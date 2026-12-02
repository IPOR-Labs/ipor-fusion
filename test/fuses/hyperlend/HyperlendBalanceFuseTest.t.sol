// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

import {Errors} from "../../../contracts/libraries/errors/Errors.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {IMarketBalanceFuse} from "../../../contracts/fuses/IMarketBalanceFuse.sol";
import {HyperlendBalanceFuse} from "../../../contracts/fuses/hyperlend/HyperlendBalanceFuse.sol";
import {HyperlendPoolDataProviderMock} from "./mocks/HyperlendPoolDataProviderMock.sol";
import {HyperlendPoolAddressesProviderMock} from "./mocks/HyperlendPoolAddressesProviderMock.sol";
import {HyperlendPriceOracleMiddlewareMock} from "./mocks/HyperlendPriceOracleMiddlewareMock.sol";
import {HyperlendTokenMock} from "./mocks/HyperlendTokenMock.sol";

/// @notice Stands in for a Plasma Vault: keeps the substrates and the price oracle middleware in its own storage and
///         runs the balance fuse by delegatecall, as the vault does.
contract HyperlendBalanceFuseVaultHarness {
    function grantMarketSubstrates(uint256 marketId_, bytes32[] calldata substrates_) external {
        PlasmaVaultConfigLib.grantMarketSubstrates(marketId_, substrates_);
    }

    function setPriceOracleMiddleware(address priceOracleMiddleware_) external {
        PlasmaVaultLib.setPriceOracleMiddleware(priceOracleMiddleware_);
    }

    function balanceOf(address fuse_) external returns (uint256) {
        (bool success, bytes memory result) = fuse_.delegatecall(abi.encodeCall(IMarketBalanceFuse.balanceOf, ()));
        if (!success) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
        return abi.decode(result, (uint256));
    }
}

/// @title HyperlendBalanceFuseTest
/// @notice Floor-rule tests of HyperlendBalanceFuse: F + max(0, C - D), never negative, no revert when underwater.
/// @dev Expected values are literal numbers worked out by hand from the prices below, not computed by the library.
contract HyperlendBalanceFuseTest is Test {
    uint256 internal constant MARKET_ID = IporFusionMarkets.HYPERLEND;
    uint256 internal constant PRICE_DECIMALS = 8;
    uint256 internal constant WHYPE_PRICE = 40e8; // $40
    uint256 internal constant USDC_PRICE = 1e8; // $1
    uint256 internal constant OTHER_PRICE = 2e8; // $2

    address internal constant POOL = address(0x1001);

    HyperlendBalanceFuseVaultHarness internal vault;
    HyperlendBalanceFuse internal fuse;
    HyperlendPoolDataProviderMock internal dataProvider;
    HyperlendPoolAddressesProviderMock internal addressesProvider;
    HyperlendPriceOracleMiddlewareMock internal oracle;

    HyperlendTokenMock internal whype; // 18 decimals, $40
    HyperlendTokenMock internal usdc; // 6 decimals, $1
    HyperlendTokenMock internal other; // 18 decimals, $2

    function setUp() public {
        vault = new HyperlendBalanceFuseVaultHarness();
        dataProvider = new HyperlendPoolDataProviderMock();
        addressesProvider = new HyperlendPoolAddressesProviderMock(POOL, address(dataProvider));
        oracle = new HyperlendPriceOracleMiddlewareMock();
        vault.setPriceOracleMiddleware(address(oracle));
        fuse = new HyperlendBalanceFuse(MARKET_ID, address(addressesProvider));

        whype = new HyperlendTokenMock("Wrapped HYPE", "WHYPE", 18);
        usdc = new HyperlendTokenMock("USD Coin", "USDC", 6);
        other = new HyperlendTokenMock("Other", "OTH", 18);

        oracle.setPrice(address(whype), WHYPE_PRICE, PRICE_DECIMALS);
        oracle.setPrice(address(usdc), USDC_PRICE, PRICE_DECIMALS);
        oracle.setPrice(address(other), OTHER_PRICE, PRICE_DECIMALS);

        bytes32[] memory words = new bytes32[](3);
        words[0] = _assetWord(address(whype));
        words[1] = _assetWord(address(usdc));
        words[2] = _assetWord(address(other));
        vault.grantMarketSubstrates(MARKET_ID, words);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // constructor
    // ---------------------------------------------------------------------------------------------------------------

    function test_constructor_setsImmutables() public view {
        assertEq(fuse.VERSION(), address(fuse), "version");
        assertEq(fuse.MARKET_ID(), MARKET_ID, "market id");
        assertEq(fuse.HYPERLEND_POOL_ADDRESSES_PROVIDER(), address(addressesProvider), "provider");
    }

    function test_constructor_revertsOnZeroMarketId() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendBalanceFuse(0, address(addressesProvider));
    }

    function test_constructor_revertsOnZeroProvider() public {
        vm.expectRevert(Errors.WrongAddress.selector);
        new HyperlendBalanceFuse(MARKET_ID, address(0));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // floor rule
    // ---------------------------------------------------------------------------------------------------------------

    function test_balanceOf_underwaterPositionNextToFreeDepositIsWorthFreeDeposit() public {
        _setPosition(whype, 10e18, 0, true); // C = $400
        _setPosition(usdc, 50e6, 0, false); // F = $50
        _setPosition(other, 0, 500e18, false); // D = $1000, shortfall $600

        assertEq(vault.balanceOf(address(fuse)), 50e18, "F only, the shortfall does not reduce F");
    }

    function test_balanceOf_onlyUnderwaterPositionIsZeroAndDoesNotRevert() public {
        _setPosition(whype, 10e18, 0, true); // C = $400
        _setPosition(other, 0, 500e18, false); // D = $1000

        assertEq(vault.balanceOf(address(fuse)), 0, "floored at zero");
    }

    function test_balanceOf_healthyPositionIsFreePlusCollateralMinusDebt() public {
        _setPosition(whype, 10e18, 0, true); // C = $400
        _setPosition(usdc, 50e6, 0, false); // F = $50
        _setPosition(other, 0, 50e18, false); // D = $100

        assertEq(vault.balanceOf(address(fuse)), 350e18, "F + C - D = 50 + 400 - 100");
    }

    function test_balanceOf_collateralEqualToDebtIsFreeSupply() public {
        _setPosition(whype, 10e18, 0, true); // C = $400
        _setPosition(usdc, 50e6, 0, false); // F = $50
        _setPosition(other, 0, 200e18, false); // D = $400

        assertEq(vault.balanceOf(address(fuse)), 50e18, "C == D leaves F");
    }

    function test_balanceOf_collateralOnlyNoDebt() public {
        _setPosition(whype, 10e18, 0, true);

        assertEq(vault.balanceOf(address(fuse)), 400e18, "C");
    }

    function test_balanceOf_emptyPositionIsZeroWithoutPriceReads() public {
        oracle.setRevertAll(true); // proves no price is read for assets without a position

        assertEq(vault.balanceOf(address(fuse)), 0, "no position");
    }

    function test_balanceOf_emptySubstrateListIsZero() public {
        bytes32[] memory words = new bytes32[](0);
        vault.grantMarketSubstrates(MARKET_ID, words);

        assertEq(vault.balanceOf(address(fuse)), 0, "no substrates");
    }

    function test_balanceOf_skipsMaxLtvAndUnknownWords() public {
        bytes32[] memory words = new bytes32[](4);
        words[0] = bytes32((uint256(0x01) << 248) | 0.5e18); // MaxLtv
        words[1] = bytes32((uint256(0x02) << 248) | uint160(address(whype))); // unknown tag, would carry WHYPE
        words[2] = _assetWord(address(usdc));
        words[3] = bytes32(0);
        vault.grantMarketSubstrates(MARKET_ID, words);

        _setPosition(whype, 10e18, 0, true); // not granted as an Asset word, must not count
        _setPosition(usdc, 50e6, 0, false);

        assertEq(vault.balanceOf(address(fuse)), 50e18, "only the USDC Asset word counts");
    }

    function test_balanceOf_stableAndVariableDebtBothCount() public {
        _setPosition(whype, 10e18, 0, true); // C = $400
        dataProvider.setPosition(address(vault), address(other), 0, 50e18, 25e18, false); // D = $150

        assertEq(vault.balanceOf(address(fuse)), 250e18, "C - (stable + variable)");
    }

    function test_balanceOf_zeroPriceWithPositionReverts() public {
        oracle.setPrice(address(whype), 0, PRICE_DECIMALS);
        _setPosition(whype, 10e18, 0, true);

        vm.expectRevert(Errors.UnsupportedQuoteCurrencyFromOracle.selector);
        vault.balanceOf(address(fuse));
    }

    function test_balanceOf_zeroPriceWithoutPositionDoesNotRevert() public {
        oracle.setPrice(address(whype), 0, PRICE_DECIMALS);
        _setPosition(usdc, 50e6, 0, false);

        assertEq(vault.balanceOf(address(fuse)), 50e18, "unpriced asset without a position is ignored");
    }

    function test_balanceOf_roundsDebtUpAndSupplyDown() public {
        // USDC at a 18-decimal price of 0.999999999999999999: 1_000_001 units are worth 1_000_000.999999999999999998.. WAD
        oracle.setPrice(address(usdc), 999_999_999_999_999_999, 18);
        _setPosition(usdc, 1_000_001, 0, true); // C = 1_000_000_999_999_999_998.99.. -> down
        _setPosition(other, 0, 500_000_000_000_000_000, false); // D = 1e18 exactly ($2 * 0.5)

        // C rounds down to 1_000_000_999_999_999_998, D = 1e18 -> C - D = 999_999_999_998
        assertEq(vault.balanceOf(address(fuse)), 999_999_999_998, "C floored, D exact");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _setPosition(HyperlendTokenMock token_, uint256 supply_, uint256 variableDebt_, bool flag_) internal {
        dataProvider.setPosition(address(vault), address(token_), supply_, 0, variableDebt_, flag_);
    }

    function _assetWord(address asset_) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(asset_)));
    }
}

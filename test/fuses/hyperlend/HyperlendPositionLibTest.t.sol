// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

import {Errors} from "../../../contracts/libraries/errors/Errors.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {IHyperlendPoolAddressesProvider} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPoolAddressesProvider.sol";
import {IHyperlendPoolDataProvider} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPoolDataProvider.sol";
import {HyperlendPositionLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendPositionLib.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {HyperlendPositionLibHarness} from "./mocks/HyperlendPositionLibHarness.sol";
import {HyperlendPoolDataProviderMock} from "./mocks/HyperlendPoolDataProviderMock.sol";
import {HyperlendPoolAddressesProviderMock} from "./mocks/HyperlendPoolAddressesProviderMock.sol";
import {HyperlendPriceOracleMiddlewareMock} from "./mocks/HyperlendPriceOracleMiddlewareMock.sol";
import {HyperlendTokenMock} from "./mocks/HyperlendTokenMock.sol";

/// @title HyperlendPositionLibTest
/// @notice Unit and fuzz tests of HyperlendPositionLib (C, F, D in USD and the LTV cap check) on mocks.
/// @dev The library runs inside `HyperlendPositionLibHarness`, which keeps the market substrates and the price oracle
///      middleware in its own storage, as a fuse sees them under delegatecall. Expected values come from literal
///      numbers or from the floor/ceil helpers of this test, never from the library.
contract HyperlendPositionLibTest is Test {
    /// @dev Inputs of the position fuzz test, grouped in a struct to keep the stack small.
    struct PositionFuzz {
        uint256 whypeSupply;
        uint256 whypeDebt;
        uint256 usdcSupply;
        uint256 usdcDebt;
        uint256 usdcStableShare;
        uint256 whypePrice;
        uint256 usdcPrice;
        bool whypeFlag;
        bool usdcFlag;
        bool usdcPriceIn18Decimals;
    }

    uint256 internal constant MARKET_ID = IporFusionMarkets.HYPERLEND;
    uint256 internal constant WAD = 1e18;
    uint256 internal constant GLOBAL_MAX_LTV = 0.8e18;

    uint256 internal constant PRICE_DECIMALS = 8;
    uint256 internal constant WHYPE_PRICE = 40e8; // $40
    uint256 internal constant USDC_PRICE = 1e8; // $1
    uint256 internal constant DAI_PRICE = 1e8; // $1, an 18-decimal asset whose USD value equals its amount in wei
    uint256 internal constant OTHER_PRICE = 2e8; // $2
    uint256 internal constant ODD_PRICE = 3_712_345_679; // $37.12345679, drops 8 decimals with a remainder

    address internal constant POOL = address(0x1001);
    address internal constant STRANGER = address(0xBEEF);

    HyperlendPositionLibHarness internal harness;
    HyperlendPoolDataProviderMock internal dataProvider;
    HyperlendPoolAddressesProviderMock internal addressesProvider;
    HyperlendPriceOracleMiddlewareMock internal oracle;

    HyperlendTokenMock internal whype; // 18 decimals
    HyperlendTokenMock internal usdc; // 6 decimals
    HyperlendTokenMock internal dai; // 18 decimals
    HyperlendTokenMock internal other; // 18 decimals

    function setUp() public {
        harness = new HyperlendPositionLibHarness();
        dataProvider = new HyperlendPoolDataProviderMock();
        addressesProvider = new HyperlendPoolAddressesProviderMock(POOL, address(dataProvider));
        oracle = new HyperlendPriceOracleMiddlewareMock();
        harness.setPriceOracleMiddleware(address(oracle));

        whype = new HyperlendTokenMock("Wrapped HYPE", "WHYPE", 18);
        usdc = new HyperlendTokenMock("USD Coin", "USDC", 6);
        dai = new HyperlendTokenMock("Dai", "DAI", 18);
        other = new HyperlendTokenMock("Other", "OTH", 18);

        oracle.setPrice(address(whype), WHYPE_PRICE, PRICE_DECIMALS);
        oracle.setPrice(address(usdc), USDC_PRICE, PRICE_DECIMALS);
        oracle.setPrice(address(dai), DAI_PRICE, PRICE_DECIMALS);
        oracle.setPrice(address(other), OTHER_PRICE, PRICE_DECIMALS);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // getPositionUsd
    // ---------------------------------------------------------------------------------------------------------------

    function test_getPositionUsd_splitsSupplyByCollateralFlag() public {
        _grantAllAssets();
        _setPosition(whype, 10e18, 0, 0, true); // $400 collateral
        _setPosition(usdc, 1_000e6, 0, 0, false); // $1000 free supply

        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, 400e18, "flagged supply is collateral");
        assertEq(f, 1_000e18, "unflagged supply is free supply");
        assertEq(d, 0, "no debt");

        // the flag alone moves the whole supply of an asset between C and F
        _setPosition(whype, 10e18, 0, 0, false);
        _setPosition(usdc, 1_000e6, 0, 0, true);
        (c, f, d) = _position();
        assertEq(c, 1_000e18, "flag flipped on: collateral");
        assertEq(f, 400e18, "flag flipped off: free supply");
        assertEq(d, 0, "still no debt");
    }

    function test_getPositionUsd_debtIsStablePlusVariable() public {
        _grantAllAssets();
        _setPosition(usdc, 0, 3e6, 7e6, false); // $3 stable + $7 variable
        _setPosition(dai, 0, 0, 5e18, false); // $5 variable

        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, 0, "no collateral");
        assertEq(f, 0, "no free supply");
        assertEq(d, 15e18, "debt = stable + variable over all assets");
    }

    function test_getPositionUsd_roundsSupplyDownAndDebtUp_18DecimalAsset() public {
        _grantAllAssets();
        oracle.setPrice(address(whype), ODD_PRICE, PRICE_DECIMALS);
        oracle.setPrice(address(other), ODD_PRICE, PRICE_DECIMALS);
        _setPosition(whype, 1e18 + 1, 0, 1e18 + 1, true);
        _setPosition(other, 1e18 + 1, 0, 0, false);

        (uint256 c, uint256 f, uint256 d) = _position();
        // (1e18 + 1) * 3_712_345_679 / 1e8 = 37_123_456_790_000_000_037.12345679
        assertEq(c, 37_123_456_790_000_000_037, "collateral rounded down");
        assertEq(f, 37_123_456_790_000_000_037, "free supply rounded down");
        assertEq(d, 37_123_456_790_000_000_038, "debt rounded up");
        assertEq(c, _floorUsd(1e18 + 1, 18, ODD_PRICE, PRICE_DECIMALS), "helper floor");
        assertEq(d, _ceilUsd(1e18 + 1, 18, ODD_PRICE, PRICE_DECIMALS), "helper ceil");
    }

    function test_getPositionUsd_roundsSupplyDownAndDebtUp_6DecimalAssetWith18DecimalPrice() public {
        _grantAllAssets();
        oracle.setPrice(address(usdc), 999_999_999_999_999_999, 18);
        _setPosition(usdc, 1_000_001, 0, 1_000_001, true);

        (uint256 c, uint256 f, uint256 d) = _position();
        // 1_000_001 * 999_999_999_999_999_999 / 1e6 = 1_000_000_999_999_999_998.999999
        assertEq(c, 1_000_000_999_999_999_998, "collateral rounded down");
        assertEq(f, 0, "no free supply");
        assertEq(d, 1_000_000_999_999_999_999, "debt rounded up");
    }

    function test_getPositionUsd_6DecimalAssetWith8DecimalPriceIsExact() public {
        _grantAllAssets();
        oracle.setPrice(address(usdc), 99_987_654, PRICE_DECIMALS);
        _setPosition(usdc, 1_234_567, 0, 1_234_567, false);

        (, uint256 f, uint256 d) = _position();
        // 14 value decimals are scaled up to 18, so neither side rounds
        assertEq(f, 1_234_414_580_358_180_000, "free supply exact");
        assertEq(d, 1_234_414_580_358_180_000, "debt exact");
    }

    function test_getPositionUsd_skipsNonAssetWords() public {
        // every non-Asset word carries the WHYPE address in its low bits; WHYPE has a position that would show up
        // (or revert on its price read) if any of these words were taken as an asset
        bytes32[] memory words = new bytes32[](6);
        words[0] = _maxLtvWord(0.5e18);
        words[1] = bytes32((uint256(0x02) << 248) | uint160(address(whype))); // unknown tag
        words[2] = bytes32((uint256(0xff) << 248) | uint160(address(whype))); // unknown tag
        words[3] = bytes32((uint256(1) << 200) | uint160(address(whype))); // tag 0x00 with dirty bits 247..160
        words[4] = bytes32(0);
        words[5] = _assetWord(address(usdc));
        harness.grantMarketSubstrates(MARKET_ID, words);

        _setPosition(whype, 10e18, 0, 1e18, true);
        _setPosition(usdc, 100e6, 0, 0, false);
        oracle.setRevertForAsset(address(whype), true);

        vm.expectCall(address(dataProvider), _userReserveDataCall(address(whype)), 0);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(usdc)), 1);
        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, 0, "no collateral from non-Asset words");
        assertEq(f, 100e18, "only the USDC Asset word counts");
        assertEq(d, 0, "no debt from non-Asset words");
    }

    function test_getPositionUsd_noPositionReadsNoPrice() public {
        _grantAllAssets();
        _setPosition(whype, 0, 0, 0, true); // collateral flag on an empty reserve
        oracle.setRevertAll(true);

        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, 0, "c");
        assertEq(f, 0, "f");
        assertEq(d, 0, "d");

        // twin: a position forces a price read, so the switch really guards the read
        _setPosition(usdc, 1, 0, 0, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlendPriceOracleMiddlewareMock.HyperlendPriceOracleMiddlewareMockPriceRead.selector,
                address(usdc)
            )
        );
        harness.getPositionUsd(MARKET_ID, address(addressesProvider));
    }

    function test_getPositionUsd_emptySubstrateListMakesNoCall() public {
        dataProvider.setRevertOnRead(true);
        oracle.setRevertAll(true);

        vm.expectCall(address(addressesProvider), _poolDataProviderCall(), 0);
        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c + f + d, 0, "empty list is worth 0");
    }

    function test_getPositionUsd_revertsOnZeroPriceWithSupply() public {
        _grantAllAssets();
        oracle.setPrice(address(whype), 0, PRICE_DECIMALS);
        _setPosition(whype, 1, 0, 0, true);

        vm.expectRevert(Errors.UnsupportedQuoteCurrencyFromOracle.selector);
        harness.getPositionUsd(MARKET_ID, address(addressesProvider));
    }

    function test_getPositionUsd_revertsOnZeroPriceWithDebtOnly() public {
        _grantAllAssets();
        oracle.setPrice(address(usdc), 0, PRICE_DECIMALS);
        _setPosition(usdc, 0, 0, 1, false);

        vm.expectRevert(Errors.UnsupportedQuoteCurrencyFromOracle.selector);
        harness.getPositionUsd(MARKET_ID, address(addressesProvider));
    }

    function test_getPositionUsd_zeroPriceWithoutPositionDoesNotRevert() public {
        _grantAllAssets();
        oracle.setPrice(address(whype), 0, PRICE_DECIMALS);
        _setPosition(usdc, 100e6, 0, 0, false);

        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, 0, "c");
        assertEq(f, 100e18, "f");
        assertEq(d, 0, "d");
    }

    function test_getPositionUsd_readsOnlyPositionOfVault() public {
        _grantAllAssets();
        dataProvider.setPosition(STRANGER, address(whype), 10e18, 0, 1e18, true);

        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c + f + d, 0, "a position of another account is not read");

        // twin: the same position on the vault is read
        _setPosition(whype, 10e18, 0, 1e18, true);
        (c, f, d) = _position();
        assertEq(c, 400e18, "c");
        assertEq(d, 40e18, "d");
    }

    function test_getPositionUsd_ungrantedAssetIsInvisible() public {
        bytes32[] memory words = new bytes32[](1);
        words[0] = _assetWord(address(whype));
        harness.grantMarketSubstrates(MARKET_ID, words);

        _setPosition(whype, 10e18, 0, 0, true);
        _setPosition(other, 1e18, 0, 5e18, true);
        oracle.setRevertForAsset(address(other), true);

        vm.expectCall(address(dataProvider), _userReserveDataCall(address(other)), 0);
        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, 400e18, "only the granted asset counts");
        assertEq(f, 0, "f");
        assertEq(d, 0, "debt on an ungranted asset is invisible (accepted, documented in the README)");
    }

    function test_getPositionUsd_underwaterPositionReturnsComponentsWithoutRevert() public {
        _grantAllAssets();
        _setPosition(whype, 10e18, 0, 0, true); // C = $400
        _setPosition(usdc, 0, 0, 1_000e6, false); // D = $1000
        _setPosition(dai, 50e18, 0, 0, false); // F = $50

        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, 400e18, "c");
        assertEq(f, 50e18, "f");
        assertEq(d, 1_000e18, "d");
    }

    function test_getPositionUsd_oneDataProviderCallAndOnePriceReadPerAsset() public {
        bytes32[] memory words = new bytes32[](5);
        words[0] = _assetWord(address(whype));
        words[1] = _maxLtvWord(0.5e18);
        words[2] = _assetWord(address(usdc));
        words[3] = _assetWord(address(dai));
        words[4] = _assetWord(address(other));
        harness.grantMarketSubstrates(MARKET_ID, words);

        _setPosition(whype, 10e18, 0, 1e18, true);
        _setPosition(usdc, 100e6, 0, 10e6, false);
        _setPosition(dai, 0, 0, 1e18, false);
        // `other` has no position: one data read, no price read

        vm.expectCall(address(addressesProvider), _poolDataProviderCall(), 1);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(whype)), 1);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(usdc)), 1);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(dai)), 1);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(other)), 1);
        vm.expectCall(address(oracle), _priceCall(address(whype)), 1);
        vm.expectCall(address(oracle), _priceCall(address(usdc)), 1);
        vm.expectCall(address(oracle), _priceCall(address(dai)), 1);
        vm.expectCall(address(oracle), _priceCall(address(other)), 0);
        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, 400e18, "c");
        assertEq(f, 100e18, "f");
        assertEq(d, 40e18 + 10e18 + 1e18, "d");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // checkLtvCap
    // ---------------------------------------------------------------------------------------------------------------

    function test_checkLtvCap_noDebtPassesWithoutPriceReads() public {
        bytes32[] memory words = new bytes32[](3);
        words[0] = _assetWord(address(whype));
        words[1] = _assetWord(address(usdc));
        words[2] = _maxLtvWord(0);
        harness.grantMarketSubstrates(MARKET_ID, words);

        _setPosition(whype, 10e18, 0, 0, true);
        _setPosition(usdc, 100e6, 0, 0, false);
        oracle.setRevertAll(true);

        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0);

        // twin: 1 wei of debt makes the check price the collateral first
        _setPosition(usdc, 100e6, 0, 1, false);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlendPriceOracleMiddlewareMock.HyperlendPriceOracleMiddlewareMockPriceRead.selector,
                address(whype)
            )
        );
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_noDebtIgnoresMalformedMaxLtv() public {
        bytes32 malformed = _malformedMaxLtvWord();
        bytes32[] memory words = new bytes32[](2);
        words[0] = _assetWord(address(whype));
        words[1] = malformed;
        harness.grantMarketSubstrates(MARKET_ID, words);
        _setPosition(whype, 10e18, 0, 0, true);

        // with no debt the LTV is 0, so the MaxLtv words are not read at all
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_malformedMaxLtvRevertsWithDebt() public {
        bytes32 malformed = _malformedMaxLtvWord();
        bytes32[] memory words = new bytes32[](3);
        words[0] = _assetWord(address(whype));
        words[1] = _assetWord(address(usdc));
        words[2] = malformed;
        harness.grantMarketSubstrates(MARKET_ID, words);
        _setPosition(whype, 10e18, 0, 0, true); // C = $400
        _setPosition(usdc, 0, 0, 1e6, false); // D = $1, far below any cap

        vm.expectRevert(
            abi.encodeWithSelector(HyperlendSubstrateLib.HyperlendInvalidMaxLtvSubstrate.selector, malformed)
        );
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_equalityPasses() public {
        _grantAllAssets();
        _setPosition(whype, 10e18, 0, 0, true); // C = $400
        _setPosition(dai, 0, 0, 200e18, false); // D = $200 = 0.5 * C

        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0.5e18);
    }

    function test_checkLtvCap_oneWeiOfDebtAboveCapRevertsWithArguments() public {
        _grantAllAssets();
        _setPosition(whype, 10e18, 0, 0, true); // C = $400
        _setPosition(dai, 0, 0, 200e18 + 1, false); // D = $200 + 1 wei

        vm.expectRevert(_capExceeded(200e18 + 1, 400e18, 0.5e18));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0.5e18);
    }

    function test_checkLtvCap_oneWeiOfCollateralBelowCapRevertsWithArguments() public {
        _grantAllAssets();
        _setPosition(dai, 400e18 - 1, 0, 0, true); // C = $400 - 1 wei
        _setPosition(usdc, 0, 0, 200e6, false); // D = $200

        vm.expectRevert(_capExceeded(200e18, 400e18 - 1, 0.5e18));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0.5e18);
    }

    function test_checkLtvCap_zeroCollateralWithDebtAlwaysReverts() public {
        _grantAllAssets();
        _setPosition(usdc, 1_000e6, 0, 1e6, false); // free supply $1000, D = $1, C = 0

        vm.expectRevert(_capExceeded(1e18, 0, 1e18));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 1e18);

        _setPosition(usdc, 0, 0, 1, false); // 1 wei of USDC debt = 1e12 wei of USD
        vm.expectRevert(_capExceeded(1e12, 0, 1e18));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 1e18);
    }

    function test_checkLtvCap_freeSupplyDoesNotEnterCollateral() public {
        _grantAllAssets();
        _setPosition(whype, 3.75e18, 0, 0, true); // C = $150
        _setPosition(usdc, 10_000e6, 0, 100e6, false); // F = $10000, D = $100

        vm.expectRevert(_capExceeded(100e18, 150e18, 0.5e18));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0.5e18);

        // twin: the same USDC supply with the flag on enters C and the check passes
        _setPosition(usdc, 10_000e6, 0, 100e6, true);
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0.5e18);
    }

    function test_checkLtvCap_freeSupplyAssetWithoutPriceDoesNotBlock() public {
        _grantAllAssets();
        _setPosition(whype, 10e18, 0, 0, true); // C = $400
        _setPosition(usdc, 0, 0, 100e6, false); // D = $100
        _setPosition(other, 1_000e18, 0, 0, false); // free supply only
        oracle.setRevertForAsset(address(other), true);

        vm.expectCall(address(oracle), _priceCall(address(other)), 0);
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_collateralFlaggedAssetIsPriced() public {
        // twin of the test above: with the flag on, the asset enters C and its price is read
        _grantAllAssets();
        _setPosition(whype, 10e18, 0, 0, true);
        _setPosition(usdc, 0, 0, 100e6, false);
        _setPosition(other, 1_000e18, 0, 0, true);
        oracle.setRevertForAsset(address(other), true);

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperlendPriceOracleMiddlewareMock.HyperlendPriceOracleMiddlewareMockPriceRead.selector,
                address(other)
            )
        );
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_revertsOnZeroPriceOfDebtAsset() public {
        _grantAllAssets();
        _setPosition(whype, 10e18, 0, 0, true);
        _setPosition(usdc, 0, 0, 100e6, false);
        oracle.setPrice(address(usdc), 0, PRICE_DECIMALS);

        vm.expectRevert(Errors.UnsupportedQuoteCurrencyFromOracle.selector);
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_revertsOnZeroPriceOfCollateralAsset() public {
        _grantAllAssets();
        _setPosition(whype, 10e18, 0, 0, true);
        _setPosition(usdc, 0, 0, 100e6, false);
        oracle.setPrice(address(whype), 0, PRICE_DECIMALS);

        vm.expectRevert(Errors.UnsupportedQuoteCurrencyFromOracle.selector);
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_effectiveCapIsLowestOfGlobalAndSubstrates() public {
        _setPosition(whype, 10e18, 0, 0, true); // C = $400
        _setPosition(dai, 0, 0, 200e18, false); // D = $200, LTV 50%

        // two MaxLtv words below the global limit: the lowest wins
        _grantAssetsWith(_maxLtvWord(0.6e18), _maxLtvWord(0.45e18));
        vm.expectRevert(_capExceeded(200e18, 400e18, 0.45e18));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);

        // a MaxLtv word above the global limit is clipped to the global limit
        _grantAssetsWith(_maxLtvWord(0.9e18), bytes32(0));
        vm.expectRevert(_capExceeded(200e18, 400e18, 0.4e18));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0.4e18);

        // a MaxLtv word at exactly the position LTV passes
        _grantAssetsWith(_maxLtvWord(0.5e18), bytes32(0));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);

        // no MaxLtv word: the global limit alone
        _grantAllAssets();
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0.5e18);
        vm.expectRevert(_capExceeded(200e18, 400e18, 0.5e18 - 1));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0.5e18 - 1);
    }

    function test_checkLtvCap_maxLtvZeroBlocksAnyDebt() public {
        _grantAssetsWith(_maxLtvWord(0), bytes32(0));
        _setPosition(whype, 1_000_000e18, 0, 0, true); // C = $40M
        _setPosition(dai, 0, 0, 1, false); // D = 1 wei

        vm.expectRevert(_capExceeded(1, 40_000_000e18, 0));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_roundingWorksAgainstBorrower() public {
        _grantAllAssets();
        oracle.setPrice(address(whype), ODD_PRICE, PRICE_DECIMALS);
        oracle.setPrice(address(other), ODD_PRICE, PRICE_DECIMALS);
        // the same nominal amount at the same price on both sides: collateral rounds down, debt rounds up
        _setPosition(whype, 1e18 + 1, 0, 0, true);
        _setPosition(other, 0, 0, 1e18 + 1, false);

        vm.expectRevert(_capExceeded(37_123_456_790_000_000_038, 37_123_456_790_000_000_037, 1e18));
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 1e18);
    }

    function test_checkLtvCap_oneDataProviderCallPerAsset() public {
        _grantAssetsWith(_maxLtvWord(0.7e18), bytes32(0));
        _setPosition(whype, 10e18, 0, 0, true);
        _setPosition(usdc, 50e6, 0, 100e6, false);
        _setPosition(dai, 0, 0, 1e18, false);

        vm.expectCall(address(addressesProvider), _poolDataProviderCall(), 1);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(whype)), 1);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(usdc)), 1);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(dai)), 1);
        vm.expectCall(address(dataProvider), _userReserveDataCall(address(other)), 1);
        vm.expectCall(address(oracle), _priceCall(address(whype)), 1);
        vm.expectCall(address(oracle), _priceCall(address(usdc)), 1);
        vm.expectCall(address(oracle), _priceCall(address(dai)), 1);
        vm.expectCall(address(oracle), _priceCall(address(other)), 0);
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    function test_checkLtvCap_emptySubstrateListMakesNoCall() public {
        dataProvider.setRevertOnRead(true);
        oracle.setRevertAll(true);

        vm.expectCall(address(addressesProvider), _poolDataProviderCall(), 0);
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), 0);
    }

    function test_checkLtvCap_debtOnUngrantedAssetIsInvisible() public {
        bytes32[] memory words = new bytes32[](1);
        words[0] = _assetWord(address(whype));
        harness.grantMarketSubstrates(MARKET_ID, words);
        _setPosition(whype, 10e18, 0, 0, true);
        _setPosition(other, 0, 0, 1_000e18, false); // far above any cap, but the asset has no grant

        // accepted side effect, documented in the README: grant changes are not validated against open positions
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), GLOBAL_MAX_LTV);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // fuzz
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Random positions: WHYPE (18 decimals) as collateral, USDC (6 decimals) as debt, prices with 8 decimals, a
    ///      MaxLtv word and a global limit; a free supply without a price is always present and must never be read.
    function testFuzz_checkLtvCap_revertsIffDebtTimesWadAboveCapTimesCollateral(
        uint256 collateralAmount_,
        uint256 collateralPrice_,
        uint256 debtAmount_,
        uint256 debtPrice_,
        uint256 maxLtvWord_,
        uint256 globalMaxLtv_
    ) public {
        collateralAmount_ = bound(collateralAmount_, 0, 1e30);
        collateralPrice_ = bound(collateralPrice_, 1, 1e14);
        debtAmount_ = bound(debtAmount_, 0, 1e18);
        debtPrice_ = bound(debtPrice_, 1, 1e12);
        maxLtvWord_ = bound(maxLtvWord_, 0, WAD);
        globalMaxLtv_ = bound(globalMaxLtv_, 1, WAD);

        _grantAssetsWith(_maxLtvWord(maxLtvWord_), bytes32(0));
        oracle.setPrice(address(whype), collateralPrice_, PRICE_DECIMALS);
        oracle.setPrice(address(usdc), debtPrice_, PRICE_DECIMALS);
        oracle.setRevertForAsset(address(other), true);
        _setPosition(whype, collateralAmount_, 0, 0, true);
        _setPosition(usdc, 0, 0, debtAmount_, false);
        _setPosition(other, 1e24, 0, 0, false);

        if (debtAmount_ == 0) {
            oracle.setRevertAll(true);
            harness.checkLtvCap(MARKET_ID, address(addressesProvider), globalMaxLtv_);
            return;
        }

        uint256 expectedC = _floorUsd(collateralAmount_, 18, collateralPrice_, PRICE_DECIMALS);
        uint256 expectedD = _ceilUsd(debtAmount_, 6, debtPrice_, PRICE_DECIMALS);
        uint256 effective = maxLtvWord_ < globalMaxLtv_ ? maxLtvWord_ : globalMaxLtv_;

        if (expectedD * WAD > effective * expectedC) {
            vm.expectRevert(_capExceeded(expectedD, expectedC, effective));
        }
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), globalMaxLtv_);
    }

    /// @dev Positions at the cap boundary: 18-decimal assets at $1, so the USD value equals the amount in wei and the
    ///      debt can sit exactly on, just under or just over `cap * C / 1e18`.
    function testFuzz_checkLtvCap_boundary(uint256 collateralUsd_, uint256 cap_, uint256 delta_, bool above_) public {
        collateralUsd_ = bound(collateralUsd_, 1, 1e30);
        cap_ = bound(cap_, 0, WAD);
        delta_ = bound(delta_, 0, 3);

        uint256 boundaryDebt = (cap_ * collateralUsd_) / WAD;
        uint256 debtUsd;
        if (above_) {
            debtUsd = boundaryDebt + 1 + delta_;
        } else {
            debtUsd = boundaryDebt > delta_ ? boundaryDebt - delta_ : 0;
        }

        oracle.setPrice(address(other), 1e8, PRICE_DECIMALS);
        _grantAllAssets();
        _setPosition(dai, collateralUsd_, 0, 0, true);
        _setPosition(other, 0, 0, debtUsd, false);

        bool expectedRevert = debtUsd * WAD > cap_ * collateralUsd_;
        assertEq(expectedRevert, above_, "test arithmetic: only debt above the boundary breaks the cap");

        if (expectedRevert) {
            vm.expectRevert(_capExceeded(debtUsd, collateralUsd_, cap_));
        }
        harness.checkLtvCap(MARKET_ID, address(addressesProvider), cap_);
    }

    /// @dev Random positions on an 18-decimal and a 6-decimal asset, random flags, a random stable/variable split and
    ///      a price with 8 or 18 decimals: C, F, D match the floor/ceil arithmetic of this test.
    function testFuzz_getPositionUsd_matchesIndependentArithmetic(PositionFuzz memory input_) public {
        input_.whypeSupply = bound(input_.whypeSupply, 0, 1e30);
        input_.whypeDebt = bound(input_.whypeDebt, 0, 1e30);
        input_.usdcSupply = bound(input_.usdcSupply, 0, 1e18);
        input_.usdcDebt = bound(input_.usdcDebt, 0, 1e18);
        input_.usdcStableShare = bound(input_.usdcStableShare, 0, input_.usdcDebt);
        input_.whypePrice = bound(input_.whypePrice, 1, 1e14);
        uint256 usdcPriceDecimals = input_.usdcPriceIn18Decimals ? 18 : PRICE_DECIMALS;
        input_.usdcPrice = bound(input_.usdcPrice, 1, input_.usdcPriceIn18Decimals ? 1e24 : 1e14);

        _grantAllAssets();
        oracle.setPrice(address(whype), input_.whypePrice, PRICE_DECIMALS);
        oracle.setPrice(address(usdc), input_.usdcPrice, usdcPriceDecimals);
        _setPosition(whype, input_.whypeSupply, 0, input_.whypeDebt, input_.whypeFlag);
        _setPosition(
            usdc,
            input_.usdcSupply,
            input_.usdcStableShare,
            input_.usdcDebt - input_.usdcStableShare,
            input_.usdcFlag
        );

        (uint256 expectedC, uint256 expectedF, uint256 expectedD) = _expectedPosition(input_, usdcPriceDecimals);

        (uint256 c, uint256 f, uint256 d) = _position();
        assertEq(c, expectedC, "collateral");
        assertEq(f, expectedF, "free supply");
        assertEq(d, expectedD, "debt");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _position() internal view returns (uint256 c, uint256 f, uint256 d) {
        return harness.getPositionUsd(MARKET_ID, address(addressesProvider));
    }

    function _setPosition(
        HyperlendTokenMock token_,
        uint256 supply_,
        uint256 stableDebt_,
        uint256 variableDebt_,
        bool flag_
    ) internal {
        dataProvider.setPosition(address(harness), address(token_), supply_, stableDebt_, variableDebt_, flag_);
    }

    /// @dev Grants the four assets (WHYPE, USDC, DAI, OTHER) and no MaxLtv word.
    function _grantAllAssets() internal {
        bytes32[] memory words = new bytes32[](4);
        words[0] = _assetWord(address(whype));
        words[1] = _assetWord(address(usdc));
        words[2] = _assetWord(address(dai));
        words[3] = _assetWord(address(other));
        harness.grantMarketSubstrates(MARKET_ID, words);
    }

    /// @dev Grants the four assets plus one or two extra words (a zero `extraB_` is left out).
    function _grantAssetsWith(bytes32 extraA_, bytes32 extraB_) internal {
        bytes32[] memory words = new bytes32[](extraB_ == bytes32(0) ? 5 : 6);
        words[0] = _assetWord(address(whype));
        words[1] = extraA_;
        words[2] = _assetWord(address(usdc));
        words[3] = _assetWord(address(dai));
        words[4] = _assetWord(address(other));
        if (extraB_ != bytes32(0)) {
            words[5] = extraB_;
        }
        harness.grantMarketSubstrates(MARKET_ID, words);
    }

    function _assetWord(address asset_) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(asset_)));
    }

    function _maxLtvWord(uint256 value_) internal pure returns (bytes32) {
        return bytes32((uint256(0x01) << 248) | value_);
    }

    /// @dev MaxLtv tag 0x01 with a non-zero reserved bit (bit 100) and a value of 0.5e18.
    function _malformedMaxLtvWord() internal pure returns (bytes32) {
        return bytes32((uint256(0x01) << 248) | (uint256(1) << 100) | 0.5e18);
    }

    function _capExceeded(
        uint256 debtUsd_,
        uint256 collateralUsd_,
        uint256 maxLtv_
    ) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperlendPositionLib.HyperlendLtvCapExceeded.selector,
                debtUsd_,
                collateralUsd_,
                maxLtv_
            );
    }

    function _userReserveDataCall(address asset_) internal view returns (bytes memory) {
        return abi.encodeCall(IHyperlendPoolDataProvider.getUserReserveData, (asset_, address(harness)));
    }

    function _poolDataProviderCall() internal pure returns (bytes memory) {
        return abi.encodeCall(IHyperlendPoolAddressesProvider.getPoolDataProvider, ());
    }

    function _priceCall(address asset_) internal pure returns (bytes memory) {
        return abi.encodeCall(IPriceOracleMiddleware.getAssetPrice, (asset_));
    }

    /// @dev Expected C, F, D of the position fuzz test, from the floor/ceil helpers of this test.
    function _expectedPosition(
        PositionFuzz memory input_,
        uint256 usdcPriceDecimals_
    ) internal pure returns (uint256 expectedC, uint256 expectedF, uint256 expectedD) {
        uint256 whypeSupplyUsd = _floorUsd(input_.whypeSupply, 18, input_.whypePrice, PRICE_DECIMALS);
        uint256 usdcSupplyUsd = _floorUsd(input_.usdcSupply, 6, input_.usdcPrice, usdcPriceDecimals_);
        expectedC = (input_.whypeFlag ? whypeSupplyUsd : 0) + (input_.usdcFlag ? usdcSupplyUsd : 0);
        expectedF = (input_.whypeFlag ? 0 : whypeSupplyUsd) + (input_.usdcFlag ? 0 : usdcSupplyUsd);
        expectedD = _ceilUsd(input_.whypeDebt, 18, input_.whypePrice, PRICE_DECIMALS);
        expectedD += _ceilUsd(input_.usdcDebt, 6, input_.usdcPrice, usdcPriceDecimals_);
    }

    /// @dev amount * price in `tokenDecimals_ + priceDecimals_` decimals, scaled to 18 decimals, rounded down.
    function _floorUsd(
        uint256 amount_,
        uint256 tokenDecimals_,
        uint256 price_,
        uint256 priceDecimals_
    ) internal pure returns (uint256) {
        uint256 value = amount_ * price_;
        uint256 decimals = tokenDecimals_ + priceDecimals_;
        if (decimals >= 18) {
            return value / 10 ** (decimals - 18);
        }
        return value * 10 ** (18 - decimals);
    }

    /// @dev amount * price in `tokenDecimals_ + priceDecimals_` decimals, scaled to 18 decimals, rounded up.
    function _ceilUsd(
        uint256 amount_,
        uint256 tokenDecimals_,
        uint256 price_,
        uint256 priceDecimals_
    ) internal pure returns (uint256) {
        uint256 value = amount_ * price_;
        uint256 decimals = tokenDecimals_ + priceDecimals_;
        if (decimals >= 18) {
            uint256 divisor = 10 ** (decimals - 18);
            uint256 quotient = value / divisor;
            return value % divisor == 0 ? quotient : quotient + 1;
        }
        return value * 10 ** (18 - decimals);
    }
}

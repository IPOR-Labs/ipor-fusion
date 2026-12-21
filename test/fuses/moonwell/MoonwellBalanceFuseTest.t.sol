// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {MoonwellBalanceFuse} from "../../../contracts/fuses/moonwell/MoonwellBalanceFuse.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";
import {IMoonwellHealthCheckBalanceFuse} from "../../../contracts/fuses/moonwell/ext/IMoonwellHealthCheckBalanceFuse.sol";
import {TransientStorageLib} from "../../../contracts/transient_storage/TransientStorageLib.sol";
import {PlasmaVaultStorageLib} from "../../../contracts/libraries/PlasmaVaultStorageLib.sol";

/// @dev Test-only underlying token with configurable decimals.
contract MoonwellBalanceFuseTestToken {
    uint8 private immutable _DECIMALS;

    constructor(uint8 decimals_) {
        _DECIMALS = decimals_;
    }

    function decimals() external view returns (uint8) {
        return _DECIMALS;
    }
}

/// @dev Test-only mToken stub with per-account supply and debt.
contract MoonwellBalanceFuseTestMToken {
    address public underlying;
    mapping(address => uint256) public supplied;
    mapping(address => uint256) public borrowed;

    constructor(address underlying_) {
        underlying = underlying_;
    }

    function set(address account_, uint256 supplied_, uint256 borrowed_) external {
        supplied[account_] = supplied_;
        borrowed[account_] = borrowed_;
    }

    /// @dev Interest accrued by the next accruing call, added to the debt
    uint256 public accrualOnDebt;

    function setAccrual(uint256 accrualOnDebt_) external {
        accrualOnDebt = accrualOnDebt_;
    }

    /// @dev Accrues like the real mToken: the debt grows by `accrualOnDebt` on the first accruing call
    function _accrue(address account_) private {
        if (accrualOnDebt != 0) {
            borrowed[account_] += accrualOnDebt;
            accrualOnDebt = 0;
        }
    }

    function balanceOfUnderlying(address account_) external returns (uint256) {
        _accrue(account_);
        return supplied[account_];
    }

    function borrowBalanceCurrent(address account_) external returns (uint256) {
        _accrue(account_);
        return borrowed[account_];
    }

    /// @dev Accrues the market for the position read of the final check
    function exchangeRateCurrent() external returns (uint256) {
        return 1e18;
    }

    /// @dev Stale on purpose: returns the debt as of the last accrual, never accrues
    function borrowBalanceStored(address account_) external view returns (uint256) {
        return borrowed[account_];
    }
}

/// @dev Test-only price oracle middleware stub returning one fixed price for every asset.
contract MoonwellBalanceFuseTestMiddleware {
    uint256 public price;
    uint256 public priceDecimals;

    function setPrice(uint256 price_, uint256 priceDecimals_) external {
        price = price_;
        priceDecimals = priceDecimals_;
    }

    function getAssetPrice(address) external view returns (uint256, uint256) {
        return (price, priceDecimals);
    }
}

/// @dev Test-only comptroller: one entered market, a fixed oracle that returns a zero price
contract MoonwellBalanceFuseTestComptroller {
    address public immutable ENTERED;

    constructor(address entered_) {
        ENTERED = entered_;
    }

    function getAssetsIn(address) external view returns (address[] memory assets) {
        assets = new address[](1);
        assets[0] = ENTERED;
    }

    function oracle() external view returns (address) {
        return address(this);
    }

    function getUnderlyingPrice(address) external pure returns (uint256) {
        return 0;
    }
}

/// @dev Test-only stand-in for a Plasma Vault: stores the middleware in the vault storage slot and
///      runs the fuse through delegatecall, bubbling the revert data.
contract MoonwellBalanceFuseTestHarness {
    function setMiddleware(address middleware_) external {
        PlasmaVaultLib.setPriceOracleMiddleware(middleware_);
    }

    /// @dev Sets the vault's own underlying, the value PlasmaVault.asset() returns
    function setAsset(address asset_) external {
        PlasmaVaultStorageLib.getERC4626Storage().asset = asset_;
    }

    /// @dev Records a deferred health check for the market, as a health-lowering action would
    function recordDeferredCheck(uint256 slot_, address comptroller_) external {
        TransientStorageLib.tstore(bytes32(slot_), bytes32(uint256(uint160(comptroller_))));
    }

    function recorded(uint256 slot_) external view returns (address) {
        return address(uint160(uint256(TransientStorageLib.tload(bytes32(slot_)))));
    }

    function run(address fuse_, bytes memory data_) external returns (bytes memory result) {
        bool ok;
        (ok, result) = fuse_.delegatecall(data_);
        if (!ok) {
            assembly {
                revert(add(result, 32), mload(result))
            }
        }
    }
}

/// @title MoonwellBalanceFuseTest
/// @notice Unit tests of MoonwellBalanceFuse through a delegatecall harness, without a fork
contract MoonwellBalanceFuseTest is Test {
    MoonwellBalanceFuse private _fuse;
    MoonwellBalanceFuseTestHarness private _harness;
    MoonwellBalanceFuseTestMiddleware private _middleware;

    address private constant OTHER_VAULT = address(0xBEEF);

    function setUp() public {
        _fuse = new MoonwellBalanceFuse(1);
        _harness = new MoonwellBalanceFuseTestHarness();
        _middleware = new MoonwellBalanceFuseTestMiddleware();
        _harness.setMiddleware(address(_middleware));
    }

    function _mToken(uint8 tokenDecimals_) private returns (MoonwellBalanceFuseTestMToken) {
        return new MoonwellBalanceFuseTestMToken(address(new MoonwellBalanceFuseTestToken(tokenDecimals_)));
    }

    function _substrates(address mToken_) private pure returns (bytes32[] memory substrates) {
        substrates = new bytes32[](1);
        substrates[0] = PlasmaVaultConfigLib.addressToBytes32(mToken_);
    }

    function _call(address mToken_, address vault_) private returns (bytes memory) {
        return
            _harness.run(
                address(_fuse),
                abi.encodeWithSignature("balanceOf(bytes32[],address)", _substrates(mToken_), vault_)
            );
    }

    function _balance(address mToken_, address vault_) private returns (uint256) {
        return abi.decode(_call(mToken_, vault_), (uint256));
    }

    function _balanceOfMarket(bytes32[] memory substrates_) private returns (uint256) {
        return
            abi.decode(
                _harness.run(
                    address(_fuse),
                    abi.encodeWithSignature("balanceOf(bytes32[],address)", substrates_, address(_harness))
                ),
                (uint256)
            );
    }

    function _twoSubstrates(address a_, address b_) private pure returns (bytes32[] memory substrates) {
        substrates = new bytes32[](2);
        substrates[0] = PlasmaVaultConfigLib.addressToBytes32(a_);
        substrates[1] = PlasmaVaultConfigLib.addressToBytes32(b_);
    }

    /// @notice Controlled boundary test of the supply-leg cast. Only with combined decimals of exactly 18
    ///         (token 0 + price 18) did the previous int256(price) cast return 0 instead of reverting with
    ///         MathOverflow: price 2**255 times one raw unit equals type(int256).min, which passes
    ///         convertToWadInt unchanged and falls under the zero floor. SafeCast must now revert.
    function testShouldRevertWhenPriceExceedsInt256MaxOnSupplyLeg() public {
        MoonwellBalanceFuseTestMToken mToken = _mToken(0);
        mToken.set(address(_harness), 1, 0);
        _middleware.setPrice(2 ** 255, 18);

        vm.expectRevert(abi.encodeWithSelector(SafeCast.SafeCastOverflowedUintToInt.selector, uint256(2 ** 255)));
        _call(address(mToken), address(_harness));
    }

    function testShouldRevertWhenPriceIsZero() public {
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        mToken.set(address(_harness), 100e6, 0);
        _middleware.setPrice(0, 18);

        vm.expectRevert(MoonwellBalanceFuse.MoonwellBalanceFuseInvalidPrice.selector);
        _call(address(mToken), address(_harness));
    }

    function testShouldReturnSuppliedMinusBorrowedInWad() public {
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        mToken.set(address(_harness), 100e6, 30e6);
        _middleware.setPrice(2e18, 18);

        assertEq(_balance(address(mToken), address(_harness)), 140e18);
    }

    function testShouldFloorAtZeroWhenDebtExceedsSupply() public {
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        mToken.set(address(_harness), 10e6, 30e6);
        _middleware.setPrice(2e18, 18);

        assertEq(_balance(address(mToken), address(_harness)), 0);
    }

    /// @notice The two-argument overload values the vault passed in, not the caller of the delegatecall
    function testShouldValueTheVaultPassedToTheOverloadViaDelegatecall() public {
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        mToken.set(address(_harness), 500e6, 0);
        mToken.set(OTHER_VAULT, 10e6, 0);
        _middleware.setPrice(2e18, 18);

        uint256 other = _balance(address(mToken), OTHER_VAULT);
        uint256 own = _balance(address(mToken), address(_harness));

        assertEq(other, 20e18, "other vault value");
        assertEq(own, 1000e18, "harness value");
        assertTrue(other != own, "values differ");
    }

    /// @notice IL-9739: an mToken that is the vault's own underlying is idle and PlasmaVault counts it live, so the
    ///         market must not count its supply a second time (before the fix NAV held it twice)
    function testShouldSkipSupplyOfMTokenThatIsTheVaultUnderlying() public {
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        mToken.set(address(_harness), 100e6, 0);
        _middleware.setPrice(2e18, 18);
        _harness.setAsset(address(mToken));

        assertEq(_balance(address(mToken), address(_harness)), 0, "idle underlying mToken is not counted again");
    }

    /// @notice IL-9739: only the supply leg of the underlying mToken is skipped; the other mTokens are counted and the
    ///         debt of the underlying mToken is still subtracted
    function testShouldKeepOtherSuppliesAndDebtOfUnderlyingMToken() public {
        MoonwellBalanceFuseTestMToken underlyingMToken = _mToken(6);
        MoonwellBalanceFuseTestMToken otherMToken = _mToken(6);
        underlyingMToken.set(address(_harness), 100e6, 10e6);
        otherMToken.set(address(_harness), 50e6, 0);
        _middleware.setPrice(2e18, 18);
        _harness.setAsset(address(underlyingMToken));

        // (50 other supply - 10 debt) * 2 = 80; the 100 of idle underlying supply is left to the vault
        assertEq(_balanceOfMarket(_twoSubstrates(address(underlyingMToken), address(otherMToken))), 80e18);
    }

    /// @notice IL-9739: a vault whose underlying is not a granted mToken is valued as before
    function testShouldCountSupplyWhenVaultUnderlyingIsAnotherToken() public {
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        mToken.set(address(_harness), 100e6, 30e6);
        _middleware.setPrice(2e18, 18);
        _harness.setAsset(mToken.underlying());

        assertEq(_balance(address(mToken), address(_harness)), 140e18);
    }

    /// @notice IL-9739: the skip applies only to the calling vault; the overload valuing another vault counts its supply
    function testShouldNotSkipWhenOverloadValuesAnotherVault() public {
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        mToken.set(OTHER_VAULT, 10e6, 0);
        _middleware.setPrice(2e18, 18);
        _harness.setAsset(address(mToken));

        assertEq(_balance(address(mToken), OTHER_VAULT), 20e18);
    }

    function testShouldReturnZeroForEmptySubstrateListCalledDirectly() public {
        bytes32[] memory empty = new bytes32[](0);
        assertEq(_fuse.balanceOf(empty, OTHER_VAULT), 0);
    }

    /// @notice The debt of the skipped underlying mToken is accrued before it is subtracted: with a stored read the
    ///         10e6 of pending interest would be missed
    function testShouldAccrueDebtOfSkippedUnderlyingMToken() public {
        MoonwellBalanceFuseTestMToken underlyingMToken = _mToken(6);
        MoonwellBalanceFuseTestMToken otherMToken = _mToken(6);
        underlyingMToken.set(address(_harness), 100e6, 10e6);
        underlyingMToken.setAccrual(10e6);
        otherMToken.set(address(_harness), 50e6, 0);
        _middleware.setPrice(2e18, 18);
        _harness.setAsset(address(underlyingMToken));

        // (50 other supply - (10 stored + 10 accrued) debt) * 2 = 60
        assertEq(_balanceOfMarket(_twoSubstrates(address(underlyingMToken), address(otherMToken))), 60e18);
        assertEq(underlyingMToken.borrowed(address(_harness)), 20e6, "debt accrued on the venue");
    }

    /// @notice The marker the supply, borrow and enable-market fuses query before deferring their check
    function testShouldReportHealthCheckMarker() public view {
        assertTrue(_fuse.supportsHealthFactorCheckAfterExecute());
        assertTrue(IMoonwellHealthCheckBalanceFuse(address(_fuse)).supportsHealthFactorCheckAfterExecute());
    }

    /// @notice `balanceOf()` runs the deferred check; the two-argument overload leaves the record untouched
    function testShouldNotRunFinalCheckInTheOverload() public {
        uint256 slot = _recordSlot();
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        mToken.set(address(_harness), 100e6, 30e6);
        _middleware.setPrice(2e18, 18);
        // the final position read of this comptroller reverts with a known error (zero price of an entered debt market)
        _harness.recordDeferredCheck(slot, address(new MoonwellBalanceFuseTestComptroller(address(mToken))));

        // the overload does not run the check: no revert, record still there
        assertEq(_balance(address(mToken), address(_harness)), 140e18, "overload values the vault");
        assertTrue(_harness.recorded(slot) != address(0), "record untouched by the overload");

        // balanceOf() runs it and fails with exactly the error of the final position read
        vm.expectRevert(
            abi.encodeWithSelector(MoonwellPositionLib.MoonwellPositionLibInvalidPrice.selector, address(mToken))
        );
        _harness.run(address(_fuse), abi.encodeWithSignature("balanceOf()"));
    }

    /// @notice A passing final check of `balanceOf()` clears the record
    function testShouldClearTheRecordWhenBalanceOfRunsTheFinalCheck() public {
        uint256 slot = _recordSlot();
        MoonwellBalanceFuseTestMToken mToken = _mToken(6);
        // no debt on the venue: the final check passes
        mToken.set(address(_harness), 100e6, 0);
        _harness.recordDeferredCheck(slot, address(new MoonwellBalanceFuseTestComptroller(address(mToken))));
        assertTrue(_harness.recorded(slot) != address(0), "record set");

        _harness.run(address(_fuse), abi.encodeWithSignature("balanceOf()"));

        assertEq(_harness.recorded(slot), address(0), "record cleared by balanceOf()");
    }

    function _recordSlot() private pure returns (uint256) {
        return uint256(keccak256(abi.encode(uint256(1), MoonwellPositionLib.MOONWELL_HEALTH_CHECK_TRANSIENT_SLOT)));
    }
}

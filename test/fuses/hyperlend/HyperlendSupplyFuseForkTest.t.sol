// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {TransientStorageLib} from "../../../contracts/transient_storage/TransientStorageLib.sol";
import {HyperlendSupplyFuse} from "../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {HyperlendPositionLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendPositionLib.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {HyperlendForkTestBase} from "./HyperlendForkTestBase.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @notice Test-only fuse that copies the transient outputs of a fuse into an event, so the test can read what
///         `enterTransient` / `exitTransient` wrote (transient storage belongs to the vault)
contract HyperlendTransientOutputsProbeFuse {
    address public immutable VERSION;
    uint256 public immutable MARKET_ID;

    event TransientOutputs(bytes32[] outputs);

    constructor(uint256 marketId_) {
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    function probe(address fuse_) external {
        emit TransientOutputs(TransientStorageLib.getOutputs(fuse_));
    }
}

/// @title HyperlendSupplyFuseForkTest
/// @notice IL-9776 T11. `HyperlendSupplyFuse` on a HyperEVM fork, everything through `PlasmaVault.execute`:
///         supply and withdraw of WHYPE and USDC (K3), the LTV cap on the withdrawal of a collateral-flagged asset
///         (K5), no cap on supply and on withdrawal of an unflagged asset (K6), the substrate list (K7) and the
///         transient entry points.
/// @dev Cap scenario used by most tests: 100 WHYPE collateral and a USDC debt worth 10% of the collateral, with a
///      MaxLtv substrate of 0.3 (the effective cap is min(global 0.98, 0.3)). Withdrawing 66 WHYPE leaves LTV
///      ~0.294 (passes), withdrawing 67 WHYPE leaves ~0.303 (rejected). Expected values come from the test's own
///      arithmetic (`_usdValue`), never from `HyperlendPositionLib`. Where a price move creates the breach, the VAULT
///      view is moved (`_mockVaultPrice`), because the cap uses the vault price oracle; the Hyperlend pool keeps its
///      own prices, so the pool never blocks the withdrawal itself.
contract HyperlendSupplyFuseForkTest is HyperlendForkTestBase {
    uint256 internal constant COLLATERAL = 100e18;
    uint256 internal constant CAP = 0.3e18;

    HyperlendTransientOutputsProbeFuse internal probeFuse;

    function _forkBlock() internal pure override returns (uint256) {
        return 2;
    }

    function setUp() public override {
        super.setUp();
        probeFuse = new HyperlendTransientOutputsProbeFuse(HYPERLEND_MARKET_ID);
        address[] memory fuses = new address[](1);
        fuses[0] = address(probeFuse);
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).addFuses(fuses);
    }

    // ------------------------------------------------------------------ K3: supply and withdraw

    function test_SupplyWithdraw_Whype() public {
        _dealToVault(C.WHYPE, 10e18);

        _execute(_supplyAction(C.WHYPE, 10e18));
        assertApproxEqAbs(_supplied(C.WHYPE), 10e18, ROUNDING_TOLERANCE, "aToken after supply");
        assertEq(IERC20(C.WHYPE).balanceOf(address(vault)), 0, "WHYPE left the vault");
        assertEq(_poolAllowance(C.WHYPE), 0, "pool allowance consumed by the supply");

        _execute(_withdrawAction(C.WHYPE, 4e18));
        assertApproxEqAbs(_supplied(C.WHYPE), 6e18, ROUNDING_TOLERANCE, "aToken after partial withdraw");
        assertEq(IERC20(C.WHYPE).balanceOf(address(vault)), 4e18, "WHYPE received");

        _execute(_withdrawAction(C.WHYPE, type(uint256).max));
        assertLe(_supplied(C.WHYPE), 1, "aToken drained");
        assertApproxEqAbs(IERC20(C.WHYPE).balanceOf(address(vault)), 10e18, ROUNDING_TOLERANCE, "WHYPE back");
    }

    function test_SupplyWithdraw_Usdc() public {
        _dealToVault(C.USDC, 1_000e6);

        _execute(_supplyAction(C.USDC, 1_000e6));
        assertApproxEqAbs(_supplied(C.USDC), 1_000e6, ROUNDING_TOLERANCE, "aToken after supply");
        assertEq(IERC20(C.USDC).balanceOf(address(vault)), 0, "USDC left the vault");
        assertEq(_poolAllowance(C.USDC), 0, "pool allowance consumed by the supply");

        _execute(_withdrawAction(C.USDC, 400e6));
        assertApproxEqAbs(_supplied(C.USDC), 600e6, ROUNDING_TOLERANCE, "aToken after partial withdraw");
        assertEq(IERC20(C.USDC).balanceOf(address(vault)), 400e6, "USDC received");

        _execute(_withdrawAction(C.USDC, type(uint256).max));
        assertLe(_supplied(C.USDC), 1, "aToken drained");
        assertApproxEqAbs(IERC20(C.USDC).balanceOf(address(vault)), 1_000e6, ROUNDING_TOLERANCE, "USDC back");
    }

    function test_Supply_ClipsToVaultBalance() public {
        _dealToVault(C.WHYPE, 10e18);

        _execute(_supplyAction(C.WHYPE, 50e18));

        assertApproxEqAbs(_supplied(C.WHYPE), 10e18, ROUNDING_TOLERANCE, "only the vault balance is supplied");
        assertEq(IERC20(C.WHYPE).balanceOf(address(vault)), 0, "vault wallet emptied");
        assertEq(_poolAllowance(C.WHYPE), 0, "pool allowance consumed by the clipped supply");
    }

    // ------------------------------------------------------------------ K5: cap on withdrawal of a flagged asset

    function test_Withdraw_FlaggedWhype_AboveCap_Reverts() public {
        _openCapPosition();
        uint256 suppliedBefore = _supplied(C.WHYPE);
        uint256 debtBefore = _debt(C.USDC);

        // independent arithmetic: after withdrawing 67 WHYPE the LTV is above the 0.3 cap
        assertTrue(_ltvAboveCap(COLLATERAL - 67e18), "scenario: 67 WHYPE out breaches the cap");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE is flagged as collateral");

        _executeExpectPartialRevert(
            _withdrawAction(C.WHYPE, 67e18),
            HyperlendPositionLib.HyperlendLtvCapExceeded.selector
        );

        assertEq(_supplied(C.WHYPE), suppliedBefore, "aToken balance unchanged");
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertTrue(_collateralFlag(C.WHYPE), "flag unchanged");
    }

    /// @dev Full-balance exit of a flagged asset: the flag is read BEFORE the pool call (a full withdrawal clears it
    ///      on the pool), so the cap still applies. Position: 100 WHYPE + USDC supply worth 20% of it (both
    ///      flagged), USDC debt worth 10%. Removing ALL WHYPE leaves debt / collateral = 0.5, above the 0.3 cap but
    ///      far below the pool limit, so the pool accepts the withdrawal and only the fuse cap can reject it.
    function test_Withdraw_FlaggedWhype_FullBalance_AboveCap_Reverts() public {
        _openCapPosition();
        _supplyUsdcFlag(_amountForUsd(C.USDC, _usdValue(C.WHYPE, COLLATERAL) / 5), true);
        uint256 suppliedBefore = _supplied(C.WHYPE);
        uint256 usdcSuppliedBefore = _supplied(C.USDC);
        uint256 debtBefore = _debt(C.USDC);

        assertTrue(_collateralFlag(C.WHYPE), "WHYPE is flagged as collateral");
        assertTrue(_collateralFlag(C.USDC), "USDC is flagged as collateral");
        assertTrue(_ltvAboveCap(0), "scenario: with all WHYPE out the position is above the cap");

        // precondition: the pool itself accepts the full withdrawal (no MaxLtv substrate -> only the global cap)
        uint256 snapshot = vm.snapshotState();
        _grantSubstrates(_whypeOnly());
        _execute(_withdrawAction(C.WHYPE, type(uint256).max));
        assertLe(_supplied(C.WHYPE), 1, "precondition: the pool accepts the full withdrawal");
        assertGe(_healthFactor(), 1e18, "precondition: pool health factor stays above 1");
        assertTrue(vm.revertToState(snapshot), "snapshot reverted");

        _executeExpectPartialRevert(
            _withdrawAction(C.WHYPE, type(uint256).max),
            HyperlendPositionLib.HyperlendLtvCapExceeded.selector
        );

        assertEq(_supplied(C.WHYPE), suppliedBefore, "WHYPE aToken balance unchanged");
        assertEq(_supplied(C.USDC), usdcSuppliedBefore, "USDC aToken balance unchanged");
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE flag unchanged");
    }

    function test_Withdraw_FlaggedWhype_JustUnderCap_Passes() public {
        _openCapPosition();
        uint256 debtBefore = _debt(C.USDC);

        assertFalse(_ltvAboveCap(COLLATERAL - 66e18), "scenario: 66 WHYPE out stays under the cap");

        _execute(_withdrawAction(C.WHYPE, 66e18));

        assertApproxEqAbs(_supplied(C.WHYPE), 34e18, ROUNDING_TOLERANCE, "aToken after withdraw");
        assertEq(IERC20(C.WHYPE).balanceOf(address(vault)), 66e18, "WHYPE received");
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertTrue(_collateralFlag(C.WHYPE), "flag still on");
    }

    /// @dev Breach created by a vault price move: WHYPE falls to a quarter, 10 WHYPE out leaves LTV ~0.44 > 0.3
    function test_Withdraw_FlaggedWhype_PriceMove_AboveCap_Reverts() public {
        _openCapPosition();
        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 4);
        uint256 suppliedBefore = _supplied(C.WHYPE);
        uint256 debtBefore = _debt(C.USDC);

        assertTrue(_ltvAboveCap(COLLATERAL - 10e18), "scenario: price move puts the position above the cap");

        _executeExpectPartialRevert(
            _withdrawAction(C.WHYPE, 10e18),
            HyperlendPositionLib.HyperlendLtvCapExceeded.selector
        );

        assertEq(_supplied(C.WHYPE), suppliedBefore, "aToken balance unchanged");
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertTrue(_collateralFlag(C.WHYPE), "flag unchanged");
    }

    /// @dev Twin of the test above: WHYPE falls only to a half, 10 WHYPE out leaves LTV ~0.22 <= 0.3
    function test_Withdraw_FlaggedWhype_PriceMove_UnderCap_Passes() public {
        _openCapPosition();
        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 2);

        assertFalse(_ltvAboveCap(COLLATERAL - 10e18), "scenario: mild price move stays under the cap");

        _execute(_withdrawAction(C.WHYPE, 10e18));

        assertApproxEqAbs(_supplied(C.WHYPE), 90e18, ROUNDING_TOLERANCE, "aToken after withdraw");
        assertEq(IERC20(C.WHYPE).balanceOf(address(vault)), 10e18, "WHYPE received");
    }

    // ------------------------------------------------------------------ K6: no cap without the flag, no cap on supply

    /// @dev USDC supply with the flag turned off is withdrawn while the position (driven there by a price move) is
    ///      above the cap
    function test_Withdraw_UnflaggedUsdc_AboveCap_Passes() public {
        _openCapPosition();
        uint256 usdcSupply = _usdcSupplyWorthOnePercentOfCollateral();
        _supplyUsdcFlag(usdcSupply, false);
        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 4);
        uint256 vaultUsdcBefore = IERC20(C.USDC).balanceOf(address(vault));
        uint256 debtBefore = _debt(C.USDC);

        assertFalse(_collateralFlag(C.USDC), "USDC flag is off");
        assertTrue(_ltvAboveCap(COLLATERAL), "scenario: position is above the cap before the withdrawal");

        _execute(_withdrawAction(C.USDC, usdcSupply));

        assertApproxEqAbs(
            IERC20(C.USDC).balanceOf(address(vault)) - vaultUsdcBefore,
            usdcSupply,
            ROUNDING_TOLERANCE,
            "USDC received"
        );
        assertLe(_supplied(C.USDC), ROUNDING_TOLERANCE, "USDC aToken drained");
        assertEq(_debt(C.USDC), debtBefore, "debt unchanged");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE flag unchanged");
    }

    /// @dev Twin of the test above: same position, USDC flag left on, the same withdrawal is rejected
    function test_Withdraw_FlaggedUsdc_AboveCap_Reverts() public {
        _openCapPosition();
        uint256 usdcSupply = _usdcSupplyWorthOnePercentOfCollateral();
        _supplyUsdcFlag(usdcSupply, true);
        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 4);
        uint256 suppliedBefore = _supplied(C.USDC);

        assertTrue(_collateralFlag(C.USDC), "USDC flag is on");
        // collateral after the withdrawal is the quarter-priced WHYPE only: 0.1 / 0.25 = 0.4 > 0.3
        assertTrue(_ltvAboveCap(COLLATERAL), "scenario: the position stays above the cap");

        _executeExpectPartialRevert(
            _withdrawAction(C.USDC, usdcSupply),
            HyperlendPositionLib.HyperlendLtvCapExceeded.selector
        );

        assertEq(_supplied(C.USDC), suppliedBefore, "aToken balance unchanged");
        assertTrue(_collateralFlag(C.USDC), "flag unchanged");
    }

    function test_Supply_AboveCap_Passes() public {
        _openCapPosition();
        _mockVaultPrice(C.WHYPE, _price8(C.WHYPE) / 4);
        assertTrue(_ltvAboveCap(COLLATERAL), "scenario: position is above the cap");
        uint256 suppliedBefore = _supplied(C.WHYPE);

        _dealToVault(C.WHYPE, 1e18);
        _execute(_supplyAction(C.WHYPE, 1e18));
        assertApproxEqAbs(_supplied(C.WHYPE), suppliedBefore + 1e18, ROUNDING_TOLERANCE, "WHYPE supplied");

        _dealToVault(C.USDC, 100e6);
        _execute(_supplyAction(C.USDC, 100e6));
        assertApproxEqAbs(_supplied(C.USDC), 100e6, ROUNDING_TOLERANCE, "USDC supplied");
    }

    /// @dev A malformed MaxLtv word only matters when there is debt (debt is open here): supply never reads it
    function test_Supply_MalformedMaxLtvWord_WithDebt_Passes() public {
        _openCapPosition();
        assertGt(_debt(C.USDC), 0, "debt is open");
        // tag 0x01 with dirty reserved bits (bit 100 set) is not a canonical MaxLtv word
        _grantSubstratesWithRawWord(bytes32((uint256(1) << 248) | (uint256(1) << 100) | CAP));
        uint256 suppliedBefore = _supplied(C.WHYPE);

        _dealToVault(C.WHYPE, 1e18);
        _execute(_supplyAction(C.WHYPE, 1e18));

        assertApproxEqAbs(_supplied(C.WHYPE), suppliedBefore + 1e18, ROUNDING_TOLERANCE, "supply passed");
    }

    /// @dev Twin: with the same malformed word and the same debt a withdrawal of the flagged asset reaches the cap
    ///      check and is rejected for the malformed word
    function test_Withdraw_FlaggedWhype_MalformedMaxLtvWord_WithDebt_Reverts() public {
        _openCapPosition();
        bytes32 raw = bytes32((uint256(1) << 248) | (uint256(1) << 100) | CAP);
        _grantSubstratesWithRawWord(raw);

        _executeExpectPartialRevert(
            _withdrawAction(C.WHYPE, 1e18),
            HyperlendSubstrateLib.HyperlendInvalidMaxLtvSubstrate.selector
        );
    }

    /// @dev Withdrawing an unflagged asset never reads the MaxLtv words, so a malformed word does not matter
    function test_Withdraw_UnflaggedUsdc_MalformedMaxLtvWord_Passes() public {
        _openCapPosition();
        uint256 usdcSupply = _usdcSupplyWorthOnePercentOfCollateral();
        _supplyUsdcFlag(usdcSupply, false);
        _grantSubstratesWithRawWord(bytes32((uint256(1) << 248) | (uint256(1) << 100) | CAP));

        _execute(_withdrawAction(C.USDC, usdcSupply));

        assertLe(_supplied(C.USDC), ROUNDING_TOLERANCE, "USDC aToken drained");
    }

    // ------------------------------------------------------------------ K7: asset outside the list

    function test_Enter_AssetOutsideList_Reverts_ThenPassesWhenGranted() public {
        _grantSubstrates(_whypeOnly());
        _dealToVault(C.USDC, 100e6);

        _executeExpectRevert(
            _supplyAction(C.USDC, 100e6),
            abi.encodeWithSelector(HyperlendSupplyFuse.HyperlendSupplyFuseUnsupportedAsset.selector, "enter", C.USDC)
        );
        assertEq(_supplied(C.USDC), 0, "nothing supplied");

        _grantSubstrates(_marketSubstrates());
        _execute(_supplyAction(C.USDC, 100e6));
        assertApproxEqAbs(_supplied(C.USDC), 100e6, ROUNDING_TOLERANCE, "supplied once granted");
    }

    function test_Exit_AssetOutsideList_Reverts_ThenPassesWhenGranted() public {
        _dealToVault(C.USDC, 100e6);
        _execute(_supplyAction(C.USDC, 100e6));
        _grantSubstrates(_whypeOnly());

        _executeExpectRevert(
            _withdrawAction(C.USDC, 50e6),
            abi.encodeWithSelector(HyperlendSupplyFuse.HyperlendSupplyFuseUnsupportedAsset.selector, "exit", C.USDC)
        );
        assertApproxEqAbs(_supplied(C.USDC), 100e6, ROUNDING_TOLERANCE, "balance unchanged");

        _grantSubstrates(_marketSubstrates());
        _execute(_withdrawAction(C.USDC, 50e6));
        assertEq(IERC20(C.USDC).balanceOf(address(vault)), 50e6, "withdrawn once granted");
    }

    // ------------------------------------------------------------------ transient entry points

    function test_EnterTransient_OutputsAndState() public {
        _dealToVault(C.WHYPE, 10e18);

        bytes32[] memory outputs = _executeWithOutputs(_supplyTransientActions(C.WHYPE, 10e18));

        assertEq(outputs.length, 2, "outputs length");
        assertEq(address(uint160(uint256(outputs[0]))), C.WHYPE, "output asset");
        assertEq(uint256(outputs[1]), 10e18, "output amount");
        assertApproxEqAbs(_supplied(C.WHYPE), 10e18, ROUNDING_TOLERANCE, "aToken after supply");
        assertEq(_poolAllowance(C.WHYPE), 0, "pool allowance consumed by the transient supply");
    }

    function test_EnterTransient_ClipsAmountToVaultBalance() public {
        _dealToVault(C.WHYPE, 10e18);

        bytes32[] memory outputs = _executeWithOutputs(_supplyTransientActions(C.WHYPE, 50e18));

        assertEq(uint256(outputs[1]), 10e18, "output amount is the clipped amount");
        assertApproxEqAbs(_supplied(C.WHYPE), 10e18, ROUNDING_TOLERANCE, "aToken after supply");
        assertEq(_poolAllowance(C.WHYPE), 0, "pool allowance consumed by the clipped transient supply");
    }

    function test_EnterTransient_AssetOutsideList_Reverts() public {
        _grantSubstrates(_whypeOnly());
        _dealToVault(C.USDC, 100e6);

        _executeExpectRevert(
            _supplyTransientActions(C.USDC, 100e6),
            abi.encodeWithSelector(HyperlendSupplyFuse.HyperlendSupplyFuseUnsupportedAsset.selector, "enter", C.USDC)
        );
    }

    function test_ExitTransient_OutputsAndState() public {
        _dealToVault(C.WHYPE, 10e18);
        _execute(_supplyAction(C.WHYPE, 10e18));

        bytes32[] memory outputs = _executeWithOutputs(_withdrawTransientActions(C.WHYPE, 4e18));

        assertEq(outputs.length, 2, "outputs length");
        assertEq(address(uint160(uint256(outputs[0]))), C.WHYPE, "output asset");
        assertEq(uint256(outputs[1]), 4e18, "output amount");
        assertApproxEqAbs(_supplied(C.WHYPE), 6e18, ROUNDING_TOLERANCE, "aToken after withdraw");
        assertEq(IERC20(C.WHYPE).balanceOf(address(vault)), 4e18, "WHYPE received");
    }

    function test_ExitTransient_FlaggedWhype_AboveCap_Reverts() public {
        _openCapPosition();
        uint256 suppliedBefore = _supplied(C.WHYPE);
        assertTrue(_ltvAboveCap(COLLATERAL - 67e18), "scenario: 67 WHYPE out breaches the cap");

        _executeExpectPartialRevert(
            _withdrawTransientActions(C.WHYPE, 67e18),
            HyperlendPositionLib.HyperlendLtvCapExceeded.selector
        );

        assertEq(_supplied(C.WHYPE), suppliedBefore, "aToken balance unchanged");
    }

    function test_ExitTransient_FlaggedWhype_UnderCap_Passes() public {
        _openCapPosition();
        assertFalse(_ltvAboveCap(COLLATERAL - 66e18), "scenario: 66 WHYPE out stays under the cap");

        bytes32[] memory outputs = _executeWithOutputs(_withdrawTransientActions(C.WHYPE, 66e18));

        assertEq(address(uint160(uint256(outputs[0]))), C.WHYPE, "output asset");
        assertEq(uint256(outputs[1]), 66e18, "output amount");
        assertApproxEqAbs(_supplied(C.WHYPE), 34e18, ROUNDING_TOLERANCE, "aToken after withdraw");
    }

    function test_ExitTransient_AssetOutsideList_Reverts() public {
        _dealToVault(C.USDC, 100e6);
        _execute(_supplyAction(C.USDC, 100e6));
        _grantSubstrates(_whypeOnly());

        _executeExpectRevert(
            _withdrawTransientActions(C.USDC, 50e6),
            abi.encodeWithSelector(HyperlendSupplyFuse.HyperlendSupplyFuseUnsupportedAsset.selector, "exit", C.USDC)
        );
    }

    // ------------------------------------------------------------------ helpers

    function _poolAllowance(address asset_) internal view returns (uint256) {
        return IERC20(asset_).allowance(address(vault), C.POOL);
    }

    /// @dev 100 WHYPE collateral, USDC debt worth 10% of it, then a MaxLtv substrate of 0.3 (opened under the 0.98
    ///      global cap, so the borrow itself is never limited by the substrate)
    function _openCapPosition() internal {
        uint256 collateralUsd = _usdValue(C.WHYPE, COLLATERAL);
        _openWhypeCollateralUsdcDebt(COLLATERAL, _amountForUsd(C.USDC, collateralUsd / 10));
        _grantSubstratesWithMaxLtv(CAP);
    }

    /// @dev True when debt * 1e18 > CAP * collateral, with collateral = `whypeCollateral_` WHYPE at the vault price
    ///      (the USDC and WHYPE debt are summed; only USDC debt is used by these tests)
    function _ltvAboveCap(uint256 whypeCollateral_) internal view returns (bool) {
        uint256 debtUsd = _usdValue(C.USDC, _debt(C.USDC));
        uint256 collateralUsd = _usdValue(C.WHYPE, whypeCollateral_);
        if (_collateralFlag(C.USDC)) {
            collateralUsd += _usdValue(C.USDC, _supplied(C.USDC));
        }
        return debtUsd * WAD > CAP * collateralUsd;
    }

    /// @dev USDC amount worth 1% of the 100 WHYPE collateral at the current vault price
    function _usdcSupplyWorthOnePercentOfCollateral() internal view returns (uint256) {
        return _amountForUsd(C.USDC, _usdValue(C.WHYPE, COLLATERAL) / 100);
    }

    /// @dev Supplies `amount_` USDC from a dealt balance and sets the collateral flag as requested; `deal` replaces
    ///      the vault USDC balance, so the borrowed USDC is added back
    function _supplyUsdcFlag(uint256 amount_, bool flag_) internal {
        _dealToVault(C.USDC, IERC20(C.USDC).balanceOf(address(vault)) + amount_);
        _execute(_supplyAction(C.USDC, amount_));
        if (!flag_) {
            _execute(_disableCollateralAction(C.USDC));
        }
    }

    function _whypeOnly() internal pure returns (bytes32[] memory s_) {
        s_ = new bytes32[](1);
        s_[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
    }

    function _executeWithOutputs(FuseAction[] memory actions_) internal returns (bytes32[] memory outputs_) {
        FuseAction[] memory probe = new FuseAction[](1);
        probe[0] = FuseAction(
            address(probeFuse),
            abi.encodeCall(HyperlendTransientOutputsProbeFuse.probe, (address(supplyFuse)))
        );
        vm.recordLogs();
        _execute(_concat(actions_, probe));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("TransientOutputs(bytes32[])");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics.length > 0 && logs[i].topics[0] == topic) {
                return abi.decode(logs[i].data, (bytes32[]));
            }
        }
        revert("TransientOutputs event not found");
    }

    /// @dev Expects `execute` to revert with an error of the given selector (arguments are not compared)
    function _executeExpectPartialRevert(FuseAction memory action_, bytes4 selector_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        _executeExpectPartialRevert(actions, selector_);
    }

    function _executeExpectPartialRevert(FuseAction[] memory actions_, bytes4 selector_) internal {
        vm.prank(ALPHA);
        vm.expectPartialRevert(selector_);
        vault.execute(actions_);
    }

    /// @dev Expects `execute` to revert with exactly `revertData_` (selector plus arguments)
    function _executeExpectRevert(FuseAction memory action_, bytes memory revertData_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        _executeExpectRevert(actions, revertData_);
    }

    function _executeExpectRevert(FuseAction[] memory actions_, bytes memory revertData_) internal {
        vm.prank(ALPHA);
        vm.expectRevert(revertData_);
        vault.execute(actions_);
    }
}

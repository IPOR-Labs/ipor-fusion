// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {HyperCoreCapitalFlowGatedPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowGatedPreHook.sol";
import {HyperCoreCapitalFlowFullRefreshGatedPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowFullRefreshGatedPreHook.sol";
import {HyperCoreReferencePriceGateLib} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreReferencePriceGateLib.sol";
import {HyperCoreHookWiringLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";

import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {HyperCoreGatedHookTestBase} from "./HyperCoreGatedHookTestBase.sol";

/// @title HyperCoreGatedHookSmokeTest
/// @notice Proves that `HyperCoreGatedHookTestBase` works: a vault built by the base accepts a deposit through a
///         factory-created hook in the band and rejects it out of the band, for both hook variants; all six flows
///         reach the gate; `execute` and `updateMarketsBalances` are not gated.
contract HyperCoreGatedHookSmokeTest is HyperCoreGatedHookTestBase {
    function testDepositPassesInBandGated() public {
        _assertDepositPassesInBand(HookVariant.Gated);
    }

    function testDepositPassesInBandFullRefresh() public {
        _assertDepositPassesInBand(HookVariant.FullRefreshGated);
    }

    function testDepositRevertsOutOfBandGated() public {
        _assertDepositRevertsOutOfBand(HookVariant.Gated);
    }

    function testDepositRevertsOutOfBandFullRefresh() public {
        _assertDepositRevertsOutOfBand(HookVariant.FullRefreshGated);
    }

    /// @dev Every one of the six flows passes in the band and reverts with the exact deviation error out of it.
    function testAllSixFlowsGatedBothVariants() public {
        for (uint256 variantIndex; variantIndex < 2; ++variantIndex) {
            GatedVault memory v = _deployGatedVault(HookVariant(variantIndex));
            // 3% above the reference with the Core oracle moved together (the existing 5% band stays quiet).
            uint64 highMark = _markAtDeviation(300, true);
            for (uint256 flowIndex; flowIndex < 6; ++flowIndex) {
                Flow flow = Flow(flowIndex);

                uint256 snapshot = vm.snapshotState();
                assertGt(_runFlow(v, flow), 0, "flow passes in the band");
                vm.revertToState(snapshot);
                snapshot = vm.snapshotState();

                _moveMarkWithOracle(highMark);
                _expectFlowRevert(
                    v,
                    flow,
                    abi.encodeWithSelector(
                        HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                        PERP_INDEX,
                        uint256(highMark) * 1e14,
                        uint256(REFERENCE_ANSWER) * 1e10,
                        v.maxDeviationBps
                    )
                );
                vm.revertToState(snapshot);
            }
        }
    }

    /// @dev `run` of either variant rejects `execute` and `updateMarketsBalances` with the exact error.
    function testRunRevertsUnderExecuteAndUpdateMarketsBalances() public {
        GatedVault memory gated = _deployGatedVault(HookVariant.Gated);
        GatedVault memory full = _deployGatedVault(HookVariant.FullRefreshGated);

        bytes4[2] memory selectors = [PlasmaVault.execute.selector, PlasmaVault.updateMarketsBalances.selector];
        for (uint256 i; i < 2; ++i) {
            bytes memory err = abi.encodeWithSelector(
                HyperCoreCapitalFlowGatedPreHook.HyperCorePreHookWrongSelector.selector,
                selectors[i]
            );
            vm.expectRevert(err);
            HyperCoreCapitalFlowGatedPreHook(gated.hook).run(selectors[i]);

            err = abi.encodeWithSelector(
                HyperCoreCapitalFlowFullRefreshGatedPreHook.HyperCorePreHookWrongSelector.selector,
                selectors[i]
            );
            vm.expectRevert(err);
            HyperCoreCapitalFlowFullRefreshGatedPreHook(full.hook).run(selectors[i]);
        }
    }

    /// @dev Hooks created by the factory carry the capital-flow marker and are registered with the right variant.
    function testFactoryHooksAreRegisteredAndMarked() public {
        GatedVault memory gated = _deployGatedVault(HookVariant.Gated);
        GatedVault memory full = _deployGatedVault(HookVariant.FullRefreshGated);

        assertEq(factory.getPreHookVariant(gated.hook), factory.VARIANT_GATED());
        assertEq(factory.getPreHookVariant(full.hook), factory.VARIANT_FULL_REFRESH_GATED());
        assertEq(
            HyperCoreCapitalFlowGatedPreHook(gated.hook).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID
        );
        assertEq(
            HyperCoreCapitalFlowFullRefreshGatedPreHook(full.hook).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID
        );
    }

    /// @dev With a short open on market 159 the base lets the mark move with the Core oracle: the new gate (not the
    ///      existing band) rejects, and `execute` (reduce-only order) and `updateMarketsBalances` still pass.
    function testOpenPositionOutOfBandGateRevertsAndAlphaActionsPass() public {
        GatedVault memory v = _deployGatedVault(HookVariant.Gated);
        _openPosition(v, DEFAULT_SHORT_SZI);
        uint64 highMark = _markAtDeviation(300, true);
        _moveMarkWithOracle(highMark);

        _expectFlowRevert(
            v,
            Flow.Deposit,
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                uint256(highMark) * 1e14,
                uint256(REFERENCE_ANSWER) * 1e10,
                v.maxDeviationBps
            )
        );

        _executeReduceOnlyOrder(v, 1);
        assertGt(coreWriter.lastAction().length, 0, "reduce-only order reached CoreWriter");
        _updateMarketsBalances(v);
    }

    function _assertDepositPassesInBand(HookVariant variant_) private {
        GatedVault memory v = _deployGatedVault(variant_);
        uint256 sharesBefore = v.vault.balanceOf(TestAddresses.USER);
        uint256 shares = _runFlow(v, Flow.Deposit);
        assertGt(shares, 0, "deposit returned shares");
        assertEq(v.vault.balanceOf(TestAddresses.USER), sharesBefore + shares, "shares minted to the depositor");
    }

    function _assertDepositRevertsOutOfBand(HookVariant variant_) private {
        GatedVault memory v = _deployGatedVault(variant_);
        // Mark and Core oracle move together +3%, the reference stays: 300 bps > the 200 bps band.
        uint64 highMark = _markAtDeviation(300, true);
        _moveMarkWithOracle(highMark);
        _expectFlowRevert(
            v,
            Flow.Deposit,
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                uint256(highMark) * 1e14,
                uint256(REFERENCE_ANSWER) * 1e10,
                v.maxDeviationBps
            )
        );

        // And downwards.
        uint64 lowMark = _markAtDeviation(300, false);
        _moveMarkWithOracle(lowMark);
        _expectFlowRevert(
            v,
            Flow.Deposit,
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                uint256(lowMark) * 1e14,
                uint256(REFERENCE_ANSWER) * 1e10,
                v.maxDeviationBps
            )
        );
    }
}

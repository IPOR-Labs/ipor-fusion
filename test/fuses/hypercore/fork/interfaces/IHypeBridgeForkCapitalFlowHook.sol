// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title IHypeBridgeForkCapitalFlowHook
/// @notice The marker getter of the deployed capital-flow pre-hook
interface IHypeBridgeForkCapitalFlowHook {
    // solhint-disable-next-line func-name-mixedcase
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external view returns (bytes32);
}

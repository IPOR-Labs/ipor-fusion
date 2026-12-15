// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title IAccountModeDeployedCapitalFlowPreHook
/// @notice Marker getter exposed by the deployed capital-flow pre-hook.
interface IAccountModeDeployedCapitalFlowPreHook {
    // solhint-disable-next-line func-name-mixedcase
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external view returns (bytes32);
}

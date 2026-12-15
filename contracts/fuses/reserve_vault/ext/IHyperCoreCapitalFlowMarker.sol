// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title IHyperCoreCapitalFlowMarker
/// @notice Marker getter of a HyperCore capital-flow pre-hook, read to tell such a hook from any other contract.
interface IHyperCoreCapitalFlowMarker {
    /// @notice Marker identifying a HyperCore capital-flow hook.
    /// @return Constant marker value of the hook family.
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external view returns (bytes32);
}

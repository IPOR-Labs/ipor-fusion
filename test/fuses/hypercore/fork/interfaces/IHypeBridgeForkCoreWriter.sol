// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title IHypeBridgeForkCoreWriter
/// @notice The CoreWriter system contract on HyperEVM (`0x3333...3333`), as called by the fork test
interface IHypeBridgeForkCoreWriter {
    function sendRawAction(bytes calldata data_) external;
}

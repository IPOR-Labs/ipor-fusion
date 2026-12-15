// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Minimal view of the HyperCore simulator used by RealL1Read, so that RealL1Read does not import the simulator.
interface IHyperCoreSimulatorFlags {
    function useRealL1Read() external view returns (bool);
}

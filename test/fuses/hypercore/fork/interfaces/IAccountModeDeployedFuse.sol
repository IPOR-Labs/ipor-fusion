// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title IAccountModeDeployedFuse
/// @notice Minimal view of a deployed HyperCore fuse: every fuse of the deployed market-55 set exposes these getters.
interface IAccountModeDeployedFuse {
    // solhint-disable-next-line func-name-mixedcase
    function MARKET_ID() external view returns (uint256);

    // solhint-disable-next-line func-name-mixedcase
    function VERSION() external view returns (address);
}

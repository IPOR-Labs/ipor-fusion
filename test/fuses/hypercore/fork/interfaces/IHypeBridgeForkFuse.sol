// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title IHypeBridgeForkFuse
/// @notice The two getters every deployed HyperCore fuse exposes
interface IHypeBridgeForkFuse {
    // solhint-disable-next-line func-name-mixedcase
    function MARKET_ID() external view returns (uint256);

    // solhint-disable-next-line func-name-mixedcase
    function VERSION() external view returns (address);
}

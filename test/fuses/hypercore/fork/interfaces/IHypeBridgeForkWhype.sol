// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title IHypeBridgeForkWhype
/// @notice The wrapped HYPE contract on HyperEVM (WETH9 shape), as used by the fork test
interface IHypeBridgeForkWhype {
    function deposit() external payable;

    function withdraw(uint256 amount_) external;

    function transfer(address to_, uint256 amount_) external returns (bool);

    function balanceOf(address account_) external view returns (uint256);
}

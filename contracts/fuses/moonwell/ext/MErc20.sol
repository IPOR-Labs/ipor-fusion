// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

interface MErc20 {
    function mint(uint256 mintAmount) external returns (uint256);
    function underlying() external view returns (address);
    function balanceOfUnderlying(address account) external returns (uint256);
    function redeemUnderlying(uint256 redeemAmount) external returns (uint256);

    /// @notice Underlying held by the market and free to redeem or borrow
    function getCash() external view returns (uint256);
    function borrow(uint256 borrowAmount) external returns (uint256);
    function repayBorrow(uint256 repayAmount) external returns (uint256);
    function borrowBalanceStored(address account) external returns (uint256);
    function borrowBalanceCurrent(address account) external returns (uint256);

    /// @notice Accrues interest of the market up to the current block and returns the exchange rate
    function exchangeRateCurrent() external returns (uint256);
    function balanceOf(address account) external returns (uint256);

    /// @notice The comptroller of the venue this market belongs to
    function comptroller() external view returns (address);
}

// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

interface MComptroller {
    /// @notice Enters multiple markets (enables them as collateral)
    /// @param mTokens The list of markets to enter
    /// @return uint[] Returns array of error codes (0=success, otherwise a failure)
    function enterMarkets(address[] calldata mTokens) external returns (uint256[] memory);

    /// @notice Exits a market (disables it as collateral)
    /// @param mToken The market to exit
    /// @return uint Returns error code (0=success, otherwise a failure)
    function exitMarket(address mToken) external returns (uint256);

    /// @notice Whether the account has entered the market (its supply there counts as collateral)
    function checkMembership(address account, address mToken) external view returns (bool);

    /// @notice Markets the account has entered; every market with debt of the account is among them
    function getAssetsIn(address account) external view returns (address[] memory);

    /// @notice Account liquidity as the venue computes it from stored balances and its own prices
    /// @return error Error code (0 = success)
    /// @return liquidity USD (WAD) the account is above the point where it can be liquidated
    /// @return shortfall USD (WAD) the account is below that point
    function getAccountLiquidity(
        address account
    ) external view returns (uint256 error, uint256 liquidity, uint256 shortfall);

    /// @notice The price oracle the venue uses for account liquidity
    function oracle() external view returns (address);

    function claimReward(address holder, address[] memory mTokens) external;

    function rewardDistributor() external view returns (address);
}

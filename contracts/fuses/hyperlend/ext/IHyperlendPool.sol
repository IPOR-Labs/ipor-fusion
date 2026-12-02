// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

/// @title IHyperlendPool
/// @notice Trimmed interface of the Hyperlend core pool (Aave V3 fork on HyperEVM, POOL_REVISION 10)
interface IHyperlendPool {
    /// @notice Supplies an `amount` of underlying asset into the reserve, receiving in return overlying aTokens
    /// @param asset The address of the underlying asset to supply
    /// @param amount The amount to be supplied
    /// @param onBehalfOf The address that will receive the aTokens
    /// @param referralCode Code used to register the integrator originating the operation (0 when not used)
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;

    /// @notice Withdraws an `amount` of underlying asset from the reserve, burning the equivalent aTokens
    /// @param asset The address of the underlying asset to withdraw
    /// @param amount The underlying amount to be withdrawn (type(uint256).max withdraws the whole aToken balance)
    /// @param to The address that will receive the underlying
    /// @return The final amount withdrawn
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);

    /// @notice Borrows an `amount` of the reserve underlying asset against the collateral of `onBehalfOf`
    /// @param asset The address of the underlying asset to borrow
    /// @param amount The amount to be borrowed
    /// @param interestRateMode The interest rate mode: 1 for Stable, 2 for Variable
    /// @param referralCode Code used to register the integrator originating the operation (0 when not used)
    /// @param onBehalfOf The address that will receive the debt
    function borrow(
        address asset,
        uint256 amount,
        uint256 interestRateMode,
        uint16 referralCode,
        address onBehalfOf
    ) external;

    /// @notice Repays a borrowed `amount` on a reserve, burning the equivalent debt tokens of `onBehalfOf`
    /// @param asset The address of the borrowed underlying asset
    /// @param amount The amount to repay (type(uint256).max repays the whole debt)
    /// @param interestRateMode The interest rate mode of the debt: 1 for Stable, 2 for Variable
    /// @param onBehalfOf The address whose debt is reduced
    /// @return The final amount repaid
    function repay(
        address asset,
        uint256 amount,
        uint256 interestRateMode,
        address onBehalfOf
    ) external returns (uint256);

    /// @notice Repays a borrowed `amount` on a reserve using the reserve aTokens of the caller
    /// @param asset The address of the borrowed underlying asset
    /// @param amount The amount to repay (type(uint256).max repays the whole debt)
    /// @param interestRateMode The interest rate mode of the debt: 1 for Stable, 2 for Variable
    /// @return The final amount repaid
    function repayWithATokens(address asset, uint256 amount, uint256 interestRateMode) external returns (uint256);

    /// @notice Enables or disables a supplied asset as collateral
    /// @param asset The address of the underlying asset supplied
    /// @param useAsCollateral True to use the supply as collateral, false otherwise
    function setUserUseReserveAsCollateral(address asset, bool useAsCollateral) external;

    /// @notice Virtual underlying balance of the reserve
    /// @param asset The address of the underlying asset of the reserve
    /// @return The virtual underlying balance of the reserve
    function getVirtualUnderlyingBalance(address asset) external view returns (uint128);

    /// @notice Returns the user account data across all the reserves
    /// @param user The address of the user
    /// @return totalCollateralBase The total collateral of the user in the base currency of the price feed
    /// @return totalDebtBase The total debt of the user in the base currency of the price feed
    /// @return availableBorrowsBase The borrowing power left of the user in the base currency of the price feed
    /// @return currentLiquidationThreshold The liquidation threshold of the user
    /// @return ltv The loan to value of the user
    /// @return healthFactor The current health factor of the user
    function getUserAccountData(
        address user
    )
        external
        view
        returns (
            uint256 totalCollateralBase,
            uint256 totalDebtBase,
            uint256 availableBorrowsBase,
            uint256 currentLiquidationThreshold,
            uint256 ltv,
            uint256 healthFactor
        );
}

// SPDX-License-Identifier: AGPL-3.0
pragma solidity 0.8.30;

/// @title IHyperlendPoolDataProvider
/// @notice Trimmed interface of the Hyperlend pool data provider
interface IHyperlendPoolDataProvider {
    /// @notice Returns the token addresses of a reserve
    /// @param asset The address of the underlying asset of the reserve
    /// @return aTokenAddress The address of the aToken
    /// @return stableDebtTokenAddress The address of the stable debt token
    /// @return variableDebtTokenAddress The address of the variable debt token
    function getReserveTokensAddresses(
        address asset
    ) external view returns (address aTokenAddress, address stableDebtTokenAddress, address variableDebtTokenAddress);

    /// @notice Returns the position of a user in a reserve
    /// @param asset The address of the underlying asset of the reserve
    /// @param user The address of the user
    function getUserReserveData(
        address asset,
        address user
    )
        external
        view
        returns (
            uint256 currentATokenBalance,
            uint256 currentStableDebt,
            uint256 currentVariableDebt,
            uint256 principalStableDebt,
            uint256 scaledVariableDebt,
            uint256 stableBorrowRate,
            uint256 liquidityRate,
            uint40 stableRateLastUpdated,
            bool usageAsCollateralEnabled
        );
}

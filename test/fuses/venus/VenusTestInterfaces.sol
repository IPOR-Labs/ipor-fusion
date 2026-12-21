// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @notice Test-only view of a Venus core pool vToken (Compound V2 fork)
interface IVenusVToken {
    function underlying() external view returns (address);

    function decimals() external view returns (uint8);

    function accrueInterest() external returns (uint256);

    function balanceOf(address account_) external view returns (uint256);

    function balanceOfUnderlying(address account_) external returns (uint256);

    function borrowBalanceCurrent(address account_) external returns (uint256);

    function borrowBalanceStored(address account_) external view returns (uint256);

    function exchangeRateStored() external view returns (uint256);

    /// @return error Venus error code
    /// @return vTokenBalance vToken balance of the account
    /// @return borrowBalance Debt of the account in underlying units
    /// @return exchangeRate Exchange rate (1e18 scale)
    function getAccountSnapshot(
        address account_
    ) external view returns (uint256 error, uint256 vTokenBalance, uint256 borrowBalance, uint256 exchangeRate);

    function getCash() external view returns (uint256);

    function totalBorrows() external view returns (uint256);

    function totalSupply() external view returns (uint256);

    function mint(uint256 mintAmount_) external returns (uint256);

    function borrow(uint256 borrowAmount_) external returns (uint256);

    function accessControlManager() external view returns (address);

    function interestRateModel() external view returns (address);
}

/// @notice Test-only view of the Venus core pool comptroller
interface IVenusComptroller {
    function admin() external view returns (address);

    function getAllMarkets() external view returns (address[] memory);

    function getAssetsIn(address account_) external view returns (address[] memory);

    function oracle() external view returns (address);

    /// @return error Error code, 0 on success
    /// @return liquidity Weighted collateral above the debt in USD (WAD)
    /// @return shortfall Debt above the weighted collateral in USD (WAD)
    function getAccountLiquidity(
        address account_
    ) external view returns (uint256 error, uint256 liquidity, uint256 shortfall);

    /// @notice Listing data of a vToken (layout confirmed on the BNB Chain fork: seven words)
    /// @return isListed True for a listed market
    /// @return collateralFactorMantissa Collateral factor, 1e18 scale (0.8e18 for USDT, USDC, BTCB and WBNB)
    /// @return isVenus True when the market receives XVS rewards
    /// @return liquidationThresholdMantissa Liquidation threshold, 1e18 scale (equal to the collateral factor of the
    ///         main markets)
    /// @return liquidationIncentiveMantissa Liquidation incentive, 1e18 scale (1.1e18)
    /// @return marketPoolId Isolated pool id (0 for the core pool)
    /// @return isBorrowAllowed True when borrowing the market is allowed
    function markets(
        address vToken_
    )
        external
        view
        returns (
            bool isListed,
            uint256 collateralFactorMantissa,
            bool isVenus,
            uint256 liquidationThresholdMantissa,
            uint256 liquidationIncentiveMantissa,
            uint96 marketPoolId,
            bool isBorrowAllowed
        );

    function checkMembership(address account_, address vToken_) external view returns (bool);

    function enterMarkets(address[] calldata vTokens_) external returns (uint256[] memory);

    function treasuryPercent() external view returns (uint256);

    function supplyCaps(address vToken_) external view returns (uint256);

    function borrowCaps(address vToken_) external view returns (uint256);

    /// @dev Action ids: MINT 0, REDEEM 1, BORROW 2, REPAY 3, SEIZE 4, LIQUIDATE 5, TRANSFER 6, ENTER_MARKET 7,
    ///      EXIT_MARKET 8
    function actionPaused(address vToken_, uint8 action_) external view returns (bool);

    function _setActionsPaused(address[] calldata vTokens_, uint8[] calldata actions_, bool paused_) external;

    function _setMarketSupplyCaps(address[] calldata vTokens_, uint256[] calldata caps_) external;

    function _setMarketBorrowCaps(address[] calldata vTokens_, uint256[] calldata caps_) external;

    function _setTreasuryData(
        address newTreasuryGuardian_,
        address newTreasuryAddress_,
        uint256 newTreasuryPercent_
    ) external returns (uint256);
}

/// @notice Test-only view of the Venus price oracle
interface IVenusOracle {
    /// @notice USD price of one whole underlying unit scaled by 1e(36 - underlying decimals), so that
    ///         amount * price / 1e18 is USD in WAD
    function getUnderlyingPrice(address vToken_) external view returns (uint256);

    /// @notice USD price of one whole `asset_` unit in the same scale; read by the redeem path of Venus
    function getPrice(address asset_) external view returns (uint256);
}

/// @notice Test-only view of the interest rate model of a Venus core pool vToken
interface IVenusInterestRateModel {
    /// @notice Borrow rate per block; `accrueInterest` reverts when it is above the maximum of the vToken
    function getBorrowRate(uint256 cash_, uint256 borrows_, uint256 reserves_) external view returns (uint256);
}

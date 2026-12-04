// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IHyperlendPoolDataProvider} from "../../../../contracts/fuses/hyperlend/ext/IHyperlendPoolDataProvider.sol";

/// @title HyperlendPoolDataProviderMock
/// @notice Configurable Hyperlend pool data provider for unit tests.
/// @dev Positions are kept per (user, asset), so a test proves that the caller passes the right user
///      (`address(this)` of the vault). `revertOnRead` makes every `getUserReserveData` revert, which proves that a
///      code path makes no read at all.
contract HyperlendPoolDataProviderMock is IHyperlendPoolDataProvider {
    /// @notice Position of a user in one reserve.
    struct Position {
        uint256 aTokenBalance;
        uint256 stableDebt;
        uint256 variableDebt;
        bool usageAsCollateralEnabled;
    }

    /// @notice Raised by `getUserReserveData` while `revertOnRead` is set.
    error HyperlendPoolDataProviderMockReadDisabled(address asset, address user);

    /// @notice When true, every `getUserReserveData` reverts.
    bool public revertOnRead;

    mapping(address user => mapping(address asset => Position)) private _positions;

    /// @notice Sets the position of `user_` in the reserve of `asset_`.
    function setPosition(
        address user_,
        address asset_,
        uint256 aTokenBalance_,
        uint256 stableDebt_,
        uint256 variableDebt_,
        bool usageAsCollateralEnabled_
    ) external {
        _positions[user_][asset_] = Position(aTokenBalance_, stableDebt_, variableDebt_, usageAsCollateralEnabled_);
    }

    /// @notice Switches the revert of `getUserReserveData` on or off.
    function setRevertOnRead(bool revertOnRead_) external {
        revertOnRead = revertOnRead_;
    }

    /// @inheritdoc IHyperlendPoolDataProvider
    function getReserveTokensAddresses(
        address
    ) external pure returns (address aTokenAddress, address stableDebtTokenAddress, address variableDebtTokenAddress) {
        return (address(0), address(0), address(0));
    }

    /// @inheritdoc IHyperlendPoolDataProvider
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
        )
    {
        if (revertOnRead) {
            revert HyperlendPoolDataProviderMockReadDisabled(asset, user);
        }
        Position memory position = _positions[user][asset];
        currentATokenBalance = position.aTokenBalance;
        currentStableDebt = position.stableDebt;
        currentVariableDebt = position.variableDebt;
        principalStableDebt = position.stableDebt;
        scaledVariableDebt = position.variableDebt;
        stableBorrowRate = 0;
        liquidityRate = 0;
        stableRateLastUpdated = 0;
        usageAsCollateralEnabled = position.usageAsCollateralEnabled;
    }
}

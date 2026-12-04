// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Errors} from "../../libraries/errors/Errors.sol";
import {IMarketBalanceFuse} from "../IMarketBalanceFuse.sol";
import {HyperlendPositionLib} from "./lib/HyperlendPositionLib.sol";

/// @title HyperlendBalanceFuse
/// @author IPOR Labs
/// @notice Fuse for the Hyperlend protocol responsible for calculating the balance of the Plasma Vault in USD
/// @dev The vault holds one account in the Hyperlend pool, and that account is the isolation unit. With C = supply
///      enabled as collateral, F = every other supply and D = the debt of all granted assets, the market is worth
///      F + max(0, C - D):
///      - F survives a liquidation, so it counts in full;
///      - an underwater account (C below D) contributes F only; its shortfall is never charged to F, the value is
///        never negative and the fuse never reverts on an underwater position, so the market does not freeze.
///      Supply values are rounded down and debt values up, so the value is never overstated by rounding.
///      Prices come from the PriceOracleMiddleware of the Plasma Vault and are read only for an asset with a
///      position. A zero price for an asset with a position reverts, because a silent zero would understate NAV.
///      The result is the USD value normalized to WAD (18 decimals). An empty substrate list gives 0. The fuse does
///      not signal bad debt: monitor the health factor of the vault account off-chain.
contract HyperlendBalanceFuse is IMarketBalanceFuse {
    /// @notice The address of this fuse version for tracking purposes
    address public immutable VERSION;

    /// @notice The market ID associated with this fuse
    uint256 public immutable MARKET_ID;

    /// @notice The address of the Hyperlend Pool Addresses Provider
    address public immutable HYPERLEND_POOL_ADDRESSES_PROVIDER;

    /// @notice Constructor to initialize the fuse
    /// @param marketId_ The unique identifier for the market configuration
    /// @param poolAddressesProvider_ The address of the Hyperlend Pool Addresses Provider
    constructor(uint256 marketId_, address poolAddressesProvider_) {
        if (marketId_ == 0) {
            revert Errors.WrongValue();
        }
        if (poolAddressesProvider_ == address(0)) {
            revert Errors.WrongAddress();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        HYPERLEND_POOL_ADDRESSES_PROVIDER = poolAddressesProvider_;
    }

    /// @notice Calculates the balance of the Plasma Vault in the Hyperlend market
    /// @dev Returns F + max(0, C - D) (see the contract NatSpec); never reverts on an underwater position.
    /// @return The balance in USD, normalized to WAD (18 decimals)
    /// @custom:revert Errors.UnsupportedQuoteCurrencyFromOracle When the oracle returns a zero price for an asset
    ///                with a position
    function balanceOf() external view override returns (uint256) {
        (uint256 collateralUsd, uint256 freeSupplyUsd, uint256 debtUsd) = HyperlendPositionLib.getPositionUsd(
            MARKET_ID,
            HYPERLEND_POOL_ADDRESSES_PROVIDER
        );

        return collateralUsd > debtUsd ? freeSupplyUsd + (collateralUsd - debtUsd) : freeSupplyUsd;
    }
}

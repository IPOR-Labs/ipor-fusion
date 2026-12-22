// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IMorpho, MarketParams, Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {MorphoBalancesLib} from "@morpho-org/morpho-blue/src/libraries/periphery/MorphoBalancesLib.sol";
import {SharesMathLib} from "@morpho-org/morpho-blue/src/libraries/SharesMathLib.sol";

import {IFuseCommon} from "../IFuseCommon.sol";
import {IFuseInstantWithdraw} from "../IFuseInstantWithdraw.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {ListaLendingSubstrateLib} from "./lib/ListaLendingSubstrateLib.sol";

/// @notice Data for entering (supplying) to a Lista Lending market
struct ListaLendingSupplyFuseEnterData {
    /// @notice The Lista Lending market ID (bytes32) to supply assets to
    bytes32 marketId;
    /// @notice The amount of loan tokens to supply
    uint256 amount;
}

/// @notice Data for exiting (withdrawing) from a Lista Lending market
struct ListaLendingSupplyFuseExitData {
    /// @notice The Lista Lending market ID (bytes32) to withdraw assets from
    bytes32 marketId;
    /// @notice The amount of loan tokens to withdraw, type(uint256).max means the whole position
    uint256 amount;
}

/**
 * @title Fuse for supplying to and withdrawing from Lista Lending markets
 * @notice Supplies the loan token of a Lista Lending market on behalf of the vault and withdraws it back
 * @dev Substrates are Lista Lending market ids (market words, see ListaLendingSubstrateLib). Only the market word is
 *      required for enter, exit and instant withdraw, so a revoked collateral word never blocks a withdrawal.
 *      The exit amount is trimmed to the vault position and to the free liquidity of Moolah, both computed
 *      from `expectedMarketBalances` (Moolah is ABI-identical to Morpho Blue for the calls used here).
 *      `accrueInterest` is not called: `withdraw` accrues itself and the view math includes the accrued interest.
 *      Alpha exit and instant withdraw share one internal `_exit`. All reads are outside any `try`, so a failing
 *      read reverts loudly. Only `Moolah.withdraw` is wrapped in `try/catch`, and only on the instant path;
 *      a failure (for example a Lista pause) emits `ListaLendingSupplyFuseExitFailed` and withdraws nothing.
 *      No transient variants are provided.
 */
contract ListaLendingSupplyFuse is IFuseCommon, IFuseInstantWithdraw {
    using SafeERC20 for ERC20;
    using MorphoBalancesLib for IMorpho;
    using SharesMathLib for uint256;

    /// @notice Address of this fuse contract version
    /// @dev Immutable value set in constructor, used for tracking and versioning
    address public immutable VERSION;

    /// @notice Market ID this fuse operates on
    /// @dev Immutable value set in constructor, used to retrieve market substrates (Lista Lending market ids)
    uint256 public immutable MARKET_ID;

    /// @notice Moolah core contract (Morpho-compatible ABI)
    /// @dev Immutable value set in constructor
    IMorpho public immutable MOOLAH;

    /// @notice Emitted when assets are supplied to a Lista Lending market
    /// @param version The address of this fuse contract version
    /// @param asset The address of the loan token supplied
    /// @param market The Lista Lending market ID
    /// @param amount The amount of assets supplied
    event ListaLendingSupplyFuseEnter(address version, address asset, bytes32 market, uint256 amount);

    /// @notice Emitted when assets are withdrawn from a Lista Lending market
    /// @param version The address of this fuse contract version
    /// @param asset The address of the loan token withdrawn
    /// @param market The Lista Lending market ID
    /// @param amount The amount of assets withdrawn
    event ListaLendingSupplyFuseExit(address version, address asset, bytes32 market, uint256 amount);

    /// @notice Emitted when an instant withdraw from a Lista Lending market fails and is skipped
    /// @param version The address of this fuse contract version
    /// @param asset The address of the loan token
    /// @param market The Lista Lending market ID
    event ListaLendingSupplyFuseExitFailed(address version, address asset, bytes32 market);

    /// @notice Thrown when a market that is not granted as a substrate is accessed
    /// @param action The action being performed ("enter" or "exit")
    /// @param marketId The market ID that is not supported
    error ListaLendingSupplyFuseUnsupportedMarket(string action, bytes32 marketId);

    /**
     * @notice Initializes the fuse with a market ID and the Moolah address
     * @param marketId_ The market ID used to identify the market substrates
     * @param moolah_ The address of the Moolah contract
     * @dev Reverts with `Errors.WrongValue` when `marketId_` is zero and with `Errors.WrongAddress` when `moolah_`
     *      is the zero address
     */
    constructor(uint256 marketId_, address moolah_) {
        if (marketId_ == 0) {
            revert Errors.WrongValue();
        }
        if (moolah_ == address(0)) {
            revert Errors.WrongAddress();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        MOOLAH = IMorpho(moolah_);
    }

    /**
     * @notice Supplies loan tokens to a Lista Lending market on behalf of the vault
     * @param data_ Market ID and amount to supply
     * @return asset The loan token supplied
     * @return market The Lista Lending market ID
     * @return amount The amount supplied
     * @dev Returns zeros without any call when the amount is zero. Core errors (pause, freeze, supply cap) pass through.
     */
    function enter(
        ListaLendingSupplyFuseEnterData memory data_
    ) public returns (address asset, bytes32 market, uint256 amount) {
        if (data_.amount == 0) {
            return (address(0), bytes32(0), 0);
        }

        if (!ListaLendingSubstrateLib.isMarketGranted(MARKET_ID, data_.marketId)) {
            revert ListaLendingSupplyFuseUnsupportedMarket("enter", data_.marketId);
        }

        MarketParams memory marketParams = MOOLAH.idToMarketParams(Id.wrap(data_.marketId));

        ERC20(marketParams.loanToken).forceApprove(address(MOOLAH), data_.amount);

        (uint256 assetsSupplied, ) = MOOLAH.supply(marketParams, data_.amount, 0, address(this), bytes(""));

        ERC20(marketParams.loanToken).forceApprove(address(MOOLAH), 0);

        asset = marketParams.loanToken;
        market = data_.marketId;
        amount = assetsSupplied;

        emit ListaLendingSupplyFuseEnter(VERSION, asset, market, amount);
    }

    /**
     * @notice Withdraws loan tokens from a Lista Lending market
     * @param data_ Market ID and amount to withdraw (type(uint256).max for the whole position)
     * @return asset The loan token withdrawn
     * @return market The Lista Lending market ID
     * @return amount The amount withdrawn
     * @dev Returns zeros without any call when the amount is zero, the vault has no supply shares, or the
     *      trimmed amount is zero. When the requested amount covers the whole position and the whole position is
     *      liquid, withdraws by shares, which clears rounding dust. Otherwise withdraws by assets
     *      `min(amount, position, free liquidity)`, so the core never reports insufficient liquidity.
     *      Core errors (pause) pass through.
     */
    function exit(
        ListaLendingSupplyFuseExitData memory data_
    ) public returns (address asset, bytes32 market, uint256 amount) {
        return _exit(data_, false);
    }

    /**
     * @notice Instant withdraw from a Lista Lending market, called by the vault
     * @param params_ params_[0] amount in the underlying asset of the vault, params_[1] Lista Lending market ID
     * @dev Only markets whose loan token is the vault asset may be configured for instant withdraw (not checked here).
     *      A failing `Moolah.withdraw` is caught and reported with `ListaLendingSupplyFuseExitFailed`.
     */
    function instantWithdraw(bytes32[] calldata params_) external override {
        _exit(ListaLendingSupplyFuseExitData(params_[1], uint256(params_[0])), true);
    }

    function _exit(
        ListaLendingSupplyFuseExitData memory data_,
        bool catchExceptions_
    ) internal returns (address asset, bytes32 market, uint256 amount) {
        if (data_.amount == 0) {
            return (address(0), bytes32(0), 0);
        }

        if (!ListaLendingSubstrateLib.isMarketGranted(MARKET_ID, data_.marketId)) {
            revert ListaLendingSupplyFuseUnsupportedMarket("exit", data_.marketId);
        }

        Id id = Id.wrap(data_.marketId);
        MarketParams memory marketParams = MOOLAH.idToMarketParams(id);

        uint256 shares = MOOLAH.position(id, address(this)).supplyShares;
        if (shares == 0) {
            return (address(0), bytes32(0), 0);
        }

        (uint256 totalSupplyAssets, uint256 totalSupplyShares, uint256 totalBorrowAssets, ) = MOOLAH
            .expectedMarketBalances(marketParams);

        uint256 position = shares.toAssetsDown(totalSupplyAssets, totalSupplyShares);
        uint256 liquidity = totalSupplyAssets > totalBorrowAssets ? totalSupplyAssets - totalBorrowAssets : 0;

        uint256 withdrawAssets;
        uint256 withdrawShares;
        if (data_.amount >= position && position <= liquidity) {
            withdrawShares = shares;
        } else {
            withdrawAssets = data_.amount < position ? data_.amount : position;
            if (withdrawAssets > liquidity) {
                withdrawAssets = liquidity;
            }
            if (withdrawAssets == 0) {
                return (address(0), bytes32(0), 0);
            }
        }

        asset = marketParams.loanToken;
        market = data_.marketId;

        if (catchExceptions_) {
            try MOOLAH.withdraw(marketParams, withdrawAssets, withdrawShares, address(this), address(this)) returns (
                uint256 assetsWithdrawn,
                uint256
            ) {
                amount = assetsWithdrawn;
            } catch {
                emit ListaLendingSupplyFuseExitFailed(VERSION, asset, market);
                return (asset, market, 0);
            }
        } else {
            (amount, ) = MOOLAH.withdraw(marketParams, withdrawAssets, withdrawShares, address(this), address(this));
        }

        emit ListaLendingSupplyFuseExit(VERSION, asset, market, amount);
    }
}

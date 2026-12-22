// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IMorpho, MarketParams, Id, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {IFuseCommon} from "../IFuseCommon.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {ListaLendingSubstrateLib} from "./lib/ListaLendingSubstrateLib.sol";
import {IMoolah} from "./ext/IMoolah.sol";
import {IMoolahProvider} from "./ext/IMoolahProvider.sol";

/// @notice Data for entering (supplyCollateral) the Lista Lending core
struct ListaLendingCollateralFuseEnterData {
    /// @notice The Lista Lending market id (bytes32)
    bytes32 marketId;
    /// @notice The maximum amount of collateral tokens to supply, trimmed to the vault balance
    uint256 amount;
}

/// @notice Data for exiting (withdrawCollateral) the Lista Lending core
struct ListaLendingCollateralFuseExitData {
    /// @notice The Lista Lending market id (bytes32)
    bytes32 marketId;
    /// @notice The amount of collateral tokens to withdraw; type(uint256).max withdraws the whole position collateral
    uint256 amount;
}

/**
 * @title Fuse for supplying and withdrawing collateral of Lista Lending markets
 * @notice Enter supplies collateral only for approved collateral tokens; exit withdraws collateral with the market word
 *         only. On a market whose collateral goes through a Lista collateral provider, both enter and exit also need
 *         the provider word of that provider.
 * @dev Substrate rules: enter requires the market word AND the collateral word of the market's collateralToken. Exit
 *      requires only the market word, so Alpha can always withdraw collateral donated by a stranger or collateral whose
 *      approval has been revoked.
 *
 *      Two paths. After the substrate checks and the amount trim (a zero amount returns before any read), the fuse
 *      reads `providers(id, collateralToken)` from Moolah, only to choose the path:
 *      - direct path (no provider registered): enter approves Moolah for the exact amount, calls
 *        `Moolah.supplyCollateral` and resets the allowance to zero; exit calls `Moolah.withdrawCollateral`;
 *      - provider path (a provider registered, for example the slisBNB provider): the provider must be granted as a
 *        provider word of this market (`ListaLendingSubstrateLib.encodeProvider`) on BOTH enter and exit, otherwise the
 *        fuse reverts with `ListaLendingCollateralFuseUnsupportedProvider`. Enter approves the provider for the exact
 *        amount, calls `provider.supplyCollateral(marketParams, amount, vault, "")` and resets the allowance to zero;
 *        exit calls `provider.withdrawCollateral(marketParams, amount, vault, vault)`.
 *
 *      The provider address never comes from calldata and is never trusted from Lista alone: Lista's MANAGER can
 *      attach or swap a provider without a timelock, and the fuse approves the provider and calls it from the vault
 *      context. The provider word is required on exit too, so when Lista attaches a provider to a market that holds
 *      vault collateral (donated collateral included), that collateral leaves only after the atomist grants the
 *      provider word. Neither the provider `TOKEN()` nor the effects of the provider call are checked: the providers
 *      and Moolah are upgraded by the same Lista timelock. A provider may book an auxiliary Lista token for the vault
 *      (the slisBNB provider rebalances slisBNBx); the fuse neither values nor manages it.
 *
 *      `BNBProvider` (native BNB collateral) is NOT supported, even when its provider word is granted: its
 *      supplyCollateral takes native BNB through a different signature and its withdrawCollateral pays native BNB,
 *      which the vault does not accept, so both paths revert.
 *
 *      Lista and provider errors are passed through unchanged (for example `EnforcedPause()`, `not whitelist` on
 *      enter, `insufficient collateral` on exit). No transient variants are provided.
 */
contract ListaLendingCollateralFuse is IFuseCommon {
    using SafeERC20 for ERC20;

    /// @notice Address of this fuse contract version
    /// @dev Immutable value set in constructor, used for tracking and versioning
    address public immutable VERSION;

    /// @notice Market ID this fuse operates on
    /// @dev Immutable value set in constructor, used to retrieve market, collateral and provider substrates
    uint256 public immutable MARKET_ID;

    /// @notice Lista Lending core contract (Moolah, Morpho-compatible)
    /// @dev Immutable value set in constructor
    IMorpho public immutable MOOLAH;

    /// @notice Emitted when collateral is supplied to the Lista Lending core
    /// @param version The address of this fuse contract version
    /// @param asset The address of the collateral token supplied
    /// @param market The Lista Lending market id
    /// @param amount The amount of collateral tokens supplied
    event ListaLendingCollateralFuseEnter(address version, address asset, bytes32 market, uint256 amount);

    /// @notice Emitted when collateral is withdrawn from the Lista Lending core
    /// @param version The address of this fuse contract version
    /// @param asset The address of the collateral token withdrawn
    /// @param market The Lista Lending market id
    /// @param amount The amount of collateral tokens withdrawn
    event ListaLendingCollateralFuseExit(address version, address asset, bytes32 market, uint256 amount);

    /// @notice Thrown when the market word is not granted as a substrate
    /// @param action The action being performed ("enter" or "exit")
    /// @param marketId The market id that is not granted
    error ListaLendingCollateralFuseUnsupportedMarket(string action, bytes32 marketId);

    /// @notice Thrown when the collateral token of the market is not granted as a collateral substrate
    /// @param token The collateral token that is not granted
    error ListaLendingCollateralFuseUnsupportedCollateral(address token);

    /// @notice Thrown when Moolah registers a collateral provider for the market that is not granted as a provider
    ///         substrate
    /// @param provider The provider read from Moolah that is not granted
    error ListaLendingCollateralFuseUnsupportedProvider(address provider);

    /**
     * @notice Initializes the fuse with a market ID and the Lista Lending core address
     * @param marketId_ The market ID used to identify the substrates
     * @param moolah_ The address of the Lista Lending core contract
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
     * @notice Supplies collateral to a Lista Lending market, directly or through the market's collateral provider
     * @param data_ Market id and maximum amount
     * @return asset The collateral token
     * @return market The market id
     * @return amount The amount supplied (trimmed to the vault balance)
     * @dev Returns without any call when the amount is zero or the vault holds none of the collateral token.
     *      Requires the market word and the collateral word of the market's collateralToken; when Moolah registers a
     *      provider for that token, also its provider word. The allowance (to Moolah or to the provider) is set to
     *      the exact amount and reset to zero after the call.
     */
    function enter(
        ListaLendingCollateralFuseEnterData memory data_
    ) public returns (address asset, bytes32 market, uint256 amount) {
        if (data_.amount == 0) {
            return (address(0), bytes32(0), 0);
        }

        if (!ListaLendingSubstrateLib.isMarketGranted(MARKET_ID, data_.marketId)) {
            revert ListaLendingCollateralFuseUnsupportedMarket("enter", data_.marketId);
        }

        Id id = Id.wrap(data_.marketId);
        MarketParams memory marketParams = MOOLAH.idToMarketParams(id);

        if (!ListaLendingSubstrateLib.isCollateralGranted(MARKET_ID, marketParams.collateralToken)) {
            revert ListaLendingCollateralFuseUnsupportedCollateral(marketParams.collateralToken);
        }

        uint256 balance = ERC20(marketParams.collateralToken).balanceOf(address(this));
        uint256 transferAmount = data_.amount <= balance ? data_.amount : balance;

        if (transferAmount == 0) {
            return (address(0), bytes32(0), 0);
        }

        address provider = _grantedProvider(id, marketParams.collateralToken);

        if (provider == address(0)) {
            ERC20(marketParams.collateralToken).forceApprove(address(MOOLAH), transferAmount);

            MOOLAH.supplyCollateral(marketParams, transferAmount, address(this), bytes(""));

            ERC20(marketParams.collateralToken).forceApprove(address(MOOLAH), 0);
        } else {
            ERC20(marketParams.collateralToken).forceApprove(provider, transferAmount);

            IMoolahProvider(provider).supplyCollateral(marketParams, transferAmount, address(this), bytes(""));

            ERC20(marketParams.collateralToken).forceApprove(provider, 0);
        }

        asset = marketParams.collateralToken;
        market = data_.marketId;
        amount = transferAmount;

        emit ListaLendingCollateralFuseEnter(VERSION, asset, market, amount);
    }

    /**
     * @notice Withdraws collateral from a Lista Lending market, directly or through the market's collateral provider
     * @param data_ Market id and amount (type(uint256).max = all collateral)
     * @return asset The collateral token
     * @return market The market id
     * @return amount The amount withdrawn (trimmed to the position collateral)
     * @dev Requires only the market word; when Moolah registers a provider for the market's collateralToken, also its
     *      provider word. Returns without any call when the amount is zero or the position holds no collateral. The
     *      collateral token is received by the vault in both paths.
     */
    function exit(
        ListaLendingCollateralFuseExitData memory data_
    ) public returns (address asset, bytes32 market, uint256 amount) {
        if (data_.amount == 0) {
            return (address(0), bytes32(0), 0);
        }

        if (!ListaLendingSubstrateLib.isMarketGranted(MARKET_ID, data_.marketId)) {
            revert ListaLendingCollateralFuseUnsupportedMarket("exit", data_.marketId);
        }

        Id id = Id.wrap(data_.marketId);
        MarketParams memory marketParams = MOOLAH.idToMarketParams(id);
        Position memory position = MOOLAH.position(id, address(this));

        uint256 collateral = uint256(position.collateral);
        uint256 withdrawAmount = data_.amount < collateral ? data_.amount : collateral;

        if (withdrawAmount == 0) {
            return (address(0), bytes32(0), 0);
        }

        address provider = _grantedProvider(id, marketParams.collateralToken);

        if (provider == address(0)) {
            MOOLAH.withdrawCollateral(marketParams, withdrawAmount, address(this), address(this));
        } else {
            IMoolahProvider(provider).withdrawCollateral(marketParams, withdrawAmount, address(this), address(this));
        }

        asset = marketParams.collateralToken;
        market = data_.marketId;
        amount = withdrawAmount;

        emit ListaLendingCollateralFuseExit(VERSION, asset, market, amount);
    }

    /**
     * @notice Reads the collateral provider that Moolah registers for a token of a market and checks its grant
     * @param id_ The Lista Lending market id
     * @param collateralToken_ The market's collateral token
     * @return provider The provider to route through, zero for the direct path
     * @dev Reverts with `ListaLendingCollateralFuseUnsupportedProvider` when the provider is non-zero and its provider
     *      word is not granted for MARKET_ID
     */
    function _grantedProvider(Id id_, address collateralToken_) private view returns (address provider) {
        provider = IMoolah(address(MOOLAH)).providers(id_, collateralToken_);

        if (provider != address(0) && !ListaLendingSubstrateLib.isProviderGranted(MARKET_ID, provider)) {
            revert ListaLendingCollateralFuseUnsupportedProvider(provider);
        }
    }
}

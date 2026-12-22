// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {IFuseCommon} from "../IFuse.sol";
import {IFuseInstantWithdraw} from "../IFuseInstantWithdraw.sol";
import {MErc20} from "./ext/MErc20.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultStorageLib} from "../../libraries/PlasmaVaultStorageLib.sol";
import {MoonwellHelperLib} from "./MoonwellHelperLib.sol";
import {MoonwellPositionLib} from "./MoonwellPositionLib.sol";
import {MComptroller} from "./ext/MComptroller.sol";
import {TransientStorageLib} from "../../transient_storage/TransientStorageLib.sol";
import {TypeConversionLib} from "../../libraries/TypeConversionLib.sol";

/// @notice Data for supplying assets to Moonwell
/// @param asset Asset address to supply
/// @param amount Amount of asset to supply
/// @param minMTokenAmountOut Minimum mToken amount the vault must receive from the mint (in mToken units, 0 = no
///        minimum). The minimum is absolute for the call: it is not scaled when `amount` is clamped to the vault
///        balance, so a caller who may be clamped must size it for the clamped amount. It is not checked on the two
///        early returns (`amount` equal to zero, or the vault holding none of the asset), which mint nothing
struct MoonwellSupplyFuseEnterData {
    address asset;
    uint256 amount;
    uint256 minMTokenAmountOut;
}

/// @notice Data for withdrawing assets from Moonwell
/// @param asset Asset address to withdraw
/// @param amount Amount of asset to withdraw
struct MoonwellSupplyFuseExitData {
    address asset;
    uint256 amount;
}

/// @title MoonwellSupplyFuse
/// @notice Fuse for supplying and withdrawing assets in the Moonwell protocol
/// @dev Handles supplying assets to Moonwell markets and withdrawing supplied positions
/// @dev Substrates in this fuse are the mTokens used in Moonwell for given assets
/// @dev A withdrawal of supply entered as collateral lowers the health of the vault account and is checked by
///      `MoonwellPositionLib` (IL-9860): it reverts `MoonwellHealthFactorTooLow` only when the account ends below the
///      minimum health factor AND with a lower health factor than before. A withdrawal of supply that is not entered
///      as collateral is not checked.
///      - ALPHA exit inside `PlasmaVault.execute`: the check is deferred to the end of the execute, where the balance
///        fuse of the market runs it once (when that balance fuse supports it; otherwise the check runs right after
///        the redeem). A sequence "withdraw collateral, sell, repay" may therefore pass below the minimum on the way.
///      - Instant withdraw: the check runs right after the redeem. Before it, with a minimum above 1e18 and debt, the
///        amount is capped at what keeps the account at the minimum (collateral counted at full weight); without such
///        headroom the fuse emits `MoonwellSupplyExitFailed` and returns without redeeming, so the vault moves on to
///        the next instant withdraw fuse. A revert of the check or of a position read carries error data, so the
///        vault skips the entry and asks the next one.
///      - Instant withdraw of the mToken that is the vault's own underlying `asset()` returns without redeeming: those
///        mTokens are the vault's idle balance. The ALPHA exit of that mToken (an unwrap) stays allowed.
contract MoonwellSupplyFuse is IFuseCommon, IFuseInstantWithdraw {
    using SafeERC20 for ERC20;

    /// @notice Version of this contract for tracking
    address public immutable VERSION;

    /// @notice Market ID this fuse is associated with
    uint256 public immutable MARKET_ID;

    /// @notice Comptroller of the venue (membership and account liquidity read for the health factor)
    address public immutable COMPTROLLER;

    /// @notice Minimum health factor of the vault account in WAD (1e18 = the venue limit only), see MoonwellPositionLib
    uint256 public immutable MIN_HEALTH_FACTOR;

    /// @dev Minimum health factor that keeps only the venue's own limit; the instant withdraw cap is skipped there
    uint256 private constant VENUE_LIMIT_HEALTH_FACTOR = 1e18;

    /// @notice Emitted when assets are successfully supplied to Moonwell
    /// @param version The address of this fuse contract version
    /// @param asset The underlying asset address that was supplied
    /// @param market The mToken (market) address where the asset was supplied
    /// @param amount The amount of underlying asset supplied (in asset decimals)
    event MoonwellSupplyEnterFuse(address version, address asset, address market, uint256 amount);

    /// @notice Emitted when assets are successfully withdrawn from Moonwell
    /// @param version The address of this fuse contract version
    /// @param asset The underlying asset address that was withdrawn
    /// @param market The mToken (market) address from which the asset was withdrawn
    /// @param amount The amount of underlying asset withdrawn (in asset decimals)
    event MoonwellSupplyExitFuse(address version, address asset, address market, uint256 amount);

    /// @notice Emitted on the instant withdraw path when the redeem fails, or when no amount can be withdrawn without
    ///         taking the vault account below the minimum health factor (nothing is redeemed then)
    /// @param version The address of this fuse contract version
    /// @param asset The underlying asset address for which withdrawal was attempted
    /// @param market The mToken (market) address from which withdrawal was attempted
    /// @param amount The amount of underlying asset that was attempted to be withdrawn (in asset decimals)
    event MoonwellSupplyExitFailed(address version, address asset, address market, uint256 amount);

    error MoonwellSupplyFuseMintFailed();

    /// @notice Thrown when the mint gives the vault fewer mTokens than the caller-supplied minimum
    /// @param mToken The mToken (market) address that was minted
    /// @param mTokenAmountReceived The increase of the vault mToken balance caused by the mint
    /// @param minMTokenAmountOut The minimum mToken amount requested by the caller
    error MoonwellSupplyFuseInsufficientMTokenAmount(
        address mToken,
        uint256 mTokenAmountReceived,
        uint256 minMTokenAmountOut
    );

    /// @notice Thrown when the ALPHA exit is rejected by the mToken
    /// @param errorCode The non-zero error code returned by `redeemUnderlying`
    error MoonwellSupplyFuseRedeemFailed(uint256 errorCode);

    /// @param marketId_ Market id (21 Moonwell on Base, 64 Venus core pool); zero reverts `MoonwellInvalidMarketId`
    /// @param comptroller_ Comptroller of the venue; zero, without code or with a zero `oracle()` reverts
    ///        `MoonwellInvalidComptroller`
    /// @param minHealthFactor_ Minimum health factor of the vault account in WAD, from 1e18 to 10e18, otherwise reverts
    ///        `MoonwellInvalidMinHealthFactor` (see MoonwellPositionLib). Use the same value in the borrow and
    ///        enable market fuses of the market.
    constructor(uint256 marketId_, address comptroller_, uint256 minHealthFactor_) {
        MoonwellPositionLib.validateMarketId(marketId_);
        MoonwellPositionLib.validateMinHealthFactor(minHealthFactor_);
        MoonwellPositionLib.validateComptroller(comptroller_);
        VERSION = address(this);
        MARKET_ID = marketId_;
        COMPTROLLER = comptroller_;
        MIN_HEALTH_FACTOR = minHealthFactor_;
    }

    /// @notice Supply assets to Moonwell
    /// @param data_ Struct containing asset, amount to supply and minimum mToken amount out
    /// @return asset Asset address supplied
    /// @return market Market address (mToken)
    /// @return amount Amount supplied
    function enter(
        MoonwellSupplyFuseEnterData memory data_
    ) public returns (address asset, address market, uint256 amount) {
        if (data_.amount == 0) {
            return (data_.asset, address(0), 0);
        }

        bytes32[] memory assetsRaw = PlasmaVaultConfigLib.getMarketSubstrates(MARKET_ID);
        MErc20 mToken = MErc20(MoonwellHelperLib.getMToken(assetsRaw, data_.asset));
        market = address(mToken);

        uint256 balance = ERC20(data_.asset).balanceOf(address(this));
        uint256 finalAmount = data_.amount > balance ? balance : data_.amount;

        if (finalAmount == 0) {
            return (data_.asset, market, 0);
        }

        asset = data_.asset;
        amount = finalAmount;

        uint256 mTokenBalanceBefore = ERC20(market).balanceOf(address(this));

        ERC20(asset).forceApprove(market, amount);

        uint256 mintResult = mToken.mint(amount);
        if (mintResult != 0) {
            revert MoonwellSupplyFuseMintFailed();
        }

        ERC20(asset).forceApprove(market, 0);

        uint256 mTokenAmountReceived = ERC20(market).balanceOf(address(this)) - mTokenBalanceBefore;
        if (mTokenAmountReceived < data_.minMTokenAmountOut) {
            revert MoonwellSupplyFuseInsufficientMTokenAmount(market, mTokenAmountReceived, data_.minMTokenAmountOut);
        }

        emit MoonwellSupplyEnterFuse(VERSION, asset, market, amount);
    }

    /// @notice Withdraw assets from Moonwell (ALPHA exit)
    /// @dev The amount is capped at the vault supply. A redeem error code reverts `MoonwellSupplyFuseRedeemFailed`.
    ///      A withdrawal of collateral is checked with the health factor rule, at the end of the execute when the
    ///      balance fuse of the market supports it, otherwise right after the redeem (see the contract notes).
    /// @param data_ Struct containing asset and amount to withdraw
    /// @return asset Asset address withdrawn
    /// @return market Market address (mToken)
    /// @return amount Amount withdrawn
    function exit(
        MoonwellSupplyFuseExitData memory data_
    ) public returns (address asset, address market, uint256 amount) {
        return _exit(data_, false);
    }

    /// @notice Handle instant withdrawals
    /// @dev params[0] - amount in underlying asset, params[1] - asset address (the vault's `asset()`)
    /// @dev Never reverts on a redeem failure or a missing headroom (emits `MoonwellSupplyExitFailed`); reverts with
    ///      error data on a failing read or when the health factor check after the redeem fails, so the vault skips
    ///      this entry. Returns without redeeming when the mToken is the vault's own underlying.
    /// @param params_ Array of parameters for withdrawal
    function instantWithdraw(bytes32[] calldata params_) external override {
        uint256 amount = uint256(params_[0]);
        address asset = TypeConversionLib.toAddress(params_[1]);

        _exit(MoonwellSupplyFuseExitData(asset, amount), true);
    }

    /// @dev Internal function to handle withdrawals
    /// @dev Order of work:
    ///      1. resolve the mToken of `asset`; on the instant path return when it is the vault's own underlying;
    ///      2. cap the amount at the vault supply and, on the instant path, at the mToken cash;
    ///      3. when the supply is entered as collateral: `beforeHealthLoweringAction` (immediate on the instant path),
    ///         and on the instant path with a minimum above 1e18 the cap `maxWithdrawKeepingMinimum` (zero = emit
    ///         `MoonwellSupplyExitFailed` and return);
    ///      4. redeem; after a successful redeem of collateral, `afterHealthLoweringAction`.
    /// @param data_ Struct containing withdrawal parameters
    /// @param catchExceptions_ True on the instant withdraw path: catch redeem failures, check immediately
    /// @return asset Asset address withdrawn
    /// @return market Market address (mToken)
    /// @return amount Amount withdrawn (or attempted if the redeem failed); zero when nothing was attempted
    function _exit(
        MoonwellSupplyFuseExitData memory data_,
        bool catchExceptions_
    ) internal returns (address asset, address market, uint256 amount) {
        if (data_.amount == 0) {
            return (data_.asset, address(0), 0);
        }

        bytes32[] memory assetsRaw = PlasmaVaultConfigLib.getMarketSubstrates(MARKET_ID);
        MErc20 mToken = MErc20(MoonwellHelperLib.getMToken(assetsRaw, data_.asset));
        market = address(mToken);
        asset = data_.asset;

        /// @dev Instant withdraw path only: the mTokens of the vault's own underlying are its idle balance, a redeem
        ///      would only turn them into another token. Returns before any call to the mToken or the comptroller.
        if (catchExceptions_ && market == PlasmaVaultStorageLib.getERC4626Storage().asset) {
            return (asset, market, 0);
        }

        uint256 balance = mToken.balanceOfUnderlying(address(this));
        uint256 amountToWithdraw = data_.amount > balance ? balance : data_.amount;

        /// @dev Instant withdraw path only: an mToken redeems in full or not at all (above its cash it returns an
        ///      error code), so cap the request at its cash. A partly liquid mToken then pays what it has and the
        ///      next instant withdraw fuse pays the rest. The ALPHA exit stays uncapped. The read is outside the
        ///      try block (fail closed).
        if (catchExceptions_ && amountToWithdraw > 0) {
            uint256 cash = mToken.getCash();
            if (cash < amountToWithdraw) {
                amountToWithdraw = cash;
            }
        }

        if (amountToWithdraw == 0) {
            return (asset, market, 0);
        }

        /// @dev The venue does not count supply that is not entered as collateral in the account liquidity, so its
        ///      withdrawal does not lower the health of the account and is not checked
        bool isCollateral = MComptroller(COMPTROLLER).checkMembership(address(this), market);

        MoonwellPositionLib.Position memory before;
        bool deferred;

        if (isCollateral) {
            /// @dev Outside the try block: a failing position read reverts with error data, also on the instant path
            (before, deferred) = MoonwellPositionLib.beforeHealthLoweringAction(
                MARKET_ID,
                COMPTROLLER,
                MIN_HEALTH_FACTOR,
                catchExceptions_
            );

            /// @dev Instant withdraw path only (immediate, so `before` is the current position): cap the amount at
            ///      the headroom above the minimum, so a partly withdrawable collateral pays what it can instead of
            ///      failing the check. Without headroom return normally, so the vault still refreshes the market and
            ///      asks the next fuse. Not applied at 1e18, where the venue's own limit is the minimum; the check
            ///      after the redeem stays as the backstop.
            if (catchExceptions_ && MIN_HEALTH_FACTOR > VENUE_LIMIT_HEALTH_FACTOR) {
                uint256 maxAmount = MoonwellPositionLib.maxWithdrawKeepingMinimum(
                    before,
                    COMPTROLLER,
                    market,
                    MIN_HEALTH_FACTOR
                );

                if (maxAmount == 0) {
                    emit MoonwellSupplyExitFailed(VERSION, asset, market, amountToWithdraw);
                    return (asset, market, 0);
                }

                if (maxAmount < amountToWithdraw) {
                    amountToWithdraw = maxAmount;
                }
            }
        }

        bool withdrawn;
        (amount, withdrawn) = _performWithdraw(asset, market, amountToWithdraw, catchExceptions_);

        /// @dev Outside the try block: a check that fails reverts with error data, also on the instant path, where the
        ///      vault then skips this entry. Nothing to check when the redeem failed (state unchanged). In deferred
        ///      mode this does nothing and the balance fuse runs the check at the end of the execute.
        if (withdrawn && isCollateral) {
            MoonwellPositionLib.afterHealthLoweringAction(before, deferred, COMPTROLLER, MIN_HEALTH_FACTOR);
        }
    }

    /// @dev Internal function to perform withdrawal
    /// @param asset_ Asset address
    /// @param mToken_ Market address (mToken)
    /// @param amountToWithdraw_ Amount to withdraw
    /// @param catchExceptions_ Whether to catch exceptions
    /// @return amount Amount withdrawn (or attempted if failed)
    /// @return withdrawn True when the redeem succeeded
    function _performWithdraw(
        address asset_,
        address mToken_,
        uint256 amountToWithdraw_,
        bool catchExceptions_
    ) private returns (uint256 amount, bool withdrawn) {
        amount = amountToWithdraw_;
        if (catchExceptions_) {
            try MErc20(mToken_).redeemUnderlying(amountToWithdraw_) returns (uint256 redeemResult) {
                if (redeemResult == 0) {
                    withdrawn = true;
                    emit MoonwellSupplyExitFuse(VERSION, asset_, mToken_, amount);
                } else {
                    /// @dev a redeem error code means nothing moved, continue with the next step
                    emit MoonwellSupplyExitFailed(VERSION, asset_, mToken_, amount);
                }
            } catch {
                /// @dev if withdraw failed, continue with the next step
                emit MoonwellSupplyExitFailed(VERSION, asset_, mToken_, amount);
            }
        } else {
            uint256 redeemResult = MErc20(mToken_).redeemUnderlying(amountToWithdraw_);
            if (redeemResult != 0) {
                revert MoonwellSupplyFuseRedeemFailed(redeemResult);
            }
            withdrawn = true;
            emit MoonwellSupplyExitFuse(VERSION, asset_, mToken_, amount);
        }
    }

    /// @notice Enters the Fuse using transient storage for parameters
    /// @dev Inputs: [asset, amount, minMTokenAmountOut]; all three are required
    function enterTransient() external {
        bytes32[] memory inputs = TransientStorageLib.getInputs(VERSION);
        address asset = TypeConversionLib.toAddress(inputs[0]);
        uint256 amount = TypeConversionLib.toUint256(inputs[1]);
        uint256 minMTokenAmountOut = TypeConversionLib.toUint256(inputs[2]);

        (address returnedAsset, address returnedMarket, uint256 returnedAmount) = enter(
            MoonwellSupplyFuseEnterData(asset, amount, minMTokenAmountOut)
        );

        bytes32[] memory outputs = new bytes32[](3);
        outputs[0] = TypeConversionLib.toBytes32(returnedAsset);
        outputs[1] = TypeConversionLib.toBytes32(returnedMarket);
        outputs[2] = TypeConversionLib.toBytes32(returnedAmount);
        TransientStorageLib.setOutputs(VERSION, outputs);
    }

    /// @notice Exits the Fuse using transient storage for parameters
    function exitTransient() external {
        bytes32[] memory inputs = TransientStorageLib.getInputs(VERSION);
        address asset = TypeConversionLib.toAddress(inputs[0]);
        uint256 amount = TypeConversionLib.toUint256(inputs[1]);

        (address returnedAsset, address returnedMarket, uint256 returnedAmount) = exit(
            MoonwellSupplyFuseExitData(asset, amount)
        );

        bytes32[] memory outputs = new bytes32[](3);
        outputs[0] = TypeConversionLib.toBytes32(returnedAsset);
        outputs[1] = TypeConversionLib.toBytes32(returnedMarket);
        outputs[2] = TypeConversionLib.toBytes32(returnedAmount);
        TransientStorageLib.setOutputs(VERSION, outputs);
    }
}

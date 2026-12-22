// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MErc20} from "./ext/MErc20.sol";
import {MComptroller} from "./ext/MComptroller.sol";
import {MPriceOracle} from "./ext/MPriceOracle.sol";
import {IMoonwellHealthCheckBalanceFuse} from "./ext/IMoonwellHealthCheckBalanceFuse.sol";
import {PlasmaVaultLib} from "../../libraries/PlasmaVaultLib.sol";
import {FusesLib} from "../../libraries/FusesLib.sol";
import {TransientStorageLib} from "../../transient_storage/TransientStorageLib.sol";

/// @title MoonwellPositionLib
/// @notice Minimum health factor of the vault account on a Compound V2 style venue (Moonwell, Venus core pool),
///         enforced by the Moonwell fuses around the actions that lower the health of the account (IL-9860)
/// @dev The venue itself accepts an action up to the point where the account can be liquidated (on the Venus core
///      pool the collateral factor of the main markets equals the liquidation threshold). The check keeps a buffer
///      before that point, measured with the venue's own numbers:
///        health factor = W / D, W = D + L - S (at least 0)
///      D is the debt of the account in USD at the venue's oracle prices; L and S are the liquidity and the shortfall
///      the venue reports for the account (`getAccountLiquidity`, computed from collateral weighted by the weights
///      `getAccountLiquidity` uses, minus debt), so W is the weighted collateral. Both come from the venue, so the
///      buffer holds for every mix of collateral, follows a weight changed by the venue's governance, uses the prices
///      a liquidation uses and sees every market the account has entered, granted to the vault or not. The vault's
///      own prices are not used.
/// @dev Rule (`requireNotWorse`): an action that lowers the health of the account (a borrow, a withdrawal of supply
///      entered as collateral, a disable of collateral) reverts `MoonwellHealthFactorTooLow` only when the account
///      ends below the minimum AND with a lower health factor or a higher debt than before that action. An account
///      that was already below the minimum may therefore do anything that does not make it worse (a disable of an
///      empty market, an exit from zero-weight collateral, a deleverage that lowers the debt), but may not grow its
///      debt even at an unchanged health factor; an account without debt before may not open debt below the minimum.
///      A repay, a supply and an enable are never checked, so a repay is never blocked by a failing position read.
/// @dev When it runs:
///      - Top-level actions of `PlasmaVault.execute` (deferred): the first health-lowering action of a market stores
///        the starting position in transient storage keyed by the market id; the balance fuse of the market runs the
///        check once (`finishDeferredCheck`), when the vault refreshes the market after `executeFinished()`. The
///        sequence "withdraw collateral, sell, repay" is therefore allowed below the minimum when the account ends at
///        or above the minimum, or at least not worse than it started.
///      - Immediately after the action (same rule, starting position read just before it): inside a callback (a
///        flash loan; the vault runs the callback actions through `executeInternal`, a call of the vault to itself),
///        outside `execute` (the instant withdraw path) and when the balance fuse registered for the market does not
///        answer the marker `IMoonwellHealthCheckBalanceFuse.supportsHealthFactorCheckAfterExecute()` with true.
///        Callbacks are never deferred because vault builds that do not refresh the markets of a callback after
///        `executeFinished()` refresh them only inside the callback, while the execute is still running, so a
///        deferred record would never be checked. Inside a callback the order "repay, withdraw, sell" therefore
///        works, and a withdrawal must leave the account at or above the minimum (or not worse) right after it runs.
///      - minHealthFactor = 1e18 keeps only the venue's limit: the account may then be left at the point of
///        liquidation by one ALPHA borrow or one user withdrawal of collateral.
/// @dev Market id 0 must never be used: the vault does not refresh market 0 after `execute`, so a check deferred
///      there would never run (`validateMarketId`).
library MoonwellPositionLib {
    uint256 private constant WAD = 1e18;

    /// @notice Highest accepted minimum health factor (10.0): catches scale mistakes and keeps `min * debt` small
    uint256 internal constant MAX_MIN_HEALTH_FACTOR = 10e18;

    /// @notice Transient namespace (ERC-7201) of the health factor check deferred to the end of an execute
    /// @dev Calculation:
    ///      keccak256(abi.encode(uint256(keccak256("io.ipor.fusion.transient.MoonwellHealthCheck")) - 1))
    ///      & ~bytes32(uint256(0xff))
    ///      The record of market `m` starts at uint256(keccak256(abi.encode(m, MOONWELL_HEALTH_CHECK_TRANSIENT_SLOT)))
    ///      and has four words: +0 comptroller (zero = nothing recorded), +1 starting debt (USD, WAD), +2 starting
    ///      weighted collateral (USD, WAD), +3 highest minimum health factor of the execute. The library runs in the
    ///      vault's context (delegatecall), so the record lives in the transient storage of the vault.
    bytes32 internal constant MOONWELL_HEALTH_CHECK_TRANSIENT_SLOT =
        0x1829be74393fd63335adad996d19f51f16eb987d27a84178a8434292cfc5e400;

    /// @notice Position of the vault account on the venue
    /// @param debtUsd Debt in USD at the venue's prices (WAD, rounded up); zero when the account has no debt
    /// @param weightedCollateralUsd Collateral weighted as `getAccountLiquidity` weights it (USD, WAD): debt plus
    ///        liquidity minus shortfall, at least 0. Not read (zero) when the account has no debt.
    struct Position {
        uint256 debtUsd;
        uint256 weightedCollateralUsd;
    }

    /// @notice The health factor of the vault account is below the minimum and lower than before the action
    /// @param debtUsd Debt of the account in USD at the venue's prices (WAD, rounded up)
    /// @param liquidityUsd Weighted collateral above the debt in USD (WAD), as the venue reports it as liquidity;
    ///        zero when the account is in shortfall
    /// @param minHealthFactor The minimum health factor in WAD
    error MoonwellHealthFactorTooLow(uint256 debtUsd, uint256 liquidityUsd, uint256 minHealthFactor);

    /// @notice The venue's oracle returned a zero price for a market
    error MoonwellPositionLibInvalidPrice(address mToken);

    /// @notice The venue returned an error code from `getAccountLiquidity`
    error MoonwellPositionLibLiquidityFailed(uint256 errorCode);

    /// @notice The minimum health factor given to a fuse constructor is below 1e18 or above 10e18
    error MoonwellInvalidMinHealthFactor(uint256 minHealthFactor);

    /// @notice The comptroller given to a fuse constructor is zero, has no code or returns a zero oracle
    error MoonwellInvalidComptroller(address comptroller);

    /// @notice The market id given to a fuse constructor is zero
    error MoonwellInvalidMarketId(uint256 marketId);

    /// @notice A second comptroller deferred a health factor check of the same market in one execute
    /// @param marketId The market id of the fuses
    /// @param recordedComptroller The comptroller recorded by the first health-lowering action of the execute
    /// @param comptroller The comptroller of the current action
    error MoonwellHealthCheckComptrollerMismatch(uint256 marketId, address recordedComptroller, address comptroller);

    /// @notice Validates the minimum health factor of a fuse constructor
    /// @param minHealthFactor_ Minimum health factor in WAD, from 1e18 to 10e18. 1e18 keeps only the venue's limit.
    function validateMinHealthFactor(uint256 minHealthFactor_) internal pure {
        if (minHealthFactor_ < WAD || minHealthFactor_ > MAX_MIN_HEALTH_FACTOR) {
            revert MoonwellInvalidMinHealthFactor(minHealthFactor_);
        }
    }

    /// @notice Validates the comptroller of a fuse constructor: non-zero, with code and a non-zero `oracle()`
    /// @param comptroller_ The comptroller of the venue
    function validateComptroller(address comptroller_) internal view {
        if (
            comptroller_ == address(0) ||
            comptroller_.code.length == 0 ||
            MComptroller(comptroller_).oracle() == address(0)
        ) {
            revert MoonwellInvalidComptroller(comptroller_);
        }
    }

    /// @notice Validates the market id of a fuse constructor; market 0 is never refreshed after an execute
    /// @param marketId_ The market id of the fuse
    function validateMarketId(uint256 marketId_) internal pure {
        if (marketId_ == 0) {
            revert MoonwellInvalidMarketId(marketId_);
        }
    }

    /// @notice Reads the position of the vault account (address(this)) on the venue
    /// @dev Order of work:
    ///      1. stored borrow per entered market (`getAssetsIn`; a borrow enters the borrowed market and a market with
    ///         debt cannot be exited, so every market with debt is entered). Without a stored borrow in any entered
    ///         market returns (0, 0) before any accrual, price or liquidity read: interest accrues only on a stored
    ///         principal, so the account has no debt, and an entered market whose accrual reverts cannot block the
    ///         read;
    ///      2. accrual and debt per entered market: every entered market accrues interest first
    ///         (`exchangeRateCurrent`), because the venue's liquidity is computed from stored balances and exchange
    ///         rates; the balance fuse accrues every granted market the same way, so the position read before an
    ///         action and the one read after it share the same interest state. With debt, one entered market whose
    ///         accrual reverts reverts the read; a repay is never checked, so repaying all debt first opens the exits;
    ///      3. `getAccountLiquidity` after the accruals; an error code reverts. A shortfall is not a revert here: it
    ///         gives a weighted collateral below the debt.
    /// @param comptroller_ The comptroller of the venue
    /// @return position Debt and weighted collateral of the account
    function readPosition(address comptroller_) internal returns (Position memory position) {
        address[] memory mTokens = MComptroller(comptroller_).getAssetsIn(address(this));
        uint256 length = mTokens.length;
        address oracle;
        uint256 price;
        uint256 debtUsd;

        /// @dev Without a stored borrow in any entered market the account has no debt (interest accrues only on a
        ///      stored principal), so nothing is accrued and a market whose accrual reverts cannot block the read
        bool hasDebt;
        for (uint256 i; i < length; ++i) {
            if (MErc20(mTokens[i]).borrowBalanceStored(address(this)) != 0) {
                hasDebt = true;
                break;
            }
        }
        if (!hasDebt) {
            return position;
        }

        for (uint256 i; i < length; ++i) {
            /// @dev Accrues the market (borrow and supply side), also when it has no debt: collateral at a stale
            ///      exchange rate would make the starting health factor look lower than the final one
            MErc20(mTokens[i]).exchangeRateCurrent();
            if (MErc20(mTokens[i]).borrowBalanceStored(address(this)) == 0) {
                continue;
            }
            if (oracle == address(0)) {
                oracle = MComptroller(comptroller_).oracle();
            }
            price = MPriceOracle(oracle).getUnderlyingPrice(mTokens[i]);
            if (price == 0) {
                revert MoonwellPositionLibInvalidPrice(mTokens[i]);
            }
            /// @dev price is scaled by 1e(36 - underlying decimals), so amount * price / 1e18 is USD in WAD
            debtUsd += Math.mulDiv(
                MErc20(mTokens[i]).borrowBalanceCurrent(address(this)),
                price,
                WAD,
                Math.Rounding.Ceil
            );
        }

        if (debtUsd == 0) {
            return position;
        }

        (uint256 errorCode, uint256 liquidityUsd, uint256 shortfallUsd) = MComptroller(comptroller_)
            .getAccountLiquidity(address(this));

        if (errorCode != 0) {
            revert MoonwellPositionLibLiquidityFailed(errorCode);
        }

        uint256 total = debtUsd + liquidityUsd;

        position.debtUsd = debtUsd;
        position.weightedCollateralUsd = total > shortfallUsd ? total - shortfallUsd : 0;
    }

    /// @notice Reverts `MoonwellHealthFactorTooLow` when the account ends below the minimum and with a lower health
    ///         factor or a higher debt than before
    /// @dev Below the minimum: W1 * 1e18 < min * D1. Lower: W1 / D1 < W0 / D0, compared as W1 * D0 < W0 * D1; with
    ///      D0 == 0 (no debt before, health factor unbounded) any debt after is lower. Higher debt: D1 > D0, so a
    ///      position below the minimum cannot be grown at an unchanged ratio (collateral added and borrowed against).
    ///      Without debt after the account is never below the minimum. Overflow-free for USD values below 1e57 (min
    ///      is at most 10e18).
    /// @param before_ Position before the first health-lowering action
    /// @param after_ Position after the action(s)
    /// @param minHealthFactor_ Minimum health factor in WAD
    function requireNotWorse(Position memory before_, Position memory after_, uint256 minHealthFactor_) internal pure {
        if (after_.weightedCollateralUsd * WAD >= minHealthFactor_ * after_.debtUsd) {
            return;
        }

        bool lower = before_.debtUsd == 0
            ? after_.debtUsd != 0
            : after_.debtUsd > before_.debtUsd ||
                after_.weightedCollateralUsd * before_.debtUsd < before_.weightedCollateralUsd * after_.debtUsd;

        if (lower) {
            revert MoonwellHealthFactorTooLow(
                after_.debtUsd,
                after_.weightedCollateralUsd > after_.debtUsd ? after_.weightedCollateralUsd - after_.debtUsd : 0,
                minHealthFactor_
            );
        }
    }

    /// @notice Call before an action that lowers the health of the account: a borrow, a withdrawal of supply entered
    ///         as collateral, a disable of collateral
    /// @dev Deferred when `immediate_` is false, `PlasmaVault.execute` is running, the action is not inside a callback
    ///      and the balance fuse registered for `marketId_` answers `supportsHealthFactorCheckAfterExecute()` with
    ///      true. Then the first deferred call of the market in the execute reads and stores the starting position and
    ///      the comptroller; every deferred call raises the stored minimum to `minHealthFactor_` when it is higher; a
    ///      different comptroller reverts `MoonwellHealthCheckComptrollerMismatch`. The returned position is empty in
    ///      this mode.
    ///      An action inside a callback runs in `PlasmaVault.executeInternal`, a call of the vault to itself
    ///      (`msg.sender == address(this)` in the delegatecall of the fuse), and is checked right after it runs: a
    ///      vault build that does not refresh the markets of a callback after the execution flag is cleared would
    ///      never run the deferred check.
    ///      In every other case reads and returns the current position, for `afterHealthLoweringAction` and
    ///      `maxWithdrawKeepingMinimum`.
    /// @param marketId_ The market id of the calling fuse (non-zero)
    /// @param comptroller_ The comptroller of the calling fuse
    /// @param minHealthFactor_ Minimum health factor of the calling fuse in WAD
    /// @param immediate_ True to check right after the action whatever the context (the instant withdraw path)
    /// @return before Position before the action (immediate mode only)
    /// @return deferred True when the check runs at the end of the execute
    function beforeHealthLoweringAction(
        uint256 marketId_,
        address comptroller_,
        uint256 minHealthFactor_,
        bool immediate_
    ) internal returns (Position memory before, bool deferred) {
        if (
            !immediate_ &&
            msg.sender != address(this) &&
            PlasmaVaultLib.isExecutionStarted() &&
            _balanceFuseRunsFinalCheck(marketId_)
        ) {
            _recordDeferredCheck(marketId_, comptroller_, minHealthFactor_);
            return (before, true);
        }

        before = readPosition(comptroller_);
    }

    /// @notice Call after a successful health-lowering action, with the result of `beforeHealthLoweringAction`
    /// @dev Immediate mode reads the position and applies `requireNotWorse`; deferred mode does nothing.
    /// @param before_ Position returned by `beforeHealthLoweringAction`
    /// @param deferred_ Mode returned by `beforeHealthLoweringAction`
    /// @param comptroller_ The comptroller of the calling fuse
    /// @param minHealthFactor_ Minimum health factor of the calling fuse in WAD
    function afterHealthLoweringAction(
        Position memory before_,
        bool deferred_,
        address comptroller_,
        uint256 minHealthFactor_
    ) internal {
        if (deferred_) {
            return;
        }

        requireNotWorse(before_, readPosition(comptroller_), minHealthFactor_);
    }

    /// @notice Runs the health factor check deferred to the end of the execute, from the market's balance fuse
    /// @dev Returns while `PlasmaVault.execute` is running (a refresh in the middle of the execute or inside a
    ///      callback) and when nothing is recorded for the market. Otherwise clears the record, reads the position
    ///      and applies `requireNotWorse` with the starting position and the highest minimum of the execute.
    /// @param marketId_ The market id of the balance fuse
    function finishDeferredCheck(uint256 marketId_) internal {
        if (PlasmaVaultLib.isExecutionStarted()) {
            return;
        }

        uint256 slot = _recordSlot(marketId_);
        address comptroller = address(uint160(uint256(TransientStorageLib.tload(bytes32(slot)))));

        if (comptroller == address(0)) {
            return;
        }

        Position memory before = Position({
            debtUsd: uint256(TransientStorageLib.tload(bytes32(slot + 1))),
            weightedCollateralUsd: uint256(TransientStorageLib.tload(bytes32(slot + 2)))
        });
        uint256 minHealthFactor = uint256(TransientStorageLib.tload(bytes32(slot + 3)));

        TransientStorageLib.tstore(bytes32(slot), bytes32(0));
        TransientStorageLib.tstore(bytes32(slot + 1), bytes32(0));
        TransientStorageLib.tstore(bytes32(slot + 2), bytes32(0));
        TransientStorageLib.tstore(bytes32(slot + 3), bytes32(0));

        requireNotWorse(before, readPosition(comptroller), minHealthFactor);
    }

    /// @notice Largest withdrawal of the underlying of `mToken_` that keeps the account at the minimum, counting the
    ///         collateral at full weight, so it is safe for any weight the venue uses
    /// @dev headroom = W - ceil(min * D / 1e18) = L - ceil((min - 1) * D) in USD (WAD); amount =
    ///      headroom * 1e18 / venue price, rounded down. Returns 0 when there is no headroom (also in shortfall),
    ///      before the price is read, and type(uint256).max when the account has no debt.
    /// @param before_ Position returned by `beforeHealthLoweringAction` (immediate mode)
    /// @param comptroller_ The comptroller of the venue
    /// @param mToken_ The market of the withdrawn supply
    /// @param minHealthFactor_ Minimum health factor in WAD
    /// @return Amount of the underlying of `mToken_`
    function maxWithdrawKeepingMinimum(
        Position memory before_,
        address comptroller_,
        address mToken_,
        uint256 minHealthFactor_
    ) internal view returns (uint256) {
        if (before_.debtUsd == 0) {
            return type(uint256).max;
        }

        uint256 requiredUsd = Math.mulDiv(minHealthFactor_, before_.debtUsd, WAD, Math.Rounding.Ceil);

        if (before_.weightedCollateralUsd <= requiredUsd) {
            return 0;
        }

        uint256 price = MPriceOracle(MComptroller(comptroller_).oracle()).getUnderlyingPrice(mToken_);
        if (price == 0) {
            revert MoonwellPositionLibInvalidPrice(mToken_);
        }

        return Math.mulDiv(before_.weightedCollateralUsd - requiredUsd, WAD, price);
    }

    /// @notice Reverts when the health factor of the vault account (address(this)) is below the minimum
    /// @dev Absolute check after the action, without the starting position. Kept for fuses built before the
    ///      before/after rule; new code uses `beforeHealthLoweringAction` and `afterHealthLoweringAction`.
    ///      Reverts `MoonwellHealthFactorTooLow` when W * 1e18 < min * D (also in any shortfall), never without debt.
    /// @param comptroller_ The comptroller of the venue
    /// @param minHealthFactor_ Minimum health factor in WAD (1e18 = the venue's own limit only)
    function checkHealthFactor(address comptroller_, uint256 minHealthFactor_) internal {
        Position memory position = readPosition(comptroller_);

        if (position.weightedCollateralUsd * WAD < minHealthFactor_ * position.debtUsd) {
            revert MoonwellHealthFactorTooLow(
                position.debtUsd,
                position.weightedCollateralUsd > position.debtUsd
                    ? position.weightedCollateralUsd - position.debtUsd
                    : 0,
                minHealthFactor_
            );
        }
    }

    function _balanceFuseRunsFinalCheck(uint256 marketId_) private view returns (bool) {
        address balanceFuse = FusesLib.getBalanceFuse(marketId_);

        if (balanceFuse == address(0)) {
            return false;
        }

        /// @dev Low-level call: a balance fuse without the marker (no such function, no fallback data, a revert or a
        ///      malformed answer) means an immediate check, never a revert
        (bool success, bytes memory result) = balanceFuse.staticcall(
            abi.encodeCall(IMoonwellHealthCheckBalanceFuse.supportsHealthFactorCheckAfterExecute, ())
        );

        return success && result.length == 32 && abi.decode(result, (uint256)) == 1;
    }

    function _recordDeferredCheck(uint256 marketId_, address comptroller_, uint256 minHealthFactor_) private {
        uint256 slot = _recordSlot(marketId_);
        address recorded = address(uint160(uint256(TransientStorageLib.tload(bytes32(slot)))));

        if (recorded == address(0)) {
            Position memory start = readPosition(comptroller_);
            TransientStorageLib.tstore(bytes32(slot), bytes32(uint256(uint160(comptroller_))));
            TransientStorageLib.tstore(bytes32(slot + 1), bytes32(start.debtUsd));
            TransientStorageLib.tstore(bytes32(slot + 2), bytes32(start.weightedCollateralUsd));
            TransientStorageLib.tstore(bytes32(slot + 3), bytes32(minHealthFactor_));
            return;
        }

        if (recorded != comptroller_) {
            revert MoonwellHealthCheckComptrollerMismatch(marketId_, recorded, comptroller_);
        }

        if (minHealthFactor_ > uint256(TransientStorageLib.tload(bytes32(slot + 3)))) {
            TransientStorageLib.tstore(bytes32(slot + 3), bytes32(minHealthFactor_));
        }
    }

    function _recordSlot(uint256 marketId_) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(marketId_, MOONWELL_HEALTH_CHECK_TRANSIENT_SLOT)));
    }
}

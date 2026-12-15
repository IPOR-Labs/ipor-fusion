// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IporMath} from "../../libraries/math/IporMath.sol";
import {PlasmaVaultLib} from "../../libraries/PlasmaVaultLib.sol";
import {IPriceOracleMiddleware} from "../../price_oracle/IPriceOracleMiddleware.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {IFuseCommon} from "../IFuseCommon.sol";
import {HyperCoreLib} from "./lib/HyperCoreLib.sol";
import {HyperCoreHypeLib} from "./lib/HyperCoreHypeLib.sol";
import {HyperCoreHypeBridgeStorageLib} from "./lib/HyperCoreHypeBridgeStorageLib.sol";
import {HyperCoreSubstrateLib} from "./lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "./lib/HyperCorePendingLib.sol";
import {HyperCoreHookWiringLib} from "./lib/HyperCoreHookWiringLib.sol";
import {HyperCoreValuationLib} from "./lib/HyperCoreValuationLib.sol";

/// @dev Data structure for entering the HYPE bridge fuse (HyperEVM -> HyperCore)
struct HyperCoreHypeBridgeFuseEnterData {
    /// @notice Amount of WHYPE to move, in wei (18 decimals). The fuse takes at most the vault's WHYPE balance and
    ///         rounds down to a multiple of 1e10 wei (one HyperCore unit); the remainder stays in the vault.
    uint256 amount;
}

/// @dev Data structure for exiting the HYPE bridge fuse (HyperCore -> HyperEVM)
struct HyperCoreHypeBridgeFuseExitData {
    /// @notice Amount of HYPE to move, in HyperCore units (8 decimals)
    uint64 amountWei;
}

/// @title HyperCoreHypeBridgeFuse
/// @author IPOR Labs
/// @notice Moves HYPE between the vault's HyperCore spot account and HyperEVM through the vault's own
///         `HyperCoreHypeBridgeAdapter`; on HyperEVM the vault always holds the HYPE as WHYPE (IL-9781).
/// @dev Executes in PlasmaVault storage context via delegatecall. MUST NOT contain storage variables; the only write
///      is the `HyperCorePendingLib` record. The adapter address (`HyperCoreHypeBridgeStorageLib`) is only read.
///
///      Units: `a` is the transfer amount in HyperCore units of HYPE (8 decimals), `aEvm = a * 1e10` the same amount in
///      wei, `A` its USD value in WAD, priced like the market value (vault oracle price of `WHYPE`, the price key of the
///      `SpotToken` grant, over 8 decimals), and `S` the live value of this market before the transfer.
///
///      Route:
///      - The adapter is created once by `HyperCoreHypeBridgeCreateFuse`, a separate fuse of the same market, which
///        stores its address in vault storage. Creation is a separate step because the adapter's HyperCore account
///        must be activated and funded with a small HYPE reserve before the first transfer; the creation code lives in
///        its own fuse to keep this fuse within the contract size limit.
///      - `enter` (HyperEVM to HyperCore) transfers `aEvm` WHYPE to the adapter and calls `startToCore(a)`. The adapter
///        unwraps it and sends native HYPE to the HYPE system address, which credits the adapter's HyperCore account.
///        An operator of the vault then calls `finalize()` on the adapter once; it sends `a` to the vault's HyperCore
///        account.
///      - `exit` (HyperCore to HyperEVM) sends `spotSend(adapter, HYPE, a)` from the vault's HyperCore account and calls
///        `startToEvm(a)`. An operator then calls `finalize()` twice: the adapter bridges `a` out to HyperEVM, then
///        wraps the delivered native HYPE and pays the vault exactly `aEvm` WHYPE. HyperCore never delivers HYPE to the
///        vault directly, because a PlasmaVault cannot receive native HYPE.
///      The adapter address is read only from the vault's own storage, where `HyperCoreHypeBridgeCreateFuse` wrote it.
///      It never comes from calldata, and no `Destination` grant is involved.
///
///      Admission, in this order; every refusal reverts before any funds move:
///      1. no open pending record;
///      2. `enter` only: the six share-priced flows are wired to one HyperCoreCapitalFlowPreHook. `exit` is not gated,
///         so a mis-wired vault can still bring its HYPE back, as with the send fuse;
///      3. HYPE is granted as `SpotToken(HYPE_TOKEN_INDEX)` with `WHYPE` as its EVM asset, and HyperCore reports 8
///         decimals for it;
///      4. the vault's HyperCore account exists; the adapter exists, is bound to this vault, `WHYPE` and
///         `HYPE_TOKEN_INDEX`, its HyperCore account exists and it is idle;
///      5. the amount: `enter` takes `min(WHYPE balance, amount)` rounded down to a multiple of 1e10 wei; both
///         directions refuse an amount below `HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS` (0.01 HYPE), zero included. The
///         minimum keeps every transfer far above any sender-side HyperCore fee, so a resubmission by the adapter
///         always fits next to that fee;
///      6. the amount is at most the `SendCap` granted for HYPE. One cap limits both directions, and a missing cap
///         refuses. `SpotBalanceCap` is not read. That cap limits only the HYPE the vault holds on HyperCore when a
///         spot buy is placed (the spot order fuse compares it with the HyperCore balance at that moment), not the
///         vault's total HYPE exposure: buying on HyperCore, bridging the HYPE out with `exit` and buying again can
///         take the total above the cap, and `enter` can bring the HYPE back to HyperCore above it. The total HYPE
///         exposure is bounded only by the market limits of this market and of the market that values WHYPE, which
///         the atomist sets for that purpose;
///      7. `exit` only: the free HyperCore balance (`total - hold`) covers `a`, and `A <= S`.
///
///      Accounting, with the existing `EFFECT_EVM_BALANCE` kind of `HyperCorePendingLib` in both directions. The effect
///      asset is the vault's adapter, not a token: the adapter's `balanceOf(vault)` is the amount it has delivered to
///      the vault in transfers, in wei (see `HyperCoreHypeBridgeAdapter`). The threshold is that counter, read after
///      the route checks (the adapter is idle) and before any funds move, plus `aEvm`; the effect token index is 0.
///      Only a delivery of the adapter moves the counter, so the record settles only through the delivery of this
///      transfer or at its timeout. No WHYPE inflow or outflow of the vault (its own batch, a donation, a push of a
///      rewards manager), no HYPE credit on the vault's HyperCore account (a late spot fill, a transfer from another
///      account), and no sweep, rescue, abandon or donation of the adapter settles it early. The one stated case that
///      delays the record is the masking HYPE donation to the adapter's HyperCore account described below. The adapter
///      is never the vault's underlying, so the record settles on the delivery also on a vault whose underlying is
///      WHYPE and that has a rewards manager.
///      - `enter` records action id 0 and the payload hash `keccak256(abi.encode(index, aEvm))` with the cached value
///        `S + A`. It settles once the debit of the adapter's forward to the vault's HyperCore account is visible (the
///        counter shows `aEvm` more from then on). The WHYPE leaves the market that values it in the same `execute`,
///        so the reported vault value does not change.
///      - `exit` records action id 6 and the hash of the vault's action payload with the cached value `S - A`. It
///        settles once the adapter has paid `aEvm` WHYPE to the vault. For the whole window the reported vault value
///        is lower by `A`, as with the USDC bridge of `HyperCoreSendFuse`; deposits, withdrawals and ordinary
///        `execute` are refused until settlement, so no flow uses the understated value. After settlement the value
///        returns with the next refresh of the market that holds WHYPE (the ERC20 vault balance market, on which this
///        market must depend).
///      Toward HyperCore the counter reads the debit of the forward on the adapter's HyperCore account, so a HYPE
///      donation of at least `a` to that account after the forward and before the record is latched masks the debit:
///      the record then waits for a resubmission or its timeout, and the donor pays at least `a`, which reaches the
///      vault. The first `execute`, `updateMarketsBalances` or share-priced flow after the window that sees the
///      delivery latches the record, and a later donation cannot reopen it. An extra `finalize()` records the
///      delivery in the adapter for good only when there was no resubmission or the quiet delay after it has passed.
///      HYPE in transit is never counted twice. The adapter's own balances (its reserve, donations, a late credit) are
///      outside the vault value until a sweep or the owner rescue moves them to the vault; neither settles the record.
///
///      Closing step: the adapter's `finalize()` runs outside `execute`; its closing steps are open to anyone, a
///      resubmission stays with an operator of the vault. Without the closing step the vault value lacks `A`: toward
///      HyperEVM from `execute` on, toward HyperCore once the timeout has passed, when the NAV jump breaker can also
///      stop refreshes (the HyperCore README describes the three timeout cases and the recovery lever). User flows
///      are not priced on that value: while the adapter holds the amount, or the amount is on its way to it, the
///      capital-flow pre-hooks refuse deposits and withdrawals (`HyperCoreCapitalFlowGatesLib`, the transit gate),
///      also after the transfer timeout. The gate needs a capital-flow pre-hook deployed with it; the fuse does not
///      check the hooks of the vault. At most one transfer, i.e. at most `SendCap`, is outside the vault value, under
///      the adapter's stated assumption about Hyperliquid.
///
///      The fuse carries no pending-safe marker (IL-9778): both entries move value between domains and open a new
///      pending record, so they refuse while any record is open, and the HyperCore pending-safe executor refuses a batch
///      that contains them.
///
///      Not checked here (deployment and configuration, see the constructor and the README): that `HYPE_TOKEN_INDEX`
///      is the native HYPE token of the network (only the grant and the 8 HyperCore decimals are checked), that `WHYPE`
///      has 18 decimals, WHYPE granted in the ERC20 vault balance market and the dependency of this market on it. The
///      fuse does not police the consequences of granting or revoking substrates. The fuse assumes the default
///      HyperCore account mode.
contract HyperCoreHypeBridgeFuse is IFuseCommon {
    using SafeERC20 for IERC20;

    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;
    /// @notice The wrapped HYPE token the vault holds on HyperEVM
    address public immutable WHYPE;
    /// @notice The HyperCore token index of HYPE (150 on mainnet)
    uint64 public immutable HYPE_TOKEN_INDEX;

    /// @dev Values resolved before any funds move and reused by the transfer and the pending record
    struct BridgeContext {
        /// @dev The vault's adapter, read from vault storage
        address adapter;
        /// @dev `a`, in HyperCore units
        uint64 amount;
        /// @dev `aEvm`, in wei
        uint256 amountEvm;
        /// @dev Value returned by the balance fuse while the record is open: `S + A` or `S - A`
        uint256 cachedValueWad;
        /// @dev Value the effect must reach in both directions: the adapter's `balanceOf(vault)`, the amount it has
        ///      delivered to the vault (wei), read before any funds move, plus `aEvm`
        uint256 expectedBalance;
        /// @dev `Config{WindowTransferSeconds}`
        uint64 windowSeconds;
        /// @dev `Config{TransferTimeoutSeconds}`
        uint64 timeoutSeconds;
    }

    /// @notice Emitted when a transfer from HyperEVM to HyperCore starts
    /// @param version The address of the fuse version
    /// @param adapter The vault's adapter
    /// @param amount The WHYPE amount transferred to the adapter, in wei (`aEvm`)
    /// @param coreWei The same amount in HyperCore units (`a`)
    event HyperCoreHypeBridgeFuseEnter(address version, address adapter, uint256 amount, uint64 coreWei);

    /// @notice Emitted when a transfer from HyperCore to HyperEVM starts
    /// @param version The address of the fuse version
    /// @param adapter The vault's adapter
    /// @param amountWei The amount sent to the adapter on HyperCore, in HyperCore units (`a`)
    /// @param evmAmount The WHYPE amount the vault will receive, in wei (`aEvm`)
    event HyperCoreHypeBridgeFuseExit(address version, address adapter, uint64 amountWei, uint256 evmAmount);

    /// @notice Thrown when the market ID passed to the constructor is zero
    error HyperCoreHypeBridgeFuseInvalidMarketId();

    /// @notice Thrown when the WHYPE address passed to the constructor is zero
    error HyperCoreHypeBridgeFuseZeroAddress();

    /// @notice Thrown when HYPE is not granted as a `SpotToken` substrate for this market
    /// @param tokenIndex The HyperCore token index of HYPE
    error HyperCoreHypeBridgeFuseUnsupportedToken(uint64 tokenIndex);

    /// @notice Thrown when the `SpotToken` grant of HYPE names an EVM asset other than `WHYPE`
    /// @param tokenIndex The HyperCore token index of HYPE
    /// @param grantedEvmAsset The EVM asset of the grant
    error HyperCoreHypeBridgeFuseTokenMismatch(uint64 tokenIndex, address grantedEvmAsset);

    /// @notice Thrown when HyperCore reports a number of decimals other than 8 for HYPE
    /// @param weiDecimals The reported `TokenInfo.weiDecimals`
    error HyperCoreHypeBridgeFuseUnexpectedCoreDecimals(uint8 weiDecimals);

    /// @notice Thrown when the vault's HyperCore account does not exist yet
    error HyperCoreHypeBridgeFuseAccountNotActivated();

    /// @notice Thrown when the vault has no adapter yet; create it with `HyperCoreHypeBridgeCreateFuse` first
    error HyperCoreHypeBridgeFuseAdapterNotCreated();

    /// @notice Thrown when the stored adapter is not bound to this vault, `WHYPE` or `HYPE_TOKEN_INDEX`. The creation
    ///         fuse is deployed separately and may have been deployed with another `WHYPE` or HYPE token index; the fix
    ///         is a bridge fuse deployed with the adapter's values.
    /// @param adapter The stored adapter
    error HyperCoreHypeBridgeFuseAdapterMismatch(address adapter);

    /// @notice Thrown when the adapter's HyperCore account does not exist yet
    /// @param adapter The vault's adapter
    error HyperCoreHypeBridgeFuseAdapterAccountNotActivated(address adapter);

    /// @notice Thrown when the adapter has an open transfer or Core sweep that is not resolved yet
    /// @param adapter The vault's adapter
    error HyperCoreHypeBridgeFuseAdapterBusy(address adapter);

    /// @notice Thrown when the transfer amount is below `HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS` (zero included)
    /// @param amount The amount in HyperCore units (for `enter`, after capping at the balance and rounding down)
    /// @param minimum The minimum in HyperCore units
    error HyperCoreHypeBridgeFuseAmountBelowMinimum(uint64 amount, uint64 minimum);

    /// @notice Thrown when the amount exceeds the `SendCap` granted for HYPE, or no cap is granted
    /// @param amountWei The amount in HyperCore units
    /// @param maxWei The granted cap in HyperCore units; zero when no cap is granted
    error HyperCoreHypeBridgeFuseExceedsSendCap(uint64 amountWei, uint128 maxWei);

    /// @notice Thrown when the vault's free HyperCore HYPE balance (`total - hold`) is below the amount
    /// @param available The free balance in HyperCore units
    /// @param required The amount in HyperCore units
    error HyperCoreHypeBridgeFuseInsufficientBalance(uint256 available, uint256 required);

    /// @notice Thrown when the USD value leaving HyperCore exceeds the live value of the market, which would let the
    ///         cached value overstate the value after settlement
    /// @param liveValueWad The live market value `S`, USD WAD
    /// @param transitValueWad The value in transit `A`, USD WAD
    error HyperCoreHypeBridgeFuseTransitExceedsValue(uint256 liveValueWad, uint256 transitValueWad);

    /// @notice Thrown when the configured transfer-class window is below `MIN_WINDOW_TRANSFER_SECONDS` (2) or exceeds
    ///         `type(uint64).max`
    /// @param value The configured window in seconds
    error HyperCoreHypeBridgeFuseInvalidWindow(uint240 value);

    /// @notice Thrown when the configured transfer timeout is below `MIN_TRANSFER_TIMEOUT_SECONDS` (60) or exceeds
    ///         `type(uint64).max`
    /// @param value The configured timeout in seconds
    error HyperCoreHypeBridgeFuseInvalidTimeout(uint240 value);

    /// @notice Constructor for HyperCoreHypeBridgeFuse
    /// @dev Validates only a non-zero market id and a non-zero `whype_`. The deployer reads `HYPE_TOKEN_INDEX()` and
    ///      `WHYPE()` of this fuse and of `HyperCoreHypeBridgeCreateFuse`, and checks `decimals()` of `WHYPE`, before
    ///      `addFuses`.
    /// @param marketId_ The Market ID associated with the Fuse (HyperCore, 55)
    /// @param whype_ The wrapped HYPE token: the canonical wrapped native HYPE with 18 decimals. The bridge never reads
    ///        its `decimals()` and converts every amount with the fixed factor 1e10 (`HyperCoreHypeLib`), so with a
    ///        token of `d` decimals every transfer would move `10^(18 - d)` times the amount whose value `A` the
    ///        pending record and this market book.
    /// @param hypeTokenIndex_ The HyperCore token index of native HYPE on the target network (150 on mainnet; a
    ///        deployment parameter, on testnet 150 is not HYPE). Not validated here; the adapter rejects only index 0
    ///        (USDC). Any other wrong index with 8 HyperCore decimals and a matching `SpotToken` grant passes every
    ///        admission check: the adapter's native route always moves real HYPE, while its balance reads and spot
    ///        sends use this index, so the first transfer toward HyperCore leaves real HYPE on the adapter's HyperCore
    ///        account, recoverable only by the owner's HyperCore rescue with the real index, which retires the adapter.
    constructor(uint256 marketId_, address whype_, uint64 hypeTokenIndex_) {
        if (marketId_ == 0) {
            revert HyperCoreHypeBridgeFuseInvalidMarketId();
        }
        if (whype_ == address(0)) {
            revert HyperCoreHypeBridgeFuseZeroAddress();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        WHYPE = whype_;
        HYPE_TOKEN_INDEX = hypeTokenIndex_;
    }

    /// @notice Moves WHYPE from the vault to its HyperCore account as HYPE (HyperEVM -> HyperCore)
    /// @dev Opens an `EFFECT_EVM_BALANCE` record on the adapter with the cached value `S + A` and the threshold
    ///      `adapter.balanceOf(vault) + aEvm`, read before the WHYPE leaves the vault; the reported vault value does
    ///      not change. The record settles once the debit of the adapter's forward to the vault's HyperCore account is
    ///      visible, or at its timeout; another HYPE credit on the vault's HyperCore account does not settle it. The
    ///      transfer completes only after an operator calls the adapter's `finalize()` once (see the contract
    ///      documentation for what happens without it).
    /// @param data_ Enter data with the WHYPE amount in wei
    /// @custom:revert HyperCoreActionPending When any HyperCore pending record is open
    /// @custom:revert HyperCorePreHooksNotWired When the six share-priced selectors are not all wired to one
    ///      HyperCoreCapitalFlowPreHook
    /// @custom:revert HyperCoreInvalidSubstrate When a substrate word of the market is malformed, or the HYPE `SendCap`
    ///      is granted twice
    /// @custom:revert HyperCoreHypeBridgeFuseUnsupportedToken When HYPE has no `SpotToken` grant
    /// @custom:revert HyperCoreHypeBridgeFuseTokenMismatch When the HYPE grant's EVM asset is not `WHYPE`
    /// @custom:revert HyperCorePrecompileFailed When a HyperCore read (0x801, 0x809, 0x80C, 0x80F, 0x810) fails
    /// @custom:revert HyperCoreHypeBridgeFuseUnexpectedCoreDecimals When HyperCore does not report 8 decimals for HYPE
    /// @custom:revert HyperCoreHypeBridgeFuseAccountNotActivated When the vault has no HyperCore account
    /// @custom:revert HyperCoreHypeBridgeFuseAdapterNotCreated When the vault has no adapter
    /// @custom:revert HyperCoreHypeBridgeFuseAdapterMismatch When the stored adapter is bound to other values
    /// @custom:revert HyperCoreHypeBridgeFuseAdapterAccountNotActivated When the adapter has no HyperCore account
    /// @custom:revert HyperCoreHypeBridgeFuseAdapterBusy When the adapter's last transfer or sweep is not resolved
    /// @custom:revert HyperCoreHypeBridgeFuseAmountBelowMinimum When the capped, rounded amount is below 0.01 HYPE
    /// @custom:revert HyperCoreHypeBridgeFuseExceedsSendCap When the amount exceeds the HYPE `SendCap` or none is granted
    /// @custom:revert HyperCoreNavJumpExceeded When the live market value trips the NAV jump breaker (with the other
    ///      errors of `HyperCoreValuationLib.liveValueWad`)
    /// @custom:revert HyperCoreHypeBridgeFuseInvalidWindow When the configured window is out of range
    /// @custom:revert HyperCoreHypeBridgeFuseInvalidTimeout When the configured timeout is out of range
    /// @custom:revert HyperCoreHypeBridgeAdapterNativeTransferFailed When the adapter cannot send the native HYPE to the
    ///      HYPE system address
    /// @custom:revert HyperCorePendingWindowOverflow When the window or the timeout overflows `uint64`
    function enter(HyperCoreHypeBridgeFuseEnterData memory data_) public {
        // No other HyperCore action may be in flight; this also keeps the value cached below from being booked twice.
        HyperCorePendingLib.requireNotPendingAction();
        // No HYPE reaches HyperCore unless the share-priced flows refresh this market before pricing (IL-8529).
        HyperCoreHookWiringLib.requireCapitalFlowWired();

        BridgeContext memory context;
        context.adapter = _validateRoute();

        (context.amount, context.amountEvm) = HyperCoreHypeLib.evmToCore(
            IporMath.min(IERC20(WHYPE).balanceOf(address(this)), data_.amount)
        );
        _validateAmount(context.amount);

        // `S` and the adapter's delivered counter are read after the route checks (the adapter is idle) and before any
        // funds move.
        context.cachedValueWad = HyperCoreValuationLib.liveValueWad(MARKET_ID) + _transitValueWad(context.amount);
        context.expectedBalance =
            IHyperCoreHypeBridgeAdapter(context.adapter).balanceOf(address(this)) + context.amountEvm;
        context.windowSeconds = _windowTransfer();
        context.timeoutSeconds = _transferTimeout();

        IERC20(WHYPE).safeTransfer(context.adapter, context.amountEvm);
        IHyperCoreHypeBridgeAdapter(context.adapter).startToCore(context.amount);

        HyperCorePendingLib.enqueueTransferWithEffect(
            context.cachedValueWad,
            context.windowSeconds,
            0,
            keccak256(abi.encode(HYPE_TOKEN_INDEX, context.amountEvm)),
            HyperCorePendingLib.EFFECT_EVM_BALANCE,
            0,
            context.adapter,
            context.expectedBalance,
            context.timeoutSeconds
        );

        emit HyperCoreHypeBridgeFuseEnter(VERSION, context.adapter, context.amountEvm, context.amount);
    }

    /// @notice Moves HYPE from the vault's HyperCore account to the vault as WHYPE (HyperCore -> HyperEVM)
    /// @dev Opens an `EFFECT_EVM_BALANCE` record on the adapter with the cached value `S - A` and the threshold
    ///      `adapter.balanceOf(vault) + aEvm`, read before the action is sent: for the whole window the reported vault
    ///      value is lower by `A` and user flows are refused. The record settles once the adapter has paid `aEvm` WHYPE
    ///      to the vault, or at its timeout; a WHYPE inflow or outflow of the vault neither settles nor delays it. The
    ///      transfer completes only after an operator calls the adapter's `finalize()` twice (see the contract
    ///      documentation for what happens without it). Not gated by the hook wiring check, so a mis-wired vault can
    ///      still bring its HYPE back.
    /// @param data_ Exit data with the amount in HyperCore units
    /// @custom:revert HyperCoreActionPending When any HyperCore pending record is open
    /// @custom:revert HyperCoreInvalidSubstrate When a substrate word of the market is malformed, or the HYPE `SendCap`
    ///      is granted twice
    /// @custom:revert HyperCoreHypeBridgeFuseUnsupportedToken When HYPE has no `SpotToken` grant
    /// @custom:revert HyperCoreHypeBridgeFuseTokenMismatch When the HYPE grant's EVM asset is not `WHYPE`
    /// @custom:revert HyperCorePrecompileFailed When a HyperCore read (0x801, 0x809, 0x80C, 0x80F, 0x810) fails
    /// @custom:revert HyperCoreHypeBridgeFuseUnexpectedCoreDecimals When HyperCore does not report 8 decimals for HYPE
    /// @custom:revert HyperCoreHypeBridgeFuseAccountNotActivated When the vault has no HyperCore account
    /// @custom:revert HyperCoreHypeBridgeFuseAdapterNotCreated When the vault has no adapter
    /// @custom:revert HyperCoreHypeBridgeFuseAdapterMismatch When the stored adapter is bound to other values
    /// @custom:revert HyperCoreHypeBridgeFuseAdapterAccountNotActivated When the adapter has no HyperCore account
    /// @custom:revert HyperCoreHypeBridgeFuseAdapterBusy When the adapter's last transfer or sweep is not resolved
    /// @custom:revert HyperCoreHypeBridgeFuseAmountBelowMinimum When the amount is below 0.01 HYPE
    /// @custom:revert HyperCoreHypeBridgeFuseExceedsSendCap When the amount exceeds the HYPE `SendCap` or none is granted
    /// @custom:revert HyperCoreHypeBridgeFuseInsufficientBalance When the free HyperCore HYPE balance is below the amount
    /// @custom:revert HyperCoreNavJumpExceeded When the live market value trips the NAV jump breaker (with the other
    ///      errors of `HyperCoreValuationLib.liveValueWad`)
    /// @custom:revert HyperCoreHypeBridgeFuseTransitExceedsValue When `A` exceeds the live market value `S`
    /// @custom:revert HyperCoreHypeBridgeFuseInvalidWindow When the configured window is out of range
    /// @custom:revert HyperCoreHypeBridgeFuseInvalidTimeout When the configured timeout is out of range
    /// @custom:revert HyperCorePendingWindowOverflow When the window or the timeout overflows `uint64`
    function exit(HyperCoreHypeBridgeFuseExitData memory data_) public {
        // No other HyperCore action may be in flight; this also keeps the value cached below from being booked twice.
        HyperCorePendingLib.requireNotPendingAction();

        BridgeContext memory context;
        context.adapter = _validateRoute();

        context.amount = data_.amountWei;
        _validateAmount(context.amount);
        _requireFreeBalance(context.amount);
        context.amountEvm = HyperCoreHypeLib.coreToEvm(context.amount);

        // `S` and the adapter's delivered counter are read after the route checks (the adapter is idle) and before the
        // action is sent.
        uint256 liveValue = HyperCoreValuationLib.liveValueWad(MARKET_ID);
        uint256 transitValue = _transitValueWad(context.amount);
        if (transitValue > liveValue) {
            revert HyperCoreHypeBridgeFuseTransitExceedsValue(liveValue, transitValue);
        }
        context.cachedValueWad = liveValue - transitValue;
        context.expectedBalance =
            IHyperCoreHypeBridgeAdapter(context.adapter).balanceOf(address(this)) + context.amountEvm;
        context.windowSeconds = _windowTransfer();
        context.timeoutSeconds = _transferTimeout();

        bytes memory payload = HyperCoreLib.encodeSpotSend(context.adapter, HYPE_TOKEN_INDEX, context.amount);
        HyperCoreLib.sendRawAction(payload);
        IHyperCoreHypeBridgeAdapter(context.adapter).startToEvm(context.amount);

        HyperCorePendingLib.enqueueTransferWithEffect(
            context.cachedValueWad,
            context.windowSeconds,
            HyperCoreLib.ACTION_SPOT_SEND,
            keccak256(payload),
            HyperCorePendingLib.EFFECT_EVM_BALANCE,
            0,
            context.adapter,
            context.expectedBalance,
            context.timeoutSeconds
        );

        emit HyperCoreHypeBridgeFuseExit(VERSION, context.adapter, context.amount, context.amountEvm);
    }

    /// @notice Returns the vault's adapter, zero when it was not created yet
    /// @dev Reads vault storage, so it must run in the vault's context: `PlasmaVault.read(fuse, getAdapter())`.
    ///      Called on the fuse directly it reads the fuse's own, empty storage.
    /// @return The vault's adapter
    function getAdapter() external view returns (address) {
        return HyperCoreHypeBridgeStorageLib.getHypeBridgeAdapter();
    }

    /// @notice Admission checks shared by both directions, after the pending check (and the wiring gate of `enter`):
    ///      the HYPE grant and its EVM asset, the HyperCore decimals of HYPE, the vault's HyperCore account, and the
    ///      adapter (stored, bound to this vault, `WHYPE` and `HYPE_TOKEN_INDEX`, activated on HyperCore, idle).
    /// @dev Does not prove that `HYPE_TOKEN_INDEX` is native HYPE: a token index with 8 HyperCore decimals and a
    ///      matching grant passes. Never reads `decimals()` of `WHYPE`. Both are deployment duties (see the
    ///      constructor). An idle adapter is also what makes its delivered counter, read next, a valid starting point
    ///      for the pending record: no transfer of its own is unresolved, a rescue request is not open and the adapter
    ///      is not retired.
    /// @return adapter The vault's adapter, read from vault storage only
    function _validateRoute() internal view returns (address adapter) {
        (bool granted, address evmAsset) = HyperCoreSubstrateLib.getSpotToken(MARKET_ID, HYPE_TOKEN_INDEX);
        if (!granted) {
            revert HyperCoreHypeBridgeFuseUnsupportedToken(HYPE_TOKEN_INDEX);
        }
        if (evmAsset != WHYPE) {
            revert HyperCoreHypeBridgeFuseTokenMismatch(HYPE_TOKEN_INDEX, evmAsset);
        }

        uint8 weiDecimals = HyperCoreLib.tokenInfo(HYPE_TOKEN_INDEX).weiDecimals;
        if (weiDecimals != HyperCoreHypeLib.CORE_DECIMALS) {
            revert HyperCoreHypeBridgeFuseUnexpectedCoreDecimals(weiDecimals);
        }

        if (!HyperCoreLib.coreUserExists(address(this))) {
            revert HyperCoreHypeBridgeFuseAccountNotActivated();
        }

        adapter = HyperCoreHypeBridgeStorageLib.getHypeBridgeAdapter();
        if (adapter == address(0)) {
            revert HyperCoreHypeBridgeFuseAdapterNotCreated();
        }
        IHyperCoreHypeBridgeAdapter bridgeAdapter = IHyperCoreHypeBridgeAdapter(adapter);
        if (
            bridgeAdapter.VAULT() != address(this) ||
            bridgeAdapter.WHYPE() != WHYPE ||
            bridgeAdapter.HYPE_TOKEN_INDEX() != HYPE_TOKEN_INDEX
        ) {
            revert HyperCoreHypeBridgeFuseAdapterMismatch(adapter);
        }
        if (!HyperCoreLib.coreUserExists(adapter)) {
            revert HyperCoreHypeBridgeFuseAdapterAccountNotActivated(adapter);
        }
        if (!bridgeAdapter.isIdle()) {
            revert HyperCoreHypeBridgeFuseAdapterBusy(adapter);
        }
    }

    /// @dev The minimum transfer amount, then the `SendCap` of HYPE (one cap for both directions, required)
    function _validateAmount(uint64 amount_) internal view {
        if (amount_ < HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS) {
            revert HyperCoreHypeBridgeFuseAmountBelowMinimum(amount_, HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS);
        }
        (bool capSet, uint128 maxWei) = HyperCoreSubstrateLib.getSendCap(MARKET_ID, HYPE_TOKEN_INDEX);
        if (!capSet || amount_ > maxWei) {
            revert HyperCoreHypeBridgeFuseExceedsSendCap(amount_, capSet ? maxWei : 0);
        }
    }

    /// @dev The vault's free HyperCore HYPE balance (`total - hold`) covers `amount_`
    function _requireFreeBalance(uint64 amount_) internal view {
        HyperCoreLib.SpotBalance memory balance = HyperCoreLib.spotBalance(address(this), HYPE_TOKEN_INDEX);
        uint256 available = balance.total > balance.hold ? uint256(balance.total) - uint256(balance.hold) : 0;
        if (available < amount_) {
            revert HyperCoreHypeBridgeFuseInsufficientBalance(available, amount_);
        }
    }

    /// @dev `A`: USD WAD value of `amount_` HyperCore units, on the same basis as `HyperCoreValuationLib.liveValueWad`
    ///      (Core quantity, the vault oracle price of the grant's EVM asset `WHYPE`, 8 Core decimals), so `S` and `A`
    ///      are directly comparable. Both directions use it.
    function _transitValueWad(uint64 amount_) internal view returns (uint256) {
        (uint256 price, uint256 priceDecimals) = IPriceOracleMiddleware(PlasmaVaultLib.getPriceOracleMiddleware())
            .getAssetPrice(WHYPE);
        return IporMath.convertToWad(uint256(amount_) * price, uint256(HyperCoreHypeLib.CORE_DECIMALS) + priceDecimals);
    }

    /// @dev Reads the configured transfer-class settlement window; defaults to 2 seconds when unset. A configured value
    ///      below `HyperCorePendingLib.MIN_WINDOW_TRANSFER_SECONDS` (2) reverts, as in every HyperCore fuse that reads
    ///      `Config{WindowTransferSeconds}`.
    function _windowTransfer() internal view returns (uint64) {
        (bool set, uint240 value) = HyperCoreSubstrateLib.getConfig(
            MARKET_ID,
            HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds
        );
        if (!set) {
            return 2;
        }
        if (value < HyperCorePendingLib.MIN_WINDOW_TRANSFER_SECONDS || value > type(uint64).max) {
            revert HyperCoreHypeBridgeFuseInvalidWindow(value);
        }
        // The range check above keeps the value within uint64
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(value);
    }

    /// @dev Reads the configured effect timeout (seconds after the window); defaults to 600 when unset. The key
    ///      `Config{TransferTimeoutSeconds}` is shared with `HyperCoreDepositFuse` and `HyperCoreSendFuse`, and the
    ///      only bound enforced is their common minimum `HyperCorePendingLib.MIN_TRANSFER_TIMEOUT_SECONDS` (60). Their
    ///      records wait for a HyperCore credit of a few seconds; a bridge record waits for the operator's closing
    ///      transactions (one `finalize()` toward HyperCore, two toward HyperEVM; 60 to 61 s and 121 to 122 s on
    ///      mainnet with transactions in the big blocks produced once a minute). After the timeout the record opens
    ///      without the delivery and user flows are priced on a vault value lower by `A`: a deposit `D` made then
    ///      gains `A * D / (N + D)` at the cost of the other holders, `N` being that understated value. With a timeout
    ///      of 60 to 120 s an `exit` closed by a prompt operator in the measured 121 to 122 s is already past it, or at
    ///      it. On a vault with the bridge the timeout must exceed the time of the operator's closing transactions with
    ///      a margin: at least 300 s when they go into big blocks once a minute; the default 600 s fits. Sizing the
    ///      timeout close to the HyperCore credit latency, as advised for vaults without the bridge, does not apply
    ///      to a vault with the bridge.
    function _transferTimeout() internal view returns (uint64) {
        (bool set, uint240 value) = HyperCoreSubstrateLib.getConfig(
            MARKET_ID,
            HyperCoreSubstrateLib.ConfigKey.TransferTimeoutSeconds
        );
        if (!set) {
            return 600;
        }
        if (value < HyperCorePendingLib.MIN_TRANSFER_TIMEOUT_SECONDS || value > type(uint64).max) {
            revert HyperCoreHypeBridgeFuseInvalidTimeout(value);
        }
        // The range check above keeps the value within uint64
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(value);
    }
}

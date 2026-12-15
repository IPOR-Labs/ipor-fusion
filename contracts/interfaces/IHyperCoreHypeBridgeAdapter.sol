// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title IHyperCoreHypeBridgeAdapter
/// @author IPOR Labs
/// @notice Interface of the per-vault custody contract that moves native HYPE between the vault's HyperCore account
///         and HyperEVM and pays the vault in WHYPE on the HyperEVM side (IL-9781).
/// @dev The adapter is created by `HyperCoreHypeBridgeCreateFuse` running in the context of its vault and is bound to
///      that vault forever. Only the vault starts a transfer. The transfer steps, the abandon and the sweeps are for an
///      operator of the vault (an address that holds the role guarding `PlasmaVault.execute` with no execution delay).
///      The only privileged path is the owner rescue: a member of `Roles.OWNER_ROLE` in the vault's current authority
///      requests it, and `RESCUE_DELAY_SECONDS` (7 days) later the same address can move any ERC-20 balance of the
///      adapter (native HYPE wrapped into WHYPE first) and any spot token of the adapter's HyperCore account to the
///      vault, without any HyperCore read. An open request closes the bridge until it is cancelled (by an owner or a
///      GUARDIAN), and the first HyperCore rescue retires the adapter for good. Funds leave the adapter only to the
///      vault or to the adapter's own account in the other domain. See `HyperCoreHypeBridgeAdapter` for the full
///      trust model, the stated assumption about Hyperliquid and the recovery rules.
///
///      `balanceOf(vault)` is the amount the adapter has delivered to the vault in transfers, not a token balance: the
///      bridge fuse binds the vault's pending record to it, so the record settles only through the adapter's own
///      delivery or its timeout.
///
///      An event of this interface proves that the adapter SENT a HyperCore action, never that HyperCore EXECUTED it:
///      a rejected HyperCore action leaves no trace in the EVM receipt or in the read precompiles.
interface IHyperCoreHypeBridgeAdapter {
    /// @notice Phase of the transfer the adapter is working on.
    /// @dev `ToCore…` phases move HYPE from HyperEVM to the vault's HyperCore account, `ToEvm…` phases move HYPE from
    ///      the vault's HyperCore account to the vault as WHYPE. A Core sweep is tracked as `ToCoreSubmitted`.
    ///      Values: `Idle` (no open transfer); `ToCoreAwaitingCredit` (native HYPE sent to the HYPE system address,
    ///      waiting for the credit on the adapter's HyperCore account); `ToCoreSubmitted` (spot send to the vault's
    ///      HyperCore account sent, waiting for its debit); `ToEvmAwaitingCredit` (the vault's spot send to the adapter
    ///      is expected, waiting for the credit); `ToEvmSubmitted` (spot send to the HYPE system address sent, waiting
    ///      for the native delivery); `ToEvmPaid` (WHYPE paid to the vault, waiting for the debit of the bridge-out
    ///      action on HyperCore).
    enum Phase {
        Idle,
        ToCoreAwaitingCredit,
        ToCoreSubmitted,
        ToEvmAwaitingCredit,
        ToEvmSubmitted,
        ToEvmPaid
    }

    /// @notice The step that `finalize()` takes now; returned by `nextStep()` and by `finalize()`.
    /// @dev Values: `None` (nothing to do: the adapter is idle, or its transfer is resolved and is recorded as completed
    ///      by the next call that needs a free adapter); `Wait` (waiting for HyperCore, for the delivery or for the
    ///      quiet delay; `finalize()` reverts); `ForwardToVault` (the credit arrived, send it to the vault's HyperCore
    ///      account); `BridgeOut` (the vault's HYPE arrived, send it to HyperEVM); `WrapAndPay` (the native HYPE
    ///      arrived, wrap it and pay the vault in WHYPE); `Resubmit` (the debit of the adapter's last action is still
    ///      not visible after the retry delay, send it again with an amount that excludes the execution of both).
    enum Step {
        None,
        Wait,
        ForwardToVault,
        BridgeOut,
        WrapAndPay,
        Resubmit
    }

    /// @notice State of the open transfer; every field is zero when the adapter is idle.
    struct TransferState {
        /// @dev Current phase
        Phase phase;
        /// @dev Transfer amount in HyperCore units of HYPE (8 decimals)
        uint64 amount;
        /// @dev HyperCore HYPE balance (`total`) of the adapter taken when the transfer started
        uint64 coreBaseline;
        /// @dev Timestamp of the start of the transfer
        uint64 startedAt;
        /// @dev Native HYPE balance of the adapter in wei taken when a transfer to HyperEVM started; zero toward
        ///      HyperCore
        uint256 evmBaseline;
        /// @dev Timestamp of the last HyperCore action the adapter sent for this transfer; zero before the first one
        uint64 lastSubmittedAt;
        /// @dev HyperCore block number read when the last action was sent; zero before the first one
        uint64 lastSubmittedL1Block;
        /// @dev Amount of the last action the adapter sent, in HyperCore units; zero before the first one
        uint64 lastSubmittedAmount;
        /// @dev True once an action of this transfer was sent again; the quiet delay then applies before the adapter
        ///      is free
        bool resubmitted;
    }

    /// @notice State of the owner rescue; stored in one slot after the transfer state.
    struct RescueState {
        /// @dev The owner that requested the rescue; zero when no request is open. Only this address can execute the
        ///      rescue, and only while it is still a member of `Roles.OWNER_ROLE`
        address requestedBy;
        /// @dev First timestamp at which the request can be executed: the request time plus `RESCUE_DELAY_SECONDS`;
        ///      zero when no request is open
        uint64 executableAt;
        /// @dev True for good once the first `rescueCoreToVault` was sent; no transfer or sweep can start afterwards
        bool retired;
    }

    /// @notice Emitted when the vault starts a transfer
    /// @param phase The first phase of the transfer (`ToCoreAwaitingCredit` or `ToEvmAwaitingCredit`)
    /// @param amount The transfer amount in HyperCore units
    /// @param coreBaseline The adapter's HyperCore HYPE balance before the transfer
    /// @param evmBaseline The adapter's native HYPE balance in wei before a transfer to HyperEVM; zero toward HyperCore
    event HyperCoreHypeBridgeAdapterTransferStarted(
        Phase phase,
        uint64 amount,
        uint64 coreBaseline,
        uint256 evmBaseline
    );

    /// @notice Emitted when an operator starts a sweep of the adapter's HyperCore HYPE to the vault's HyperCore account
    /// @param amount The swept amount in HyperCore units
    /// @param coreBaseline The adapter's HyperCore HYPE balance expected after the sweep
    event HyperCoreHypeBridgeAdapterCoreSweepStarted(uint64 amount, uint64 coreBaseline);

    /// @notice Emitted when the adapter sends a HyperCore spot send through CoreWriter
    /// @dev Proves that the action was sent, not that HyperCore executed it: a rejected action leaves no trace
    /// @param phase The phase after the send (`ToCoreSubmitted`, `ToEvmSubmitted` or `ToEvmPaid`)
    /// @param destination The HyperCore destination: the vault, or the HYPE system address toward HyperEVM
    /// @param amount The amount of the action in HyperCore units
    /// @param resubmission True when the action replaces an earlier action of the same transfer
    /// @param l1Block The HyperCore block number read when the action was sent
    event HyperCoreHypeBridgeAdapterActionSubmitted(
        Phase phase,
        address destination,
        uint64 amount,
        bool resubmission,
        uint64 l1Block
    );

    /// @notice Emitted when the adapter wraps the delivered native HYPE and pays the vault in WHYPE
    /// @param amountWei The WHYPE amount transferred to the vault, in wei
    event HyperCoreHypeBridgeAdapterPaidToVault(uint256 amountWei);

    /// @notice Emitted when a transfer or a Core sweep is recorded as completed and the adapter becomes idle
    /// @param phase The phase the transfer was in (`ToCoreSubmitted` or `ToEvmPaid`)
    /// @param amount The transfer amount in HyperCore units
    event HyperCoreHypeBridgeAdapterTransferCompleted(Phase phase, uint64 amount);

    /// @notice Emitted when an operator abandons a transfer whose credit or delivery did not arrive
    /// @param phase The phase the transfer was in (`ToCoreAwaitingCredit`, `ToEvmAwaitingCredit` or `ToEvmSubmitted`)
    /// @param amount The transfer amount in HyperCore units
    event HyperCoreHypeBridgeAdapterTransferAbandoned(Phase phase, uint64 amount);

    /// @notice Emitted when an operator sweeps the adapter's native HYPE and WHYPE to the vault
    /// @param nativeWrapped The native HYPE wrapped into WHYPE, in wei
    /// @param whypeTransferred The WHYPE transferred to the vault, in wei
    event HyperCoreHypeBridgeAdapterSweptToVault(uint256 nativeWrapped, uint256 whypeTransferred);

    /// @notice Emitted when an owner requests a rescue; the bridge is closed from now until the request is cancelled
    /// @param requestedBy The owner that requested the rescue and the only address that can execute it
    /// @param executableAt The first timestamp at which the rescue can be executed
    event HyperCoreHypeBridgeAdapterRescueRequested(address requestedBy, uint64 executableAt);

    /// @notice Emitted when an owner or a GUARDIAN cancels the open rescue request
    /// @dev Cancelling does not recall a HyperCore rescue action already sent and does not reopen a retired adapter
    /// @param cancelledBy The caller
    /// @param requestedBy The owner that requested the cancelled rescue
    event HyperCoreHypeBridgeAdapterRescueCancelled(address cancelledBy, address requestedBy);

    /// @notice Emitted when the requester of the rescue releases the open transfer: its amount no longer counts as in
    ///         transit and the vault's capital-flow gate opens
    /// @param phase The phase the transfer is in
    /// @param amount The transfer amount in HyperCore units
    event HyperCoreHypeBridgeAdapterTransitReleased(Phase phase, uint64 amount);

    /// @notice Emitted when the requester moves an ERC-20 balance of the adapter to the vault
    /// @param token The rescued token
    /// @param nativeWrapped The native HYPE wrapped into WHYPE before the transfer, in wei; zero for another token
    /// @param amount The amount of `token` transferred to the vault
    event HyperCoreHypeBridgeAdapterRescuedToVault(address token, uint256 nativeWrapped, uint256 amount);

    /// @notice Emitted when the requester sends `spotSend(vault, tokenIndex, amount)` from the adapter's HyperCore
    ///         account
    /// @dev Proves that the action was sent, not that HyperCore executed it: a rejected action leaves no trace
    /// @param tokenIndex The HyperCore token index
    /// @param amount The amount of the action in HyperCore units of that token
    event HyperCoreHypeBridgeAdapterCoreRescueSubmitted(uint64 tokenIndex, uint64 amount);

    /// @notice Emitted once, by the first HyperCore rescue, when the adapter is retired for good
    event HyperCoreHypeBridgeAdapterRetired();

    /// @notice Thrown by the constructor when an address argument is zero
    error HyperCoreHypeBridgeAdapterZeroAddress();

    /// @notice Thrown by the constructor when the HYPE token index is the USDC token index (0)
    /// @param tokenIndex The rejected token index
    error HyperCoreHypeBridgeAdapterInvalidTokenIndex(uint64 tokenIndex);

    /// @notice Thrown when a start function is called by an address other than the vault
    /// @param caller The caller
    error HyperCoreHypeBridgeAdapterCallerNotVault(address caller);

    /// @notice Thrown when the caller does not hold the role guarding `PlasmaVault.execute` on the vault, or holds it
    ///         with an execution delay
    /// @param caller The caller
    error HyperCoreHypeBridgeAdapterCallerNotOperator(address caller);

    /// @notice Thrown when a transfer or a sweep starts while the adapter's open transfer is not resolved
    /// @param phase The phase of the open transfer
    error HyperCoreHypeBridgeAdapterBusy(Phase phase);

    /// @notice Thrown when a transfer or a Core sweep amount is below the minimum transfer amount
    /// @param amount The amount in HyperCore units
    /// @param minimum The minimum in HyperCore units
    error HyperCoreHypeBridgeAdapterAmountBelowMinimum(uint64 amount, uint64 minimum);

    /// @notice Thrown when `finalize()` or `sweepToVault()` has nothing to do now
    /// @param phase The current phase
    error HyperCoreHypeBridgeAdapterNothingToDo(Phase phase);

    /// @notice Thrown when `abandon()` is called in a phase in which the adapter already sent an action, or when idle
    /// @param phase The current phase
    error HyperCoreHypeBridgeAdapterAbandonNotAllowed(Phase phase);

    /// @notice Thrown when `abandon()` is called before the quiet delay after the start of the transfer has passed
    /// @param notBefore The first timestamp at which the transfer can be abandoned
    error HyperCoreHypeBridgeAdapterAbandonTooEarly(uint256 notBefore);

    /// @notice Thrown when `abandon()` is called while the adapter's HyperCore balance shows the credit of the transfer
    /// @param coreBalance The adapter's HyperCore HYPE balance
    /// @param threshold The baseline plus the transfer amount
    error HyperCoreHypeBridgeAdapterAbandonCreditArrived(uint64 coreBalance, uint256 threshold);

    /// @notice Thrown when `abandon()` is called in `ToEvmSubmitted` while the adapter holds at least the transfer
    ///         amount in native HYPE
    /// @param nativeBalance The adapter's native HYPE balance in wei
    /// @param amountWei The transfer amount in wei
    error HyperCoreHypeBridgeAdapterAbandonDeliveryArrived(uint256 nativeBalance, uint256 amountWei);

    /// @notice Thrown when a Core sweep amount exceeds the adapter's free HyperCore HYPE balance
    /// @param amount The requested amount in HyperCore units
    /// @param available The free balance (`total - hold`) in HyperCore units
    error HyperCoreHypeBridgeAdapterSweepExceedsBalance(uint64 amount, uint64 available);

    /// @notice Thrown when the native HYPE transfer to the HYPE system address fails
    error HyperCoreHypeBridgeAdapterNativeTransferFailed();

    /// @notice Thrown when the caller is not a member of `Roles.OWNER_ROLE` in the vault's current authority
    /// @param caller The caller
    error HyperCoreHypeBridgeAdapterCallerNotOwner(address caller);

    /// @notice Thrown when the caller of `cancelRescue()` is neither a member of `Roles.OWNER_ROLE` nor of
    ///         `Roles.GUARDIAN_ROLE` in the vault's current authority
    /// @param caller The caller
    error HyperCoreHypeBridgeAdapterCallerNotOwnerOrGuardian(address caller);

    /// @notice Thrown when an owner other than the requester tries to execute the open rescue request
    /// @param caller The caller
    /// @param requestedBy The owner that requested the rescue
    error HyperCoreHypeBridgeAdapterCallerNotRescueRequester(address caller, address requestedBy);

    /// @notice Thrown by `requestRescue()` while a request is open and its requester is still an owner
    /// @param requestedBy The owner that requested the open rescue
    /// @param executableAt The first timestamp at which the open rescue can be executed
    error HyperCoreHypeBridgeAdapterRescueAlreadyRequested(address requestedBy, uint64 executableAt);

    /// @notice Thrown when a rescue is executed or cancelled while no request is open
    error HyperCoreHypeBridgeAdapterRescueNotRequested();

    /// @notice Thrown when a rescue is executed before the delay after its request has passed
    /// @param notBefore The first timestamp at which the rescue can be executed
    error HyperCoreHypeBridgeAdapterRescueTooEarly(uint256 notBefore);

    /// @notice Thrown when a transfer or a sweep starts while a rescue request is open
    /// @param executableAt The first timestamp at which the open rescue can be executed
    error HyperCoreHypeBridgeAdapterRescueRequestOpen(uint64 executableAt);

    /// @notice Thrown when `rescueToVault` finds a zero balance or `rescueCoreToVault` gets a zero amount
    error HyperCoreHypeBridgeAdapterNothingToRescue();

    /// @notice Thrown when a transfer or a sweep starts after the adapter was retired by a HyperCore rescue
    error HyperCoreHypeBridgeAdapterIsRetired();

    /// @notice The vault this adapter serves; the only payee and the only address that can start a transfer
    /// @return The vault address
    function VAULT() external view returns (address);

    /// @notice The wrapped HYPE token in which the vault is paid
    /// @return The WHYPE address
    function WHYPE() external view returns (address);

    /// @notice The HyperCore token index of HYPE
    /// @return The token index
    function HYPE_TOKEN_INDEX() external view returns (uint64);

    /// @notice Minimum time between two actions of one transfer before a resubmission is allowed, in seconds
    /// @return The retry delay in seconds
    function RETRY_DELAY_SECONDS() external view returns (uint256);

    /// @notice Time after which Hyperliquid is assumed to have applied or dropped an action or a credit, in seconds
    /// @return The quiet delay in seconds
    function QUIET_DELAY_SECONDS() external view returns (uint256);

    /// @notice Delay between a rescue request and the first moment it can be executed, in seconds (7 days)
    /// @return The rescue delay in seconds
    function RESCUE_DELAY_SECONDS() external view returns (uint256);

    /// @notice Starts a transfer from HyperEVM to the vault's HyperCore account; called by the vault only
    /// @dev The vault must have transferred `amount_ * 1e10` WHYPE to the adapter before the call. The adapter records
    ///      the transfer, unwraps the WHYPE and sends the native HYPE to the HYPE system address, which credits the
    ///      adapter's own HyperCore account in a later HyperCore block. An operator then calls `finalize()` once.
    /// @param amount_ The amount in HyperCore units (8 decimals); at least the minimum transfer amount
    function startToCore(uint64 amount_) external;

    /// @notice Starts a transfer from the vault's HyperCore account to the vault as WHYPE; called by the vault only
    /// @dev The vault sends `spotSend(adapter, HYPE, amount_)` on HyperCore in the same call. The adapter only records
    ///      the transfer and its baselines and sends nothing. An operator then calls `finalize()` twice: once to send
    ///      the HYPE to HyperEVM and once to wrap the delivered HYPE and pay the vault.
    /// @param amount_ The amount in HyperCore units (8 decimals); at least the minimum transfer amount
    function startToEvm(uint64 amount_) external;

    /// @notice Takes the one step the open transfer needs now. A step that moves the transfer forward (forward to the
    ///         vault, bridge-out, payout, recording a resolved transfer) may be called by anyone; a resubmission is
    ///         for an operator of the vault only
    /// @dev Reverts with `HyperCoreHypeBridgeAdapterNothingToDo` when there is no step (`nextStep()` is `Wait`, or the
    ///      adapter is idle). When the transfer is already resolved, records its completion and returns `None`.
    /// @return step The step taken
    function finalize() external returns (Step step);

    /// @notice Gives up a transfer whose credit or delivery never arrived; called by an operator of the vault only
    /// @dev Allowed in `ToCoreAwaitingCredit` and `ToEvmAwaitingCredit` after the quiet delay from the start, and in
    ///      `ToEvmSubmitted` after the quiet delay from the last action while the adapter's native balance is below
    ///      the amount; in every case only while the adapter's HyperCore balance is below the baseline plus the
    ///      amount. Rests on an assumption about Hyperliquid; see `HyperCoreHypeBridgeAdapter`.
    function abandon() external;

    /// @notice Wraps the adapter's whole native HYPE balance and transfers its whole WHYPE balance to the vault;
    ///         called by an operator of the vault only, while the adapter is idle, no rescue request is open and the
    ///         adapter is not retired
    /// @dev A sweep is never a delivery of a transfer: it does not change `balanceOf(vault)`
    function sweepToVault() external;

    /// @notice Sends `amount_` of the adapter's HyperCore HYPE to the vault's HyperCore account as a tracked action;
    ///         called by an operator of the vault only, while the adapter is idle, no rescue request is open and the
    ///         adapter is not retired
    /// @dev A sweep is never a delivery of a transfer: it does not change `balanceOf(vault)`
    /// @param amount_ The amount in HyperCore units; at least the minimum transfer amount and at most the free balance
    function sweepCoreToVault(uint64 amount_) external;

    /// @notice Whether a new transfer or a sweep can start now
    /// @dev False while a rescue request is open and for good after the adapter was retired, without reading
    ///      HyperCore. Otherwise true when no transfer is open, or when the open transfer is resolved: the HyperCore
    ///      debit of the adapter's own last action is visible and, after a resubmission, the quiet delay has passed;
    ///      this reads HyperCore and reverts when the precompile read fails.
    /// @return True when the adapter is free
    function isIdle() external view returns (bool);

    /// @notice Whether the amount of the open transfer has left the vault's accounts and has not reached them yet
    /// @dev The vault value does not count that amount, so the HyperCore capital-flow pre-hooks refuse deposits and
    ///      withdrawals while this is true, also after the transfer timeout. False when no transfer is open, after the
    ///      payout to the vault, for a sweep, for a send toward HyperEVM that HyperCore has not credited to the adapter
    ///      (the HYPE is still on the vault's HyperCore account), and after `releaseTransit()`.
    /// @return True while the amount is in transit
    function isTransferInTransit() external view returns (bool);

    /// @notice The step that `finalize()` would take now
    /// @return The next step
    function nextStep() external view returns (Step);

    /// @notice The state of the open transfer; all zero when idle
    /// @return The transfer state
    function getTransfer() external view returns (TransferState memory);

    /// @notice Opens a rescue request; called by a member of `Roles.OWNER_ROLE` in the vault's current authority only
    /// @dev Stores the caller as the requester and `block.timestamp + RESCUE_DELAY_SECONDS` as the first execution
    ///      time. The request names no asset, no amount and no recipient. From now until `cancelRescue()` no transfer
    ///      or sweep can start and `isIdle()` is false; `finalize()` and `abandon()` keep working. A request whose
    ///      requester has lost the owner role can be replaced, with a fresh full delay.
    function requestRescue() external;

    /// @notice Cancels the open rescue request; called by a member of `Roles.OWNER_ROLE` or `Roles.GUARDIAN_ROLE` in
    ///         the vault's current authority only
    /// @dev Reopens the bridge unless the adapter was retired. Does not recall a HyperCore rescue action already sent.
    ///      An EVM-only rescue does not retire the adapter, but with a transfer toward HyperEVM open the bridge
    ///      reopens only after the native top-up of the lost-delivery rule, because `rescueToVault(WHYPE)` takes the
    ///      native balance the delivery check measures.
    function cancelRescue() external;

    /// @notice Moves the adapter's whole balance of `token_` to the vault; called by the requester of the open rescue
    ///         request only, while it is still an owner, once the delay has passed
    /// @dev When `token_` is `WHYPE`, the whole native HYPE balance is wrapped first, so native HYPE leaves the adapter
    ///      only as WHYPE. Any ERC-20 can be rescued. Reads no HyperCore precompile and does not change the transfer
    ///      state or `balanceOf(vault)`. Can be called any number of times while the request is open.
    /// @param token_ The token to move to the vault
    function rescueToVault(address token_) external;

    /// @notice Sends `spotSend(vault, tokenIndex_, amount_)` from the adapter's HyperCore account; called by the
    ///         requester of the open rescue request only, while it is still an owner, once the delay has passed
    /// @dev Blind on purpose: reads no HyperCore precompile, so it works when the read precompiles fail; the amount comes
    ///      from the Hyperliquid API. The event proves that the action was sent, not that HyperCore executed it; the
    ///      call can be repeated. The first call retires the adapter for good: an untracked HyperCore debit invalidates
    ///      the baselines of any later transfer. Does not change the transfer state or `balanceOf(vault)`.
    /// @param tokenIndex_ The HyperCore token index (any spot token, not only HYPE)
    /// @param amount_ The amount in HyperCore units of that token; not zero
    function rescueCoreToVault(uint64 tokenIndex_, uint64 amount_) external;

    /// @notice The state of the owner rescue
    /// @return The requester and the first execution time of the open request (zero when none) and the retired flag
    function getRescueState() external view returns (RescueState memory);

    /// @notice Declares that the amount of the open transfer no longer counts as in transit, which opens the vault's
    ///         capital-flow gate; called by the requester of the rescue after the rescue delay
    /// @dev For a transfer that cannot move forward (the amount is lost, already rescued, or HyperCore cannot be read).
    ///      Moves nothing and leaves the transfer open. After the release the vault prices shares on its value as it
    ///      is: rescue what the adapter holds first.
    function releaseTransit() external;

    /// @notice Amount of HYPE the adapter has delivered to `account_` in transfers, in wei; zero for every account
    ///         other than the vault
    /// @dev Not a token: there is no transfer, allowance, supply, `decimals()` or `symbol()`. The ERC-20 shape lets the
    ///      vault's pending record use the adapter as the asset of an EVM-balance effect. The stored counter grows by
    ///      exactly the transfer amount in wei when the adapter pays WHYPE to the vault and when it records the
    ///      completion of a forward to the vault's HyperCore account. The view adds the amount of an open forward
    ///      whose debit is already visible and whose completion is not yet recorded (no quiet delay is awaited); that
    ///      part reads HyperCore, reverts when the read fails and drops again if a donation to the adapter's HyperCore
    ///      account masks the debit before the completion is recorded. Sweeps, rescues, abandons and donations never
    ///      count. After retirement a HyperCore debit is no longer read as a delivery; WHYPE payouts still count.
    /// @param account_ The account
    /// @return The delivered amount in wei
    function balanceOf(address account_) external view returns (uint256);
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IAccessManaged} from "@openzeppelin/contracts/access/manager/IAccessManaged.sol";
import {IAccessManager} from "@openzeppelin/contracts/access/manager/IAccessManager.sol";
import {IPlasmaVault} from "../../interfaces/IPlasmaVault.sol";
import {IWETH9} from "../../interfaces/ext/IWETH9.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {Roles} from "../../libraries/Roles.sol";
import {HyperCoreLib} from "./lib/HyperCoreLib.sol";
import {HyperCoreHypeLib} from "./lib/HyperCoreHypeLib.sol";

/// @title HyperCoreHypeBridgeAdapter
/// @author IPOR Labs
/// @notice Per-vault custody contract that moves native HYPE between the vault's HyperCore account and HyperEVM and
///         pays the vault in WHYPE on the HyperEVM side (IL-9781). A PlasmaVault cannot receive native HYPE, so this
///         contract receives it, wraps it and transfers WHYPE to the vault.
/// @dev Route. `a` is the transfer amount in HyperCore units of HYPE (8 decimals) and `aEvm = a * 1e10` the same amount
///      in wei.
///      - HyperEVM to HyperCore: the bridge fuse transfers `aEvm` WHYPE to the adapter and calls `startToCore(a)`. The
///        adapter unwraps it and sends the native HYPE to the HYPE system address, which credits the adapter's own
///        HyperCore account. One operator call of `finalize()` then sends `spotSend(vault, HYPE, a)` on HyperCore.
///      - HyperCore to HyperEVM: the bridge fuse sends `spotSend(adapter, HYPE, a)` from the vault's HyperCore account
///        and calls `startToEvm(a)`. The first `finalize()` sends `spotSend(HYPE system address, HYPE, a)`, whose
///        delivery arrives as native HYPE in a system transaction; the second `finalize()` wraps exactly `aEvm` and
///        transfers it to the vault as WHYPE.
///      Two HyperCore actions are never sent in one transaction, because the order in which HyperCore applies two
///      actions of one EVM block is not established.
///
///      Custody. `VAULT`, `WHYPE` and `HYPE_TOKEN_INDEX` are immutable; there is no admin, no setting and no upgrade
///      path. Funds leave the adapter in exactly six ways: (1) `WHYPE.transfer(VAULT, x)`; (2) the HyperCore action
///      `spotSend(VAULT, HYPE, x)`; (3) native HYPE sent to the HYPE system address, credited to the adapter's own
///      HyperCore account; (4) the HyperCore action `spotSend(HYPE system address, HYPE, x)`, delivered back to the
///      adapter's own address; and, only through the owner rescue, (5) `token.transfer(VAULT, x)` for any ERC-20, with
///      native HYPE wrapped into WHYPE first, and (6) the HyperCore action `spotSend(VAULT, token, x)` for any spot
///      token. Every exit goes to the vault or to the adapter's own account in the other domain. Wrapping and
///      unwrapping through `WHYPE` keep the funds with the adapter. There is no approval and no arbitrary call. This
///      rule does not depend on any assumption about Hyperliquid.
///
///      Callers.
///      - `startToCore` and `startToEvm`: only `VAULT`, which means a fuse running in `PlasmaVault.execute`. Which fuses
///        run is decided by the vault's fuse manager; a start without the matching funds can only stall the adapter
///        until it is abandoned, never move funds elsewhere.
///      - `finalize` when its step is a closing step (completion, `ForwardToVault`, `BridgeOut`, `WrapAndPay`): anyone.
///        These steps move the amount only toward the vault, so an operator cannot hold a transfer open.
///      - `finalize` when its step is `Resubmit`, `abandon`, `sweepToVault` and `sweepCoreToVault`: only an operator
///        of the vault, i.e. a member of
///        the role that guards `PlasmaVault.execute` in the vault's current authority (`getTargetFunctionRole`),
///        holding it with a zero execution delay (`hasRole`). This is deliberately not `canCall`: it does not depend on
///        the vault target being open, so the closing step also works while the GUARDIAN has paused the vault, and the
///        vault value can be corrected before the pause is lifted. A role with an execution delay is not supported.
///        Calls relayed through a ContextManager are not supported: the raw `msg.sender` is checked. Granting or
///        revoking that role changes who can call from the next call on; the adapter does not police grants. An
///        operator can delay or withhold `finalize()` (the vault value then lacks the amount in transit, see the
///        HyperCore README) and can abandon an unarrived transfer after the quiet delay, but can never send funds
///        anywhere other than the exits above, and has no right on the rescue path.
///      - The operator set follows the current role mapping of `PlasmaVault.execute`, not only its grants. If that
///        selector is mapped to `PUBLIC_ROLE` (`type(uint64).max`), every address is an operator: funds still reach
///        only the vault, but anyone can then abandon an unarrived transfer and break its close-out, and a token called
///        by `rescueToVault` can call `finalize()` or `abandon()` from its callback exactly as it could in a separate
///        transaction. An unmapped selector belongs to `ADMIN_ROLE` (0), which a factory vault usually leaves empty, so
///        nobody is an operator and only the owner rescue remains. The vault must keep `execute` on a non-public role
///        whose members hold it with a zero execution delay.
///      - `requestRescue`, `rescueToVault` and `rescueCoreToVault`: only a member of `Roles.OWNER_ROLE` in the vault's
///        current authority (`hasRole` membership; an execution delay on the role is not checked, and the target
///        being closed does not matter); the two rescue functions only by the requester of the open request.
///        `cancelRescue`: a member of `Roles.OWNER_ROLE` or `Roles.GUARDIAN_ROLE`.
///
///      Balance-driven steps. HyperCore does not run adapter code when it applies an action, and a rejected HyperCore
///      action leaves no trace on HyperEVM: the receipt, the CoreWriter `RawAction` log and the read precompiles look
///      the same as for an accepted action. The adapter therefore never infers success from an EVM transaction and
///      acts only on balances it reads: its HyperCore HYPE balance `total` against the baseline `B` taken at the start,
///      and its native balance against the baseline `E`. A credit counts only when the HyperCore balance reaches
///      `B + a`, a delivery only when the native balance reaches `E + aEvm`; a reserve, a donation or an earlier
///      surplus never stands in for transfer funds, and a delivery reduced by anything does not complete a transfer.
///      Every event of this contract proves that an action was SENT, not that HyperCore EXECUTED it. The baselines
///      assume that the adapter's HyperCore HYPE balance falls only through its own actions. HyperCore's daily spot
///      dusting (documented by the provider, not measured here) can sell or burn a balance below one lot around
///      00:00 UTC; a reserve below one lot dusted after a start and before the credit keeps the balance below
///      `B + a`, so the transfer waits until the missing amount is sent to the adapter's HyperCore account, or until
///      `abandon()` after the quiet delay (the credit then stays as surplus for a sweep). Keep the reserve at zero or
///      at least one lot (0.01 HYPE) and below the smallest transfer, and do not start transfers around 00:00 UTC.
///      USDC that dusting leaves on the adapter's HyperCore account can be recovered only by a HyperCore rescue,
///      which retires the adapter.
///
///      Readiness. An action of the adapter is unresolved from its send until its debit is visible, i.e. until the
///      HyperCore balance falls below `B + a`. The adapter is free again only then: in `ToCoreSubmitted` after the
///      forward to the vault, and in `ToEvmPaid` after the WHYPE payout, because a native donation can meet the payout
///      threshold before the bridge-out action is applied, and a next transfer must not take its baseline before that
///      late debit. Completion runs no adapter code, so it is derived from the phase and the balances (`isIdle()`) and
///      recorded lazily by the next start, sweep or `finalize()`. State is written before every external call: the
///      intent before an asynchronous send, the action data before an action, and the payout phase before the wrap and
///      the WHYPE transfer. The transfer is cleared only by a terminal transition (completion, abandon). An open
///      rescue request and a retired adapter also keep the adapter from being free, whatever the phase.
///
///      Resubmission. While the HyperCore balance still shows `B + a` after `RETRY_DELAY_SECONDS` and a later HyperCore
///      block, an operator may send the action again through `finalize()`. Neither the delay nor the later block is
///      evidence that the earlier action was rejected; they only pace retries. Safety comes from the amount: the
///      resubmission sends `x = max(a, total - a + 1)`, so `a + x > total` and the earlier and the new action cannot
///      both fit in the balance; every pending action of the transfer is at least `a`, so the same holds for every
///      later resubmission. Consequences: with a reserve below `a` the resubmission sends exactly `a`; with a reserve of
///      at least `a` it sends almost the whole balance (toward HyperCore the reserve then goes to the vault, toward
///      HyperEVM it stays in the adapter as native surplus), so keep the reserve below the smallest transfer. HYPE sent
///      to the adapter's HyperCore account after a resubmission can fund both actions; the sender pays and the vault
///      gains. A HyperCore donation can also mask the debit and keep the adapter busy until a resubmission; the donor
///      pays. If HyperCore charges the sender a separate fee `f` per action, a resubmission fits only when `a > f`; the
///      minimum transfer amount (`HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS`, 0.01 HYPE) keeps every admitted transfer far
///      above such a fee. A fee spike above the transfer amount makes a resubmission infeasible until the fee falls;
///      topping up the reserve does not help then.
///
///      Assumption about Hyperliquid (a stated assumption about the provider, not a proof): within
///      `QUIET_DELAY_SECONDS` Hyperliquid either applies or drops a CoreWriter action and a cross-domain credit, and
///      applies nothing later. The normal route does not need it. Only two rules rest on it:
///      - after a transfer with a resubmission the adapter stays busy for the quiet delay after its last action, so an
///        unresolved action of one transfer cannot hit the funds of the next one;
///      - `abandon()` is allowed only in the awaiting-credit phases (no adapter action was sent for the transfer),
///        after the quiet delay from the start and while the HyperCore balance is below `B + a`.
///      If the assumption fails (a credit arrives after an abandon, or an action is applied after the quiet delay), the
///      funds can still reach only the vault or the adapter's own accounts; what lands in the adapter stays outside the
///      vault value until swept, may meet a threshold of the next transfer early and leave a surplus after it. Every
///      start takes fresh baselines, so what arrived earlier counts as surplus. The bound "at most one transfer
///      outside the vault value" holds only under the assumption. A bridge-out action that is applied on HyperCore
///      but whose delivery is lost or short does not strand the adapter in `ToEvmSubmitted`: the delivery check looks
///      only at the native balance, so anyone may send the missing native HYPE (the amount plus the baseline, minus
///      the current native balance), after which one operator `finalize()` pays the vault exactly the transfer
///      amount and frees the adapter. A delivery that arrives later is surplus that `sweepToVault()` returns to the
///      vault. The HYPE of a lost delivery is lost unless someone pays the top-up.
///
///      Sweeps. Donations, a late credit and the reserve are outside the vault value and would be stranded without an
///      admin. `sweepToVault()` wraps all native HYPE and transfers all WHYPE to the vault, synchronously.
///      `sweepCoreToVault(x)` sends `x` HyperCore HYPE to the vault's HyperCore account as a tracked `ToCoreSubmitted`
///      action with the same completion, resubmission and quiet rules as a forward, marked as a sweep in storage;
///      `x` must be at least the minimum transfer amount, so a balance below it can be swept only after a top-up.
///      Both run only while the adapter is idle, no rescue request is open and the adapter is not retired. A sweep is
///      never a delivery of a transfer, so it cannot settle the vault's bridge record; it still credits the vault
///      outside a transfer and can meet the expected balance of another HyperCore pending record on the same vault
///      balance early.
///
///      Delivered to the vault. `balanceOf(VAULT)` is the amount the adapter delivered to the vault in transfers, in
///      wei: the stored counter grows by exactly `aEvm` in the WHYPE payout and when the completion of a forward to
///      the vault's HyperCore account is recorded, and the view adds `aEvm` of an open forward whose debit is visible
///      but whose completion is not recorded yet (it does not wait for the quiet delay after a resubmission). The
///      bridge fuse records the adapter as the effect asset of the vault's pending record with the counter plus
///      `aEvm` as the threshold, so in both directions the record settles only through the adapter's own delivery or
///      its timeout: no WHYPE inflow or outflow of the vault, HYPE credit on the vault's HyperCore account, sweep,
///      rescue, abandon or donation moves the counter. A HyperCore donation of at least `a` to the adapter after the
///      forward and before the record is latched or the completion recorded masks the debit; the record then waits
///      for a resubmission or its timeout, and the donor pays at least `a`, which reaches the vault. Latching the
///      record through the vault (a refresh of the market or any `execute`) closes that window; an extra
///      `finalize()` records the delivery for good only when there was no resubmission or the quiet delay has passed.
///      After retirement a HyperCore debit is no longer read as a delivery, because it may come from a rescue.
///
///      Owner rescue. A member of `Roles.OWNER_ROLE` calls `requestRescue()`; `RESCUE_DELAY_SECONDS` (7 days) later
///      the same address, while still an owner, can call `rescueToVault(token)` (the whole balance of any ERC-20, with
///      native HYPE wrapped into WHYPE first) and `rescueCoreToVault(tokenIndex, amount)` (a blind `spotSend` to the
///      vault's HyperCore account) any number of times. The request names no asset, amount or recipient, and is not
///      consumed. Neither rescue function reads a HyperCore precompile or writes the transfer state, so they work when
///      the read precompiles fail or change, in any phase and while the vault target is closed. While a request is
///      open, no transfer or sweep can start and `isIdle()` is false; `finalize()` and `abandon()` keep working. An
///      owner or a GUARDIAN can cancel the request. A rescue in the middle of a transfer takes the funds the transfer
///      waits for, so the transfer then stays open until they are topped up: complete the transfer first when its
///      closing steps work. A HyperCore rescue is an untracked action that a cancel cannot recall, so the first one
///      retires the adapter for good: no transfer or sweep starts again, also after a cancel, a new request or any
///      time; `finalize()`, `abandon()` and further rescues keep working. An EVM-only rescue followed by a cancel does
///      not retire the adapter. But with a transfer toward HyperEVM open, the bridge reopens only after the native
///      top-up of the lost-delivery rule (`E + aEvm` minus the native balance), because `rescueToVault(WHYPE)` takes
///      the native balance that the delivery check measures, also a baseline surplus `E` taken before the delivery.
///      A rescue credits the vault outside a transfer, like a sweep, and can meet the expected balance of another
///      HyperCore pending record early: rescue only while the vault target is closed or no other HyperCore record is
///      pending. Not covered: ERC-721 and ERC-1155 tokens, perp and staking balances on the adapter's HyperCore
///      account, any HyperCore balance after a change of CoreWriter, and, when `WHYPE` cannot wrap, the native HYPE
///      and, while any native HYPE is present, also the WHYPE. If the requester loses the owner role, its request can
///      no longer be executed but still closes the bridge until another owner replaces or cancels it; regaining the
///      role revives it with its original time.
///
///      Other: the adapter is a plain contract created with `new`, not a clone, so its empty `receive()` runs within the
///      2300 gas stipend of a WHYPE withdrawal and within the gas limit of the HyperCore delivery transaction. Its
///      HyperCore account must be activated before the first transfer (checked by the bridge fuse). The time constants,
///      including the rescue delay, cannot be changed after deployment.
contract HyperCoreHypeBridgeAdapter is IHyperCoreHypeBridgeAdapter {
    using SafeERC20 for IERC20;

    /// @notice Minimum time between the last action of a transfer and its resubmission, in seconds
    /// @dev Pace limit only, not evidence of a rejection. HyperCore applied CoreWriter actions 0.39-0.46 s after the EVM
    ///      block on mainnet, so 10 s is well above five times that delay.
    uint256 public constant RETRY_DELAY_SECONDS = 10;

    /// @notice Time after which Hyperliquid is assumed to have applied or dropped an action or a credit, in seconds
    /// @dev Stated assumption about the provider, not a proof; see the contract documentation.
    uint256 public constant QUIET_DELAY_SECONDS = 3600;

    /// @notice Delay between a rescue request and the first moment it can be executed, in seconds (7 days)
    /// @dev A property of the code, not a setting: there is no way to shorten it.
    uint256 public constant RESCUE_DELAY_SECONDS = 7 days;

    /// @notice The vault this adapter serves
    address public immutable VAULT;

    /// @notice The wrapped HYPE token
    address public immutable WHYPE;

    /// @notice The HyperCore token index of HYPE
    uint64 public immutable HYPE_TOKEN_INDEX;

    /// @dev The open transfer; all zero when idle (slots 0 to 2)
    TransferState private _transfer;

    /// @dev True while the open `ToCoreSubmitted` transfer is a Core sweep, which never counts as a delivery; set by
    ///      `sweepCoreToVault`, cleared when its completion is recorded (slot 3)
    bool private _coreSweepOpen;

    /// @dev The owner rescue: the open request and the retired flag; a cancel clears only the request (slot 4)
    RescueState private _rescue;

    /// @dev Amount the adapter has delivered to the vault in transfers, in wei; see `balanceOf` (slot 5)
    uint256 private _deliveredToVaultWei;

    /// @dev True once the owner released the open transfer with `releaseTransit()`: its amount no longer counts as in
    ///      transit; cleared when the next transfer starts (slot 6)
    bool private _transitReleased;

    /// @notice Binds the adapter to its vault for good; called by `HyperCoreHypeBridgeCreateFuse` running in the
    ///         vault's context
    /// @param vault_ The vault this adapter serves
    /// @param whype_ The wrapped HYPE token: the canonical wrapped native HYPE with 18 decimals (the adapter never
    ///        reads `decimals()`)
    /// @param hypeTokenIndex_ The HyperCore token index of native HYPE on this network (150 on mainnet). Index 0 (USDC)
    ///        is rejected; any other wrong index is not detected. The native route always moves real HYPE, while the
    ///        balance reads and the spot sends use this index, so with a wrong index the first transfer toward HyperCore
    ///        leaves real HYPE on the adapter's HyperCore account, recoverable only by a HyperCore rescue with the real
    ///        index, which retires the adapter. The deployer reads `HYPE_TOKEN_INDEX()` and `WHYPE()` of both bridge
    ///        fuses before adding them to the vault.
    constructor(address vault_, address whype_, uint64 hypeTokenIndex_) {
        if (vault_ == address(0) || whype_ == address(0)) {
            revert HyperCoreHypeBridgeAdapterZeroAddress();
        }
        if (hypeTokenIndex_ == HyperCoreLib.USDC_TOKEN) {
            revert HyperCoreHypeBridgeAdapterInvalidTokenIndex(hypeTokenIndex_);
        }
        VAULT = vault_;
        WHYPE = whype_;
        HYPE_TOKEN_INDEX = hypeTokenIndex_;
    }

    /// @notice Accepts native HYPE from anyone: the WHYPE withdrawal, the HyperCore delivery and donations
    /// @dev Empty on purpose: it must run within the 2300 gas stipend of a WHYPE withdrawal and within the gas limit of
    ///      the HyperCore delivery transaction. A native donation is surplus: it can meet the payout threshold of an open
    ///      transfer to HyperEVM early (the vault is then paid from it and the later delivery stays as surplus), and
    ///      otherwise only `sweepToVault()` or the owner's `rescueToVault(WHYPE)` moves it, to the vault, as WHYPE.
    receive() external payable {}

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Checks, in order: caller is `VAULT`; amount at least the minimum; the adapter is not retired and no rescue
    ///      request is open; the adapter is free (an open resolved transfer is recorded as completed first). Records
    ///      `ToCoreAwaitingCredit` with the HyperCore baseline before unwrapping. A WHYPE balance below
    ///      `amount_ * 1e10` reverts in the withdrawal.
    function startToCore(uint64 amount_) external {
        _requireVault();
        _requireMinimum(amount_);
        _settleOrRevertBusy();

        uint64 coreBaseline = _coreTotal();
        uint256 amountWei = HyperCoreHypeLib.coreToEvm(amount_);

        _transitReleased = false;
        _transfer = TransferState({
            phase: Phase.ToCoreAwaitingCredit,
            amount: amount_,
            coreBaseline: coreBaseline,
            startedAt: _timestamp(),
            evmBaseline: 0,
            lastSubmittedAt: 0,
            lastSubmittedL1Block: 0,
            lastSubmittedAmount: 0,
            resubmitted: false
        });

        emit HyperCoreHypeBridgeAdapterTransferStarted(Phase.ToCoreAwaitingCredit, amount_, coreBaseline, 0);

        IWETH9(WHYPE).withdraw(amountWei);
        // The destination is the constant HYPE system address, which credits the adapter's own HyperCore account
        // forge-lint: disable-next-line(arbitrary-send-eth)
        (bool success, ) = HyperCoreHypeLib.HYPE_SYSTEM_ADDRESS.call{value: amountWei}("");
        if (!success) {
            revert HyperCoreHypeBridgeAdapterNativeTransferFailed();
        }
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Checks, in order: caller is `VAULT`; amount at least the minimum; the adapter is not retired and no rescue
    ///      request is open; the adapter is free (an open resolved transfer is recorded as completed first). Records
    ///      `ToEvmAwaitingCredit` with both baselines; no external call.
    function startToEvm(uint64 amount_) external {
        _requireVault();
        _requireMinimum(amount_);
        _settleOrRevertBusy();

        uint64 coreBaseline = _coreTotal();
        uint256 evmBaseline = address(this).balance;

        _transitReleased = false;
        _transfer = TransferState({
            phase: Phase.ToEvmAwaitingCredit,
            amount: amount_,
            coreBaseline: coreBaseline,
            startedAt: _timestamp(),
            evmBaseline: evmBaseline,
            lastSubmittedAt: 0,
            lastSubmittedL1Block: 0,
            lastSubmittedAmount: 0,
            resubmitted: false
        });

        emit HyperCoreHypeBridgeAdapterTransferStarted(Phase.ToEvmAwaitingCredit, amount_, coreBaseline, evmBaseline);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev One step per call, chosen by `nextStep()` from the phase and the balances:
    ///      - `ToCoreAwaitingCredit` with the HyperCore balance at least `B + a`: send `spotSend(VAULT, HYPE, a)`,
    ///        phase `ToCoreSubmitted`;
    ///      - `ToEvmAwaitingCredit` with the HyperCore balance at least `B + a`: send
    ///        `spotSend(HYPE system address, HYPE, a)`, phase `ToEvmSubmitted`;
    ///      - `ToEvmSubmitted` with the native balance at least `E + aEvm`: wrap exactly `aEvm` and transfer it to
    ///        `VAULT`, phase `ToEvmPaid`, or completed at once when the debit is already visible;
    ///      - `ToCoreSubmitted`, `ToEvmSubmitted` or `ToEvmPaid` with the HyperCore balance still at least `B + a`,
    ///        after `RETRY_DELAY_SECONDS` and a later HyperCore block: resubmit with `max(a, total - a + 1)`;
    ///      - a resolved transfer: record the completion and return `None`.
    ///      An event proves that the action was sent, not that HyperCore executed it.
    function finalize() external returns (Step step) {
        TransferState memory transfer = _transfer;
        uint64 coreTotal;
        (step, coreTotal) = _evaluate(transfer);

        // A closing step moves the open transfer forward to its fixed destination: the caller chooses nothing, so
        // anyone may run it. A resubmission and a call that has nothing to do stay with the operator.
        bool closingStep = transfer.phase != Phase.Idle &&
            (step == Step.None || step == Step.ForwardToVault || step == Step.BridgeOut || step == Step.WrapAndPay);
        if (!closingStep) {
            _requireOperator();
        }
        if (transfer.phase == Phase.Idle) {
            revert HyperCoreHypeBridgeAdapterNothingToDo(Phase.Idle);
        }

        if (step == Step.None) {
            _complete(transfer);
        } else if (step == Step.ForwardToVault) {
            _submit(transfer, Phase.ToCoreSubmitted, VAULT, transfer.amount, false);
        } else if (step == Step.BridgeOut) {
            _submit(transfer, Phase.ToEvmSubmitted, HyperCoreHypeLib.HYPE_SYSTEM_ADDRESS, transfer.amount, false);
        } else if (step == Step.WrapAndPay) {
            _wrapAndPay(transfer, coreTotal);
        } else if (step == Step.Resubmit) {
            address destination = transfer.phase == Phase.ToCoreSubmitted
                ? VAULT
                : HyperCoreHypeLib.HYPE_SYSTEM_ADDRESS;
            _submit(transfer, transfer.phase, destination, _resubmitAmount(transfer.amount, coreTotal), true);
        } else {
            revert HyperCoreHypeBridgeAdapterNothingToDo(transfer.phase);
        }
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Two cases, both for an operator only:
    ///      - `ToCoreAwaitingCredit` or `ToEvmAwaitingCredit`: at least `QUIET_DELAY_SECONDS` since the start and the
    ///        HyperCore balance below `B + a` (the credit did not arrive);
    ///      - `ToEvmSubmitted`: the native balance below `aEvm` (the adapter does not hold the amount; compared
    ///        without the baseline `E`, so a rescue of the baseline surplus cannot make an arrived delivery look
    ///        missing), at least `QUIET_DELAY_SECONDS` since the last action, and the HyperCore balance below `B + a`
    ///        (the debit of the bridge-out is visible).
    ///      Then clears the transfer. Rests on the stated assumption that Hyperliquid applies nothing after the quiet
    ///      delay; if a credit or a delivery still arrives, it stays in the adapter as surplus that only a sweep
    ///      moves, to the vault.
    function abandon() external {
        _requireOperator();

        TransferState memory transfer = _transfer;
        bool awaitingCredit = transfer.phase == Phase.ToCoreAwaitingCredit ||
            transfer.phase == Phase.ToEvmAwaitingCredit;
        if (!awaitingCredit && transfer.phase != Phase.ToEvmSubmitted) {
            revert HyperCoreHypeBridgeAdapterAbandonNotAllowed(transfer.phase);
        }

        if (!awaitingCredit) {
            // The adapter holds at least the amount natively: it is paid to the vault, never given up
            uint256 amountWei = HyperCoreHypeLib.coreToEvm(transfer.amount);
            if (address(this).balance >= amountWei) {
                revert HyperCoreHypeBridgeAdapterAbandonDeliveryArrived(address(this).balance, amountWei);
            }
        }

        uint256 notBefore = uint256(awaitingCredit ? transfer.startedAt : transfer.lastSubmittedAt) +
            QUIET_DELAY_SECONDS;
        if (block.timestamp < notBefore) {
            revert HyperCoreHypeBridgeAdapterAbandonTooEarly(notBefore);
        }

        // At or above the threshold the adapter holds the amount on HyperCore: it is forwarded or resubmitted
        uint64 coreTotal = _coreTotal();
        uint256 threshold = _threshold(transfer);
        if (coreTotal >= threshold) {
            revert HyperCoreHypeBridgeAdapterAbandonCreditArrived(coreTotal, threshold);
        }
        delete _transfer;

        emit HyperCoreHypeBridgeAdapterTransferAbandoned(transfer.phase, transfer.amount);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Checks, in order: caller is an operator; the adapter is not retired and no rescue request is open; the
    ///      adapter is free (an open resolved transfer is recorded as completed first); something to sweep (otherwise
    ///      `HyperCoreHypeBridgeAdapterNothingToDo(Idle)`). The swept WHYPE enters the vault value at the next refresh
    ///      of the market that holds WHYPE. It does not count as a delivery, so it never settles the bridge record.
    function sweepToVault() external {
        _requireOperator();
        _settleOrRevertBusy();

        uint256 nativeBalance = address(this).balance;
        if (nativeBalance > 0) {
            IWETH9(WHYPE).deposit{value: nativeBalance}();
        }

        uint256 whypeBalance = IERC20(WHYPE).balanceOf(address(this));
        if (whypeBalance == 0) {
            revert HyperCoreHypeBridgeAdapterNothingToDo(Phase.Idle);
        }

        IERC20(WHYPE).safeTransfer(VAULT, whypeBalance);

        emit HyperCoreHypeBridgeAdapterSweptToVault(nativeBalance, whypeBalance);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Checks, in order: caller is an operator; amount at least the minimum transfer amount; the adapter is not
    ///      retired and no rescue request is open; the adapter is free (an open resolved transfer is recorded as
    ///      completed first); amount at most the free HyperCore balance (`total - hold`). Records `ToCoreSubmitted`
    ///      with `a = amount_` and `B = total - amount_` and the sweep marker, then sends `spotSend(VAULT, HYPE,
    ///      amount_)`; no transfer can start until the debit is visible. The sweep never counts as a delivery.
    function sweepCoreToVault(uint64 amount_) external {
        _requireOperator();
        _requireMinimum(amount_);
        _settleOrRevertBusy();

        HyperCoreLib.SpotBalance memory balance = HyperCoreLib.spotBalance(address(this), HYPE_TOKEN_INDEX);
        uint64 available = balance.total > balance.hold ? balance.total - balance.hold : 0;
        if (amount_ > available) {
            revert HyperCoreHypeBridgeAdapterSweepExceedsBalance(amount_, available);
        }

        uint64 coreBaseline = balance.total - amount_;

        TransferState memory transfer;
        transfer.phase = Phase.ToCoreSubmitted;
        transfer.amount = amount_;
        transfer.coreBaseline = coreBaseline;
        transfer.startedAt = _timestamp();
        _coreSweepOpen = true;

        emit HyperCoreHypeBridgeAdapterCoreSweepStarted(amount_, coreBaseline);

        _submit(transfer, Phase.ToCoreSubmitted, VAULT, amount_, false);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Replacing a request whose requester has lost the owner role emits only `RescueRequested`, nothing for the
    ///      old requester.
    /// @custom:revert HyperCoreHypeBridgeAdapterCallerNotOwner The caller is not a member of `Roles.OWNER_ROLE`
    /// @custom:revert HyperCoreHypeBridgeAdapterRescueAlreadyRequested A request is open and its requester is still an
    ///                owner
    function requestRescue() external {
        IAccessManager authority = _authority();
        if (!_isMember(authority, Roles.OWNER_ROLE, msg.sender)) {
            revert HyperCoreHypeBridgeAdapterCallerNotOwner(msg.sender);
        }

        RescueState memory rescue = _rescue;
        if (rescue.requestedBy != address(0) && _isMember(authority, Roles.OWNER_ROLE, rescue.requestedBy)) {
            revert HyperCoreHypeBridgeAdapterRescueAlreadyRequested(rescue.requestedBy, rescue.executableAt);
        }

        // RESCUE_DELAY_SECONDS is a 7-day constant and a uint64 timestamp does not overflow for billions of years
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 executableAt = uint64(block.timestamp + RESCUE_DELAY_SECONDS);
        _rescue.requestedBy = msg.sender;
        _rescue.executableAt = executableAt;

        emit HyperCoreHypeBridgeAdapterRescueRequested(msg.sender, executableAt);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @custom:revert HyperCoreHypeBridgeAdapterCallerNotOwnerOrGuardian The caller is a member of neither
    ///                `Roles.OWNER_ROLE` nor `Roles.GUARDIAN_ROLE`
    /// @custom:revert HyperCoreHypeBridgeAdapterRescueNotRequested No request is open
    function cancelRescue() external {
        IAccessManager authority = _authority();
        if (
            !_isMember(authority, Roles.OWNER_ROLE, msg.sender) &&
            !_isMember(authority, Roles.GUARDIAN_ROLE, msg.sender)
        ) {
            revert HyperCoreHypeBridgeAdapterCallerNotOwnerOrGuardian(msg.sender);
        }

        address requestedBy = _rescue.requestedBy;
        if (requestedBy == address(0)) {
            revert HyperCoreHypeBridgeAdapterRescueNotRequested();
        }

        // The retired flag stays
        _rescue.requestedBy = address(0);
        _rescue.executableAt = 0;

        emit HyperCoreHypeBridgeAdapterRescueCancelled(msg.sender, requestedBy);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Checks, in order: caller is an owner; a request is open; caller is its requester; the delay has passed.
    ///      Calls on `token_` only `balanceOf(address)` and `transfer(VAULT, balance)`; no state is written. The token
    ///      gets no right from the call, but keeps the rights it has: if it is an operator of the vault, its callback
    ///      can call `finalize()` or `abandon()` as it could in a separate transaction. The event `amount` is the
    ///      balance before the transfer.
    /// @custom:revert HyperCoreHypeBridgeAdapterCallerNotOwner The caller is not a member of `Roles.OWNER_ROLE`
    /// @custom:revert HyperCoreHypeBridgeAdapterRescueNotRequested No request is open
    /// @custom:revert HyperCoreHypeBridgeAdapterCallerNotRescueRequester The caller is not the requester
    /// @custom:revert HyperCoreHypeBridgeAdapterRescueTooEarly The delay after the request has not passed
    /// @custom:revert HyperCoreHypeBridgeAdapterNothingToRescue The adapter holds none of `token_` (after wrapping)
    /// @custom:revert SafeERC20FailedOperation The transfer of `token_` reverted or returned false
    /// @custom:revert The token's own reverts (`balanceOf`, `transfer`, and the wrapping `deposit` of `WHYPE`)
    function rescueToVault(address token_) external {
        _requireRescueExecutable();

        // Native HYPE leaves only as WHYPE: it is wrapped only when WHYPE is rescued
        uint256 nativeWrapped = token_ == WHYPE ? address(this).balance : 0;
        if (nativeWrapped > 0) {
            IWETH9(WHYPE).deposit{value: nativeWrapped}();
        }

        uint256 amount = IERC20(token_).balanceOf(address(this));
        if (amount == 0) {
            revert HyperCoreHypeBridgeAdapterNothingToRescue();
        }

        emit HyperCoreHypeBridgeAdapterRescuedToVault(token_, nativeWrapped, amount);

        IERC20(token_).safeTransfer(VAULT, amount);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Checks, in order: caller is an owner; a request is open; caller is its requester; the delay has passed;
    ///      the amount is not zero. Sets the retired flag (and emits `HyperCoreHypeBridgeAdapterRetired` once) before
    ///      the action is sent. No minimum amount and no balance check: nothing is read from HyperCore.
    /// @custom:revert HyperCoreHypeBridgeAdapterCallerNotOwner The caller is not a member of `Roles.OWNER_ROLE`
    /// @custom:revert HyperCoreHypeBridgeAdapterRescueNotRequested No request is open
    /// @custom:revert HyperCoreHypeBridgeAdapterCallerNotRescueRequester The caller is not the requester
    /// @custom:revert HyperCoreHypeBridgeAdapterRescueTooEarly The delay after the request has not passed
    /// @custom:revert HyperCoreHypeBridgeAdapterNothingToRescue The amount is zero
    function rescueCoreToVault(uint64 tokenIndex_, uint64 amount_) external {
        _requireRescueExecutable();
        if (amount_ == 0) {
            revert HyperCoreHypeBridgeAdapterNothingToRescue();
        }

        if (!_rescue.retired) {
            _rescue.retired = true;
            emit HyperCoreHypeBridgeAdapterRetired();
        }

        emit HyperCoreHypeBridgeAdapterCoreRescueSubmitted(tokenIndex_, amount_);

        HyperCoreLib.sendRawAction(HyperCoreLib.encodeSpotSend(VAULT, tokenIndex_, amount_));
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Checks, in order: caller is an owner; a request is open; caller is its requester; the delay has passed; a
    ///      transfer is open. Reads no HyperCore precompile and moves nothing. The transfer itself stays open: the
    ///      operator steps and the rescues work as before.
    /// @custom:revert HyperCoreHypeBridgeAdapterCallerNotOwner The caller is not a member of `Roles.OWNER_ROLE`
    /// @custom:revert HyperCoreHypeBridgeAdapterRescueNotRequested No request is open
    /// @custom:revert HyperCoreHypeBridgeAdapterCallerNotRescueRequester The caller is not the requester
    /// @custom:revert HyperCoreHypeBridgeAdapterRescueTooEarly The delay after the request has not passed
    /// @custom:revert HyperCoreHypeBridgeAdapterNothingToDo No transfer is open
    function releaseTransit() external {
        _requireRescueExecutable();

        TransferState memory transfer = _transfer;
        if (transfer.phase == Phase.Idle) {
            revert HyperCoreHypeBridgeAdapterNothingToDo(Phase.Idle);
        }

        _transitReleased = true;

        emit HyperCoreHypeBridgeAdapterTransitReleased(transfer.phase, transfer.amount);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    function getRescueState() external view returns (RescueState memory) {
        return _rescue;
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Reads HyperCore only in `ToCoreSubmitted` when the open transfer is not a sweep and the adapter is not
    ///      retired; that read reverts when the precompile fails.
    function balanceOf(address account_) external view returns (uint256) {
        if (account_ != VAULT) {
            return 0;
        }
        uint256 delivered = _deliveredToVaultWei;
        TransferState memory transfer = _transfer;
        if (
            transfer.phase == Phase.ToCoreSubmitted &&
            !_coreSweepOpen &&
            !_rescue.retired &&
            _coreTotal() < _threshold(transfer)
        ) {
            // The debit of the forward to the vault is visible, its completion is not recorded yet
            delivered += HyperCoreHypeLib.coreToEvm(transfer.amount);
        }
        return delivered;
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    function isIdle() external view returns (bool) {
        RescueState memory rescue = _rescue;
        if (rescue.retired || rescue.requestedBy != address(0)) {
            return false;
        }
        TransferState memory transfer = _transfer;
        if (transfer.phase == Phase.Idle) {
            return true;
        }
        return _isResolvedNow(transfer);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    /// @dev Reads HyperCore only in `ToEvmAwaitingCredit` and `ToCoreSubmitted`; that read reverts when the
    ///      precompile fails, which keeps the vault's flows closed.
    function isTransferInTransit() external view returns (bool) {
        TransferState memory transfer = _transfer;
        if (transfer.phase == Phase.Idle || transfer.phase == Phase.ToEvmPaid || _coreSweepOpen || _transitReleased) {
            return false;
        }
        if (transfer.phase == Phase.ToCoreAwaitingCredit || transfer.phase == Phase.ToEvmSubmitted) {
            // The amount left the vault's HyperEVM balance, or the adapter's bridge-out is on its way or delivered
            return true;
        }
        // ToEvmAwaitingCredit: the vault's send has arrived (a rejected send never left the vault's account).
        // ToCoreSubmitted: the debit of the forward to the vault is not visible yet.
        return _coreTotal() >= _threshold(transfer);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    function nextStep() external view returns (Step step) {
        (step, ) = _evaluate(_transfer);
    }

    /// @inheritdoc IHyperCoreHypeBridgeAdapter
    function getTransfer() external view returns (TransferState memory) {
        return _transfer;
    }

    /// @dev Chooses the step of `finalize()`; returns the HyperCore balance it read (zero when idle)
    function _evaluate(TransferState memory transfer_) private view returns (Step step, uint64 coreTotal) {
        if (transfer_.phase == Phase.Idle) {
            return (Step.None, 0);
        }

        coreTotal = _coreTotal();
        bool holdsAmount = coreTotal >= _threshold(transfer_);

        if (transfer_.phase == Phase.ToCoreAwaitingCredit) {
            return (holdsAmount ? Step.ForwardToVault : Step.Wait, coreTotal);
        }
        if (transfer_.phase == Phase.ToEvmAwaitingCredit) {
            return (holdsAmount ? Step.BridgeOut : Step.Wait, coreTotal);
        }
        if (transfer_.phase == Phase.ToEvmSubmitted && _isDelivered(transfer_)) {
            return (Step.WrapAndPay, coreTotal);
        }
        if (holdsAmount) {
            // ToCoreSubmitted, ToEvmSubmitted or ToEvmPaid: the debit of the last action is not visible
            return (_isResubmitAllowed(transfer_) ? Step.Resubmit : Step.Wait, coreTotal);
        }
        return (_isResolved(transfer_, coreTotal) ? Step.None : Step.Wait, coreTotal);
    }

    /// @dev Records the submission data before the action is sent, then sends `spotSend(destination_, HYPE, amount_)`
    function _submit(
        TransferState memory transfer_,
        Phase phase_,
        address destination_,
        uint64 amount_,
        bool resubmission_
    ) private {
        uint64 l1Block = HyperCoreLib.l1BlockNumber();

        transfer_.phase = phase_;
        transfer_.lastSubmittedAt = _timestamp();
        transfer_.lastSubmittedL1Block = l1Block;
        transfer_.lastSubmittedAmount = amount_;
        if (resubmission_) {
            transfer_.resubmitted = true;
        }
        _transfer = transfer_;

        emit HyperCoreHypeBridgeAdapterActionSubmitted(phase_, destination_, amount_, resubmission_, l1Block);

        HyperCoreLib.sendRawAction(HyperCoreLib.encodeSpotSend(destination_, HYPE_TOKEN_INDEX, amount_));
    }

    /// @dev Pays exactly `aEvm` to the vault. The phase and the delivered counter are written before the external
    ///      calls: `ToEvmPaid`, or the transfer is cleared at once when the debit of the bridge-out action is already
    ///      visible. The payout always counts as a delivery, also after retirement.
    function _wrapAndPay(TransferState memory transfer_, uint64 coreTotal_) private {
        uint256 amountWei = HyperCoreHypeLib.coreToEvm(transfer_.amount);

        _deliveredToVaultWei += amountWei;

        transfer_.phase = Phase.ToEvmPaid;
        bool resolved = _isResolved(transfer_, coreTotal_);
        if (resolved) {
            delete _transfer;
        } else {
            _transfer.phase = Phase.ToEvmPaid;
        }

        emit HyperCoreHypeBridgeAdapterPaidToVault(amountWei);
        if (resolved) {
            emit HyperCoreHypeBridgeAdapterTransferCompleted(Phase.ToEvmPaid, transfer_.amount);
        }

        IWETH9(WHYPE).deposit{value: amountWei}();
        IERC20(WHYPE).safeTransfer(VAULT, amountWei);
    }

    /// @dev Clears a resolved transfer. A forward to the vault's HyperCore account (`ToCoreSubmitted`, not a sweep)
    ///      adds `aEvm` to the delivered counter, unless the adapter is retired; a sweep only clears its marker.
    function _complete(TransferState memory transfer_) private {
        delete _transfer;
        if (_coreSweepOpen) {
            _coreSweepOpen = false;
        } else if (transfer_.phase == Phase.ToCoreSubmitted && !_rescue.retired) {
            _deliveredToVaultWei += HyperCoreHypeLib.coreToEvm(transfer_.amount);
        }
        emit HyperCoreHypeBridgeAdapterTransferCompleted(transfer_.phase, transfer_.amount);
    }

    /// @dev Reverts when the adapter is retired or a rescue request is open; otherwise returns when the adapter is
    ///      free, recording the completion of a resolved transfer, and reverts while the transfer is unresolved
    function _settleOrRevertBusy() private {
        RescueState memory rescue = _rescue;
        if (rescue.retired) {
            revert HyperCoreHypeBridgeAdapterIsRetired();
        }
        if (rescue.requestedBy != address(0)) {
            revert HyperCoreHypeBridgeAdapterRescueRequestOpen(rescue.executableAt);
        }

        TransferState memory transfer = _transfer;
        if (transfer.phase == Phase.Idle) {
            return;
        }
        if (_isResolvedNow(transfer)) {
            _complete(transfer);
            return;
        }
        revert HyperCoreHypeBridgeAdapterBusy(transfer.phase);
    }

    /// @dev `_isResolved` with a fresh HyperCore read, only for the phases that can resolve
    function _isResolvedNow(TransferState memory transfer_) private view returns (bool) {
        if (transfer_.phase != Phase.ToCoreSubmitted && transfer_.phase != Phase.ToEvmPaid) {
            return false;
        }
        return _isResolved(transfer_, _coreTotal());
    }

    /// @dev Resolved: the phase is `ToCoreSubmitted` or `ToEvmPaid`, the HyperCore balance is below `B + a` (the debit
    ///      of the adapter's own last action is visible) and, after a resubmission, the quiet delay has passed
    function _isResolved(TransferState memory transfer_, uint64 coreTotal_) private view returns (bool) {
        return
            (transfer_.phase == Phase.ToCoreSubmitted || transfer_.phase == Phase.ToEvmPaid) &&
            coreTotal_ < _threshold(transfer_) &&
            _isQuietPassed(transfer_);
    }

    /// @dev True when there was no resubmission, or when the quiet delay after the last action has passed
    function _isQuietPassed(TransferState memory transfer_) private view returns (bool) {
        return !transfer_.resubmitted || block.timestamp >= uint256(transfer_.lastSubmittedAt) + QUIET_DELAY_SECONDS;
    }

    /// @dev Pace limit of a resubmission: the retry delay has passed and HyperCore has produced a later block
    function _isResubmitAllowed(TransferState memory transfer_) private view returns (bool) {
        return
            block.timestamp >= uint256(transfer_.lastSubmittedAt) + RETRY_DELAY_SECONDS &&
            HyperCoreLib.l1BlockNumber() > transfer_.lastSubmittedL1Block;
    }

    /// @dev The native balance shows the baseline plus the transfer amount in wei
    function _isDelivered(TransferState memory transfer_) private view returns (bool) {
        return address(this).balance >= transfer_.evmBaseline + HyperCoreHypeLib.coreToEvm(transfer_.amount);
    }

    /// @dev Amount of a resubmission: `max(a, total - a + 1)`, so that `a + x > total` and the earlier and the new
    ///      action cannot both fit in the HyperCore balance. Called only when `total >= B + a >= a`.
    function _resubmitAmount(uint64 amount_, uint64 coreTotal_) private pure returns (uint64) {
        uint64 exclusive = coreTotal_ - amount_ + 1;
        return exclusive > amount_ ? exclusive : amount_;
    }

    /// @dev `B + a` in a type that cannot overflow
    function _threshold(TransferState memory transfer_) private pure returns (uint256) {
        return uint256(transfer_.coreBaseline) + transfer_.amount;
    }

    /// @dev The adapter's HyperCore HYPE balance including any part on hold; reverts when the precompile read fails
    function _coreTotal() private view returns (uint64) {
        return HyperCoreLib.spotBalance(address(this), HYPE_TOKEN_INDEX).total;
    }

    /// @dev Current block timestamp as uint64
    function _timestamp() private view returns (uint64) {
        // A uint64 timestamp does not overflow for billions of years
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint64(block.timestamp);
    }

    function _requireVault() private view {
        if (msg.sender != VAULT) {
            revert HyperCoreHypeBridgeAdapterCallerNotVault(msg.sender);
        }
    }

    /// @dev Role membership with a zero execution delay for the role that guards `PlasmaVault.execute` in the vault's
    ///      current authority. Deliberately not `canCall`, so it also holds while the vault target is closed.
    function _requireOperator() private view {
        address authority = IAccessManaged(VAULT).authority();
        uint64 executeRole = IAccessManager(authority).getTargetFunctionRole(VAULT, IPlasmaVault.execute.selector);
        (bool isMember, uint32 executionDelay) = IAccessManager(authority).hasRole(executeRole, msg.sender);
        if (!isMember || executionDelay != 0) {
            revert HyperCoreHypeBridgeAdapterCallerNotOperator(msg.sender);
        }
    }

    /// @dev Checks, in order: caller is a member of `Roles.OWNER_ROLE` (membership only, any execution delay); a
    ///      request is open; caller is its requester; the delay after the request has passed. Reads no HyperCore
    ///      precompile.
    function _requireRescueExecutable() private view {
        if (!_isMember(_authority(), Roles.OWNER_ROLE, msg.sender)) {
            revert HyperCoreHypeBridgeAdapterCallerNotOwner(msg.sender);
        }
        RescueState memory rescue = _rescue;
        if (rescue.requestedBy == address(0)) {
            revert HyperCoreHypeBridgeAdapterRescueNotRequested();
        }
        if (msg.sender != rescue.requestedBy) {
            revert HyperCoreHypeBridgeAdapterCallerNotRescueRequester(msg.sender, rescue.requestedBy);
        }
        if (block.timestamp < rescue.executableAt) {
            revert HyperCoreHypeBridgeAdapterRescueTooEarly(rescue.executableAt);
        }
    }

    /// @dev The vault's current authority, read on every call
    function _authority() private view returns (IAccessManager) {
        return IAccessManager(IAccessManaged(VAULT).authority());
    }

    /// @dev Role membership in `authority_`; the execution delay is not checked and the vault target being closed does
    ///      not matter
    function _isMember(IAccessManager authority_, uint64 role_, address account_) private view returns (bool isMember) {
        (isMember, ) = authority_.hasRole(role_, account_);
    }

    function _requireMinimum(uint64 amount_) private pure {
        if (amount_ < HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS) {
            revert HyperCoreHypeBridgeAdapterAmountBelowMinimum(amount_, HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS);
        }
    }
}

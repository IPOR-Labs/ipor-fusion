// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {HyperCoreHypeBridgeFlowTestBase} from "./HyperCoreHypeBridgeFlowTestBase.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {
    HyperCoreHypeBridgeFuse,
    HyperCoreHypeBridgeFuseEnterData,
    HyperCoreHypeBridgeFuseExitData
} from "../../../contracts/fuses/hypercore/HyperCoreHypeBridgeFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreHypeLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHypeLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {CoreWriterSim} from "./simulation/CoreWriterSim.sol";
import {HyperCore, CoreExecution} from "./simulation/HyperCore.sol";

/// @notice ERC-20 for the rescue steps of the sequence test. It holds no role in the vault. Every transfer out of the
///         adapter calls each state-changing function of the adapter from the token's own address, inside the rescue
///         call, and records each result, so the test can prove that a called token without the operator role changes
///         nothing through its callback.
contract HyperCoreHypeBridgeSequenceCallbackToken is ERC20 {
    address public immutable ADAPTER;

    /// @notice Number of callbacks run, one per transfer out of the adapter
    uint256 public callbackRuns;

    bool[] internal _lastOk;
    bytes[] internal _lastReturned;

    constructor(address adapter_) ERC20("Rescue callback token", "RCB") {
        ADAPTER = adapter_;
    }

    function mint(address to_, uint256 amount_) external {
        _mint(to_, amount_);
    }

    /// @notice The calls of the callback, in order: four operator functions, then four owner functions
    function callbackCalls() public view returns (bytes[] memory calls) {
        calls = new bytes[](8);
        calls[0] = abi.encodeCall(IHyperCoreHypeBridgeAdapter.finalize, ());
        calls[1] = abi.encodeCall(IHyperCoreHypeBridgeAdapter.abandon, ());
        calls[2] = abi.encodeCall(IHyperCoreHypeBridgeAdapter.sweepToVault, ());
        calls[3] = abi.encodeCall(IHyperCoreHypeBridgeAdapter.sweepCoreToVault, (1e6));
        calls[4] = abi.encodeCall(IHyperCoreHypeBridgeAdapter.requestRescue, ());
        calls[5] = abi.encodeCall(IHyperCoreHypeBridgeAdapter.cancelRescue, ());
        calls[6] = abi.encodeCall(IHyperCoreHypeBridgeAdapter.rescueToVault, (address(this)));
        calls[7] = abi.encodeCall(IHyperCoreHypeBridgeAdapter.rescueCoreToVault, (150, 1));
    }

    /// @notice Results of the last callback
    function lastResults() external view returns (bool[] memory ok, bytes[] memory returned) {
        return (_lastOk, _lastReturned);
    }

    function _update(address from_, address to_, uint256 value_) internal override {
        super._update(from_, to_, value_);
        if (from_ != ADAPTER) return;
        delete _lastOk;
        delete _lastReturned;
        bytes[] memory calls = callbackCalls();
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory returned) = ADAPTER.call(calls[i]);
            _lastOk.push(ok);
            _lastReturned.push(returned);
        }
        ++callbackRuns;
    }
}

/// @title HyperCoreHypeBridgeAdapterSequenceTest
/// @author IPOR Labs
/// @notice Seeded sequences of the HYPE bridge on the offline HyperCore simulator (IL-9781): the real factory vault,
///         both bridge fuses, the real adapter and the CoreWriter queue of the simulator. A run takes at most 40 steps
///         drawn from: `enter`, `exit`, `finalize`, `abandon`, both sweeps, a simulator block, time passing, actions
///         held in the CoreWriter queue and executed later, top-ups of the three HYPE balances of the adapter, a silent
///         rejection of a queued action, calls from addresses without the right and direct start attempts. Half of the
///         runs also take the owner rescue steps: `requestRescue`, `cancelRescue` (owner or GUARDIAN),
///         `rescueToVault` of WHYPE (with the native HYPE) and of a token whose transfer calls back into the adapter,
///         `rescueCoreToVault` of HYPE or USDC (queued like any HyperCore action, so it can be held, rejected or
///         dropped for lack of balance), the 7-day delay passing, a change of the vault owners (a second owner granted,
///         one of two revoked) and top-ups of the callback token; in half of those runs the HyperCore rescue is
///         replaced by the EVM rescue, so that a cancel without a HyperCore rescue reopens the bridge.
/// @dev The test keeps its own economic ledger (what the vault sent, what it received, what the owner rescued to it,
///      what others sent to the adapter, fees, credits dropped in flight) from the steps it takes, the CoreWriter
///      actions it observes in the logs and its own replay of the HyperCore queue. It never reads the ledger from the
///      adapter or from a reported value. A reference model of the adapter, written from its documented rules,
///      predicts the outcome of every call: a refusal is asserted by its full revert data, a success by the exact
///      action bytes and amounts. The model of the vault's pending record settles it only by the adapter's delivery
///      (the adapter's `balanceOf(vault)`, from the model, reaching the counter read at the start plus the amount) or
///      by its timeout; no other balance of the vault takes part.
///      Checked after every step:
///      1. custody: WHYPE leaves the adapter only to the vault (or is burned by an unwrap), every HyperCore action of
///         the adapter is a HYPE spot send to the vault or to the HYPE system address, or, only in a HyperCore rescue
///         step, a spot send of the rescued token to the vault; the rescued token and the adapter's USDC reach only
///         the vault, and no other address (the owners and the GUARDIAN included) gains HYPE;
///      2. conservation: sent by the vault + sent by others = received by the vault + rescued to the vault + adapter
///         balances + in flight + fees + credits dropped in flight; the vault's own balances and the CoreWriter's
///         native balance agree; the same for USDC and the callback token, which only the rescue moves;
///      3. single payout: unless a HyperCore top-up lands on the adapter while the transfer is open (it can fund a
///         resubmission, or mask the debit and lead to one, as the adapter documents), at most one payout action of
///         a transfer executes, even with a reserve above the amount; a transfer to HyperEVM pays WHYPE at most once;
///      4. single transfer: while every queued action resolves within the quiet delay (the stated assumption about
///         Hyperliquid), the funds of at most one vault transfer are outside the vault;
///      5. foreign callers: an address without the role is refused and changes no state, except a closing step of
///         `finalize()`, which is open to anyone and moves the amount only toward the vault;
///      6. exclusion: while an own action of the adapter from the previous transfer or sweep is unresolved (still
///         queued, never debited, or within the quiet delay after a resubmission), the adapter is not idle and no
///         start takes a snapshot;
///      7. rescue request: while a request is open no start and no sweep goes through and the adapter is not idle;
///      8. rescue and the transfer: no rescue function changes `getTransfer()`, also when the called token, which is
///         not an operator, calls every state-changing function of the adapter from its transfer (each is refused
///         but a closing step of `finalize()`);
///      9. rights: operator functions refuse the owners and the GUARDIAN, owner functions refuse the operator;
///      10. retirement: after the first HyperCore rescue no start and no sweep ever goes through again, also after a
///          cancel, a new request or any time passing;
///      11. delivered counter: the stored counter never decreases and equals the WHYPE payouts plus the forwards whose
///          completion was recorded before retirement, from the test's own ledger; sweeps, rescues, abandons and
///          donations do not move it; the view `balanceOf(vault)` equals the model's view.
///      Simulator handling, without changes to the simulator: a held action is time and block number moved forward
///      without processing the CoreWriter queue; a silent rejection replaces the selector of one queued call in the
///      CoreWriter's storage, so HyperCore drops exactly that action, as it drops a rejected action (no balance moves,
///      no trace on HyperEVM). The storage layout is checked before every write.
contract HyperCoreHypeBridgeAdapterSequenceTest is HyperCoreHypeBridgeFlowTestBase {
    // ------------------------------------------------------------------
    // types
    // ------------------------------------------------------------------

    /// @dev One action in the CoreWriter queue, as the test expects HyperCore to apply it.
    struct QueuedAction {
        /// @dev Queue id in the simulator: timestamp << 128 | sequence
        uint256 id;
        /// @dev One of the `Q_*` kinds
        uint8 kind;
        /// @dev HyperCore units, or wei for a native credit
        uint256 amount;
        /// @dev Transfer or sweep the action belongs to (0 for a top-up)
        uint256 tag;
        bool resubmission;
        bool rejected;
        uint64 enqueuedAt;
    }

    /// @dev Economic ledger of one vault transfer or Core sweep.
    struct TransferLedger {
        /// @dev One of the `X_*` kinds
        uint8 kind;
        /// @dev Wei that left the vault for the transfer
        uint256 sent;
        /// @dev Wei that reached the vault for the transfer
        uint256 back;
        /// @dev Wei of the transfer whose credit Hyperliquid dropped
        uint256 lost;
        /// @dev HyperCore actions the adapter sent for it
        uint32 sentOwn;
        /// @dev Of those, still in the CoreWriter queue
        uint32 queuedOwn;
        /// @dev Of those, applied by HyperCore
        uint32 executedOwn;
        /// @dev WHYPE payouts to the vault
        uint32 payouts;
        uint64 lastOwnAt;
        bool resubmitted;
        bool toppedUpWhileOpen;
        bool abandoned;
    }

    /// @dev The vault's HyperCore pending record as the test expects it. Both directions settle on the adapter's
    ///      delivered counter: `expected` is the counter at the start plus the amount in wei.
    struct VaultRecord {
        bool open;
        uint64 pendingUntil;
        uint64 enqueuedBlock;
        uint64 timeoutAt;
        uint256 expected;
    }

    /// @dev What one step must leave in the logs and in the CoreWriter queue.
    struct Expected {
        bytes adapterAction;
        bytes vaultAction;
        uint256 donorActions;
        uint256 whypeToVault;
        uint256 tokenToVault;
        uint256 retiredEvents;
        uint256 newQueued;
    }

    /// @dev What one step left in the logs.
    struct Observed {
        uint256 adapterActions;
        bytes adapterAction;
        uint256 vaultActions;
        bytes vaultAction;
        uint256 donorActions;
        uint256 whypeToVault;
        uint256 tokenToVault;
        uint256 retiredEvents;
    }

    /// @dev Paths reached by a run.
    struct Coverage {
        uint256 starts;
        uint256 refusedStarts;
        uint256 completedToCore;
        uint256 completedToEvm;
        uint256 completedSweeps;
        uint256 resubmissions;
        uint256 failedOwnActions;
        uint256 abandons;
        uint256 rejections;
        uint256 evmSweeps;
        uint256 topUps;
        uint256 foreignCalls;
        uint256 probes;
        uint256 heldPastRetry;
        /// @dev Increments of the delivered counter (payouts and recorded forwards)
        uint256 deliveries;
        RescueCoverage rescue;
    }

    /// @dev Rescue paths reached by a run.
    struct RescueCoverage {
        uint256 requests;
        uint256 requestsReplaced;
        uint256 cancels;
        uint256 cancelsAfterRetired;
        uint256 warps;
        uint256 evmRescues;
        uint256 callbackRescues;
        uint256 coreRescues;
        uint256 coreRescuesApplied;
        uint256 heldCoreRescues;
        uint256 rescuesDuringTransfer;
        uint256 refusedRescueCalls;
        uint256 ownerChanges;
        uint256 crossRoleCalls;
        uint256 refusedWhileRequested;
        uint256 refusedAfterRetired;
        uint256 refusedRetiredWithoutRequest;
        uint256 startsAfterCancel;
    }

    // ------------------------------------------------------------------
    // constants
    // ------------------------------------------------------------------

    uint256 internal constant MAX_STEPS = 40;
    /// @dev Share of steps, in percent, that take the next useful step instead of a random one.
    uint256 internal constant GUIDED_PERCENT = 35;
    uint64 internal constant MIN_AMOUNT = HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS;
    /// @dev Largest transfer of a run (3 HYPE), above and below the 1 HYPE reserve of the adapter.
    uint64 internal constant MAX_AMOUNT = 3e8;
    /// @dev Sender-side bridge-out fee used in a third of the runs, in HyperCore units.
    uint64 internal constant FUZZ_BRIDGE_OUT_FEE = 10_000;
    /// @dev The vault's HYPE on HyperCore: 10 000 HYPE, so that no transfer comes near the NAV jump breaker.
    uint64 internal constant VAULT_CORE_START = 1e12;
    uint256 internal constant VAULT_WHYPE_START = 200e18;
    uint256 internal constant DONOR_NATIVE = 1_000e18;
    uint64 internal constant DONOR_CORE = 1_000e8;
    /// @dev Transfer window granted by the base and the fuse's default transfer timeout.
    uint64 internal constant RECORD_WINDOW_SECONDS = 2;
    uint64 internal constant RECORD_TIMEOUT_SECONDS = 600;
    uint256 internal constant COVERAGE_SEEDS = 24;
    address internal constant HYPE_SYSTEM = HyperCoreHypeLib.HYPE_SYSTEM_ADDRESS;
    /// @dev Storage slot of `CoreWriterSim._actions` (after `_sequence` and `_actionQueue`).
    uint256 internal constant CORE_WRITER_ACTIONS_SLOT = 2;
    bytes4 internal constant DROPPED_SELECTOR = bytes4(keccak256("droppedByHyperCore()"));
    bytes32 internal constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 internal constant RAW_ACTION_TOPIC = keccak256("RawAction(address,bytes)");
    bytes32 internal constant RETIRED_TOPIC = keccak256("HyperCoreHypeBridgeAdapterRetired()");
    /// @dev Storage slot of the adapter's Core sweep marker (after the three slots of the transfer state).
    uint256 internal constant SWEEP_MARKER_SLOT = 3;
    /// @dev Delay between a rescue request and its first executable second, as the adapter documents it (7 days).
    uint256 internal constant RESCUE_DELAY = 604_800;

    /// @dev Rescue steps of a run: none, EVM rescues only, or all rescue steps including the HyperCore rescue.
    uint8 internal constant RESCUE_NONE = 0;
    uint8 internal constant RESCUE_EVM_ONLY = 1;
    uint8 internal constant RESCUE_FULL = 2;

    uint8 internal constant OP_ENTER = 0;
    uint8 internal constant OP_EXIT = 1;
    uint8 internal constant OP_FINALIZE = 2;
    uint8 internal constant OP_ABANDON = 3;
    uint8 internal constant OP_SWEEP_EVM = 4;
    uint8 internal constant OP_SWEEP_CORE = 5;
    uint8 internal constant OP_BLOCK = 6;
    uint8 internal constant OP_HOLD = 7;
    uint8 internal constant OP_TIME = 8;
    uint8 internal constant OP_TOP_UP_CORE = 9;
    uint8 internal constant OP_TOP_UP_NATIVE = 10;
    uint8 internal constant OP_TOP_UP_WHYPE = 11;
    uint8 internal constant OP_REJECT = 12;
    uint8 internal constant OP_FOREIGN = 13;
    uint8 internal constant OP_PROBE = 14;
    uint8 internal constant OP_RESCUE_REQUEST = 15;
    uint8 internal constant OP_RESCUE_CANCEL = 16;
    uint8 internal constant OP_RESCUE_EVM = 17;
    uint8 internal constant OP_RESCUE_CORE = 18;
    uint8 internal constant OP_RESCUE_WARP = 19;
    uint8 internal constant OP_OWNER_CHANGE = 20;
    uint8 internal constant OP_TOP_UP_TOKEN = 21;

    uint8 internal constant Q_NATIVE_CREDIT = 1;
    uint8 internal constant Q_VAULT_SEND = 2;
    uint8 internal constant Q_ADAPTER_TO_VAULT = 3;
    uint8 internal constant Q_ADAPTER_TO_EVM = 4;
    uint8 internal constant Q_DONOR_SEND = 5;
    /// @dev HyperCore rescues of the adapter: HYPE and USDC to the vault's HyperCore account.
    uint8 internal constant Q_RESCUE_HYPE = 6;
    uint8 internal constant Q_RESCUE_USDC = 7;

    uint8 internal constant X_TO_CORE = 1;
    uint8 internal constant X_TO_EVM = 2;
    uint8 internal constant X_CORE_SWEEP = 3;

    // ------------------------------------------------------------------
    // state
    // ------------------------------------------------------------------

    address internal _ad;
    address internal _donor;
    uint256 internal _retryDelay;
    uint256 internal _quietDelay;
    uint256 internal _fee;
    bool internal _assumeQuiet;

    /// @dev Reference model of the adapter's open transfer and the tag of the latest transfer or sweep.
    IHyperCoreHypeBridgeAdapter.TransferState internal _m;
    uint256 internal _mTag;

    /// @dev Balances the ledger expects, compared with the chain after every step.
    uint256 internal _bVaultCore;
    uint256 internal _bVaultWhype;
    uint256 internal _bAdapterCore;
    uint256 internal _bAdapterNative;
    uint256 internal _bAdapterWhype;

    /// @dev Economic ledger, in wei.
    uint256 internal _lSent;
    uint256 internal _lReceived;
    uint256 internal _lDonated;
    uint256 internal _lFees;
    uint256 internal _lInFlight;
    uint256 internal _lLost;

    uint256 internal _vaultHoldingsStart;
    uint256 internal _donatedAtStart;
    uint256 internal _coreWriterNativeStart;
    uint256 internal _baseLedgerStart;
    uint256 internal _outsidersLast;

    VaultRecord internal _rec;
    QueuedAction[] internal _queue;
    mapping(uint256 tag => TransferLedger) internal _xf;
    uint256 internal _xfCount;

    uint256 internal _seqBefore;
    uint256 internal _queuedThisOp;

    uint256 internal _seed;
    uint256 internal _step;
    uint8 internal _op;
    string internal _scenario;
    Coverage internal _cov;

    /// @dev Rescue: the vault owners of the run (`_owner` holds the role at the start), the GUARDIAN, the callback
    ///      token, and the rescue steps the run takes.
    address internal _owner2;
    address internal _guardian;
    bool internal _ownerHolds;
    bool internal _owner2Holds;
    HyperCoreHypeBridgeSequenceCallbackToken internal _token;
    uint8 internal _rescueMode;

    /// @dev Reference model of the adapter's rescue state (request, executable time, retired flag).
    IHyperCoreHypeBridgeAdapter.RescueState internal _rq;
    bool internal _cancelSeen;

    /// @dev Delivered counter as the test books it: WHYPE payouts plus the forwards recorded before retirement.
    uint256 internal _lDelivered;
    uint256 internal _deliveredLast;

    /// @dev Rescue columns of the ledger: HYPE rescued to the vault in wei (WHYPE, wrapped native, applied HyperCore
    ///      rescues), and the two other assets only the rescue moves (HyperCore USDC units, callback token).
    uint256 internal _lRescued;
    uint256 internal _lRescuedUsdc;
    uint256 internal _lRescuedToken;
    uint256 internal _lDonatedToken;
    uint256 internal _bAdapterUsdc;
    uint256 internal _bVaultUsdc;
    uint256 internal _bAdapterToken;
    uint256 internal _bVaultToken;
    uint256 internal _usdcStart;
    uint256 internal _vaultUsdcStart;

    // ------------------------------------------------------------------
    // setup
    // ------------------------------------------------------------------

    function setUp() public override {
        super.setUp();
        // dropped actions are silent, as on HyperCore; every balance is checked against the ledger instead
        CoreSimulatorLib.setRevertOnFailure(false);

        _ad = _adapter();
        _seedWhype(VAULT_WHYPE_START);
        _giveCoreHype(VAULT_CORE_START);

        _donor = makeAddr("DONOR");
        vm.deal(_donor, DONOR_NATIVE);
        CoreSimulatorLib.forceAccountActivation(_donor);
        CoreSimulatorLib.forceSpotBalance(_donor, HYPE_TOKEN, DONOR_CORE);

        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_ad);
        _retryDelay = adapter.RETRY_DELAY_SECONDS();
        _quietDelay = adapter.QUIET_DELAY_SECONDS();
        assertEq(adapter.RESCUE_DELAY_SECONDS(), RESCUE_DELAY, "the rescue delay is 7 days");
        _assumeQuiet = true;

        // rescue: a second owner (granted and revoked by the owner-change step) and a GUARDIAN; the operator of the
        // adapter is this contract (ALPHA), which holds no owner or GUARDIAN role
        _owner2 = makeAddr("SECOND_OWNER");
        _guardian = makeAddr("GUARDIAN");
        vm.prank(_owner);
        _accessManager.grantRole(Roles.GUARDIAN_ROLE, _guardian, 0);
        _ownerHolds = true;
        _token = new HyperCoreHypeBridgeSequenceCallbackToken(_ad);

        _bVaultCore = _hypeWei();
        _bVaultWhype = _vaultWhypeWei();
        _bAdapterCore = _adapterCoreWei();
        _bAdapterNative = _ad.balance;
        _bAdapterWhype = _whype.balanceOf(_ad);
        _bAdapterUsdc = HyperCoreLib.spotBalance(_ad, USDC_TOKEN).total;
        _bVaultUsdc = _usdcWei();
        _usdcStart = _bAdapterUsdc + _bVaultUsdc;
        _vaultUsdcStart = _bVaultUsdc;
        assertEq(_bAdapterUsdc, ADAPTER_USDC_WEI, "the adapter holds USDC on HyperCore for the USDC rescue");

        // the reserve of the adapter was sent by others before the first step
        _lDonated = _bAdapterCore * WEI_PER_CORE_UNIT + _bAdapterNative + _bAdapterWhype;
        _donatedAtStart = _lDonated;
        _vaultHoldingsStart = _bVaultCore * WEI_PER_CORE_UNIT + _bVaultWhype;
        _coreWriterNativeStart = CORE_WRITER_ADDRESS.balance;
        _baseLedgerStart = _ledgerCoreWei();
        _outsidersLast = _outsidersTotal();
        // logs of the setup do not belong to any step
        vm.getRecordedLogs();
    }

    // ------------------------------------------------------------------
    // seeded runs
    // ------------------------------------------------------------------

    /// @notice Every seeded run keeps custody, conservation, a single payout per transfer, a single transfer outside
    ///         the vault, refuses foreign callers, never starts while an own action of the adapter is unresolved, never
    ///         starts or sweeps while a rescue request is open or after the first HyperCore rescue, never changes the
    ///         transfer state by a rescue, keeps operator and owner rights apart and keeps the delivered counter equal to
    ///         the payouts plus the recorded forwards.
    /// @dev The seed is part of every assertion message; a failing seed replays the same run.
    /// @param seed_ Seed of the run: the bridge-out fee, the step kinds and their parameters
    /// forge-config: default.fuzz.runs = 256
    function testFuzzSeededSequenceKeepsCustodyConservationAndExclusion(uint256 seed_) public {
        // half of the runs without rescue steps, a quarter with EVM rescues only, a quarter with every rescue step
        uint256 mode = uint256(keccak256(abi.encode(seed_, "rescue"))) % 4;
        _runSequence(
            seed_,
            mode < 2
                ? RESCUE_NONE
                : mode == 2
                    ? RESCUE_EVM_ONLY
                    : RESCUE_FULL
        );
    }

    /// @notice Fixed seeds without rescue steps reach every bridge step kind and every recovery path, and move the
    ///         delivered counter, so the seeded runs are not vacuous.
    function testSeededRunsReachEveryStepKindAndTheRecoveryPaths() public {
        Coverage memory total;
        for (uint256 i = 1; i <= COVERAGE_SEEDS; ++i) {
            uint256 snapshot = vm.snapshotState();
            _runSequence(uint256(keccak256(abi.encode("coverage", i))), RESCUE_NONE);
            total = _addCoverage(total, _cov);
            vm.revertToState(snapshot);
        }
        string memory counts = _coverageText(total);
        assertGe(total.completedToCore, 2, string.concat("transfers to HyperCore completed; ", counts));
        assertGe(total.completedToEvm, 2, string.concat("transfers to HyperEVM completed; ", counts));
        assertGe(total.completedSweeps, 1, string.concat("Core sweeps completed; ", counts));
        assertGe(total.refusedStarts, 1, string.concat("starts refused; ", counts));
        assertGe(total.resubmissions, 1, string.concat("resubmissions; ", counts));
        assertGe(total.failedOwnActions, 1, string.concat("own actions dropped for lack of balance; ", counts));
        assertGe(total.abandons, 1, string.concat("abandons; ", counts));
        assertGe(total.rejections, 1, string.concat("silent rejections; ", counts));
        assertGe(total.evmSweeps, 1, string.concat("HyperEVM sweeps; ", counts));
        assertGe(total.topUps, 3, string.concat("top-ups; ", counts));
        assertGe(total.foreignCalls, 1, string.concat("foreign calls; ", counts));
        assertGe(total.probes, 1, string.concat("direct start probes; ", counts));
        assertGe(total.heldPastRetry, 1, string.concat("actions held past the retry delay; ", counts));
        assertGe(total.deliveries, 4, string.concat("increments of the delivered counter; ", counts));
    }

    /// @notice Fixed seeds with the rescue steps (alternately EVM rescues only and every rescue step) reach every
    ///         rescue path next to the bridge steps, so the rescue properties are not vacuous: executed EVM rescues of
    ///         WHYPE and of the callback token, HyperCore rescues sent, held in the queue and applied, rescues while a
    ///         transfer is open, cancels (also after retirement), owner changes and replaced requests, calls across
    ///         the operator and owner roles, starts and sweeps refused while a request is open and after retirement
    ///         (also without a request), starts after a cancel, and transfers completed and delivered in between.
    /// @dev The minimums are about half of what these seeds reach.
    function testSeededRescueRunsReachEveryRescuePath() public {
        Coverage memory total;
        for (uint256 i = 1; i <= COVERAGE_SEEDS; ++i) {
            uint256 snapshot = vm.snapshotState();
            uint8 mode = i % 2 == 0 ? RESCUE_EVM_ONLY : RESCUE_FULL;
            _runSequence(uint256(keccak256(abi.encode("rescue coverage", i))), mode);
            total = _addCoverage(total, _cov);
            vm.revertToState(snapshot);
        }
        RescueCoverage memory r = total.rescue;
        string memory counts = string.concat(_rescueCoverageText(r), "; ", _coverageText(total));
        assertGe(total.starts, 10, string.concat("starts; ", counts));
        assertGe(total.completedToCore + total.completedToEvm, 5, string.concat("transfers completed; ", counts));
        assertGe(total.deliveries, 5, string.concat("increments of the delivered counter; ", counts));
        assertGe(r.requests, 10, string.concat("rescue requests; ", counts));
        assertGe(r.requestsReplaced, 1, string.concat("requests of a former owner replaced; ", counts));
        assertGe(r.cancels, 10, string.concat("cancels; ", counts));
        assertGe(r.cancelsAfterRetired, 2, string.concat("cancels after retirement; ", counts));
        assertGe(r.warps, 10, string.concat("7-day delays passed; ", counts));
        assertGe(r.evmRescues, 10, string.concat("EVM rescues of WHYPE; ", counts));
        assertGe(r.callbackRescues, 2, string.concat("rescues of the callback token; ", counts));
        assertGe(r.coreRescues, 4, string.concat("HyperCore rescues sent; ", counts));
        assertGe(r.coreRescuesApplied, 2, string.concat("HyperCore rescues applied; ", counts));
        assertGe(r.heldCoreRescues, 3, string.concat("HyperCore rescues held in the queue; ", counts));
        assertGe(r.rescuesDuringTransfer, 4, string.concat("rescues while a transfer is open; ", counts));
        assertGe(r.refusedRescueCalls, 10, string.concat("refused rescue calls; ", counts));
        assertGe(r.ownerChanges, 10, string.concat("owner changes; ", counts));
        assertGe(r.crossRoleCalls, 2, string.concat("operator and owner calls across roles; ", counts));
        assertGe(r.refusedWhileRequested, 10, string.concat("starts and sweeps refused while requested; ", counts));
        assertGe(r.refusedAfterRetired, 10, string.concat("starts and sweeps refused after retirement; ", counts));
        assertGe(r.refusedRetiredWithoutRequest, 5, string.concat("refused after retirement and a cancel; ", counts));
        assertGe(r.startsAfterCancel, 4, string.concat("starts after a cancel; ", counts));
    }

    // ------------------------------------------------------------------
    // fixed scenarios
    // ------------------------------------------------------------------

    /// @notice A reserve above the amount, the forward held in the queue past the retry delay, a resubmission, then
    ///         both executed by HyperCore: exactly one of them executes and the vault receives exactly the amount.
    function testReserveAboveAmountHeldForwardAndItsResubmissionExecuteExactlyOnce() public {
        _scenario = "held forward and resubmission";
        uint64 amount = 1e7;
        assertGt(_bAdapterCore, amount, "the reserve is above the amount");
        uint256 vaultCoreBefore = _bVaultCore;

        assertTrue(_doEnter(amount), "the transfer starts");
        uint256 tag = _xfCount;
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.ForwardToVault);
        _doHold(_retryDelay + 1, 1);
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.Resubmit);
        assertEq(_queue.length, 2, "the forward and its resubmission are both queued");
        assertEq(_queue[1].amount, _bAdapterCore - amount + 1, "the resubmission excludes the execution of both");

        _doBlock();
        assertEq(_xf[tag].sentOwn, 2, "two actions were sent");
        assertEq(_xf[tag].executedOwn, 1, "exactly one action executed");
        assertEq(_hypeWei(), vaultCoreBefore + amount, "the vault received exactly the amount");
        assertFalse(IHyperCoreHypeBridgeAdapter(_ad).isIdle(), "busy for the quiet delay after a resubmission");

        _doTime(_quietDelay);
        assertTrue(IHyperCoreHypeBridgeAdapter(_ad).isIdle(), "free after the quiet delay");
        assertTrue(_doExit(amount), "the next transfer starts");
    }

    /// @notice The same with the bridge-out of a transfer to HyperEVM: one delivery, one payout of exactly the amount.
    function testReserveAboveAmountHeldBridgeOutAndItsResubmissionExecuteExactlyOnce() public {
        _scenario = "held bridge-out and resubmission";
        uint64 amount = 1e7;
        uint256 amountEvm = uint256(amount) * WEI_PER_CORE_UNIT;
        uint256 vaultWhypeBefore = _bVaultWhype;

        assertTrue(_doExit(amount), "the transfer starts");
        uint256 tag = _xfCount;
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.BridgeOut);
        _doHold(_retryDelay + 1, 1);
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.Resubmit);
        assertEq(_queue.length, 2, "the bridge-out and its resubmission are both queued");

        _doBlock();
        assertEq(_xf[tag].executedOwn, 1, "exactly one action executed");
        assertEq(_ad.balance, amountEvm, "one delivery of exactly the amount");

        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.WrapAndPay);
        assertEq(_vaultWhypeWei(), vaultWhypeBefore + amountEvm, "the vault is paid exactly the amount");
        assertEq(uint8(_m.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid), "paid, busy for the quiet delay");
        _doTime(_quietDelay);
        assertTrue(_doEnter(amount), "the next transfer starts");
    }

    /// @notice A late credit after an abandon (the assumption about Hyperliquid broken), then a new transfer: custody
    ///         and conservation hold, two transfers are outside the vault for a while (the pinned limit of the
    ///         bound), and the surplus returns to the vault by a Core sweep.
    function testLateCreditAfterAbandonThenNewTransferKeepsCustodyAndConservation() public {
        _scenario = "late credit after abandon";
        uint64 amount = 5e7;
        uint64 next = 2e7;
        uint256 holdingsBefore = _vaultHoldings();

        assertTrue(_doEnter(amount), "the transfer starts");
        uint256 first = _xfCount;
        _assumeQuiet = false;
        _doHold(_quietDelay, 1);
        assertTrue(_doAbandon(), "abandoned after the quiet delay without the credit");
        _doBlock();
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI + amount, "the late credit lands on the adapter");

        assertTrue(_doExit(next), "a new transfer starts from fresh baselines");
        _doBlock();
        assertEq(_outsideTransfers(), 2, "two transfers outside the vault: the bound holds only under the assumption");
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.BridgeOut);
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.WrapAndPay);
        assertEq(_xf[first].back, 0, "the abandoned transfer has not returned yet");

        _doSweepCore(amount);
        _doBlock();
        assertEq(_outsideTransfers(), 0, "the sweep returns the surplus to the vault");
        assertEq(_vaultHoldings(), holdingsBefore, "the vault holds what it held before, no fee");
        assertEq(_adapterCoreWei(), ADAPTER_RESERVE_WEI, "the adapter is back to its reserve");
    }

    /// @notice A Core sweep held in the queue: every start is refused until the sweep executes.
    function testHeldCoreSweepBlocksEveryStartUntilItExecutes() public {
        _scenario = "held Core sweep";
        uint64 topUp = 5e7;
        _doTopUpCore(topUp);
        _doBlock();
        assertTrue(_doSweepCore(topUp), "the sweep starts");
        _doHold(30, 2);

        assertFalse(_doEnter(1e7), "enter refused while the sweep is queued");
        assertFalse(_doExit(1e7), "exit refused while the sweep is queued");
        _doProbe();
        _doHold(_retryDelay, 1);
        assertFalse(_doEnter(1e7), "still refused later");

        uint256 vaultCoreBefore = _hypeWei();
        _doBlock();
        assertEq(_hypeWei(), vaultCoreBefore + topUp, "the sweep reached the vault");
        assertTrue(_doEnter(1e7), "the start goes through once the sweep is debited");
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.ForwardToVault);
        _doBlock();
        assertEq(_hypeWei(), vaultCoreBefore + topUp + 1e7, "the transfer completed");
    }

    /// @notice A native donation before the HyperCore debit of the first bridge-out (held, never resubmitted): the
    ///         vault is paid in WHYPE, the next transfer cannot start until the bridge-out executes, then starts and
    ///         completes without any further top-up, and the surplus stays outside the vault until swept.
    function testNativeDonationBeforeTheFirstBridgeOutDebitPaysTheVaultAndBlocksTheNextStart() public {
        _scenario = "native donation before the bridge-out debit";
        uint64 amount = 5e7;
        uint64 next = 2e7;
        uint256 amountEvm = uint256(amount) * WEI_PER_CORE_UNIT;
        uint256 whypeBefore = _bVaultWhype;

        assertTrue(_doExit(amount), "the transfer starts");
        uint256 first = _xfCount;
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.BridgeOut);
        _doTopUpNative(amountEvm);
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.WrapAndPay);
        assertEq(_vaultWhypeWei(), whypeBefore + amountEvm, "the vault is paid from the donation");
        assertEq(uint8(_m.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid), "busy until the debit");

        _doHold(3, 1);
        assertFalse(_doEnter(next), "enter refused before the bridge-out executes");
        assertFalse(_doExit(next), "exit refused before the bridge-out executes");
        _doProbe();

        _doBlock();
        assertEq(_ad.balance, amountEvm, "the late delivery stays on the adapter as surplus");
        assertTrue(_doExit(next), "the next transfer starts after the debit");
        uint256 second = _xfCount;
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.BridgeOut);
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.WrapAndPay);
        assertEq(uint8(_m.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.Idle), "completed at once");
        assertFalse(_xf[first].resubmitted || _xf[second].resubmitted, "no resubmission in either transfer");
        assertEq(_lDonated - _donatedAtStart, amountEvm, "the donation was the only top-up");
        assertEq(_ad.balance, amountEvm, "the surplus was not used by the second transfer");
        assertEq(_vaultWhypeWei(), whypeBefore + amountEvm + uint256(next) * WEI_PER_CORE_UNIT, "both transfers paid");

        _doSweepEvm();
        assertEq(_ad.balance, 0, "the sweep wraps the surplus");
        assertEq(_vaultHoldings(), _vaultHoldingsStart + amountEvm, "the vault gains the donation");
    }

    /// @notice A HyperCore rescue held in the CoreWriter queue, a GUARDIAN cancel, a new request and its cancel: no
    ///         start or sweep goes through again; `finalize()` keeps working, and a forward whose completion is
    ///         recorded after retirement is not a delivery; the held rescue reaches the vault when HyperCore applies
    ///         it; a year later the bridge is still closed, and a repeated rescue after a new request works.
    function testHeldCoreRescueRetiresTheAdapterThroughCancelAndNewRequest() public {
        _scenario = "held HyperCore rescue";
        uint64 amount = 5e7;
        uint256 amountEvm = uint256(amount) * WEI_PER_CORE_UNIT;
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_ad);

        // a transfer to HyperCore whose forward executes; its completion is not recorded yet
        assertTrue(_doEnter(amount), "the transfer starts");
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.ForwardToVault);
        _doBlock();
        assertEq(adapter.balanceOf(address(_vault)), amountEvm, "the view reads the visible debit as a delivery");
        assertEq(_storedDelivered(), 0, "the completion is not recorded yet");

        // the request closes the bridge although the record of the transfer can settle
        assertTrue(_doRequestRescue(_owner), "the owner requests");
        _doHold(RECORD_WINDOW_SECONDS + 1, 1);
        assertTrue(_recSettleable(), "the record of the transfer can settle");
        assertFalse(_doExit(amount), "exit refused while the request is open");
        assertFalse(_doSweepEvm(), "EVM sweep refused while the request is open");
        _doProbe();

        // seven days later a blind HyperCore rescue of the adapter's HYPE is sent and held in the queue
        _doRescueWarp();
        uint64 rescued = uint64(_bAdapterCore);
        assertTrue(_doRescueCore(_owner, HYPE_TOKEN, rescued), "the HyperCore rescue is sent");
        assertTrue(adapter.getRescueState().retired, "the first HyperCore rescue retires the adapter");
        assertEq(adapter.balanceOf(address(_vault)), 0, "after retirement a HyperCore debit is not a delivery");
        _doHold(30, 2);
        assertEq(_queue.length, 1, "the rescue is held in the queue");

        // the GUARDIAN cancels; the bridge stays closed
        assertTrue(_doCancelRescue(_guardian), "the GUARDIAN cancels");
        assertFalse(_doEnter(amount), "enter refused after the cancel");
        assertFalse(_doExit(amount), "exit refused after the cancel");
        assertFalse(_doSweepCore(MIN_AMOUNT), "Core sweep refused after the cancel");
        _doProbe();

        // finalize keeps working; the completion recorded after retirement does not count
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.None);
        assertEq(_storedDelivered(), 0, "a forward recorded after retirement is not a delivery");

        // a new request and its cancel do not reopen the bridge
        assertTrue(_doRequestRescue(_owner), "a new request");
        assertTrue(_doCancelRescue(_owner), "the owner cancels it");
        assertFalse(_doSweepEvm(), "EVM sweep refused after retirement");
        _doProbe();

        // HyperCore applies the held rescue
        uint256 vaultCoreBefore = _hypeWei();
        _doBlock();
        assertEq(_hypeWei(), vaultCoreBefore + rescued, "the held rescue reached the vault's HyperCore account");
        assertEq(_adapterCoreWei(), 0, "nothing left on the adapter's HyperCore account");
        assertEq(_lRescued, uint256(rescued) * WEI_PER_CORE_UNIT, "the ledger books the rescue");

        // a year later the bridge is still closed; a repeated rescue after a new request recovers the USDC
        _doTime(365 days);
        assertFalse(_doEnter(amount), "enter refused a year later");
        assertTrue(_doRequestRescue(_owner), "a request after retirement");
        _doRescueWarp();
        assertTrue(_doRescueCore(_owner, USDC_TOKEN, ADAPTER_USDC_WEI), "a repeated HyperCore rescue, of the USDC");
        _doBlock();
        assertEq(_usdcWei(), _vaultUsdcStart + ADAPTER_USDC_WEI, "the USDC reached the vault's HyperCore account");
        assertEq(_storedDelivered(), 0, "no rescue is a delivery");
        assertEq(
            _cov.rescue.refusedWhileRequested,
            4,
            "refused while requested: exit, its probe, the sweep, the probe"
        );
        assertGe(_cov.rescue.refusedRetiredWithoutRequest, 6, "starts, sweeps and probes refused after the cancel");
    }

    /// @notice An EVM rescue in the middle of a transfer to HyperEVM: the owner takes the delivered native HYPE as WHYPE
    ///         and the callback token, whose callbacks are all refused; neither changes the transfer state or counts as
    ///         a delivery; operator and owner rights do not overlap; after the cancel, with no HyperCore rescue sent,
    ///         a top-up completes the transfer, its payout counts, and the bridge reopens.
    function testEvmRescueDuringATransferIsNotADeliveryAndTheBridgeReopensAfterCancel() public {
        _scenario = "EVM rescue during a transfer";
        uint64 amount = 5e7;
        uint256 amountEvm = uint256(amount) * WEI_PER_CORE_UNIT;

        assertTrue(_doExit(amount), "the transfer starts");
        _doBlock();
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.BridgeOut);
        assertTrue(_doRequestRescue(_owner), "the owner requests while the bridge-out is queued");

        // operator and owner rights do not overlap
        _doForeign(4, 0); // the owner calls finalize()
        _doForeign(6, 3); // the GUARDIAN calls sweepCoreToVault()
        _doForeign(4, 6); // the operator calls requestRescue()
        _doForeign(4, 8); // the operator calls rescueToVault()
        assertEq(_cov.rescue.crossRoleCalls, 4, "four calls across the roles, all refused");

        // seven days later the bridge-out has delivered the native HYPE the transfer waits for
        _doRescueWarp();
        assertEq(_ad.balance, amountEvm, "the delivery waits on the adapter");
        assertEq(
            uint8(IHyperCoreHypeBridgeAdapter(_ad).nextStep()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.WrapAndPay),
            "the payout is due"
        );

        _doTopUpToken(1e18);
        uint256 vaultWhypeBefore = _vaultWhypeWei();
        assertTrue(_doRescueToVault(_owner, address(_whype)), "the native HYPE is rescued as WHYPE");
        assertEq(_vaultWhypeWei(), vaultWhypeBefore + amountEvm, "the vault received the delivery as WHYPE");
        // with the delivery gone no closing step is due, so every callback of the token is refused
        assertTrue(_doRescueToVault(_owner, address(_token)), "the callback token is rescued, every callback refused");
        assertEq(_storedDelivered(), 0, "a rescue is not a delivery");
        assertEq(uint8(_m.phase), uint8(IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted), "the transfer waits");
        assertEq(_cov.rescue.rescuesDuringTransfer, 2, "both rescues ran while the transfer was open");

        // the cancel reopens nothing while the transfer waits for its funds
        assertTrue(_doCancelRescue(_owner), "the owner cancels");
        assertFalse(_doEnter(amount), "the open transfer keeps the adapter busy");

        // a top-up of the delivery completes the transfer; the payout counts and the bridge reopens
        _doTopUpNative(amountEvm);
        _expectStep(_doFinalize(), IHyperCoreHypeBridgeAdapter.Step.WrapAndPay);
        assertEq(_storedDelivered(), amountEvm, "the payout is a delivery");
        assertTrue(_doEnter(amount), "a new transfer starts after the cancel");
        assertEq(_cov.rescue.startsAfterCancel, 1, "the start after the cancel");
    }

    // ------------------------------------------------------------------
    // run
    // ------------------------------------------------------------------

    /// @dev One seeded run of `MAX_STEPS` steps; `rescueMode_` adds the rescue steps (`RESCUE_*`).
    function _runSequence(uint256 seed_, uint8 rescueMode_) internal {
        _seed = seed_;
        if (seed_ % 3 == 0) {
            _fee = FUZZ_BRIDGE_OUT_FEE;
            _hyperCore.setHypeBridgeOutFee(FUZZ_BRIDGE_OUT_FEE);
        }
        _rescueMode = rescueMode_;
        // logs recorded before the run do not belong to any step
        vm.getRecordedLogs();
        for (uint256 i; i < MAX_STEPS; ++i) {
            _step = i + 1;
            uint256 r = uint256(keccak256(abi.encode(seed_, i)));
            uint256 p = r >> 16;
            bool guided = (r % 100) < GUIDED_PERCENT;
            _dispatch(guided ? _guidedOp(p) : _tableOp((r >> 8) % 100), p, guided);
        }
    }

    /// @dev The step that moves the open transfer forward; when the adapter is free, a start or now and then a sweep.
    ///      In a run with rescue steps, half of the guided steps, and every guided step while a HyperCore rescue is
    ///      queued, moves the rescue forward instead; while the rescue keeps the bridge closed a guided step tries a
    ///      start or a direct start.
    function _guidedOp(uint256 p_) internal view returns (uint8) {
        if (_rescueMode != RESCUE_NONE && ((p_ >> 40) % 2 == 1 || _queuedCoreRescue())) {
            return _guidedRescueOp(p_ >> 41);
        }
        IHyperCoreHypeBridgeAdapter.Phase phase = _m.phase;
        if (phase != IHyperCoreHypeBridgeAdapter.Phase.Idle) {
            IHyperCoreHypeBridgeAdapter.Step step = _mNextStep();
            if (step != IHyperCoreHypeBridgeAdapter.Step.Wait && step != IHyperCoreHypeBridgeAdapter.Step.None) {
                return OP_FINALIZE;
            }
        }
        if (_queue.length > 0) {
            return OP_BLOCK;
        }
        if (
            phase == IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit ||
            phase == IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit
        ) {
            return block.timestamp >= uint256(_m.startedAt) + _quietDelay ? OP_ABANDON : OP_TIME;
        }
        if (_mIdle()) {
            if (p_ % 5 == 4) {
                return _bAdapterNative + _bAdapterWhype > 0 && (p_ >> 3) % 2 == 0 ? OP_SWEEP_EVM : OP_SWEEP_CORE;
            }
            if (_recSettleable()) return p_ % 2 == 0 ? OP_ENTER : OP_EXIT;
        }
        if (_rescueGateClosed()) {
            uint256 k = (p_ >> 4) % 4;
            if (k == 0) return OP_ENTER;
            if (k == 1) return OP_EXIT;
            if (k == 2) return OP_PROBE;
        }
        return OP_TIME;
    }

    /// @dev The next step of the rescue: a request, the delay, then an EVM or a HyperCore rescue, a cancel or an owner
    ///      change; a request of a former owner is mostly replaced. An EVM rescue with nothing to take is preceded by
    ///      a top-up. A queued HyperCore rescue is held, the request cancelled while it waits, or a start tried; after
    ///      retirement without a request the bridge is probed before a new request.
    function _guidedRescueOp(uint256 p_) internal view returns (uint8) {
        uint256 k = p_ % 8;
        if (_queuedCoreRescue()) {
            if (k < 3) return OP_HOLD;
            if (k < 5 && _rq.requestedBy != address(0)) return OP_RESCUE_CANCEL;
            if (k < 7) return k % 2 == 0 ? OP_ENTER : OP_PROBE;
            return OP_BLOCK;
        }
        if (_rq.requestedBy == address(0)) {
            if (_rq.retired && k < 5) return k % 2 == 0 ? OP_EXIT : OP_PROBE;
            return OP_RESCUE_REQUEST;
        }
        if (!_ownerNow(_rq.requestedBy)) return k < 6 ? OP_RESCUE_REQUEST : OP_RESCUE_CANCEL;
        if (block.timestamp < _rq.executableAt) {
            if (k == 0) return OP_RESCUE_CANCEL;
            if (k == 1) return OP_OWNER_CHANGE;
            return OP_RESCUE_WARP;
        }
        if (_rq.retired && k < 4) return OP_RESCUE_CANCEL;
        k = (p_ >> 3) % 10;
        if (k < 4) {
            if (_bAdapterNative + _bAdapterWhype + _bAdapterToken == 0) {
                return
                    k < 2
                        ? OP_TOP_UP_NATIVE
                        : k < 3
                            ? OP_TOP_UP_WHYPE
                            : OP_TOP_UP_TOKEN;
            }
            return OP_RESCUE_EVM;
        }
        if (k < 8) return OP_RESCUE_CORE;
        if (k < 9) return OP_RESCUE_CANCEL;
        return OP_OWNER_CHANGE;
    }

    function _tableOp(uint256 pick_) internal view returns (uint8) {
        if (_rescueMode != RESCUE_NONE) return _rescueTableOp(pick_);
        if (pick_ < 10) return OP_ENTER;
        if (pick_ < 20) return OP_EXIT;
        if (pick_ < 36) return OP_FINALIZE;
        if (pick_ < 50) return OP_BLOCK;
        if (pick_ < 58) return OP_HOLD;
        if (pick_ < 63) return OP_TIME;
        if (pick_ < 67) return OP_ABANDON;
        if (pick_ < 70) return OP_SWEEP_EVM;
        if (pick_ < 74) return OP_SWEEP_CORE;
        if (pick_ < 77) return OP_TOP_UP_CORE;
        if (pick_ < 80) return OP_TOP_UP_NATIVE;
        if (pick_ < 83) return OP_TOP_UP_WHYPE;
        if (pick_ < 90) return OP_REJECT;
        if (pick_ < 95) return OP_FOREIGN;
        return OP_PROBE;
    }

    /// @dev The table of a run with rescue steps: the same bridge steps with smaller shares, plus the rescue steps.
    function _rescueTableOp(uint256 pick_) internal pure returns (uint8) {
        if (pick_ < 8) return OP_ENTER;
        if (pick_ < 16) return OP_EXIT;
        if (pick_ < 29) return OP_FINALIZE;
        if (pick_ < 40) return OP_BLOCK;
        if (pick_ < 47) return OP_HOLD;
        if (pick_ < 50) return OP_TIME;
        if (pick_ < 53) return OP_ABANDON;
        if (pick_ < 55) return OP_SWEEP_EVM;
        if (pick_ < 58) return OP_SWEEP_CORE;
        if (pick_ < 60) return OP_TOP_UP_CORE;
        if (pick_ < 62) return OP_TOP_UP_NATIVE;
        if (pick_ < 64) return OP_TOP_UP_WHYPE;
        if (pick_ < 66) return OP_TOP_UP_TOKEN;
        if (pick_ < 70) return OP_REJECT;
        if (pick_ < 74) return OP_FOREIGN;
        if (pick_ < 77) return OP_PROBE;
        if (pick_ < 80) return OP_RESCUE_REQUEST;
        if (pick_ < 82) return OP_RESCUE_CANCEL;
        if (pick_ < 87) return OP_RESCUE_EVM;
        if (pick_ < 92) return OP_RESCUE_CORE;
        if (pick_ < 97) return OP_RESCUE_WARP;
        return OP_OWNER_CHANGE;
    }

    /// @dev Runs one step; a guided Core sweep takes a valid amount, a random one may take an invalid amount. A guided
    ///      rescue step uses the right caller; a random one may use another owner, the GUARDIAN or the operator.
    function _dispatch(uint8 op_, uint256 p_, bool guided_) internal {
        if (op_ >= OP_RESCUE_REQUEST) {
            _dispatchRescue(op_, p_, guided_);
            return;
        }
        if (op_ == OP_ENTER) {
            uint64 amount = _pickAmount(p_, _bVaultWhype / WEI_PER_CORE_UNIT);
            if (amount == 0) _doBlock();
            else _doEnter(amount);
        } else if (op_ == OP_EXIT) {
            uint64 amount = _pickAmount(p_, _bVaultCore);
            if (amount == 0) _doBlock();
            else _doExit(amount);
        } else if (op_ == OP_FINALIZE) {
            _doFinalize();
        } else if (op_ == OP_ABANDON) {
            _doAbandon();
        } else if (op_ == OP_SWEEP_EVM) {
            _doSweepEvm();
        } else if (op_ == OP_SWEEP_CORE) {
            _doSweepCore(_pickSweepAmount(p_, !guided_));
        } else if (op_ == OP_BLOCK) {
            _doBlock();
        } else if (op_ == OP_HOLD) {
            _genHold(p_);
        } else if (op_ == OP_TIME) {
            _doTime(_timeMenu(p_ % 5));
        } else if (op_ == OP_TOP_UP_CORE) {
            _doTopUpCore(uint64(1e4 + (p_ % 5e7)));
        } else if (op_ == OP_TOP_UP_NATIVE) {
            _doTopUpNative((1e4 + (p_ % 2e8)) * WEI_PER_CORE_UNIT);
        } else if (op_ == OP_TOP_UP_WHYPE) {
            _doTopUpWhype((1e4 + (p_ % 5e7)) * WEI_PER_CORE_UNIT);
        } else if (op_ == OP_REJECT) {
            _genReject(p_);
        } else if (op_ == OP_FOREIGN) {
            _doForeign((p_ >> 4) % 8, p_ % 10);
        } else {
            _doProbe();
        }
    }

    function _dispatchRescue(uint8 op_, uint256 p_, bool guided_) internal {
        if (op_ == OP_RESCUE_REQUEST) {
            _doRequestRescue(guided_ || p_ % 4 != 0 ? _anOwner(p_ >> 2) : _anyRescueCaller(p_ >> 2));
        } else if (op_ == OP_RESCUE_CANCEL) {
            address caller = (p_ >> 2) % 2 == 0 ? _guardian : _anOwner(p_ >> 3);
            _doCancelRescue(guided_ || p_ % 4 != 0 ? caller : _anyRescueCaller(p_ >> 2));
        } else if (op_ == OP_RESCUE_EVM || (op_ == OP_RESCUE_CORE && _rescueMode != RESCUE_FULL)) {
            _doRescueToVault(_rescueCaller(p_, guided_), _pickRescueToken(p_ >> 8, guided_));
        } else if (op_ == OP_RESCUE_CORE) {
            (uint64 tokenIndex, uint64 amount) = _pickCoreRescue(p_ >> 8, guided_);
            _doRescueCore(_rescueCaller(p_, guided_), tokenIndex, amount);
        } else if (op_ == OP_RESCUE_WARP) {
            _doRescueWarp();
        } else if (op_ == OP_OWNER_CHANGE) {
            // a guided change with two owners revokes the requester, so that its request dies and gets replaced
            bool dropFirst = guided_ && _rq.requestedBy != address(0) ? _rq.requestedBy == _owner : p_ % 2 == 0;
            _doOwnerChange(dropFirst);
        } else {
            _doTopUpToken((1e4 + (p_ % 5e7)) * WEI_PER_CORE_UNIT);
        }
    }

    /// @dev The requester while it is an owner, otherwise an owner; with a random step one call in four goes to
    ///      another owner, the GUARDIAN or the operator.
    function _rescueCaller(uint256 p_, bool guided_) internal view returns (address) {
        if (guided_ || p_ % 4 != 0) {
            return _rq.requestedBy != address(0) && _ownerNow(_rq.requestedBy) ? _rq.requestedBy : _anOwner(p_ >> 2);
        }
        return _anyRescueCaller(p_ >> 2);
    }

    function _anyRescueCaller(uint256 p_) internal view returns (address) {
        uint256 k = p_ % 4;
        if (k == 0) return _owner;
        if (k == 1) return _owner2;
        if (k == 2) return _guardian;
        return address(this);
    }

    /// @dev A current owner (one of two when both hold the role).
    function _anOwner(uint256 p_) internal view returns (address) {
        if (_ownerHolds && _owner2Holds) return p_ % 2 == 0 ? _owner : _owner2;
        return _ownerHolds ? _owner : _owner2;
    }

    /// @dev WHYPE or the callback token: mostly the one the adapter holds; a random step may take either.
    function _pickRescueToken(uint256 p_, bool guided_) internal view returns (address) {
        if (!guided_ && p_ % 4 == 0) return (p_ >> 2) % 2 == 0 ? address(_token) : address(_whype);
        if (_bAdapterNative + _bAdapterWhype > 0) return address(_whype);
        return _bAdapterToken > 0 ? address(_token) : address(_whype);
    }

    /// @dev The token index and the amount of a HyperCore rescue: mostly the whole HYPE balance the ledger expects,
    ///      sometimes part of it or the USDC; a random step may take zero or more than the balance (HyperCore then
    ///      drops the action when it applies it).
    function _pickCoreRescue(uint256 p_, bool guided_) internal view returns (uint64 tokenIndex, uint64 amount) {
        uint256 mode = p_ % 8;
        uint64 hype = uint64(_bAdapterCore);
        if (!guided_ && mode == 0) return (HYPE_TOKEN, 0);
        if (!guided_ && mode == 1) return (HYPE_TOKEN, hype + 1);
        if (mode == 2) return (USDC_TOKEN, _bAdapterUsdc > 0 ? uint64(_bAdapterUsdc) : 1);
        if (mode == 3 && hype > 1) return (HYPE_TOKEN, uint64(1 + ((p_ >> 3) % (hype - 1))));
        return (HYPE_TOKEN, hype > 0 ? hype : 1);
    }

    /// @dev A transfer amount between the minimum and `MAX_AMOUNT`, capped at `max_`; zero when `max_` is below the
    ///      minimum. A quarter of the picks is the minimum itself.
    function _pickAmount(uint256 p_, uint256 max_) internal pure returns (uint64) {
        uint256 cap = max_ < MAX_AMOUNT ? max_ : MAX_AMOUNT;
        if (cap < MIN_AMOUNT) return 0;
        if (p_ % 4 == 0) return MIN_AMOUNT;
        return uint64(MIN_AMOUNT + ((p_ >> 2) % (cap - MIN_AMOUNT + 1)));
    }

    /// @dev A valid sweep amount; with `allowInvalid_` one pick in six is below the minimum and one above the balance.
    function _pickSweepAmount(uint256 p_, bool allowInvalid_) internal view returns (uint64) {
        uint256 mode = allowInvalid_ ? p_ % 6 : 2;
        if (mode == 0) return MIN_AMOUNT - 1;
        if (mode == 1) return uint64(_bAdapterCore + 1 > MIN_AMOUNT ? _bAdapterCore + 1 : MIN_AMOUNT);
        if (_bAdapterCore < MIN_AMOUNT) return MIN_AMOUNT;
        return uint64(MIN_AMOUNT + ((p_ >> 3) % (_bAdapterCore - MIN_AMOUNT + 1)));
    }

    /// @dev Holds the queue for a while. With actions queued the hold ends early enough for the next block to apply
    ///      them within the quiet delay, so the stated assumption about Hyperliquid holds in every seeded run.
    function _genHold(uint256 p_) internal {
        uint256 duration = _holdMenu(p_ % 10);
        uint256 blocks = (p_ >> 4) % 3;
        if (_queue.length > 0) {
            uint256 bound = uint256(_queue[0].enqueuedAt) + _quietDelay - 2;
            uint256 room = block.timestamp < bound ? bound - block.timestamp : 0;
            if (duration > room) duration = room;
        }
        _doHold(duration, blocks);
    }

    function _holdMenu(uint256 i_) internal view returns (uint256) {
        if (i_ == 0) return 1;
        if (i_ == 1) return 3;
        if (i_ == 2) return _retryDelay - 1;
        if (i_ == 3) return _retryDelay;
        if (i_ == 4) return _retryDelay + 5;
        if (i_ == 5) return 60;
        if (i_ == 6) return RECORD_WINDOW_SECONDS + RECORD_TIMEOUT_SECONDS + 1;
        if (i_ == 7) return _quietDelay - 10;
        if (i_ == 8) return _quietDelay;
        return _quietDelay + 1;
    }

    function _timeMenu(uint256 i_) internal view returns (uint256) {
        if (i_ == 0) return _retryDelay;
        if (i_ == 1) return RECORD_WINDOW_SECONDS + RECORD_TIMEOUT_SECONDS + 1;
        if (i_ == 2) return _quietDelay;
        if (i_ == 3) return _quietDelay + 1;
        return 2 * _quietDelay;
    }

    function _genReject(uint256 p_) internal {
        uint256 open;
        for (uint256 i; i < _queue.length; ++i) {
            if (!_queue[i].rejected) ++open;
        }
        if (open == 0) {
            _doReject(type(uint256).max);
            return;
        }
        uint256 pick = p_ % open;
        for (uint256 i; i < _queue.length; ++i) {
            if (_queue[i].rejected) continue;
            if (pick == 0) {
                _doReject(i);
                return;
            }
            --pick;
        }
    }

    // ------------------------------------------------------------------
    // steps
    // ------------------------------------------------------------------

    /// @dev `execute` of the bridge fuse's `enter` with `amount_` HyperCore units of WHYPE; returns true when started.
    function _doEnter(uint64 amount_) internal returns (bool started) {
        _opBegin(OP_ENTER);
        Expected memory e;
        uint256 amountEvm = uint256(amount_) * WEI_PER_CORE_UNIT;
        bytes memory refusal = _startRefusal();
        bool unresolvedBefore = _ownActionUnresolved();
        // the fuse reads the adapter's delivered counter before any funds move
        uint256 recordExpected = _mDeliveredView() + amountEvm;
        if (!_mIdle()) _probeDirectStarts();

        (bool ok, bytes memory ret) = address(_vault).call(
            abi.encodeCall(
                PlasmaVault.execute,
                (
                    _bridgeAction(
                        abi.encodeCall(HyperCoreHypeBridgeFuse.enter, (HyperCoreHypeBridgeFuseEnterData(amountEvm)))
                    )
                )
            )
        );
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "enter refused");
            _cov.refusedStarts++;
            if (_recSettleable()) _countRescueGate();
        } else {
            _expectSuccess(ok, ret, "enter");
            _check(!unresolvedBefore, "exclusion: a start while an own action of the adapter is unresolved");
            _checkStartAllowedByRescue();
            uint256 tag = _mStart(X_TO_CORE);
            _m = IHyperCoreHypeBridgeAdapter.TransferState({
                phase: IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit,
                amount: amount_,
                coreBaseline: uint64(_bAdapterCore),
                startedAt: uint64(block.timestamp),
                evmBaseline: 0,
                lastSubmittedAt: 0,
                lastSubmittedL1Block: 0,
                lastSubmittedAmount: 0,
                resubmitted: false
            });
            _bVaultWhype -= amountEvm;
            _lSent += amountEvm;
            _lInFlight += amountEvm;
            _xf[tag].sent = amountEvm;
            _enqueue(Q_NATIVE_CREDIT, amountEvm, tag, false);
            _openRecord(recordExpected);
            e.newQueued = 1;
            started = true;
        }
        _opEnd(e);
    }

    /// @dev `execute` of the bridge fuse's `exit` with `amount_` HyperCore units; returns true when started.
    function _doExit(uint64 amount_) internal returns (bool started) {
        _opBegin(OP_EXIT);
        Expected memory e;
        bytes memory refusal = _startRefusal();
        bool unresolvedBefore = _ownActionUnresolved();
        // the fuse reads the adapter's delivered counter before the action is sent
        uint256 recordExpected = _mDeliveredView() + uint256(amount_) * WEI_PER_CORE_UNIT;
        if (!_mIdle()) _probeDirectStarts();

        (bool ok, bytes memory ret) = address(_vault).call(
            abi.encodeCall(
                PlasmaVault.execute,
                (
                    _bridgeAction(
                        abi.encodeCall(HyperCoreHypeBridgeFuse.exit, (HyperCoreHypeBridgeFuseExitData(amount_)))
                    )
                )
            )
        );
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "exit refused");
            _cov.refusedStarts++;
            if (_recSettleable()) _countRescueGate();
        } else {
            _expectSuccess(ok, ret, "exit");
            _check(!unresolvedBefore, "exclusion: a start while an own action of the adapter is unresolved");
            _checkStartAllowedByRescue();
            uint256 tag = _mStart(X_TO_EVM);
            _m = IHyperCoreHypeBridgeAdapter.TransferState({
                phase: IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit,
                amount: amount_,
                coreBaseline: uint64(_bAdapterCore),
                startedAt: uint64(block.timestamp),
                evmBaseline: _bAdapterNative,
                lastSubmittedAt: 0,
                lastSubmittedL1Block: 0,
                lastSubmittedAmount: 0,
                resubmitted: false
            });
            _enqueue(Q_VAULT_SEND, amount_, tag, false);
            _openRecord(recordExpected);
            e.vaultAction = HyperCoreLib.encodeSpotSend(_ad, HYPE_TOKEN, amount_);
            e.newQueued = 1;
            started = true;
        }
        _opEnd(e);
    }

    /// @dev The operator's `finalize()`; returns the step the model predicted (also when refused: `Wait`).
    function _doFinalize() internal returns (IHyperCoreHypeBridgeAdapter.Step step) {
        return _finalizeAs(address(this));
    }

    /// @dev `finalize()` by `caller_`: the operator (this contract), or any address while a closing step is due.
    function _finalizeAs(address caller_) internal returns (IHyperCoreHypeBridgeAdapter.Step step) {
        _opBegin(OP_FINALIZE);
        Expected memory e;
        IHyperCoreHypeBridgeAdapter.Phase phase = _m.phase;
        step = _mNextStep();

        if (caller_ != address(this)) vm.prank(caller_);
        (bool ok, bytes memory ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.finalize, ()));
        if (phase == IHyperCoreHypeBridgeAdapter.Phase.Idle || step == IHyperCoreHypeBridgeAdapter.Step.Wait) {
            _expectRefusal(
                ok,
                ret,
                _err(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToDo.selector, phase),
                "finalize refused"
            );
            step = IHyperCoreHypeBridgeAdapter.Step.Wait;
        } else {
            _expectSuccess(ok, ret, "finalize");
            _eq(uint8(abi.decode(ret, (IHyperCoreHypeBridgeAdapter.Step))), uint8(step), "finalize step");
            _mApplyFinalize(step, phase, e);
        }
        _opEnd(e);
    }

    /// @dev A closing step is due: `finalize()` is open to anyone (it completes the transfer or moves its amount
    ///      toward the vault). A wait and a resubmission stay with the operator.
    function _mClosingStepDue() internal view returns (bool) {
        if (_m.phase == IHyperCoreHypeBridgeAdapter.Phase.Idle) return false;
        IHyperCoreHypeBridgeAdapter.Step step = _mNextStep();
        return step != IHyperCoreHypeBridgeAdapter.Step.Wait && step != IHyperCoreHypeBridgeAdapter.Step.Resubmit;
    }

    /// @dev Applies a successful `finalize()` with step `step_` in phase `phase_` to the model.
    function _mApplyFinalize(
        IHyperCoreHypeBridgeAdapter.Step step_,
        IHyperCoreHypeBridgeAdapter.Phase phase_,
        Expected memory e_
    ) internal {
        if (step_ == IHyperCoreHypeBridgeAdapter.Step.None) {
            _mComplete();
        } else if (step_ == IHyperCoreHypeBridgeAdapter.Step.ForwardToVault) {
            e_.adapterAction = _mSubmit(
                IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
                address(_vault),
                _m.amount,
                false
            );
        } else if (step_ == IHyperCoreHypeBridgeAdapter.Step.BridgeOut) {
            e_.adapterAction = _mSubmit(
                IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted,
                HYPE_SYSTEM,
                _m.amount,
                false
            );
        } else if (step_ == IHyperCoreHypeBridgeAdapter.Step.WrapAndPay) {
            e_.whypeToVault = _mWrapAndPay();
        } else {
            address destination = phase_ == IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted
                ? address(_vault)
                : HYPE_SYSTEM;
            e_.adapterAction = _mSubmit(phase_, destination, _mResubmitAmount(), true);
        }
        if (e_.adapterAction.length != 0) e_.newQueued = 1;
    }

    /// @dev The operator's `abandon()`; returns true when the transfer was abandoned.
    function _doAbandon() internal returns (bool abandoned) {
        _opBegin(OP_ABANDON);
        Expected memory e;
        IHyperCoreHypeBridgeAdapter.Phase phase = _m.phase;
        bytes memory refusal;
        bool awaitingCredit = phase == IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit ||
            phase == IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit;
        // a bridge-out whose delivery is lost is abandoned too, from the last action, never while the adapter holds
        // the amount natively
        uint256 amountWei = uint256(_m.amount) * WEI_PER_CORE_UNIT;
        uint256 notBefore = uint256(awaitingCredit ? _m.startedAt : _m.lastSubmittedAt) + _quietDelay;
        if (!awaitingCredit && phase != IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted) {
            refusal = _err(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonNotAllowed.selector, phase);
        } else if (!awaitingCredit && _bAdapterNative >= amountWei) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonDeliveryArrived.selector,
                _bAdapterNative,
                amountWei
            );
        } else if (block.timestamp < notBefore) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonTooEarly.selector,
                notBefore
            );
        } else if (_bAdapterCore >= _mThreshold()) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAbandonCreditArrived.selector,
                uint64(_bAdapterCore),
                _mThreshold()
            );
        }

        (bool ok, bytes memory ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.abandon, ()));
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "abandon refused");
        } else {
            _expectSuccess(ok, ret, "abandon");
            _xf[_mTag].abandoned = true;
            delete _m;
            _cov.abandons++;
            abandoned = true;
        }
        _opEnd(e);
    }

    /// @dev The operator's `sweepToVault()`; returns true when it swept.
    function _doSweepEvm() internal returns (bool swept) {
        _opBegin(OP_SWEEP_EVM);
        Expected memory e;
        uint256 total = _bAdapterNative + _bAdapterWhype;
        bytes memory refusal = _busyRefusal();
        if (refusal.length != 0) {
            _countRescueGate();
        } else if (total == 0) {
            refusal = _err(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToDo.selector,
                IHyperCoreHypeBridgeAdapter.Phase.Idle
            );
        }

        (bool ok, bytes memory ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.sweepToVault, ()));
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "sweep to the vault refused");
        } else {
            _expectSuccess(ok, ret, "sweep to the vault");
            _checkStartAllowedByRescue();
            swept = true;
            if (_m.phase != IHyperCoreHypeBridgeAdapter.Phase.Idle) _mComplete();
            _bVaultWhype += total;
            _lReceived += total;
            _attribute(0, total);
            _bAdapterNative = 0;
            _bAdapterWhype = 0;
            e.whypeToVault = total;
            _cov.evmSweeps++;
        }
        _opEnd(e);
    }

    /// @dev The operator's `sweepCoreToVault(amount_)`; returns true when the sweep started.
    function _doSweepCore(uint64 amount_) internal returns (bool started) {
        _opBegin(OP_SWEEP_CORE);
        Expected memory e;
        bytes memory refusal;
        if (amount_ < MIN_AMOUNT) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterAmountBelowMinimum.selector,
                amount_,
                MIN_AMOUNT
            );
        } else if (!_mIdle()) {
            refusal = _busyRefusal();
            _countRescueGate();
        } else if (amount_ > _bAdapterCore) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterSweepExceedsBalance.selector,
                amount_,
                uint64(_bAdapterCore)
            );
        }
        bool unresolvedBefore = _ownActionUnresolved();

        (bool ok, bytes memory ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.sweepCoreToVault, (amount_)));
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "Core sweep refused");
        } else {
            _expectSuccess(ok, ret, "Core sweep");
            _check(!unresolvedBefore, "exclusion: a sweep while an own action of the adapter is unresolved");
            _checkStartAllowedByRescue();
            _mStart(X_CORE_SWEEP);
            _m = IHyperCoreHypeBridgeAdapter.TransferState({
                phase: IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
                amount: amount_,
                coreBaseline: uint64(_bAdapterCore - amount_),
                startedAt: uint64(block.timestamp),
                evmBaseline: 0,
                lastSubmittedAt: 0,
                lastSubmittedL1Block: 0,
                lastSubmittedAmount: 0,
                resubmitted: false
            });
            e.adapterAction = _mSubmit(
                IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted,
                address(_vault),
                amount_,
                false
            );
            e.newQueued = 1;
            started = true;
        }
        _opEnd(e);
    }

    /// @dev One simulator block: HyperCore applies every queued action, in queue order.
    function _doBlock() internal {
        _opBegin(OP_BLOCK);
        Expected memory e;
        _applyQueue();
        _opEnd(e);
    }

    /// @dev Time and block number move forward without HyperCore processing the queue.
    function _doHold(uint256 seconds_, uint256 blocks_) internal {
        _opBegin(OP_HOLD);
        Expected memory e;
        if (seconds_ >= _retryDelay && blocks_ > 0 && _queue.length > 0) _cov.heldPastRetry++;
        if (blocks_ > 0 && _queuedCoreRescue()) _cov.rescue.heldCoreRescues++;
        vm.warp(block.timestamp + seconds_);
        vm.roll(block.number + blocks_);
        _opEnd(e);
    }

    /// @dev HyperCore processes the queue, then time passes with one more block.
    function _doTime(uint256 seconds_) internal {
        _opBegin(OP_TIME);
        Expected memory e;
        if (_queue.length > 0) _applyQueue();
        vm.warp(block.timestamp + seconds_);
        vm.roll(block.number + 1);
        _opEnd(e);
    }

    /// @dev A donor sends `amount_` HyperCore HYPE to the adapter's HyperCore account (a queued action).
    function _doTopUpCore(uint64 amount_) internal {
        _opBegin(OP_TOP_UP_CORE);
        Expected memory e;
        vm.prank(_donor);
        CoreWriterSim(CORE_WRITER_ADDRESS).sendRawAction(HyperCoreLib.encodeSpotSend(_ad, HYPE_TOKEN, amount_));
        _enqueue(Q_DONOR_SEND, amount_, 0, false);
        e.donorActions = 1;
        e.newQueued = 1;
        _cov.topUps++;
        _opEnd(e);
    }

    /// @dev A donor sends `amountWei_` native HYPE to the adapter.
    function _doTopUpNative(uint256 amountWei_) internal {
        _opBegin(OP_TOP_UP_NATIVE);
        Expected memory e;
        uint256 donorBefore = _donor.balance;
        vm.prank(_donor);
        (bool ok, bytes memory ret) = _ad.call{value: amountWei_}("");
        _expectSuccess(ok, ret, "native top-up");
        _eq(_donor.balance, donorBefore - amountWei_, "the donor paid the native top-up");
        _bAdapterNative += amountWei_;
        _lDonated += amountWei_;
        _cov.topUps++;
        _opEnd(e);
    }

    /// @dev A donor wraps `amountWei_` and sends the WHYPE to the adapter.
    function _doTopUpWhype(uint256 amountWei_) internal {
        _opBegin(OP_TOP_UP_WHYPE);
        Expected memory e;
        vm.startPrank(_donor);
        _whype.deposit{value: amountWei_}();
        _whype.transfer(_ad, amountWei_);
        vm.stopPrank();
        _bAdapterWhype += amountWei_;
        _lDonated += amountWei_;
        _cov.topUps++;
        _opEnd(e);
    }

    /// @dev HyperCore silently drops the queued action at `index_` (no-op when the index is out of range).
    function _doReject(uint256 index_) internal {
        _opBegin(OP_REJECT);
        Expected memory e;
        if (index_ < _queue.length) {
            _dropQueued(index_);
            _cov.rejections++;
        }
        _opEnd(e);
    }

    /// @dev A caller without the right calls a state-changing function of the adapter and is refused with its own
    ///      address in the error; neither the transfer state nor the rescue state changes. Functions 0 to 3
    ///      (`finalize`, `abandon`, both sweeps) are called by an address without the operator role, the owners and the
    ///      GUARDIAN included; 4 and 5 (the starts) by anyone but the vault; 6 to 9 (`requestRescue`, `cancelRescue`,
    ///      `rescueToVault`, `rescueCoreToVault`) by an address that is not an owner, the operator and a former owner
    ///      included (the GUARDIAN only for the three it may not call).
    function _doForeign(uint256 who_, uint256 function_) internal {
        // a closing step of `finalize()` is open to anyone: the foreign caller moves the transfer forward
        if (function_ == 0 && _mClosingStepDue()) {
            _finalizeAs(_nonOperator(who_));
            _cov.foreignCalls++;
            return;
        }
        _opBegin(OP_FOREIGN);
        Expected memory e;
        address caller;
        bytes memory data;
        bytes4 refusal = IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOperator.selector;
        if (function_ < 6) {
            caller = _nonOperator(who_);
            if (function_ < 4 && (_ownerNow(caller) || caller == _guardian)) _cov.rescue.crossRoleCalls++;
        } else {
            caller = _nonOwner(who_, function_ == 7);
            refusal = function_ == 7
                ? IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwnerOrGuardian.selector
                : IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector;
            if (caller == address(this)) _cov.rescue.crossRoleCalls++;
        }
        if (function_ == 0) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.finalize, ());
        } else if (function_ == 1) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.abandon, ());
        } else if (function_ == 2) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.sweepToVault, ());
        } else if (function_ == 3) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.sweepCoreToVault, (MIN_AMOUNT));
        } else if (function_ == 4) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.startToCore, (MIN_AMOUNT));
            refusal = IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotVault.selector;
        } else if (function_ == 5) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.startToEvm, (MIN_AMOUNT));
            refusal = IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotVault.selector;
        } else if (function_ == 6) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.requestRescue, ());
        } else if (function_ == 7) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.cancelRescue, ());
        } else if (function_ == 8) {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.rescueToVault, (address(_whype)));
        } else {
            data = abi.encodeCall(IHyperCoreHypeBridgeAdapter.rescueCoreToVault, (HYPE_TOKEN, MIN_AMOUNT));
        }
        bytes memory stateBefore = abi.encode(
            IHyperCoreHypeBridgeAdapter(_ad).getTransfer(),
            IHyperCoreHypeBridgeAdapter(_ad).getRescueState()
        );

        vm.prank(caller);
        (bool ok, bytes memory ret) = _ad.call(data);
        _expectRefusal(ok, ret, abi.encodeWithSelector(refusal, caller), "foreign caller refused");
        _eqBytes(
            abi.encode(
                IHyperCoreHypeBridgeAdapter(_ad).getTransfer(),
                IHyperCoreHypeBridgeAdapter(_ad).getRescueState()
            ),
            stateBefore,
            "foreign callers: the adapter state is unchanged"
        );
        _cov.foreignCalls++;
        _opEnd(e);
    }

    /// @dev An address without the operator role: four without any role on the adapter (`who_` 0 to 3), the two
    ///      owners (a former owner included) and the GUARDIAN (4 to 7).
    function _nonOperator(uint256 who_) internal view returns (address) {
        address[8] memory callers = [
            _nonWhitelistedUser,
            _atomist,
            _fuseManager,
            _user,
            _owner,
            _owner2,
            _guardian,
            _owner
        ];
        return callers[who_ % callers.length];
    }

    /// @dev An address that is not an owner: four without any role on the adapter (`who_` 0 to 3), then the operator
    ///      (this contract), the GUARDIAN unless `cancel_`, and the former owner when one of the two owners has lost
    ///      the role (4 to 7, the operator filling the free places).
    function _nonOwner(uint256 who_, bool cancel_) internal view returns (address) {
        address[8] memory callers = [
            _nonWhitelistedUser,
            _atomist,
            _fuseManager,
            _user,
            address(this),
            cancel_ ? address(this) : _guardian,
            address(this),
            address(this)
        ];
        if (!_ownerHolds) {
            callers[6] = _owner;
        } else if (!_owner2Holds) {
            callers[6] = _owner2;
        }
        return callers[who_ % callers.length];
    }

    /// @dev Direct start attempts by the vault while the model says the adapter is busy.
    function _doProbe() internal {
        _opBegin(OP_PROBE);
        Expected memory e;
        if (!_mIdle()) {
            _probeDirectStarts();
            _cov.probes++;
        }
        _opEnd(e);
    }

    /// @dev Both start functions called by the vault itself must refuse and take no snapshot, whatever the vault's
    ///      pending record says: with the retired error after the first HyperCore rescue, with the open-request error
    ///      while a rescue request is open, otherwise with the adapter's busy error.
    function _probeDirectStarts() internal {
        bytes memory busy = _busyRefusal();
        _countRescueGate();
        vm.prank(address(_vault));
        (bool ok, bytes memory ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.startToEvm, (MIN_AMOUNT)));
        _expectRefusal(ok, ret, busy, "exclusion: a direct start to HyperEVM while busy");
        vm.prank(address(_vault));
        (ok, ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.startToCore, (MIN_AMOUNT)));
        _expectRefusal(ok, ret, busy, "exclusion: a direct start to HyperCore while busy");
    }

    // ------------------------------------------------------------------
    // rescue steps
    // ------------------------------------------------------------------

    /// @dev `requestRescue()` by `caller_`; returns true when the request was recorded.
    function _doRequestRescue(address caller_) internal returns (bool requested) {
        _opBegin(OP_RESCUE_REQUEST);
        Expected memory e;
        bytes memory refusal;
        if (!_ownerNow(caller_)) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector,
                caller_
            );
        } else if (_rq.requestedBy != address(0) && _ownerNow(_rq.requestedBy)) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueAlreadyRequested.selector,
                _rq.requestedBy,
                _rq.executableAt
            );
        }
        bytes memory transferBefore = abi.encode(IHyperCoreHypeBridgeAdapter(_ad).getTransfer());

        vm.prank(caller_);
        (bool ok, bytes memory ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.requestRescue, ()));
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "rescue request refused");
            _cov.rescue.refusedRescueCalls++;
        } else {
            _expectSuccess(ok, ret, "rescue request");
            // a request whose requester lost the owner role is replaced, with the full delay
            if (_rq.requestedBy != address(0)) _cov.rescue.requestsReplaced++;
            _rq.requestedBy = caller_;
            _rq.executableAt = uint64(block.timestamp + RESCUE_DELAY);
            _cov.rescue.requests++;
            requested = true;
        }
        _checkTransferUnchangedByRescue(transferBefore);
        _opEnd(e);
    }

    /// @dev `cancelRescue()` by `caller_`; returns true when the request was cleared.
    function _doCancelRescue(address caller_) internal returns (bool cancelled) {
        _opBegin(OP_RESCUE_CANCEL);
        Expected memory e;
        bytes memory refusal;
        if (!_ownerNow(caller_) && caller_ != _guardian) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwnerOrGuardian.selector,
                caller_
            );
        } else if (_rq.requestedBy == address(0)) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector
            );
        }
        bytes memory transferBefore = abi.encode(IHyperCoreHypeBridgeAdapter(_ad).getTransfer());

        vm.prank(caller_);
        (bool ok, bytes memory ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.cancelRescue, ()));
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "rescue cancel refused");
            _cov.rescue.refusedRescueCalls++;
        } else {
            _expectSuccess(ok, ret, "rescue cancel");
            // the retired flag stays
            _rq.requestedBy = address(0);
            _rq.executableAt = 0;
            _cancelSeen = true;
            _cov.rescue.cancels++;
            if (_rq.retired) _cov.rescue.cancelsAfterRetired++;
            cancelled = true;
        }
        _checkTransferUnchangedByRescue(transferBefore);
        _opEnd(e);
    }

    /// @dev `rescueToVault(token_)` by `caller_`; returns true when the token reached the vault. WHYPE takes the
    ///      native HYPE with it; the callback token calls back into the adapter from its transfer.
    function _doRescueToVault(address caller_, address token_) internal returns (bool rescued) {
        _opBegin(OP_RESCUE_EVM);
        Expected memory e;
        bool isWhype = token_ == address(_whype);
        bytes memory refusal = _rescueRefusal(caller_);
        uint256 amount;
        if (refusal.length == 0) {
            amount = isWhype ? _bAdapterWhype + _bAdapterNative : _bAdapterToken;
            if (amount == 0) {
                refusal = abi.encodeWithSelector(
                    IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToRescue.selector
                );
            }
        }
        bool transferOpen = _m.phase != IHyperCoreHypeBridgeAdapter.Phase.Idle;
        uint256 callbacksBefore = _token.callbackRuns();
        bytes memory transferBefore = abi.encode(IHyperCoreHypeBridgeAdapter(_ad).getTransfer());
        // the callback token calls `finalize()` from its transfer: a closing step due then goes through
        bool closing = !isWhype && refusal.length == 0 && _mClosingStepDue();
        IHyperCoreHypeBridgeAdapter.Phase phaseBefore = _m.phase;
        IHyperCoreHypeBridgeAdapter.Step closingStep = _mNextStep();

        vm.prank(caller_);
        (bool ok, bytes memory ret) = _ad.call(abi.encodeCall(IHyperCoreHypeBridgeAdapter.rescueToVault, (token_)));
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "EVM rescue refused");
            _cov.rescue.refusedRescueCalls++;
        } else {
            _expectSuccess(ok, ret, "EVM rescue");
            if (isWhype) {
                _bAdapterNative = 0;
                _bAdapterWhype = 0;
                _bVaultWhype += amount;
                _lRescued += amount;
                _attribute(0, amount);
                e.whypeToVault = amount;
                _cov.rescue.evmRescues++;
            } else {
                _bAdapterToken = 0;
                _bVaultToken += amount;
                _lRescuedToken += amount;
                e.tokenToVault = amount;
                if (closing) _mApplyFinalize(closingStep, phaseBefore, e);
                _checkCallbacks(callbacksBefore, closing, closingStep);
                _cov.rescue.callbackRescues++;
            }
            if (transferOpen) _cov.rescue.rescuesDuringTransfer++;
            rescued = true;
        }
        if (!(closing && rescued)) _checkTransferUnchangedByRescue(transferBefore);
        _opEnd(e);
    }

    /// @dev `rescueCoreToVault(tokenIndex_, amount_)` by `caller_`; returns true when the action was sent. The first
    ///      one retires the adapter. HyperCore applies the action with the next block, against the balance then.
    function _doRescueCore(address caller_, uint64 tokenIndex_, uint64 amount_) internal returns (bool sent) {
        _opBegin(OP_RESCUE_CORE);
        Expected memory e;
        bytes memory refusal = _rescueRefusal(caller_);
        if (refusal.length == 0 && amount_ == 0) {
            refusal = abi.encodeWithSelector(
                IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterNothingToRescue.selector
            );
        }
        bool transferOpen = _m.phase != IHyperCoreHypeBridgeAdapter.Phase.Idle;
        bytes memory transferBefore = abi.encode(IHyperCoreHypeBridgeAdapter(_ad).getTransfer());

        vm.prank(caller_);
        (bool ok, bytes memory ret) = _ad.call(
            abi.encodeCall(IHyperCoreHypeBridgeAdapter.rescueCoreToVault, (tokenIndex_, amount_))
        );
        if (refusal.length != 0) {
            _expectRefusal(ok, ret, refusal, "HyperCore rescue refused");
            _cov.rescue.refusedRescueCalls++;
        } else {
            _expectSuccess(ok, ret, "HyperCore rescue");
            e.retiredEvents = _rq.retired ? 0 : 1;
            _rq.retired = true;
            _enqueue(tokenIndex_ == HYPE_TOKEN ? Q_RESCUE_HYPE : Q_RESCUE_USDC, amount_, 0, false);
            e.adapterAction = HyperCoreLib.encodeSpotSend(address(_vault), tokenIndex_, amount_);
            e.newQueued = 1;
            _cov.rescue.coreRescues++;
            if (transferOpen) _cov.rescue.rescuesDuringTransfer++;
            sent = true;
        }
        _checkTransferUnchangedByRescue(transferBefore);
        _opEnd(e);
    }

    /// @dev HyperCore processes the queue, then time moves to the executable second of the open request (7 days
    ///      when no request is open or it is already executable), with one more block.
    function _doRescueWarp() internal {
        _opBegin(OP_RESCUE_WARP);
        Expected memory e;
        if (_queue.length > 0) _applyQueue();
        uint256 target = _rq.requestedBy != address(0) && _rq.executableAt > block.timestamp
            ? _rq.executableAt
            : block.timestamp + RESCUE_DELAY;
        vm.warp(target);
        vm.roll(block.number + 1);
        _cov.rescue.warps++;
        _opEnd(e);
    }

    /// @dev Owner change on the vault's access manager: with one owner the other address is granted the role by it;
    ///      with two, one of them revokes the role of the other (`_owner` when `dropFirst_`). The adapter's rescue
    ///      state does not change.
    function _doOwnerChange(bool dropFirst_) internal {
        _opBegin(OP_OWNER_CHANGE);
        Expected memory e;
        if (_ownerHolds && _owner2Holds) {
            bool dropFirst = dropFirst_;
            vm.prank(dropFirst ? _owner2 : _owner);
            _accessManager.revokeRole(Roles.OWNER_ROLE, dropFirst ? _owner : _owner2);
            if (dropFirst) _ownerHolds = false;
            else _owner2Holds = false;
        } else {
            vm.prank(_ownerHolds ? _owner : _owner2);
            _accessManager.grantRole(Roles.OWNER_ROLE, _ownerHolds ? _owner2 : _owner, 0);
            if (_ownerHolds) _owner2Holds = true;
            else _ownerHolds = true;
        }
        (bool first, ) = _accessManager.hasRole(Roles.OWNER_ROLE, _owner);
        (bool second, ) = _accessManager.hasRole(Roles.OWNER_ROLE, _owner2);
        _check(first == _ownerHolds && second == _owner2Holds, "owner change: the access manager holds the model");
        _cov.rescue.ownerChanges++;
        _opEnd(e);
    }

    /// @dev A donor sends `amount_` of the callback token to the adapter.
    function _doTopUpToken(uint256 amount_) internal {
        _opBegin(OP_TOP_UP_TOKEN);
        Expected memory e;
        _token.mint(_donor, amount_);
        vm.prank(_donor);
        _token.transfer(_ad, amount_);
        _bAdapterToken += amount_;
        _lDonatedToken += amount_;
        _cov.topUps++;
        _opEnd(e);
    }

    /// @dev Refusal of `rescueToVault` and `rescueCoreToVault` by `caller_`, in the adapter's order: not an owner, no
    ///      request, not the requester, before the executable second; empty when the call may go through.
    function _rescueRefusal(address caller_) internal view returns (bytes memory) {
        if (!_ownerNow(caller_)) {
            return
                abi.encodeWithSelector(
                    IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector,
                    caller_
                );
        }
        if (_rq.requestedBy == address(0)) {
            return
                abi.encodeWithSelector(
                    IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueNotRequested.selector
                );
        }
        if (caller_ != _rq.requestedBy) {
            return
                abi.encodeWithSelector(
                    IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotRescueRequester.selector,
                    caller_,
                    _rq.requestedBy
                );
        }
        if (block.timestamp < _rq.executableAt) {
            return
                abi.encodeWithSelector(
                    IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueTooEarly.selector,
                    uint256(_rq.executableAt)
                );
        }
        return "";
    }

    /// @dev Rescue and the transfer: a rescue function leaves `getTransfer()` exactly as it was.
    function _checkTransferUnchangedByRescue(bytes memory transferBefore_) internal view {
        _eqBytes(
            abi.encode(IHyperCoreHypeBridgeAdapter(_ad).getTransfer()),
            transferBefore_,
            "rescue and the transfer: a rescue function changed the transfer state"
        );
    }

    /// @dev The callback token ran its callback once inside the rescue, and the adapter refused every call of it with
    ///      the token's own address: the operator functions as a non-operator, the owner functions as a non-owner.
    ///      The one exception is `finalize()` while a closing step is due: it is open to anyone and returns that step.
    function _checkCallbacks(
        uint256 runsBefore_,
        bool closing_,
        IHyperCoreHypeBridgeAdapter.Step closingStep_
    ) internal view {
        _eq(_token.callbackRuns(), runsBefore_ + 1, "rescue and the transfer: the called token ran its callback");
        (bool[] memory ok, bytes[] memory returned) = _token.lastResults();
        _eq(ok.length, 8, "rescue and the transfer: every callback call was made");
        address token = address(_token);
        for (uint256 i; i < ok.length; ++i) {
            if (i == 0 && closing_) {
                _check(ok[0], "rescue and the transfer: the closing step of the called token was refused");
                _eq(
                    uint8(abi.decode(returned[0], (IHyperCoreHypeBridgeAdapter.Step))),
                    uint8(closingStep_),
                    "rescue and the transfer: closing step of the called token"
                );
                continue;
            }
            _check(!ok[i], "rescue and the transfer: a callback of the called token went through");
            bytes4 selector = i < 4
                ? IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOperator.selector
                : i == 5
                    ? IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwnerOrGuardian.selector
                    : IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterCallerNotOwner.selector;
            _eqBytes(returned[i], abi.encodeWithSelector(selector, token), "rescue and the transfer: callback refusal");
        }
    }

    /// @dev Starts and sweeps: none while a rescue request is open, none ever after the first HyperCore rescue.
    function _checkStartAllowedByRescue() internal view {
        _check(_rq.requestedBy == address(0), "rescue request: a start or a sweep while a request is open");
        _check(!_rq.retired, "retirement: a start or a sweep after the first HyperCore rescue");
    }

    /// @dev Counts a refusal caused by the rescue state (the open request or the retirement).
    function _countRescueGate() internal {
        if (_rq.retired) {
            _cov.rescue.refusedAfterRetired++;
            if (_rq.requestedBy == address(0)) _cov.rescue.refusedRetiredWithoutRequest++;
        } else if (_rq.requestedBy != address(0)) {
            _cov.rescue.refusedWhileRequested++;
        }
    }

    function _rescueGateClosed() internal view returns (bool) {
        return _rq.retired || _rq.requestedBy != address(0);
    }

    function _ownerNow(address account_) internal view returns (bool) {
        if (account_ == _owner) return _ownerHolds;
        if (account_ == _owner2) return _owner2Holds;
        return false;
    }

    function _queuedCoreRescue() internal view returns (bool) {
        for (uint256 i; i < _queue.length; ++i) {
            if ((_queue[i].kind == Q_RESCUE_HYPE || _queue[i].kind == Q_RESCUE_USDC) && !_queue[i].rejected) {
                return true;
            }
        }
        return false;
    }

    // ------------------------------------------------------------------
    // reference model of the adapter
    // ------------------------------------------------------------------

    function _mThreshold() internal view returns (uint256) {
        return uint256(_m.coreBaseline) + _m.amount;
    }

    function _mQuietPassed() internal view returns (bool) {
        return !_m.resubmitted || block.timestamp >= uint256(_m.lastSubmittedAt) + _quietDelay;
    }

    /// @dev Resolved: the phase is `ToCoreSubmitted` or `ToEvmPaid`, the HyperCore balance shows the debit of the last
    ///      own action and, after a resubmission, the quiet delay has passed.
    function _mResolved() internal view returns (bool) {
        return
            (_m.phase == IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted ||
                _m.phase == IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid) &&
            _bAdapterCore < _mThreshold() &&
            _mQuietPassed();
    }

    /// @dev The transfer state alone lets a start through (no transfer, or a resolved one).
    function _mFree() internal view returns (bool) {
        return _m.phase == IHyperCoreHypeBridgeAdapter.Phase.Idle || _mResolved();
    }

    /// @dev `isIdle()`: free, no rescue request open and not retired.
    function _mIdle() internal view returns (bool) {
        return !_rescueGateClosed() && _mFree();
    }

    /// @dev Revert data of the adapter's busy check of a start or a sweep (retired, then an open request, then an
    ///      unresolved transfer); empty when it lets the call through.
    function _busyRefusal() internal view returns (bytes memory) {
        if (_rq.retired) {
            return abi.encodeWithSelector(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterIsRetired.selector);
        }
        if (_rq.requestedBy != address(0)) {
            return
                abi.encodeWithSelector(
                    IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterRescueRequestOpen.selector,
                    _rq.executableAt
                );
        }
        if (!_mFree()) return _err(IHyperCoreHypeBridgeAdapter.HyperCoreHypeBridgeAdapterBusy.selector, _m.phase);
        return "";
    }

    /// @dev The documented step rules of `finalize()`, evaluated on the ledger balances.
    function _mNextStep() internal view returns (IHyperCoreHypeBridgeAdapter.Step) {
        IHyperCoreHypeBridgeAdapter.Phase phase = _m.phase;
        if (phase == IHyperCoreHypeBridgeAdapter.Phase.Idle) return IHyperCoreHypeBridgeAdapter.Step.None;
        bool holdsAmount = _bAdapterCore >= _mThreshold();
        if (phase == IHyperCoreHypeBridgeAdapter.Phase.ToCoreAwaitingCredit) {
            return
                holdsAmount ? IHyperCoreHypeBridgeAdapter.Step.ForwardToVault : IHyperCoreHypeBridgeAdapter.Step.Wait;
        }
        if (phase == IHyperCoreHypeBridgeAdapter.Phase.ToEvmAwaitingCredit) {
            return holdsAmount ? IHyperCoreHypeBridgeAdapter.Step.BridgeOut : IHyperCoreHypeBridgeAdapter.Step.Wait;
        }
        if (
            phase == IHyperCoreHypeBridgeAdapter.Phase.ToEvmSubmitted &&
            _bAdapterNative >= _m.evmBaseline + uint256(_m.amount) * WEI_PER_CORE_UNIT
        ) {
            return IHyperCoreHypeBridgeAdapter.Step.WrapAndPay;
        }
        if (holdsAmount) {
            bool allowed = block.timestamp >= uint256(_m.lastSubmittedAt) + _retryDelay &&
                block.number > _m.lastSubmittedL1Block;
            return allowed ? IHyperCoreHypeBridgeAdapter.Step.Resubmit : IHyperCoreHypeBridgeAdapter.Step.Wait;
        }
        return _mResolved() ? IHyperCoreHypeBridgeAdapter.Step.None : IHyperCoreHypeBridgeAdapter.Step.Wait;
    }

    /// @dev `max(a, total - a + 1)`: the earlier and the new action cannot both fit in the balance.
    function _mResubmitAmount() internal view returns (uint64) {
        uint64 exclusive = uint64(_bAdapterCore) - _m.amount + 1;
        return exclusive > _m.amount ? exclusive : _m.amount;
    }

    /// @dev Records the completion of a resolved transfer (lazily, as the adapter does) and opens a new ledger entry.
    function _mStart(uint8 kind_) internal returns (uint256 tag) {
        if (_m.phase != IHyperCoreHypeBridgeAdapter.Phase.Idle) _mComplete();
        tag = ++_xfCount;
        _xf[tag].kind = kind_;
        _mTag = tag;
        _cov.starts++;
        if (_cancelSeen && kind_ != X_CORE_SWEEP) _cov.rescue.startsAfterCancel++;
    }

    /// @dev Records the completion. A forward to the vault's HyperCore account (not a sweep) adds its amount to the
    ///      delivered counter, unless the adapter is retired.
    function _mComplete() internal {
        uint8 kind = _xf[_mTag].kind;
        if (kind == X_TO_CORE) {
            _cov.completedToCore++;
            if (_m.phase == IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted && !_rq.retired) {
                _bookDelivery(uint256(_m.amount) * WEI_PER_CORE_UNIT);
            }
        } else if (kind == X_TO_EVM) {
            _cov.completedToEvm++;
        } else {
            _cov.completedSweeps++;
        }
        delete _m;
    }

    function _bookDelivery(uint256 amountWei_) internal {
        _lDelivered += amountWei_;
        _cov.deliveries++;
    }

    /// @dev The adapter's `balanceOf(vault)` from the model: the booked deliveries plus the amount of an open forward
    ///      (not a sweep, adapter not retired) whose debit is visible on the ledger, without waiting for the quiet delay.
    function _mDeliveredView() internal view returns (uint256 delivered) {
        delivered = _lDelivered;
        if (
            _m.phase == IHyperCoreHypeBridgeAdapter.Phase.ToCoreSubmitted &&
            !_mSweepOpen() &&
            !_rq.retired &&
            _bAdapterCore < _mThreshold()
        ) {
            delivered += uint256(_m.amount) * WEI_PER_CORE_UNIT;
        }
    }

    /// @dev The open transfer is a Core sweep (the adapter's sweep marker).
    function _mSweepOpen() internal view returns (bool) {
        return _m.phase != IHyperCoreHypeBridgeAdapter.Phase.Idle && _xf[_mTag].kind == X_CORE_SWEEP;
    }

    /// @dev Records an own action of the adapter in the model and the queue; returns its expected bytes.
    function _mSubmit(
        IHyperCoreHypeBridgeAdapter.Phase phase_,
        address destination_,
        uint64 amount_,
        bool resubmission_
    ) internal returns (bytes memory) {
        _m.phase = phase_;
        _m.lastSubmittedAt = uint64(block.timestamp);
        _m.lastSubmittedL1Block = uint64(block.number);
        _m.lastSubmittedAmount = amount_;
        if (resubmission_) _m.resubmitted = true;

        TransferLedger storage t = _xf[_mTag];
        t.sentOwn++;
        t.queuedOwn++;
        t.lastOwnAt = uint64(block.timestamp);
        if (resubmission_) {
            t.resubmitted = true;
            _cov.resubmissions++;
        }
        _enqueue(destination_ == HYPE_SYSTEM ? Q_ADAPTER_TO_EVM : Q_ADAPTER_TO_VAULT, amount_, _mTag, resubmission_);
        return HyperCoreLib.encodeSpotSend(destination_, HYPE_TOKEN, amount_);
    }

    /// @dev Pays exactly the amount in WHYPE; returns the payout in wei.
    function _mWrapAndPay() internal returns (uint256 amountWei) {
        amountWei = uint256(_m.amount) * WEI_PER_CORE_UNIT;
        _bAdapterNative -= amountWei;
        _bVaultWhype += amountWei;
        _lReceived += amountWei;
        _attribute(_mTag, amountWei);
        _xf[_mTag].payouts++;
        // the payout is a delivery, also after retirement
        _bookDelivery(amountWei);
        _m.phase = IHyperCoreHypeBridgeAdapter.Phase.ToEvmPaid;
        if (_mResolved()) _mComplete();
    }

    // ------------------------------------------------------------------
    // HyperCore queue and the vault record
    // ------------------------------------------------------------------

    function _enqueue(uint8 kind_, uint256 amount_, uint256 tag_, bool resubmission_) internal {
        uint256 sequence = _seqBefore + _queuedThisOp;
        _queue.push(
            QueuedAction({
                id: (block.timestamp << 128) | sequence,
                kind: kind_,
                amount: amount_,
                tag: tag_,
                resubmission: resubmission_,
                rejected: false,
                enqueuedAt: uint64(block.timestamp)
            })
        );
        _queuedThisOp++;
    }

    /// @dev Replays the queue on the ledger in queue order, then lets the simulator run the block.
    function _applyQueue() internal {
        for (uint256 i; i < _queue.length; ++i) {
            QueuedAction memory q = _queue[i];
            if (q.kind == Q_NATIVE_CREDIT) {
                _lInFlight -= q.amount;
                if (q.rejected) {
                    _lLost += q.amount;
                    _xf[q.tag].lost += q.amount;
                } else {
                    _bAdapterCore += q.amount / WEI_PER_CORE_UNIT;
                }
            } else if (q.kind == Q_VAULT_SEND) {
                if (!q.rejected && _bVaultCore >= q.amount) {
                    _bVaultCore -= q.amount;
                    _bAdapterCore += q.amount;
                    _lSent += q.amount * WEI_PER_CORE_UNIT;
                    _xf[q.tag].sent += q.amount * WEI_PER_CORE_UNIT;
                }
            } else if (q.kind == Q_DONOR_SEND) {
                if (!q.rejected) {
                    _bAdapterCore += q.amount;
                    _lDonated += q.amount * WEI_PER_CORE_UNIT;
                    _flagTopUpWhileOpen();
                }
            } else if (q.kind == Q_RESCUE_HYPE || q.kind == Q_RESCUE_USDC) {
                _applyCoreRescue(q);
            } else {
                _applyOwnAction(q);
            }
        }
        delete _queue;
        CoreSimulatorLib.nextBlock();
    }

    function _applyOwnAction(QueuedAction memory q_) internal {
        TransferLedger storage t = _xf[q_.tag];
        t.queuedOwn--;
        uint256 cost = q_.amount + (q_.kind == Q_ADAPTER_TO_EVM ? _fee : 0);
        if (q_.rejected) return;
        if (_bAdapterCore < cost) {
            _cov.failedOwnActions++;
            return;
        }
        _bAdapterCore -= cost;
        t.executedOwn++;
        if (q_.kind == Q_ADAPTER_TO_VAULT) {
            _bVaultCore += q_.amount;
            _lReceived += q_.amount * WEI_PER_CORE_UNIT;
            _attribute(q_.tag, q_.amount * WEI_PER_CORE_UNIT);
        } else {
            _lFees += _fee * WEI_PER_CORE_UNIT;
            _bAdapterNative += q_.amount * WEI_PER_CORE_UNIT;
        }
    }

    /// @dev A HyperCore rescue applied by HyperCore: the amount moves from the adapter's HyperCore account to the
    ///      vault's, or the action is dropped when the balance then is short (as a rejected action, without a trace).
    function _applyCoreRescue(QueuedAction memory q_) internal {
        if (q_.rejected) return;
        if (q_.kind == Q_RESCUE_HYPE) {
            if (_bAdapterCore < q_.amount) return;
            _bAdapterCore -= q_.amount;
            _bVaultCore += q_.amount;
            uint256 amountWei = q_.amount * WEI_PER_CORE_UNIT;
            _lRescued += amountWei;
            _attribute(0, amountWei);
        } else {
            if (_bAdapterUsdc < q_.amount) return;
            _bAdapterUsdc -= q_.amount;
            _bVaultUsdc += q_.amount;
            _lRescuedUsdc += q_.amount;
        }
        _cov.rescue.coreRescuesApplied++;
    }

    /// @dev A HyperCore top-up that lands while the latest transfer is open can fund a queued resubmission next to
    ///      the original action, or mask the visible debit so that the adapter resubmits (both documented: the sender
    ///      of the top-up pays, the vault gains); the single-payout property is then not asserted for that transfer.
    function _flagTopUpWhileOpen() internal {
        if (_xfCount == 0 || _mTag != _xfCount || _m.phase == IHyperCoreHypeBridgeAdapter.Phase.Idle) return;
        _xf[_xfCount].toppedUpWhileOpen = true;
    }

    /// @dev Replaces the selector of the queued call at `index_` in the CoreWriter's storage, so HyperCore drops the
    ///      action. Checks the slot layout (timestamp, long bytes, expected selector) before writing.
    function _dropQueued(uint256 index_) internal {
        QueuedAction storage q = _queue[index_];
        bytes32 base = keccak256(abi.encode(q.id, CORE_WRITER_ACTIONS_SLOT));
        _eq(uint256(vm.load(CORE_WRITER_ADDRESS, base)), q.enqueuedAt, "queue layout: action timestamp");
        bytes32 dataSlot = bytes32(uint256(base) + 1);
        _check(uint256(vm.load(CORE_WRITER_ADDRESS, dataSlot)) & 1 == 1, "queue layout: action data");
        bytes32 contentSlot = keccak256(abi.encode(dataSlot));
        bytes32 word = vm.load(CORE_WRITER_ADDRESS, contentSlot);
        bytes4 selector = q.kind == Q_NATIVE_CREDIT
            ? CoreExecution.executeNativeTransfer.selector
            : HyperCore.executeRawAction.selector;
        _check(bytes4(word) == selector, "queue layout: action selector");
        vm.store(
            CORE_WRITER_ADDRESS,
            contentSlot,
            (word & bytes32(uint256(type(uint224).max))) | bytes32(DROPPED_SELECTOR)
        );
        q.rejected = true;
    }

    /// @dev Opens the record of a transfer; `expected_` is the adapter's delivered counter before the start plus the
    ///      amount in wei, in both directions.
    function _openRecord(uint256 expected_) internal {
        uint64 pendingUntil = uint64(block.timestamp) + RECORD_WINDOW_SECONDS;
        _rec = VaultRecord({
            open: true,
            pendingUntil: pendingUntil,
            enqueuedBlock: uint64(block.number),
            timeoutAt: pendingUntil + RECORD_TIMEOUT_SECONDS,
            expected: expected_
        });
    }

    /// @dev Whether the pending hook clears the vault's record at the next `execute`: after the window and a later
    ///      block, only at the timeout or when the adapter's delivery (the model's view of `balanceOf(vault)`)
    ///      reaches the expected value. The vault's own HyperCore HYPE and WHYPE balances play no part: a sweep, a
    ///      rescue, a donation or a credit from elsewhere does not settle the record.
    function _recSettleable() internal view returns (bool) {
        if (!_rec.open) return true;
        if (block.timestamp < _rec.pendingUntil || block.number <= _rec.enqueuedBlock) return false;
        if (block.timestamp >= _rec.timeoutAt) return true;
        return _mDeliveredView() >= _rec.expected;
    }

    /// @dev The refusal of a fuse start: the pending hook first, then the fuse's idle check of the adapter.
    function _startRefusal() internal view returns (bytes memory) {
        if (!_recSettleable()) {
            return abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, _rec.pendingUntil);
        }
        if (!_mIdle()) {
            return abi.encodeWithSelector(HyperCoreHypeBridgeFuse.HyperCoreHypeBridgeFuseAdapterBusy.selector, _ad);
        }
        return "";
    }

    // ------------------------------------------------------------------
    // economic ledger per transfer
    // ------------------------------------------------------------------

    function _outstanding(uint256 tag_) internal view returns (uint256) {
        TransferLedger storage t = _xf[tag_];
        uint256 settled = t.back + t.lost;
        return t.sent > settled ? t.sent - settled : 0;
    }

    /// @dev Books `amountWei_` received by the vault: first to the transfer it belongs to, then to the oldest transfer
    ///      still outside the vault; the rest is surplus (reserve, top-ups).
    function _attribute(uint256 tag_, uint256 amountWei_) internal {
        uint256 rest = amountWei_;
        if (tag_ != 0) rest = _bookBack(tag_, rest);
        for (uint256 t = 1; t <= _xfCount && rest > 0; ++t) {
            rest = _bookBack(t, rest);
        }
    }

    function _bookBack(uint256 tag_, uint256 amountWei_) internal returns (uint256 rest) {
        uint256 open = _outstanding(tag_);
        uint256 take = open < amountWei_ ? open : amountWei_;
        _xf[tag_].back += take;
        return amountWei_ - take;
    }

    function _outsideTransfers() internal view returns (uint256 count) {
        for (uint256 t = 1; t <= _xfCount; ++t) {
            if (_outstanding(t) > 0) ++count;
        }
    }

    /// @dev Independent of the adapter's thresholds: an own action of the latest transfer or sweep is still queued,
    ///      none of its own actions was applied, or the quiet delay after its resubmission has not passed.
    function _ownActionUnresolved() internal view returns (bool) {
        if (_xfCount == 0) return false;
        TransferLedger storage t = _xf[_xfCount];
        if (t.abandoned || t.sentOwn == 0) return false;
        if (t.queuedOwn > 0 || t.executedOwn == 0) return true;
        return t.resubmitted && block.timestamp < uint256(t.lastOwnAt) + _quietDelay;
    }

    // ------------------------------------------------------------------
    // step frame and invariants
    // ------------------------------------------------------------------

    function _opBegin(uint8 op_) internal {
        _op = op_;
        if (bytes(_scenario).length != 0) _step++;
        _seqBefore = _coreWriterSequence();
        _queuedThisOp = 0;
    }

    function _opEnd(Expected memory e_) internal {
        Observed memory o = _observe();
        _eq(o.adapterActions, e_.adapterAction.length == 0 ? 0 : 1, "HyperCore actions sent by the adapter");
        if (e_.adapterAction.length != 0) _eqBytes(o.adapterAction, e_.adapterAction, "adapter action bytes");
        _eq(o.vaultActions, e_.vaultAction.length == 0 ? 0 : 1, "HyperCore actions sent by the vault");
        if (e_.vaultAction.length != 0) _eqBytes(o.vaultAction, e_.vaultAction, "vault action bytes");
        _eq(o.donorActions, e_.donorActions, "HyperCore actions sent by the donor");
        _eq(o.whypeToVault, e_.whypeToVault, "WHYPE paid by the adapter to the vault");
        _eq(o.tokenToVault, e_.tokenToVault, "callback token rescued by the adapter to the vault");
        _eq(o.retiredEvents, e_.retiredEvents, "retirement: the event is emitted once, by the first HyperCore rescue");
        _eq(_coreWriterSequence(), _seqBefore + e_.newQueued, "actions queued by the step");
        _eq(_queuedThisOp, e_.newQueued, "actions recorded by the step");
        _checkInvariants();
    }

    /// @dev Reads the logs of the step; custody of WHYPE and of HyperCore actions is checked on every log.
    function _observe() internal view returns (Observed memory o) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory entry = logs[i];
            if (entry.topics.length == 0) continue;
            if (entry.emitter == address(_whype) && entry.topics[0] == TRANSFER_TOPIC) {
                if (address(uint160(uint256(entry.topics[1]))) != _ad) continue;
                address to = address(uint160(uint256(entry.topics[2])));
                _check(
                    to == address(_vault) || to == address(0),
                    "custody: WHYPE leaves the adapter only to the vault or by an unwrap"
                );
                if (to == address(_vault)) o.whypeToVault += abi.decode(entry.data, (uint256));
            } else if (entry.emitter == address(_token) && entry.topics[0] == TRANSFER_TOPIC) {
                if (address(uint160(uint256(entry.topics[1]))) != _ad) continue;
                _check(
                    address(uint160(uint256(entry.topics[2]))) == address(_vault),
                    "custody: the rescued token leaves the adapter only to the vault"
                );
                o.tokenToVault += abi.decode(entry.data, (uint256));
            } else if (entry.emitter == _ad && entry.topics[0] == RETIRED_TOPIC) {
                o.retiredEvents++;
            } else if (entry.emitter == CORE_WRITER_ADDRESS && entry.topics[0] == RAW_ACTION_TOPIC) {
                address sender = address(uint160(uint256(entry.topics[1])));
                bytes memory action = abi.decode(entry.data, (bytes));
                if (sender == _ad) {
                    _checkAdapterActionCustody(action);
                    o.adapterActions++;
                    o.adapterAction = action;
                } else if (sender == address(_vault)) {
                    o.vaultActions++;
                    o.vaultAction = action;
                } else if (sender == _donor) {
                    o.donorActions++;
                } else {
                    _check(false, "a HyperCore action from an unexpected sender");
                }
            }
        }
    }

    /// @dev Every HyperCore action of the adapter is a HYPE spot send to the vault or to the HYPE system address; only
    ///      in a HyperCore rescue step a spot send of the rescued token, to the vault.
    function _checkAdapterActionCustody(bytes memory action_) internal view {
        _eq(action_.length, 100, "custody: adapter action length");
        bytes memory body = new bytes(96);
        for (uint256 i; i < 96; ++i) {
            body[i] = action_[i + 4];
        }
        (address destination, uint64 token, uint64 amount) = abi.decode(body, (address, uint64, uint64));
        if (_op == OP_RESCUE_CORE) {
            _check(destination == address(_vault), "custody: a HyperCore rescue sends only to the vault");
        } else {
            _eq(token, HYPE_TOKEN, "custody: the adapter sends only HYPE");
            _check(
                destination == address(_vault) || destination == HYPE_SYSTEM,
                "custody: the adapter sends only to the vault or to its own HyperEVM account"
            );
        }
        _eqBytes(action_, HyperCoreLib.encodeSpotSend(destination, token, amount), "custody: a spot send action");
    }

    function _checkInvariants() internal {
        IHyperCoreHypeBridgeAdapter adapter = IHyperCoreHypeBridgeAdapter(_ad);

        // the reference model agrees with the adapter
        IHyperCoreHypeBridgeAdapter.TransferState memory state = adapter.getTransfer();
        _eq(uint8(state.phase), uint8(_m.phase), "model: phase");
        IHyperCoreHypeBridgeAdapter.TransferState memory model = _m;
        _eqBytes(abi.encode(state), abi.encode(model), "model: transfer state");
        _check(adapter.isIdle() == _mIdle(), "model: idle");
        _eq(uint8(adapter.nextStep()), uint8(_mNextStep()), "model: next step");
        _eq(_pendingUntil(), _rec.open ? _rec.pendingUntil : 0, "model: the vault's pending record");
        _eqBytes(abi.encode(adapter.getRescueState()), abi.encode(_rq), "model: rescue state");
        _eq(uint256(vm.load(_ad, bytes32(SWEEP_MARKER_SLOT))), _mSweepOpen() ? 1 : 0, "model: the Core sweep marker");

        _checkBalances();
        _checkConservation();
        _checkOutsiders();
        _checkSinglePayout();
        _checkRescueGate(adapter);
        _checkDelivered(adapter);

        // single transfer outside the vault, while every queued action resolves within the quiet delay
        if (_assumeQuiet) {
            _check(_outsideTransfers() <= 1, "single transfer: funds of two transfers outside the vault");
            for (uint256 i; i < _queue.length; ++i) {
                _check(
                    block.timestamp + 1 < uint256(_queue[i].enqueuedAt) + _quietDelay,
                    "generator: a queued action outlived the quiet delay"
                );
            }
        }

        // exclusion
        if (_ownActionUnresolved()) {
            _check(!adapter.isIdle(), "exclusion: idle while an own action is unresolved");
        }
    }

    function _checkBalances() internal view {
        _eq(_adapterCoreWei(), _bAdapterCore, "ledger: adapter HyperCore HYPE");
        _eq(_ad.balance, _bAdapterNative, "ledger: adapter native HYPE");
        _eq(_whype.balanceOf(_ad), _bAdapterWhype, "ledger: adapter WHYPE");
        _eq(_hypeWei(), _bVaultCore, "ledger: vault HyperCore HYPE");
        _eq(_vaultWhypeWei(), _bVaultWhype, "ledger: vault WHYPE");
        _eq(HyperCoreLib.spotBalance(_ad, USDC_TOKEN).total, _bAdapterUsdc, "ledger: adapter HyperCore USDC");
        _eq(_usdcWei(), _bVaultUsdc, "ledger: vault HyperCore USDC");
        _eq(_token.balanceOf(_ad), _bAdapterToken, "ledger: adapter callback token");
        _eq(_token.balanceOf(address(_vault)), _bVaultToken, "ledger: vault callback token");
    }

    function _checkConservation() internal view {
        uint256 adapterHoldings = _adapterCoreWei() * WEI_PER_CORE_UNIT + _ad.balance + _whype.balanceOf(_ad);
        _eq(
            _lSent + _lDonated,
            _lReceived + _lRescued + adapterHoldings + _lInFlight + _lFees + _lLost,
            "conservation: sent by the vault and others = received + rescued by the vault + adapter + in flight + fees + lost"
        );
        _eq(
            _vaultHoldings() + _lSent,
            _vaultHoldingsStart + _lReceived + _lRescued,
            "conservation: the vault's own holdings"
        );
        // the two assets only the rescue moves; their balances equal the ledger (checked just before)
        _eq(_bAdapterUsdc + _bVaultUsdc, _usdcStart, "conservation: the adapter's USDC goes only to the vault");
        _eq(_bVaultUsdc, _vaultUsdcStart + _lRescuedUsdc, "conservation: the vault's USDC grows only by the rescue");
        _eq(
            _bAdapterToken + _bVaultToken,
            _lDonatedToken,
            "conservation: the callback token stays with the adapter or the vault"
        );
        _eq(_bVaultToken, _lRescuedToken, "conservation: the vault's callback token comes only from the rescue");
        _eq(
            CORE_WRITER_ADDRESS.balance,
            _coreWriterNativeStart + _lInFlight + _lLost,
            "conservation: credits in flight are held by the CoreWriter"
        );
        _eq(
            _ledgerCoreWei() + _lFees / WEI_PER_CORE_UNIT,
            _baseLedgerStart + (_lDonated - _donatedAtStart) / WEI_PER_CORE_UNIT,
            "conservation: the base ledger changes only by top-ups and fees"
        );
    }

    /// @dev No address other than the vault and the adapter's own accounts gains HYPE in any form.
    function _checkOutsiders() internal {
        uint256 total = _outsidersTotal();
        _check(total <= _outsidersLast, "custody: an address other than the vault or the adapter gained HYPE");
        _outsidersLast = total;
    }

    function _checkSinglePayout() internal view {
        for (uint256 t = 1; t <= _xfCount; ++t) {
            TransferLedger storage x = _xf[t];
            if (!x.toppedUpWhileOpen) {
                _check(x.executedOwn <= 1, "single payout: two payout actions of one transfer executed");
            }
            _check(x.payouts <= 1, "single payout: two WHYPE payouts for one transfer");
        }
    }

    /// @dev Rescue request and retirement: the adapter is never idle while a request is open or after the first
    ///      HyperCore rescue (the fuse refuses every start and the adapter every sweep then; each call is asserted
    ///      by its revert data in its step).
    function _checkRescueGate(IHyperCoreHypeBridgeAdapter adapter_) internal view {
        if (_rq.requestedBy != address(0)) {
            _check(!adapter_.isIdle(), "rescue request: idle while a request is open");
        }
        if (_rq.retired) {
            _check(!adapter_.isIdle(), "retirement: idle after the first HyperCore rescue");
        }
    }

    /// @dev Delivered counter: the stored value never decreases and equals the payouts plus the forwards recorded
    ///      before retirement, from the test's ledger; the view equals the model's and is zero for other accounts.
    function _checkDelivered(IHyperCoreHypeBridgeAdapter adapter_) internal {
        uint256 stored = _storedDelivered();
        _check(stored >= _deliveredLast, "delivered counter: the stored counter decreased");
        _eq(stored, _lDelivered, "delivered counter: the stored counter is the payouts plus the recorded forwards");
        _deliveredLast = stored;
        _eq(adapter_.balanceOf(address(_vault)), _mDeliveredView(), "model: the delivered view");
        _eq(adapter_.balanceOf(_donor), 0, "delivered counter: the view is zero for another account");
    }

    // ------------------------------------------------------------------
    // reads
    // ------------------------------------------------------------------

    function _vaultHoldings() internal view returns (uint256) {
        return _hypeWei() * WEI_PER_CORE_UNIT + _vaultWhypeWei();
    }

    /// @dev The adapter's delivered counter as stored (slot 5), without the view's inference.
    function _storedDelivered() internal view returns (uint256) {
        return uint256(vm.load(_ad, bytes32(DELIVERED_SLOT)));
    }

    function _outsidersTotal() internal view returns (uint256 total) {
        address[9] memory outsiders = [
            _user,
            _atomist,
            _fuseManager,
            _nonWhitelistedUser,
            _donor,
            address(this),
            _owner,
            _owner2,
            _guardian
        ];
        for (uint256 i; i < outsiders.length; ++i) {
            address who = outsiders[i];
            total +=
                who.balance +
                _whype.balanceOf(who) +
                uint256(HyperCoreLib.spotBalance(who, HYPE_TOKEN).total) * WEI_PER_CORE_UNIT;
        }
    }

    function _coreWriterSequence() internal view returns (uint256) {
        return uint256(uint128(uint256(vm.load(CORE_WRITER_ADDRESS, bytes32(0)))));
    }

    // ------------------------------------------------------------------
    // assertion helpers (the message names the seed or the scenario, the step and the step kind)
    // ------------------------------------------------------------------

    function _err(bytes4 selector_, IHyperCoreHypeBridgeAdapter.Phase phase_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(selector_, phase_);
    }

    function _expectStep(
        IHyperCoreHypeBridgeAdapter.Step actual_,
        IHyperCoreHypeBridgeAdapter.Step expected_
    ) internal view {
        _eq(uint8(actual_), uint8(expected_), "scenario: finalize step");
    }

    function _expectSuccess(bool ok_, bytes memory ret_, string memory what_) internal view {
        if (!ok_) {
            assertTrue(false, string.concat(_context(), what_, " reverted: ", vm.toString(ret_)));
        }
    }

    function _expectRefusal(bool ok_, bytes memory ret_, bytes memory expected_, string memory what_) internal view {
        if (ok_) {
            assertTrue(false, string.concat(_context(), what_, ": the call succeeded"));
        }
        _eqBytes(ret_, expected_, what_);
    }

    function _check(bool ok_, string memory what_) internal view {
        if (!ok_) assertTrue(false, string.concat(_context(), what_));
    }

    function _eq(uint256 actual_, uint256 expected_, string memory what_) internal view {
        if (actual_ != expected_) assertEq(actual_, expected_, string.concat(_context(), what_));
    }

    function _eqBytes(bytes memory actual_, bytes memory expected_, string memory what_) internal view {
        if (keccak256(actual_) != keccak256(expected_)) {
            assertEq(actual_, expected_, string.concat(_context(), what_));
        }
    }

    function _context() internal view returns (string memory) {
        string memory where = bytes(_scenario).length != 0
            ? string.concat("scenario '", _scenario, "'")
            : string.concat("seed ", vm.toString(_seed));
        return string.concat(where, ", step ", vm.toString(_step), " (", _opName(_op), "): ");
    }

    function _opName(uint8 op_) internal pure returns (string memory) {
        if (op_ == OP_ENTER) return "enter";
        if (op_ == OP_EXIT) return "exit";
        if (op_ == OP_FINALIZE) return "finalize";
        if (op_ == OP_ABANDON) return "abandon";
        if (op_ == OP_SWEEP_EVM) return "sweep to the vault";
        if (op_ == OP_SWEEP_CORE) return "Core sweep";
        if (op_ == OP_BLOCK) return "block";
        if (op_ == OP_HOLD) return "hold";
        if (op_ == OP_TIME) return "time";
        if (op_ == OP_TOP_UP_CORE) return "HyperCore top-up";
        if (op_ == OP_TOP_UP_NATIVE) return "native top-up";
        if (op_ == OP_TOP_UP_WHYPE) return "WHYPE top-up";
        if (op_ == OP_REJECT) return "silent rejection";
        if (op_ == OP_FOREIGN) return "foreign caller";
        if (op_ == OP_PROBE) return "direct start probe";
        if (op_ == OP_RESCUE_REQUEST) return "rescue request";
        if (op_ == OP_RESCUE_CANCEL) return "rescue cancel";
        if (op_ == OP_RESCUE_EVM) return "EVM rescue";
        if (op_ == OP_RESCUE_CORE) return "HyperCore rescue";
        if (op_ == OP_RESCUE_WARP) return "rescue delay";
        if (op_ == OP_OWNER_CHANGE) return "owner change";
        return "callback token top-up";
    }

    function _addCoverage(Coverage memory a_, Coverage memory b_) internal pure returns (Coverage memory) {
        a_.starts += b_.starts;
        a_.refusedStarts += b_.refusedStarts;
        a_.completedToCore += b_.completedToCore;
        a_.completedToEvm += b_.completedToEvm;
        a_.completedSweeps += b_.completedSweeps;
        a_.resubmissions += b_.resubmissions;
        a_.failedOwnActions += b_.failedOwnActions;
        a_.abandons += b_.abandons;
        a_.rejections += b_.rejections;
        a_.evmSweeps += b_.evmSweeps;
        a_.topUps += b_.topUps;
        a_.foreignCalls += b_.foreignCalls;
        a_.probes += b_.probes;
        a_.heldPastRetry += b_.heldPastRetry;
        a_.deliveries += b_.deliveries;
        a_.rescue = _addRescueCoverage(a_.rescue, b_.rescue);
        return a_;
    }

    function _addRescueCoverage(
        RescueCoverage memory a_,
        RescueCoverage memory b_
    ) internal pure returns (RescueCoverage memory) {
        a_.requests += b_.requests;
        a_.requestsReplaced += b_.requestsReplaced;
        a_.cancels += b_.cancels;
        a_.cancelsAfterRetired += b_.cancelsAfterRetired;
        a_.warps += b_.warps;
        a_.evmRescues += b_.evmRescues;
        a_.callbackRescues += b_.callbackRescues;
        a_.coreRescues += b_.coreRescues;
        a_.coreRescuesApplied += b_.coreRescuesApplied;
        a_.heldCoreRescues += b_.heldCoreRescues;
        a_.rescuesDuringTransfer += b_.rescuesDuringTransfer;
        a_.refusedRescueCalls += b_.refusedRescueCalls;
        a_.ownerChanges += b_.ownerChanges;
        a_.crossRoleCalls += b_.crossRoleCalls;
        a_.refusedWhileRequested += b_.refusedWhileRequested;
        a_.refusedAfterRetired += b_.refusedAfterRetired;
        a_.refusedRetiredWithoutRequest += b_.refusedRetiredWithoutRequest;
        a_.startsAfterCancel += b_.startsAfterCancel;
        return a_;
    }

    function _rescueCoverageText(RescueCoverage memory r_) internal pure returns (string memory) {
        string memory head = string.concat(
            "requests ",
            vm.toString(r_.requests),
            ", replaced ",
            vm.toString(r_.requestsReplaced),
            ", cancels ",
            vm.toString(r_.cancels),
            ", cancels after retirement ",
            vm.toString(r_.cancelsAfterRetired),
            ", delays ",
            vm.toString(r_.warps),
            ", EVM rescues ",
            vm.toString(r_.evmRescues),
            ", callback rescues ",
            vm.toString(r_.callbackRescues)
        );
        string memory middle = string.concat(
            ", HyperCore rescues ",
            vm.toString(r_.coreRescues),
            ", applied ",
            vm.toString(r_.coreRescuesApplied),
            ", held ",
            vm.toString(r_.heldCoreRescues),
            ", during a transfer ",
            vm.toString(r_.rescuesDuringTransfer),
            ", refused rescue calls ",
            vm.toString(r_.refusedRescueCalls),
            ", owner changes ",
            vm.toString(r_.ownerChanges)
        );
        string memory tail = string.concat(
            ", across roles ",
            vm.toString(r_.crossRoleCalls),
            ", refused while requested ",
            vm.toString(r_.refusedWhileRequested),
            ", refused after retirement ",
            vm.toString(r_.refusedAfterRetired),
            " (without a request ",
            vm.toString(r_.refusedRetiredWithoutRequest),
            "), starts after a cancel ",
            vm.toString(r_.startsAfterCancel)
        );
        return string.concat(head, middle, tail);
    }

    function _coverageText(Coverage memory c_) internal pure returns (string memory) {
        string memory head = string.concat(
            "starts ",
            vm.toString(c_.starts),
            ", refused ",
            vm.toString(c_.refusedStarts),
            ", to Core ",
            vm.toString(c_.completedToCore),
            ", to EVM ",
            vm.toString(c_.completedToEvm),
            ", Core sweeps ",
            vm.toString(c_.completedSweeps),
            ", resubmissions ",
            vm.toString(c_.resubmissions),
            ", dropped own ",
            vm.toString(c_.failedOwnActions)
        );
        string memory tail = string.concat(
            head,
            ", abandons ",
            vm.toString(c_.abandons),
            ", rejections ",
            vm.toString(c_.rejections),
            ", EVM sweeps ",
            vm.toString(c_.evmSweeps),
            ", top-ups ",
            vm.toString(c_.topUps),
            ", foreign ",
            vm.toString(c_.foreignCalls),
            ", probes ",
            vm.toString(c_.probes),
            ", held past retry ",
            vm.toString(c_.heldPastRetry)
        );
        return string.concat(tail, ", deliveries ", vm.toString(c_.deliveries));
    }
}

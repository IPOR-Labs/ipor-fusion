// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {
    ReserveVaultSupplyFuse,
    ReserveVaultSupplyFuseEnterData,
    ReserveVaultSupplyFuseExitData
} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Stateful handler of the reserve vault family. It owns a complete world (member vaults A and B, reserve vault C,
///      settlement hook on both members) and exposes bounded actions: deposits and withdrawals of ordinary holders,
///      funding of C, `enter` and `exit` of the supply fuse, losses and gains of the members. Every action catches the
///      revert of the vault under test, counts it by error selector and checks that the refusal is one of the documented
///      ones for that action. Violations of an invariant are not asserted here (a revert inside a handler is ignored by
///      the invariant runner); they are recorded in `firstViolation` and surfaced by the invariant functions.
contract ReserveVaultInvariantHandler is ReserveVaultTestBase {
    // ---------------------------------------------------------------------------------------------------------------
    // Actions and violation codes
    // ---------------------------------------------------------------------------------------------------------------

    uint8 internal constant ACTION_DEPOSIT = 1;
    uint8 internal constant ACTION_WITHDRAW = 2;
    uint8 internal constant ACTION_ENTER = 3;
    uint8 internal constant ACTION_EXIT = 4;
    uint8 internal constant ACTION_TRIGGER = 5;

    uint8 internal constant V_UNEXPECTED_REFUSAL = 1;
    uint8 internal constant V_COVERAGE_AFTER_OPERATION = 2;
    uint8 internal constant V_WITHDRAW_PASSED_WHILE_INSOLVENT = 3;
    uint8 internal constant V_INSOLVENCY_BLOCK_WHILE_SOLVENT = 4;
    uint8 internal constant V_EXIT_REFUSED_WHILE_SOLVENT_AND_LIQUID = 5;
    uint8 internal constant V_IDLE_REFUSAL_WITH_ENOUGH_IDLE = 6;
    uint8 internal constant V_EXCEEDS_REFUSAL_WITHIN_PRINCIPAL = 7;
    uint8 internal constant V_EXIT_ABOVE_IDLE_BOUND = 8;
    uint8 internal constant V_EXIT_AMOUNT_MISMATCH = 9;
    uint8 internal constant V_ENTER_AMOUNT_MISMATCH = 10;
    uint8 internal constant V_REFUSAL_CHANGED_STATE = 11;
    uint8 internal constant V_RESERVE_ASSETS = 12;

    uint256 internal constant MIN_AMOUNT = 1_000_000; // 1 USDC
    uint256 internal constant MAX_DEPOSIT = 10_000_000_000; // 10_000 USDC
    uint256 internal constant MAX_GAIN = 1_000_000_000; // 1_000 USDC
    uint256 internal constant WITHDRAW_OFFSET = 10;

    /// @dev Size of the weighted operation table decoded from the low bits of the seed of `step`
    uint256 internal constant OPS = 16;

    // ---------------------------------------------------------------------------------------------------------------
    // Ghost state
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Ghost ledger of C per member vault (index 0 = A, 1 = B): requested amounts of successful enters and exits
    uint256[2] public deposited;
    uint256[2] public withdrawn;

    /// @dev Assets that left and entered C's balance, measured on the asset balance of C
    uint256 public measuredEntered;
    uint256 public measuredExited;

    uint256 public successfulEnters;
    uint256 public successfulExits;
    uint256 public exitAttempts;
    uint256 public successfulFullExits;
    uint256 public successfulUserDeposits;
    uint256 public successfulUserWithdrawals;
    uint256 public successfulTriggers;
    uint256 public losses;
    uint256 public gains;
    uint256 public refusalsTotal;

    uint8 public firstViolation;
    uint256 public firstViolationA;
    uint256 public firstViolationB;

    /// @dev Refusals by action and error selector
    mapping(uint8 action => mapping(bytes4 selector => uint256 count)) public refusals;
    bytes32[] internal refusalKeys;

    /// @dev State read before an action
    struct Pre {
        bool solvent;
        bool limitReached;
        uint256 idle;
        uint256 principal;
        uint256 shares;
        uint256 cAssets;
    }

    constructor() {
        setUp();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Entry point of the invariant run
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev One step decoded from one seed: low 4 bits pick the operation (weighted), the next bit the member vault and
    ///      the rest the size. Time moves by a day and a second per step so that redemption locks never block a holder.
    function step(uint256 seed_) external {
        vm.warp(block.timestamp + 1 days + 1);

        uint256 slot = seed_ % OPS;
        uint256 member = (seed_ >> 4) & 1;
        uint256 size = seed_ >> 8;

        if (slot < 2) {
            userDepositAction(member, size);
        } else if (slot < 4) {
            userWithdrawAction(member, size);
        } else if (slot == 4) {
            triggerAction(member, size);
        } else if (slot < 8) {
            enterAction(member, MIN_AMOUNT + (size % MAX_DEPOSIT));
        } else if (slot < 11) {
            exitAction(member, size);
        } else if (slot < 13) {
            lossAction(member, size);
        } else {
            gainAction(member, 1 + (size % MAX_GAIN));
        }

        _checkReserveAssets();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Actions
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev USER deposits into the member vault; the settlement hook runs first
    function userDepositAction(uint256 member_, uint256 size_) public {
        _deposit(member_, USER, ACTION_DEPOSIT, MIN_AMOUNT + (size_ % MAX_DEPOSIT));
    }

    /// @dev TRIGGERER deposits into the member vault (the helper account of the settlement tests)
    function triggerAction(uint256 member_, uint256 size_) public {
        _deposit(member_, TRIGGERER, ACTION_TRIGGER, MIN_AMOUNT + (size_ % MAX_DEPOSIT));
    }

    /// @dev USER withdraws `1 + size % value` of its position in assets
    function userWithdrawAction(uint256 member_, uint256 size_) public {
        PlasmaVault member = _vault(member_);
        uint256 value = member.convertToAssets(member.balanceOf(USER));
        if (value == 0) {
            return;
        }
        uint256 assets = 1 + (size_ % value);

        Pre memory pre = _pre(member);
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(member);

        vm.prank(USER);
        (bool ok, bytes memory err) = address(member).call(abi.encodeCall(PlasmaVault.withdraw, (assets, USER, USER)));

        if (ok) {
            ++successfulUserWithdrawals;
            if (preview.insolvent) {
                _violate(V_WITHDRAW_PASSED_WHILE_INSOLVENT, member_, assets);
            }
            _checkCoverage(member, pre);
        } else {
            bytes4 selector = _refuse(ACTION_WITHDRAW, err, preview.limitReached, member, assets);
            if (selector == ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector) {
                // the holder asked for its value on the stale prices; the settlement of the call moved it down
                (, uint256 requested, uint256 max) = abi.decode(_tail(err), (address, uint256, uint256));
                if (preview.insolvent || max >= requested) {
                    _violate(V_UNEXPECTED_REFUSAL, requested, max);
                }
            }
            if (
                selector == IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookMemberInsolvent.selector &&
                !preview.insolvent
            ) {
                _violate(V_INSOLVENCY_BLOCK_WHILE_SOLVENT, member_, assets);
            }
        }
    }

    /// @dev C is funded when its idle assets are below `amount_`, then enters `amount_` into the member vault
    function enterAction(uint256 member_, uint256 amount_) public {
        PlasmaVault member = _vault(member_);

        uint256 idleC = usdc.balanceOf(address(vaultC));
        if (idleC < amount_) {
            _fundC(amount_ - idleC);
        }

        Pre memory pre = _pre(member);
        uint256 cBefore = usdc.balanceOf(address(vaultC));

        (bool ok, bytes memory err) = _executeOnC(
            abi.encodeCall(ReserveVaultSupplyFuse.enter, (ReserveVaultSupplyFuseEnterData(address(member), amount_)))
        );

        if (ok) {
            ++successfulEnters;
            deposited[member_] += amount_;
            measuredEntered += cBefore - usdc.balanceOf(address(vaultC));
            if (cBefore - usdc.balanceOf(address(vaultC)) != amount_) {
                _violate(V_ENTER_AMOUNT_MISMATCH, amount_, cBefore - usdc.balanceOf(address(vaultC)));
            }
            _checkCoverage(member, pre);
        } else {
            _refuse(ACTION_ENTER, err, pre.limitReached, member, amount_);
            _checkUnchanged(member, pre);
        }
    }

    /// @dev C exits from the member vault. The amount is decoded from `size_`: one in eight is the full principal, one in
    ///      sixteen asks for more than the principal, the rest is uniform in `[1, principal]`.
    function exitAction(uint256 member_, uint256 size_) public {
        PlasmaVault member = _vault(member_);
        Pre memory pre = _pre(member);
        uint256 amount = _exitAmount(pre.principal, size_);
        ++exitAttempts;

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(member);
        bool solventAndLiquid = !preview.insolvent && !preview.limitReached && pre.idle > amount + WITHDRAW_OFFSET;

        (bool ok, bytes memory err) = _executeOnC(
            abi.encodeCall(ReserveVaultSupplyFuse.exit, (ReserveVaultSupplyFuseExitData(address(member), amount)))
        );

        if (ok) {
            ++successfulExits;
            if (pre.principal > 0 && amount == pre.principal) {
                ++successfulFullExits;
            }
            withdrawn[member_] += amount;
            uint256 received = usdc.balanceOf(address(vaultC)) - pre.cAssets;
            measuredExited += received;
            if (received != amount) {
                _violate(V_EXIT_AMOUNT_MISMATCH, amount, received);
            }
            // the idle rule: the member vault stayed on idle assets only
            if (pre.idle <= amount + WITHDRAW_OFFSET) {
                _violate(V_EXIT_ABOVE_IDLE_BOUND, pre.idle, amount);
            }
            _checkCoverage(member, pre);
        } else {
            bytes4 selector = _refuse(ACTION_EXIT, err, pre.limitReached, member, amount);
            _checkUnchanged(member, pre);
            if (
                selector == ReserveVaultSupplyFuse.ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector &&
                pre.idle > amount + WITHDRAW_OFFSET
            ) {
                _violate(V_IDLE_REFUSAL_WITH_ENOUGH_IDLE, pre.idle, amount);
            }
            if (
                selector == ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector &&
                amount <= pre.principal
            ) {
                _violate(V_EXCEEDS_REFUSAL_WITHIN_PRINCIPAL, pre.principal, amount);
            }
            // C asks for more than its shares are worth: only when the member vault is insolvent (or at the share
            // count limit), where C's shares are worth less than its principal
            if (selector == ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector) {
                (, uint256 requested, uint256 max) = abi.decode(_tail(err), (address, uint256, uint256));
                if (pre.solvent || requested != amount || max >= requested) {
                    _violate(V_UNEXPECTED_REFUSAL, requested, max);
                }
            }
            // The fuse refuses a partial exit whose withdrawal would burn every share of C and leave principal behind
            // (one share worth a large part of the principal), or an exit while C holds no shares. Both name the
            // principal that would be left.
            bool noSharesRefusal = selector == ReserveVaultSupplyFuse.ReserveVaultSupplyFuseNoShares.selector;
            if (noSharesRefusal) {
                (, uint256 left) = abi.decode(_tail(err), (address, uint256));
                bool burnsEveryShare = pre.shares > 0 && amount < pre.principal && left == pre.principal - amount;
                bool holdsNoShares = pre.shares == 0 && left == pre.principal;
                if (!burnsEveryShare && !holdsNoShares) {
                    _violate(V_UNEXPECTED_REFUSAL, left, pre.principal);
                }
            }
            // a solvent member vault with enough idle assets lets C recover anything up to its principal; the only
            // exception is the refusal above for a partial exit
            if (solventAndLiquid && amount <= pre.principal && !(noSharesRefusal && amount < pre.principal)) {
                _violate(V_EXIT_REFUSED_WHILE_SOLVENT_AND_LIQUID, member_, amount);
            }
        }
    }

    /// @dev Loss of up to 95% of the member vault's idle USDC. An even `size_` gives a uniform loss in
    ///      `[1, 95% of idle]`; an odd one a heavy loss in the top third of that range, which is what drives the member
    ///      vault into insolvency.
    function lossAction(uint256 member_, uint256 size_) public {
        PlasmaVault member = _vault(member_);
        uint256 maxLoss = (usdc.balanceOf(address(member)) * 95) / 100;
        if (maxLoss == 0) {
            return;
        }
        uint256 rest = size_ / 2;
        uint256 amount = size_ % 2 == 0 ? 1 + (rest % maxLoss) : maxLoss - (rest % (maxLoss / 3 + 1));
        _loss(member, amount);
        ++losses;
    }

    /// @dev Gain of `amount_` USDC of the member vault
    function gainAction(uint256 member_, uint256 amount_) public {
        _gain(_vault(member_), amount_);
        ++gains;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Views for the invariants
    // ---------------------------------------------------------------------------------------------------------------

    function member(uint256 member_) external view returns (PlasmaVault) {
        return _vault(member_);
    }

    function reserveVault() external view returns (PlasmaVault) {
        return vaultC;
    }

    function assetToken() external view returns (address) {
        return address(usdc);
    }

    function principalOf(address member_) external view returns (uint256) {
        return _principal(PlasmaVault(member_));
    }

    function refusalKeysLength() external view returns (uint256) {
        return refusalKeys.length;
    }

    function refusalKeyAt(uint256 index_) external view returns (uint8 action, bytes4 selector) {
        bytes32 key = refusalKeys[index_];
        action = uint8(uint256(key) >> 32);
        selector = bytes4(uint32(uint256(key)));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Internals
    // ---------------------------------------------------------------------------------------------------------------

    function _tail(bytes memory err_) internal pure returns (bytes memory tail) {
        tail = new bytes(err_.length - 4);
        for (uint256 i; i < tail.length; ++i) {
            tail[i] = err_[i + 4];
        }
    }

    function _vault(uint256 member_) internal view returns (PlasmaVault) {
        return member_ == 0 ? vaultA : vaultB;
    }

    function _exitAmount(uint256 principal_, uint256 size_) internal pure returns (uint256) {
        uint256 mode = size_ % 16;
        uint256 rest = size_ / 16;
        if (principal_ == 0 || mode == 1) {
            return principal_ + 1 + (rest % MIN_AMOUNT);
        }
        if (mode < 4) {
            return principal_;
        }
        return 1 + (rest % principal_);
    }

    function _pre(PlasmaVault member_) internal view returns (Pre memory pre) {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(member_);
        pre.solvent = !preview.insolvent && !preview.limitReached;
        pre.limitReached = preview.limitReached;
        pre.idle = usdc.balanceOf(address(member_));
        pre.principal = _principal(member_);
        pre.shares = member_.balanceOf(address(vaultC));
        pre.cAssets = usdc.balanceOf(address(vaultC));
    }

    function _deposit(uint256 member_, address who_, uint8 action_, uint256 assets_) internal {
        PlasmaVault vault = _vault(member_);
        Pre memory pre = _pre(vault);

        usdc.mint(who_, assets_);
        vm.startPrank(who_);
        usdc.approve(address(vault), assets_);
        (bool ok, bytes memory err) = address(vault).call(abi.encodeCall(PlasmaVault.deposit, (assets_, who_)));
        vm.stopPrank();

        if (ok) {
            if (action_ == ACTION_TRIGGER) {
                ++successfulTriggers;
            } else {
                ++successfulUserDeposits;
            }
            _checkCoverage(vault, pre);
        } else {
            _refuse(action_, err, pre.limitReached, vault, assets_);
        }
    }

    function _executeOnC(bytes memory data_) internal returns (bool ok, bytes memory err) {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(address(supplyFuse), data_);
        vm.prank(ALPHA);
        (ok, err) = address(vaultC).call(abi.encodeCall(PlasmaVault.execute, (actions)));
    }

    /// @dev After an operation of the member vault that began in a solvent state, the shares of C are worth the
    ///      principal up to one share price rounded up plus one wei
    function _checkCoverage(PlasmaVault member_, Pre memory pre_) internal {
        uint256 principal = _principal(member_);
        if (!pre_.solvent || principal == 0) {
            return;
        }
        uint256 value = member_.convertToAssets(member_.balanceOf(address(vaultC)));
        uint256 tolerance = member_.previewMint(1) + 1;
        if (value + tolerance < principal) {
            _violate(V_COVERAGE_AFTER_OPERATION, value, principal);
        }
    }

    /// @dev A refused operation changed nothing the checks look at
    function _checkUnchanged(PlasmaVault member_, Pre memory pre_) internal {
        if (
            _principal(member_) != pre_.principal ||
            member_.balanceOf(address(vaultC)) != pre_.shares ||
            usdc.balanceOf(address(vaultC)) != pre_.cAssets
        ) {
            _violate(V_REFUSAL_CHANGED_STATE, pre_.principal, _principal(member_));
        }
    }

    /// @dev C's total assets equal its idle assets plus the principal, as stored and after a refresh of its market
    function _checkReserveAssets() internal {
        uint256 expected = usdc.balanceOf(address(vaultC)) + _principal(vaultA) + _principal(vaultB);
        if (vaultC.totalAssets() != expected) {
            _violate(V_RESERVE_ASSETS, vaultC.totalAssets(), expected);
        }
        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = RESERVE_MARKET;
        vm.prank(ATOMIST);
        vaultC.updateMarketsBalances(marketIds);
        if (vaultC.totalAssets() != expected) {
            _violate(V_RESERVE_ASSETS, vaultC.totalAssets(), expected);
        }
    }

    /// @dev Counts the refusal and checks that it is one of the documented ones for the action. Two classes depend on the
    ///      state of the member vault: the share count limit of the hook (refuses every call but the exit of a reserve
    ///      vault, and only while the limit is reached) and the arithmetic edge of the share supply, where the supply cap
    ///      of the vault or its own multiplication refuses a deposit (the supply is above 2^128 shares).
    function _refuse(
        uint8 action_,
        bytes memory err_,
        bool limitReached_,
        PlasmaVault member_,
        uint256 assets_
    ) internal returns (bytes4 selector) {
        selector = err_.length >= 4 ? bytes4(err_) : bytes4(0);
        if (refusals[action_][selector]++ == 0) {
            refusalKeys.push(bytes32((uint256(action_) << 32) | uint256(uint32(selector))));
        }
        ++refusalsTotal;

        bool allowed;
        if (selector == IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookShareCountLimit.selector) {
            allowed = limitReached_ && action_ != ACTION_EXIT;
        } else if (
            selector == ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector ||
            selector == Math.MathOverflowedMulDiv.selector
        ) {
            allowed =
                member_.totalSupply() > type(uint128).max &&
                (action_ == ACTION_DEPOSIT || action_ == ACTION_TRIGGER || action_ == ACTION_ENTER);
        } else if (selector == PlasmaVault.NoSharesToDeposit.selector) {
            allowed =
                (action_ == ACTION_DEPOSIT || action_ == ACTION_TRIGGER || action_ == ACTION_ENTER) &&
                _mintsNoSharesPossible(member_, assets_);
        } else {
            allowed = _isDocumentedRefusal(action_, selector);
        }
        if (!allowed) {
            _violate(V_UNEXPECTED_REFUSAL, action_, uint256(uint32(selector)));
        }
    }

    /// @dev A deposit of `assets_` can mint zero shares only when it is small against the share price after the
    ///      settlement. The shares minted are `floor(assets * (S + k) / (E + 1))` with `S` the share supply after the
    ///      settlement, which never falls below the shares `O` of the other holders (the settlement cuts only the shares
    ///      of the reserve vaults), `k` the share scale and `E` the total assets, which the settlement does not change.
    ///      So zero shares need `assets * (O + k) < E + 1`. The state is the one before the refused call (the revert
    ///      rolled the settlement back). This is the high share price left by a surplus that belonged to nobody (the
    ///      orphaned surplus of README, "No other holders"): a dust deposit is refused instead of being swallowed.
    function _mintsNoSharesPossible(PlasmaVault member_, uint256 assets_) internal view returns (bool) {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(member_);
        return assets_ * (preview.otherShares + preview.shareScale) < preview.totalAssets + 1;
    }

    /// @dev Refusals that the design allows, by action
    function _isDocumentedRefusal(uint8 action_, bytes4 selector_) internal pure returns (bool) {
        if (action_ == ACTION_WITHDRAW) {
            return
                selector_ == IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookMemberInsolvent.selector ||
                selector_ == ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector;
        }
        if (action_ == ACTION_EXIT) {
            return
                selector_ == ReserveVaultSupplyFuse.ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector ||
                selector_ == ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector ||
                selector_ == ReserveVaultSupplyFuse.ReserveVaultSupplyFuseNoShares.selector ||
                selector_ == ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector;
        }
        return false;
    }

    function _violate(uint8 code_, uint256 a_, uint256 b_) internal {
        if (firstViolation == 0) {
            firstViolation = code_;
            firstViolationA = a_;
            firstViolationB = b_;
        }
    }
}

/// @dev Stateful fuzz of the reserve vault family with the settlement pre-hook: random sequences of deposits and
///      withdrawals of ordinary holders, funding of C, `enter`, `exit`, losses and gains on both member vaults.
///      After every call of the handler: the ledger of C (withdrawn is at most deposited, principal is deposited minus
///      withdrawn, assets that left C's balance never below the ones that came back), and C's total assets equal its
///      idle assets plus principal. The handler checks inside each step: after an operation that began in a solvent
///      state the shares of C cover the principal within one share price rounded up plus one wei; an insolvent member
///      vault blocks withdrawals of ordinary holders and only then; a solvent member vault with enough idle assets never
///      refuses an exit within the principal; every refusal carries one of the documented error selectors.
///      A separate fuzz test runs one sequence twice from a snapshot, with C leaving before and after a holder, and
///      compares the holder's payout.
contract ReserveVaultInvariantFuzzTest is ReserveVaultTestBase {
    ReserveVaultInvariantHandler internal handler;

    /// @dev Flat part of the tolerance of the order independence test, on top of the settlement rounding bound
    uint256 internal constant ORDER_TOLERANCE_WEI = 4;
    uint256 internal constant MIN_ORDER_AMOUNT = 1_000_000;

    function setUp() public override {
        super.setUp();

        handler = new ReserveVaultInvariantHandler();

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = ReserveVaultInvariantHandler.step.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Invariants
    // ---------------------------------------------------------------------------------------------------------------

    /// forge-config: default.invariant.runs = 512
    /// forge-config: default.invariant.depth = 120
    function invariant_LedgerMatchesPrincipalAndC_NeverTakesOutMoreThanItPut() public view {
        for (uint256 i; i < 2; ++i) {
            PlasmaVault member = handler.member(i);
            assertLe(handler.withdrawn(i), handler.deposited(i), "withdrawn <= deposited");
            assertEq(
                _principalOf(member),
                handler.deposited(i) - handler.withdrawn(i),
                "principal == deposited - withdrawn"
            );
        }
        assertLe(handler.measuredExited(), handler.measuredEntered(), "assets out of members <= assets put in");
        assertEq(
            handler.measuredEntered() - handler.measuredExited(),
            _principalOf(handler.member(0)) + _principalOf(handler.member(1)),
            "assets put in minus assets taken out == principal"
        );
    }

    /// forge-config: default.invariant.runs = 512
    /// forge-config: default.invariant.depth = 120
    function invariant_ReserveTotalAssetsIsIdlePlusPrincipal() public view {
        PlasmaVault reserve = handler.reserveVault();
        assertEq(
            reserve.totalAssets(),
            IERC20(handler.assetToken()).balanceOf(address(reserve)) +
                _principalOf(handler.member(0)) +
                _principalOf(handler.member(1)),
            "C total assets == idle + principal"
        );
    }

    /// forge-config: default.invariant.runs = 512
    /// forge-config: default.invariant.depth = 120
    function invariant_StepChecksOfTheHandlerHold() public view {
        assertEq(uint256(handler.firstViolation()), 0, "a check of the handler failed, see the violation code");
    }

    /// @dev Non-vacuity: every run reached the operations that the invariants talk about
    function afterInvariant() public {
        assertGt(handler.successfulEnters(), 0, "run had a successful enter");
        assertGt(handler.exitAttempts(), 0, "run had an exit attempt");
        assertGt(handler.losses(), 0, "run had a loss");
        assertGt(handler.gains(), 0, "run had a gain");
        assertGt(handler.successfulUserDeposits() + handler.successfulTriggers(), 0, "run had a holder deposit");
        emit log_named_uint("enters", handler.successfulEnters());
        emit log_named_uint("exits", handler.successfulExits());
        emit log_named_uint("exit attempts", handler.exitAttempts());
        emit log_named_uint("full exits", handler.successfulFullExits());
        emit log_named_uint("holder deposits", handler.successfulUserDeposits() + handler.successfulTriggers());
        emit log_named_uint("holder withdrawals", handler.successfulUserWithdrawals());
        emit log_named_uint("losses", handler.losses());
        emit log_named_uint("gains", handler.gains());
        emit log_named_uint("refusals", handler.refusalsTotal());
        for (uint256 i; i < handler.refusalKeysLength(); ++i) {
            (uint8 action, bytes4 selector) = handler.refusalKeyAt(i);
            emit log_named_bytes32(
                string.concat("refusal action ", vm.toString(action), " selector"),
                bytes32(selector)
            );
            emit log_named_uint("  count", handler.refusals(action, selector));
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Scripted paths through the same handler: the checks fire on the cases they are written for
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldReachFullExitAfterGainInSequence() public {
        handler.userDepositAction(0, 99_000_000); // 100 USDC: 1 USDC + size % 10_000 USDC
        handler.enterAction(0, 50_000_000);
        handler.gainAction(0, 20_000_000);
        handler.exitAction(0, 0); // mode 0: full principal

        assertEq(handler.successfulEnters(), 1, "one enter");
        assertEq(handler.successfulExits(), 1, "one exit");
        assertEq(handler.successfulFullExits(), 1, "one full exit");
        assertEq(_principalOf(handler.member(0)), 0, "principal zero");
        assertEq(uint256(handler.firstViolation()), 0, "no violation");
    }

    function testShouldRefuseWithdrawalOfHolderWhileInsolventInSequence() public {
        handler.userDepositAction(0, 99_000_000);
        handler.enterAction(0, 100_000_000);
        // the loss leaves A below the principal of C
        handler.lossAction(0, 299_999_998); // loss of 150 USDC
        PlasmaVault a = handler.member(0);
        uint256 idle = IERC20(handler.assetToken()).balanceOf(address(a));
        assertLt(idle, _principalOf(a), "A is insolvent");

        vm.warp(block.timestamp + 2 days);
        handler.userWithdrawAction(0, 0);

        assertEq(
            handler.refusals(2, IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookMemberInsolvent.selector),
            1,
            "insolvency block counted"
        );
        assertEq(handler.successfulUserWithdrawals(), 0, "no withdrawal passed");
        assertEq(uint256(handler.firstViolation()), 0, "no violation");
    }

    function testShouldRefuseExitWhenIdleIsNotAboveAmountPlusOffsetInSequence() public {
        handler.userDepositAction(1, 99_000_000);
        handler.enterAction(1, 50_000_000);
        // B holds 150 USDC idle; the loss leaves 30 USDC, below the 50 USDC that C asks for
        handler.lossAction(1, 239_999_998); // loss of 120 USDC
        handler.exitAction(1, 0);

        assertEq(
            handler.refusals(4, ReserveVaultSupplyFuse.ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector),
            1,
            "idle rule refusal counted"
        );
        assertEq(handler.successfulExits(), 0, "no exit");
        assertEq(_principalOf(handler.member(1)), 50_000_000, "principal untouched");
        assertEq(uint256(handler.firstViolation()), 0, "no violation");
    }

    function testShouldRefuseExitAbovePrincipalInSequence() public {
        handler.enterAction(0, 10_000_000);
        handler.exitAction(0, 1); // mode 1: above the principal

        assertEq(
            handler.refusals(4, ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector),
            1,
            "exceeds principal counted"
        );
        assertEq(handler.successfulExits(), 0, "no exit");
        assertEq(uint256(handler.firstViolation()), 0, "no violation");
    }

    /// @dev Counterexample of an invariant run (six steps on member vault B). C enters 1 USDC and leaves in full while
    ///      B gains 11 wei, so B keeps 1099 dust shares of C and no principal. A gain of 158.67 USDC then belongs to
    ///      nobody and the first holder deposit takes 7 shares for it (orphaned surplus). Before the next deposit the
    ///      settlement cuts the 1099 shares of C, which are worth nothing, and 1 USDC buys `floor(1e6 * 107 / 159673854)
    ///      = 0` shares: the vault refuses the dust deposit with `NoSharesToDeposit`. That is a documented refusal
    ///      of the high share price, not a violation.
    function testShouldRefuseDustDepositAtSharePriceOfOrphanedSurplusInSequence() public {
        handler.enterAction(1, 1_000_000);
        vm.warp(block.timestamp + 1 days + 1);
        handler.gainAction(1, 11);
        vm.warp(block.timestamp + 1 days + 1);
        handler.exitAction(1, 0); // mode 0: full principal
        vm.warp(block.timestamp + 1 days + 1);
        handler.gainAction(1, 158_673_452);
        vm.warp(block.timestamp + 1 days + 1);
        handler.userDepositAction(1, 390); // 1_000_390 buys 7 shares
        vm.warp(block.timestamp + 1 days + 1);

        PlasmaVault b = handler.member(1);
        assertEq(_principalOf(b), 0, "no principal left");
        assertEq(handler.successfulUserDeposits(), 1, "first holder deposit passed");
        assertEq(b.balanceOf(USER), 7, "7 shares for the first deposit");

        handler.userDepositAction(1, 0); // 1_000_000

        assertEq(
            handler.refusals(1, PlasmaVault.NoSharesToDeposit.selector),
            1,
            "dust deposit refused with NoSharesToDeposit"
        );
        assertEq(handler.successfulUserDeposits(), 1, "the dust deposit did not pass");
        assertEq(uint256(handler.firstViolation()), 0, "no violation");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Order independence of a holder's payout
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev One sequence runs twice from a snapshot: the holder (USER) redeems everything and C exits its whole
    ///      principal, in both orders. The state is solvent (the loss keeps A above the principal). The payout of the
    ///      holder may differ only by the rounding of the settlement and of the vault: a few wei plus a few share prices.
    ///      C recovers its principal in the order where C leaves first; where the holder leaves first the exit of C is
    ///      either complete or refused by the idle rule only.
    /// forge-config: default.fuzz.runs = 256
    function testFuzzShouldKeepHolderPayoutIndependentOfExitOrder(
        uint256 holderDeposit_,
        uint256 principal_,
        uint256 gain_,
        uint256 lossBps_
    ) public {
        uint256 holderDeposit = bound(holderDeposit_, MIN_ORDER_AMOUNT, 10_000_000_000);
        uint256 principal = bound(principal_, MIN_ORDER_AMOUNT, 10_000_000_000);
        uint256 gain = bound(gain_, 0, 1_000_000_000);
        // the loss never takes more than 90% of what the holder and the gain add on top of the principal
        uint256 loss = ((holderDeposit + gain) * bound(lossBps_, 0, 9_000)) / 10_000;

        _userDeposit(holderDeposit);
        _fundC(principal);
        _reserveEnter(vaultA, principal);
        _gain(vaultA, gain);
        _loss(vaultA, loss);
        vm.warp(block.timestamp + 2 days);

        assertGt(vaultA.totalAssets(), principal, "scenario is solvent");

        uint256 snapshot = vm.snapshotState();
        uint256 tolerance = _settlementRoundingBound() + ORDER_TOLERANCE_WEI;

        OrderResult memory holderFirst = _leave(false, principal);
        assertTrue(vm.revertToState(snapshot), "snapshot restored");
        OrderResult memory cFirst = _leave(true, principal);

        assertTrue(cFirst.cLeft, "C leaves first without a refusal");
        assertEq(cFirst.refusal, bytes4(0), "no refusal when C leaves first");
        assertEq(cFirst.cOut, principal, "C recovers its principal when it leaves first");
        if (holderFirst.cLeft) {
            assertEq(holderFirst.cOut, principal, "C recovers its principal when it leaves last");
        } else {
            assertEq(
                holderFirst.refusal,
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector,
                "the only refusal of C leaving last is the idle rule"
            );
        }
        assertApproxEqAbs(
            holderFirst.holderPayout,
            cFirst.holderPayout,
            tolerance,
            "holder payout does not depend on the order"
        );
    }

    struct OrderResult {
        uint256 holderPayout;
        uint256 cOut;
        bool cLeft;
        bytes4 refusal;
    }

    /// @dev The holder redeems everything and C exits `principal_`, C first or last
    function _leave(bool cFirst_, uint256 principal_) internal returns (OrderResult memory result) {
        if (!cFirst_) {
            result.holderPayout = _holderRedeemsAll();
        }
        uint256 cBefore = usdc.balanceOf(address(vaultC));
        (result.cLeft, result.refusal) = _tryExit(vaultA, principal_);
        result.cOut = usdc.balanceOf(address(vaultC)) - cBefore;
        if (cFirst_) {
            result.holderPayout = _holderRedeemsAll();
        }
    }

    /// @dev The settlement leaves the shares of C worth up to `(N + 2) * E / (O + k) + 2` above the principal (N = 1
    ///      reserve vault, E total assets, O shares of the other holders, k share scale); the holder's side of the
    ///      comparison differs by as much
    function _settlementRoundingBound() internal view returns (uint256) {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        return (3 * preview.totalAssets) / (preview.otherShares + preview.shareScale);
    }

    function _holderRedeemsAll() internal returns (uint256 payout) {
        uint256 before = usdc.balanceOf(USER);
        uint256 shares = vaultA.balanceOf(USER);
        vm.prank(USER);
        vaultA.redeem(shares, USER, USER);
        payout = usdc.balanceOf(USER) - before;
    }

    function _tryExit(PlasmaVault member_, uint256 amount_) internal returns (bool ok, bytes4 selector) {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(supplyFuse),
            abi.encodeCall(ReserveVaultSupplyFuse.exit, (ReserveVaultSupplyFuseExitData(address(member_), amount_)))
        );
        vm.prank(ALPHA);
        (bool success, bytes memory err) = address(vaultC).call(abi.encodeCall(PlasmaVault.execute, (actions)));
        ok = success;
        selector = success || err.length < 4 ? bytes4(0) : bytes4(err);
    }

    function _principalOf(PlasmaVault member_) internal view returns (uint256) {
        return handler.principalOf(address(member_));
    }
}

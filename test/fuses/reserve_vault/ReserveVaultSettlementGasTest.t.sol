// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";

import {PlasmaVaultCloneLib} from "../../test_helpers/PlasmaVaultCloneLib.sol";
import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Gas ceilings of the settlement pre-hook on real clones for one, two and three reserve vaults lending to the
///      member vault A. The overhead of the hook on `deposit` and `withdraw` is the callee-side gas (`vm.lastCallGas`)
///      of the same call from the same state snapshot with the settlement wrapper wired and with no hook at all. The
///      state is warm (the whole test is one transaction), so the numbers do not depend on how a forge version counts
///      cold accesses; each ceiling is the measurement times 1.2 rounded up to the next 5 000 gas.
///      Two states are measured: `writes` (A has gained, so the settlement changes the share balances of the reserve
///      vaults) and `settled` (the settlement ran already and finds nothing to change). The last number is the cost of
///      one `execute` of a reserve vault that exits a part of its principal from A (one `withdraw` of A).
contract ReserveVaultSettlementGasTest is ReserveVaultTestBase {
    address internal constant D_INVESTOR = address(0xD1);
    address internal constant E_INVESTOR = address(0xE1);

    uint256 internal constant PRINCIPAL_EACH = 100_000_000;
    uint256 internal constant FLOW = 1_000_000;
    uint256 internal constant EXIT = 10_000_000;

    // Ceilings of the overhead of the hook (with the wrapper minus without), by number of reserve vaults
    uint256 internal constant DEPOSIT_WRITES_CEILING_N1 = 45_000;
    uint256 internal constant DEPOSIT_WRITES_CEILING_N2 = 75_000;
    uint256 internal constant DEPOSIT_WRITES_CEILING_N3 = 105_000;
    uint256 internal constant DEPOSIT_SETTLED_CEILING_N1 = 45_000;
    uint256 internal constant DEPOSIT_SETTLED_CEILING_N2 = 70_000;
    uint256 internal constant DEPOSIT_SETTLED_CEILING_N3 = 65_000;
    uint256 internal constant WITHDRAW_WRITES_CEILING_N1 = 45_000;
    uint256 internal constant WITHDRAW_WRITES_CEILING_N2 = 75_000;
    uint256 internal constant WITHDRAW_WRITES_CEILING_N3 = 105_000;
    uint256 internal constant WITHDRAW_SETTLED_CEILING_N1 = 45_000;
    uint256 internal constant WITHDRAW_SETTLED_CEILING_N2 = 70_000;
    uint256 internal constant WITHDRAW_SETTLED_CEILING_N3 = 65_000;
    // Ceilings of the whole exit of a reserve vault (execute of the reserve vault, one withdraw of A inside)
    uint256 internal constant EXIT_WRITES_CEILING_N1 = 305_000;
    uint256 internal constant EXIT_WRITES_CEILING_N2 = 330_000;
    uint256 internal constant EXIT_WRITES_CEILING_N3 = 360_000;
    uint256 internal constant EXIT_SETTLED_CEILING_N1 = 300_000;
    uint256 internal constant EXIT_SETTLED_CEILING_N2 = 325_000;
    uint256 internal constant EXIT_SETTLED_CEILING_N3 = 320_000;

    struct Measurement {
        uint256 depositWith;
        uint256 depositWithout;
        uint256 withdrawWith;
        uint256 withdrawWithout;
        uint256 exitCost;
    }

    PlasmaVault internal vaultD;
    PlasmaVault internal vaultE;

    function setUp() public override {
        super.setUp();
        vaultD = _newReserveVault("Reserve D", D_INVESTOR);
        vaultE = _newReserveVault("Reserve E", E_INVESTOR);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Ceilings
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldKeepTheHookOverheadUnderTheCeilingWhenOneReserveVaultSettlesWrites() public {
        Measurement memory m = _measure(1, true);
        _assertOverhead(m.depositWith, m.depositWithout, DEPOSIT_WRITES_CEILING_N1, "deposit");
        _assertOverhead(m.withdrawWith, m.withdrawWithout, WITHDRAW_WRITES_CEILING_N1, "withdraw");
        _assertExit(m.exitCost, EXIT_WRITES_CEILING_N1);
    }

    function testShouldKeepTheHookOverheadUnderTheCeilingWhenTwoReserveVaultsSettleWrites() public {
        Measurement memory m = _measure(2, true);
        _assertOverhead(m.depositWith, m.depositWithout, DEPOSIT_WRITES_CEILING_N2, "deposit");
        _assertOverhead(m.withdrawWith, m.withdrawWithout, WITHDRAW_WRITES_CEILING_N2, "withdraw");
        _assertExit(m.exitCost, EXIT_WRITES_CEILING_N2);
    }

    function testShouldKeepTheHookOverheadUnderTheCeilingWhenThreeReserveVaultsSettleWrites() public {
        Measurement memory m = _measure(3, true);
        _assertOverhead(m.depositWith, m.depositWithout, DEPOSIT_WRITES_CEILING_N3, "deposit");
        _assertOverhead(m.withdrawWith, m.withdrawWithout, WITHDRAW_WRITES_CEILING_N3, "withdraw");
        _assertExit(m.exitCost, EXIT_WRITES_CEILING_N3);
    }

    function testShouldKeepTheHookOverheadUnderTheCeilingWhenOneReserveVaultIsAlreadySettled() public {
        Measurement memory m = _measure(1, false);
        _assertOverhead(m.depositWith, m.depositWithout, DEPOSIT_SETTLED_CEILING_N1, "deposit");
        _assertOverhead(m.withdrawWith, m.withdrawWithout, WITHDRAW_SETTLED_CEILING_N1, "withdraw");
        _assertExit(m.exitCost, EXIT_SETTLED_CEILING_N1);
    }

    function testShouldKeepTheHookOverheadUnderTheCeilingWhenTwoReserveVaultsAreAlreadySettled() public {
        Measurement memory m = _measure(2, false);
        _assertOverhead(m.depositWith, m.depositWithout, DEPOSIT_SETTLED_CEILING_N2, "deposit");
        _assertOverhead(m.withdrawWith, m.withdrawWithout, WITHDRAW_SETTLED_CEILING_N2, "withdraw");
        _assertExit(m.exitCost, EXIT_SETTLED_CEILING_N2);
    }

    function testShouldKeepTheHookOverheadUnderTheCeilingWhenThreeReserveVaultsAreAlreadySettled() public {
        Measurement memory m = _measure(3, false);
        _assertOverhead(m.depositWith, m.depositWithout, DEPOSIT_SETTLED_CEILING_N3, "deposit");
        _assertOverhead(m.withdrawWith, m.withdrawWithout, WITHDRAW_SETTLED_CEILING_N3, "withdraw");
        _assertExit(m.exitCost, EXIT_SETTLED_CEILING_N3);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Measurement
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Builds `n_` reserve vaults lending 100 each to A, makes the state `writes` (A gained 50, nothing settled
    ///      since) or `settled` (the same, then one settlement ran), and measures the calls from snapshots.
    function _measure(uint256 n_, bool writes_) internal returns (Measurement memory m) {
        _prepare(n_, writes_);

        // deposit and withdraw of USER: with the wrapper, then without any hook, from the same state
        uint256 snapshot = vm.snapshotState();
        m.depositWith = _gasOfDeposit();
        vm.revertToState(snapshot);
        snapshot = vm.snapshotState();
        _unwireFlowHooks(vaultA);
        m.depositWithout = _gasOfDeposit();
        vm.revertToState(snapshot);

        snapshot = vm.snapshotState();
        m.withdrawWith = _gasOfWithdraw();
        vm.revertToState(snapshot);
        snapshot = vm.snapshotState();
        _unwireFlowHooks(vaultA);
        m.withdrawWithout = _gasOfWithdraw();
        vm.revertToState(snapshot);

        // exit of the first reserve vault (C): one `execute` with one `withdraw` of A inside
        m.exitCost = _gasOfExit();
    }

    function _prepare(uint256 n_, bool writes_) internal {
        address[] memory reserves = new address[](n_);
        reserves[0] = address(vaultC);
        if (n_ > 1) {
            reserves[1] = address(vaultD);
        }
        if (n_ > 2) {
            reserves[2] = address(vaultE);
        }
        // the grant replaces the list, so all reserve vaults are granted together
        _grantReserveVaults(vaultA, reserves);

        _userDeposit(100_000_000);
        _fundC(PRINCIPAL_EACH);
        _reserveEnter(vaultC, vaultA, PRINCIPAL_EACH);
        if (n_ > 1) {
            _deposit(vaultD, D_INVESTOR, PRINCIPAL_EACH);
            _reserveEnter(vaultD, vaultA, PRINCIPAL_EACH);
        }
        if (n_ > 2) {
            _deposit(vaultE, E_INVESTOR, PRINCIPAL_EACH);
            _reserveEnter(vaultE, vaultA, PRINCIPAL_EACH);
        }

        // USER may redeem (redemption delay), and A gains so that the settlement has shares to move
        vm.warp(block.timestamp + DELAY + 1);
        _gain(vaultA, 50_000_000);
        if (!writes_) {
            _triggerSettlement(vaultA, FLOW);
        }
        // Funds the measured deposit before the snapshots, so that the minting is not inside the measured call
        usdc.mint(USER, FLOW);
        vm.prank(USER);
        usdc.approve(address(vaultA), FLOW);
    }

    function _gasOfDeposit() internal returns (uint256) {
        vm.prank(USER);
        vaultA.deposit(FLOW, USER);
        return vm.lastCallGas().gasTotalUsed;
    }

    function _gasOfWithdraw() internal returns (uint256) {
        vm.prank(USER);
        vaultA.withdraw(FLOW, USER, USER);
        return vm.lastCallGas().gasTotalUsed;
    }

    function _gasOfExit() internal returns (uint256) {
        _reserveExit(vaultC, vaultA, EXIT);
        return vm.lastCallGas().gasTotalUsed;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Assertions
    // ---------------------------------------------------------------------------------------------------------------

    function _assertOverhead(uint256 with_, uint256 without_, uint256 ceiling_, string memory what_) internal pure {
        assertGt(with_, without_, string.concat(what_, ": the wrapper costs nothing, nothing was measured"));
        assertLe(with_ - without_, ceiling_, string.concat(what_, ": hook overhead above the ceiling"));
    }

    function _assertExit(uint256 exitCost_, uint256 ceiling_) internal pure {
        assertGt(exitCost_, 0, "exit: nothing was measured");
        assertLe(exitCost_, ceiling_, "exit: cost above the ceiling");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Wiring of an additional reserve vault
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Clone wired like C: market 61 with A as the substrate and the same fuse, deposits and redemptions on A
    ///      allowed without delay, `investor_` whitelisted so that the reserve vault can be funded
    function _newReserveVault(string memory name_, address investor_) internal returns (PlasmaVault reserve) {
        reserve = PlasmaVaultCloneLib.clone(plasmaVaultImpl);
        vm.label(address(reserve), name_);

        address[] memory whitelist = new address[](3);
        whitelist[0] = address(vaultA);
        whitelist[1] = address(vaultB);
        whitelist[2] = investor_;
        address[] memory updaters = new address[](1);
        updaters[0] = ATOMIST;
        _deployVault(reserve, name_, whitelist, updaters, address(usdc));

        address[] memory members = new address[](1);
        members[0] = address(vaultA);
        _addFuse(reserve, address(supplyFuse));
        _addMarket(reserve, RESERVE_MARKET, address(balanceFuse), _toSubstrates(members));

        vm.prank(ATOMIST);
        accessManagerA.grantRole(Roles.WHITELIST_ROLE, address(reserve), 0);
        address[] memory exempt = new address[](1);
        exempt[0] = address(reserve);
        vm.prank(OWNER);
        PlasmaVaultGovernance(address(vaultA)).setRedemptionDelayExemption(exempt, true);
    }
}

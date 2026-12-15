// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {stdError} from "forge-std/StdError.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {IPlasmaVaultBase} from "../../../contracts/interfaces/IPlasmaVaultBase.sol";
import {IReserveVaultMemberVault} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultMemberVault.sol";
import {ReserveVaultSupplyFuse} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";

import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {PlasmaVaultCloneLib} from "../../test_helpers/PlasmaVaultCloneLib.sol";
import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Code that replaces the code of the member vault in one test, so that the real `PlasmaVaultBase` runs a mint in
///      the member vault's own storage: the member vault delegates its token logic to the base exactly like this.
contract MemberVaultMintProbe {
    function mintShares(address plasmaVaultBase_, address to_, uint256 value_) external {
        (bool success, bytes memory result) = plasmaVaultBase_.delegatecall(
            abi.encodeCall(IPlasmaVaultBase.updateInternal, (address(0), to_, value_))
        );
        if (!success) {
            assembly ("memory-safe") {
                revert(add(result, 0x20), mload(result))
            }
        }
    }
}

/// @dev Two reserve vaults, C and D, lend to the same member vault A (market 62 of A lists both, in this order).
///      Real clones, real `execute` of both reserve vaults, real settlement hook. Share scale of A is 100, so the
///      first deposit of 100 USDC mints about 1e10 shares. The old holder X is USER.
contract ReserveVaultTwoReservesTest is ReserveVaultTestBase {
    bytes32 internal constant SETTLED_EVENT =
        keccak256("ReserveVaultSettlementPreHookSettled(address,address,uint256,uint256,uint256,uint256,bool)");

    address internal constant D_INVESTOR = address(0xD1);

    /// @dev Second reserve vault
    PlasmaVault internal vaultD;
    IporFusionAccessManager internal accessManagerD;

    function setUp() public override {
        super.setUp();

        vaultD = PlasmaVaultCloneLib.clone(plasmaVaultImpl);
        vm.label(address(vaultD), "vaultD");

        address[] memory whitelistD = new address[](3);
        whitelistD[0] = address(vaultA);
        whitelistD[1] = address(vaultB);
        whitelistD[2] = D_INVESTOR;
        address[] memory updatersD = new address[](1);
        updatersD[0] = ATOMIST;
        (accessManagerD, , ) = _deployVault(vaultD, "Reserve D", whitelistD, updatersD, address(usdc));

        // D: market 61 with A as the substrate and the same fuse as C
        address[] memory members = new address[](1);
        members[0] = address(vaultA);
        _addFuse(vaultD, address(supplyFuse));
        _addMarket(vaultD, RESERVE_MARKET, address(balanceFuse), _toSubstrates(members));

        // A: D may deposit and withdraw like C, and market 62 lists D after C
        vm.prank(ATOMIST);
        accessManagerA.grantRole(Roles.WHITELIST_ROLE, address(vaultD), 0);
        address[] memory exempt = new address[](1);
        exempt[0] = address(vaultD);
        vm.prank(OWNER);
        PlasmaVaultGovernance(address(vaultA)).setRedemptionDelayExemption(exempt, true);
        address[] memory bothReserves = new address[](2);
        bothReserves[0] = address(vaultC);
        bothReserves[1] = address(vaultD);
        _grantReserveVaults(vaultA, bothReserves);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _fundD(uint256 assets_) internal {
        _deposit(vaultD, D_INVESTOR, assets_);
    }

    /// @dev Value in A's asset of the shares `holder_` holds right now
    function _valueOf(address holder_) internal view returns (uint256) {
        return vaultA.convertToAssets(vaultA.balanceOf(holder_));
    }

    /// @dev Value of `holder_`'s shares of A right after the settlement of the current state (from the preview)
    function _valueAfterSettlement(address holder_) internal view returns (uint256) {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        uint256 shares = vaultA.balanceOf(holder_);
        uint256 supply = preview.otherShares;
        for (uint256 i; i < preview.targetShares.length; ++i) {
            supply += preview.targetShares[i];
            if (preview.reserveVaults[i] == holder_) {
                shares = preview.targetShares[i];
            }
        }
        return Math.mulDiv(shares, preview.totalAssets + 1, supply + preview.shareScale);
    }

    /// @dev X deposits 100 into A, C and D are funded with 100 each and enter 100 each (no price change in between)
    function _openTwoPositions() internal {
        _userDeposit(100_000_000);
        _fundC(100_000_000);
        _reserveEnter(vaultA, 100_000_000);
        _fundD(100_000_000);
        _reserveEnter(vaultD, vaultA, 100_000_000);
        assertEq(_principal(vaultA), 100_000_000, "C principal");
        assertEq(_principal(vaultD, vaultA), 100_000_000, "D principal");
        assertEq(vaultA.totalAssets(), 300_000_000, "A holds 300");
    }

    function _settledEvents(Vm.Log[] memory logs_) internal view returns (Vm.Log[] memory events) {
        uint256 count;
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultA) && logs_[i].topics[0] == SETTLED_EVENT) {
                ++count;
            }
        }
        events = new Vm.Log[](count);
        count = 0;
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultA) && logs_[i].topics[0] == SETTLED_EVENT) {
                events[count++] = logs_[i];
            }
        }
    }

    function _decodeSettled(
        Vm.Log memory log_
    )
        internal
        pure
        returns (address reserveVault, uint256 principal, uint256 sharesBefore, uint256 sharesAfter, bool insolvent)
    {
        (, reserveVault, principal, sharesBefore, sharesAfter, , insolvent) = abi.decode(
            log_.data,
            (address, address, uint256, uint256, uint256, uint256, bool)
        );
    }

    function _redeemAllOf(PlasmaVault reserve_) internal returns (uint256 assets) {
        uint256 shares = vaultA.balanceOf(address(reserve_));
        vm.prank(address(reserve_));
        assets = vaultA.redeem(shares, address(reserve_), address(reserve_));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Solvent member vault
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldKeepEachReserveVaultWorthItsPrincipalWhenTheSecondEntersAtAnotherPrice() public {
        // given: X deposits 100, C enters 100, A gains 100, D enters 100 at the higher share price, A gains 50 more
        _userDeposit(100_000_000);
        _fundC(100_000_000);
        _reserveEnter(vaultA, 100_000_000);
        _gain(vaultA, 100_000_000);
        _fundD(100_000_000);
        _reserveEnter(vaultD, vaultA, 100_000_000);
        _gain(vaultA, 50_000_000);

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertFalse(preview.insolvent, "solvent");
        assertEq(preview.reserveVaults.length, 2, "two reserve vaults");
        assertEq(preview.reserveVaults[0], address(vaultC), "C first");
        assertEq(preview.reserveVaults[1], address(vaultD), "D second");
        assertEq(preview.principals[0], 100_000_000, "C principal");
        assertEq(preview.principals[1], 100_000_000, "D principal");
        assertEq(preview.totalAssets, 450_000_000, "A holds 450");

        // then: the entries happened at different prices, so the two holdings differ before the settlement
        assertEq(preview.currentShares[0], 5_000_000_026, "C shares before");
        assertEq(preview.currentShares[1], 5_000_000_025, "D shares before");

        // when: a deposit of another account settles both
        vm.recordLogs();
        _triggerSettlement(vaultA, 1_000_000);
        Vm.Log[] memory events = _settledEvents(vm.getRecordedLogs());

        // then: one event per reserve vault, in the order of the substrates
        assertEq(events.length, 2, "two settlement events");
        (
            address reserveVault,
            uint256 principal,
            uint256 sharesBefore,
            uint256 sharesAfter,
            bool insolvent
        ) = _decodeSettled(events[0]);
        assertEq(reserveVault, address(vaultC), "event 0: C");
        assertEq(principal, 100_000_000, "event 0: principal");
        assertEq(sharesBefore, 5_000_000_026, "event 0: shares before");
        assertEq(sharesAfter, 4_000_000_025, "event 0: shares after");
        assertFalse(insolvent, "event 0: solvent");
        (reserveVault, principal, sharesBefore, sharesAfter, insolvent) = _decodeSettled(events[1]);
        assertEq(reserveVault, address(vaultD), "event 1: D");
        assertEq(principal, 100_000_000, "event 1: principal");
        assertEq(sharesBefore, 5_000_000_025, "event 1: shares before");
        assertEq(sharesAfter, 4_000_000_025, "event 1: shares after");
        assertFalse(insolvent, "event 1: solvent");

        // then: both are worth exactly their principal and the old holder keeps all the gains
        assertEq(vaultA.balanceOf(address(vaultC)), 4_000_000_025, "C shares");
        assertEq(vaultA.balanceOf(address(vaultD)), 4_000_000_025, "D shares");
        assertEq(_valueOf(address(vaultC)), 100_000_000, "C is worth its principal");
        assertEq(_valueOf(address(vaultD)), 100_000_000, "D is worth its principal");
        assertEq(vaultA.totalAssets(), 451_000_000, "A holds 451");
        assertApproxEqAbs(_valueOf(USER), 250_000_000, 2, "X keeps the gains");

        // and: a second settlement of the same state changes nothing
        IReserveVaultSettlementPreHook.SettlementPreview memory again = _previewSettlement(vaultA);
        assertEq(again.targetShares[0], again.currentShares[0], "C target is the balance");
        assertEq(again.targetShares[1], again.currentShares[1], "D target is the balance");

        // when: both take their whole principal back, one after the other
        uint256 cBefore = usdc.balanceOf(address(vaultC));
        uint256 dBefore = usdc.balanceOf(address(vaultD));
        _reserveExit(vaultC, vaultA, 100_000_000);
        _reserveExit(vaultD, vaultA, 100_000_000);

        // then: each got exactly the principal and the other holders keep the rest
        assertEq(usdc.balanceOf(address(vaultC)) - cBefore, 100_000_000, "C got its principal");
        assertEq(usdc.balanceOf(address(vaultD)) - dBefore, 100_000_000, "D got its principal");
        assertEq(_principal(vaultC, vaultA), 0, "C principal is zero");
        assertEq(_principal(vaultD, vaultA), 0, "D principal is zero");
        assertEq(vaultA.totalAssets(), 251_000_000, "A keeps 251 for the others");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Insolvent member vault
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldSplitTheAssetsBetweenTheReserveVaultsByTheirSharesWhenInsolvent() public {
        // given: X holds 100, C and D lent 100 each at the same price, A fell from 300 to 150
        _openTwoPositions();
        _loss(vaultA, 150_000_000);
        vm.warp(block.timestamp + 2 days);

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertTrue(preview.insolvent, "insolvent");
        assertEq(preview.totalAssets, 150_000_000, "A holds 150");
        assertEq(preview.totalPrincipal, 200_000_000, "principal is 200");
        assertEq(preview.otherShares, 10_000_000_000, "X shares");
        assertEq(preview.currentShares[0], 10_000_000_002, "C shares before");
        assertEq(preview.currentShares[1], 10_000_000_000, "D shares before");

        // then: the reserve vaults hold O * (G + 1) shares together, split by their current shares
        assertEq(preview.targetShares[0], 750_000_005_075_000_000, "C target");
        assertEq(preview.targetShares[1], 750_000_004_925_000_000, "D target");
        assertEq(
            preview.targetShares[0] + preview.targetShares[1],
            preview.otherShares * (preview.totalAssets + 1),
            "targets add up to O * (G + 1)"
        );

        // then: C is worth 75, D 75 less one wei of rounding and X nothing
        assertEq(_valueAfterSettlement(address(vaultC)), 75_000_000, "C after the settlement");
        assertEq(_valueAfterSettlement(address(vaultD)), 74_999_999, "D after the settlement");
        assertEq(_valueAfterSettlement(USER), 0, "X after the settlement");

        // when: C takes 1 out, which settles both reserve vaults
        vm.recordLogs();
        _reserveExit(vaultC, vaultA, 1_000_000);
        Vm.Log[] memory events = _settledEvents(vm.getRecordedLogs());

        // then: two events in the order of the substrates, with the numbers of the preview
        assertEq(events.length, 2, "two settlement events");
        (
            address reserveVault,
            uint256 principal,
            uint256 sharesBefore,
            uint256 sharesAfter,
            bool insolvent
        ) = _decodeSettled(events[0]);
        assertEq(reserveVault, address(vaultC), "event 0: C");
        assertEq(principal, 100_000_000, "event 0: principal");
        assertEq(sharesBefore, 10_000_000_002, "event 0: shares before");
        assertEq(sharesAfter, 750_000_005_075_000_000, "event 0: shares after");
        assertTrue(insolvent, "event 0: insolvent");
        (reserveVault, principal, sharesBefore, sharesAfter, insolvent) = _decodeSettled(events[1]);
        assertEq(reserveVault, address(vaultD), "event 1: D");
        assertEq(principal, 100_000_000, "event 1: principal");
        assertEq(sharesBefore, 10_000_000_000, "event 1: shares before");
        assertEq(sharesAfter, 750_000_004_925_000_000, "event 1: shares after");
        assertTrue(insolvent, "event 1: insolvent");

        // and: the old holder is blocked and the reserve vaults are not
        vm.expectRevert(
            abi.encodeWithSelector(
                IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookMemberInsolvent.selector,
                149_000_000,
                199_000_000
            )
        );
        vm.prank(USER);
        vaultA.redeem(1, USER, USER);
    }

    function testShouldShiftTheSplitWhenAHolderMovesItsSharesToOneReserveVaultBeforeTheInsolventSettlement() public {
        // given: X holds 100, C and D lent 100 each at the same price, and X holds the transfer role on A
        _openTwoPositions();
        vm.prank(TestAddresses.ADMIN);
        accessManagerA.grantRole(Roles.TECH_VAULT_TRANSFER_SHARES_ROLE, USER, 0);

        // when: X moves all its shares to C (a transfer is not one of the hooked selectors, so nothing is settled), and
        // then A falls from 300 to 150
        vm.warp(block.timestamp + 2 days);
        uint256 xShares = vaultA.balanceOf(USER);
        vm.prank(USER);
        vaultA.transfer(address(vaultC), xShares);
        _loss(vaultA, 150_000_000);
        vm.warp(block.timestamp + 2 days);

        // then: nobody else holds shares, so the reserve vaults keep what they hold and are weighted by it
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertTrue(preview.insolvent, "insolvent");
        assertEq(preview.totalAssets, 150_000_000, "A holds 150");
        assertEq(preview.otherShares, 0, "no other holders");
        assertEq(vaultA.balanceOf(USER), 0, "X holds nothing");
        assertEq(preview.currentShares[0], 10_000_000_002 + xShares, "C shares before");
        assertEq(preview.currentShares[1], 10_000_000_000, "D shares before");
        assertEq(preview.targetShares[0], preview.currentShares[0], "C keeps the transferred shares");
        assertEq(preview.targetShares[1], preview.currentShares[1], "D keeps its shares");

        // then: C is worth 100 and D 50 instead of 75 each
        uint256 cValue = _valueAfterSettlement(address(vaultC));
        uint256 dValue = _valueAfterSettlement(address(vaultD));
        assertEq(cValue, 100_000_000, "C after the settlement");
        assertEq(dValue, 50_000_000, "D after the settlement");

        // when: D takes 1 out, which settles both reserve vaults
        vm.recordLogs();
        _reserveExit(vaultD, vaultA, 1_000_000);
        Vm.Log[] memory events = _settledEvents(vm.getRecordedLogs());

        // then: the settlement ran and changed no share count (an unchanged count emits nothing), so the shares received
        // by the transfer are not burned in the insolvent branch
        assertEq(events.length, 0, "no share count changed");
        assertEq(vaultA.balanceOf(address(vaultC)), 10_000_000_002 + xShares, "C still holds the transferred shares");
    }

    function testShouldPayTheSameWhateverTheExitOrderWhenInsolvent() public {
        uint256 snapshot = vm.snapshotState();

        (uint256 cGotCFirst, uint256 dGotCFirst, uint256 leftCFirst) = _drainBothAfterTheLoss(true);

        vm.revertToState(snapshot);
        (uint256 cGotDFirst, uint256 dGotDFirst, uint256 leftDFirst) = _drainBothAfterTheLoss(false);

        // then: whoever goes first, each reserve vault got 75 less one wei and 2 wei stay in A
        assertEq(cGotCFirst, 74_999_999, "C first: C got");
        assertEq(dGotCFirst, 74_999_999, "C first: D got");
        assertEq(leftCFirst, 2, "C first: left in A");
        assertEq(cGotDFirst, 74_999_999, "D first: C got");
        assertEq(dGotDFirst, 74_999_999, "D first: D got");
        assertEq(leftDFirst, 2, "D first: left in A");
        assertEq(cGotCFirst + dGotCFirst + leftCFirst, 150_000_000, "all the assets are accounted for");
    }

    /// @dev A holds 150 against a principal of 200 (100 each). The reserve vault that goes first takes 74.999 through
    ///      the fuse, the other one the same, then both redeem the rest of their shares directly.
    function _drainBothAfterTheLoss(bool cFirst_) internal returns (uint256 cGot, uint256 dGot, uint256 left) {
        _openTwoPositions();
        _loss(vaultA, 150_000_000);
        vm.warp(block.timestamp + 2 days);

        uint256 cBefore = usdc.balanceOf(address(vaultC));
        uint256 dBefore = usdc.balanceOf(address(vaultD));
        PlasmaVault first = cFirst_ ? vaultC : vaultD;
        PlasmaVault second = cFirst_ ? vaultD : vaultC;

        _reserveExit(first, vaultA, 74_999_000);
        _reserveExit(second, vaultA, 74_999_000);
        _redeemAllOf(first);
        _redeemAllOf(second);

        cGot = usdc.balanceOf(address(vaultC)) - cBefore;
        dGot = usdc.balanceOf(address(vaultD)) - dBefore;
        left = vaultA.totalAssets();
    }

    function testShouldPassTheRestToTheOtherReserveVaultAfterAnAsymmetricExitAndARecovery() public {
        // given: A holds 150 against 100 + 100, C takes out everything it can, D stays in
        _openTwoPositions();
        _loss(vaultA, 150_000_000);
        vm.warp(block.timestamp + 2 days);
        _reserveExit(vaultC, vaultA, 74_999_000);
        _redeemAllOf(vaultC);
        assertEq(vaultA.totalAssets(), 75_000_000, "A holds 75");
        assertEq(_principal(vaultC, vaultA), 25_001_000, "C principal left");
        assertEq(_valueAfterSettlement(address(vaultD)), 74_999_999, "D is worth all of it");

        // when: A recovers 30 (still short of the principal 125 that remains)
        _gain(vaultA, 30_000_000);
        assertEq(vaultA.totalAssets(), 105_000_000, "A holds 105");
        assertTrue(_previewSettlement(vaultA).insolvent, "still insolvent");

        // then: D is worth more than its principal while C waits
        assertEq(_valueAfterSettlement(address(vaultD)), 104_999_999, "D above its principal");

        // and: the fuse does not pay D more than its principal
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector,
                address(vaultA),
                100_000_001,
                100_000_000
            )
        );
        _reserveExit(vaultD, vaultA, 100_000_001);

        // when: D takes its principal
        uint256 dBefore = usdc.balanceOf(address(vaultD));
        _reserveExit(vaultD, vaultA, 100_000_000);

        // then: D got exactly 100 and 5 are left for C
        assertEq(usdc.balanceOf(address(vaultD)) - dBefore, 100_000_000, "D got its principal");
        assertEq(_principal(vaultD, vaultA), 0, "D principal is zero");
        assertEq(vaultA.totalAssets(), 5_000_000, "A holds 5");
        assertEq(_valueAfterSettlement(address(vaultC)), 5_000_000, "the rest passes to C");

        // when: the next settlement moves the shares from D to C
        _triggerSettlement(vaultA, 1);

        // then: C holds the shares and D none
        assertEq(vaultA.balanceOf(address(vaultD)), 0, "D holds no shares");
        assertEq(_valueOf(address(vaultC)), 5_000_000, "C is worth the rest");

        // when: C takes it
        uint256 cBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultC, vaultA, 4_999_000);
        _redeemAllOf(vaultC);

        // then: C got all 5
        assertEq(usdc.balanceOf(address(vaultC)) - cBefore, 5_000_000, "C got the rest");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Order of the mutations
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldSettleAtTheMaximumSupplyOnlyBecauseBurnsGoBeforeMints() public {
        // given: a solvent A (300 against a principal of 200) whose supply is the largest possible number: C, first in
        // the substrate order, holds nothing and must get a mint, D holds all the rest and must be burned
        _openTwoPositions();
        uint256 others = vaultA.balanceOf(USER);
        deal(address(vaultA), address(vaultC), 0, true);
        deal(address(vaultA), address(vaultD), type(uint256).max - others, true);
        assertEq(vaultA.totalSupply(), type(uint256).max, "the supply is at its maximum");

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertFalse(preview.insolvent, "solvent");
        assertFalse(preview.limitReached, "the result fits");
        assertEq(preview.reserveVaults[0], address(vaultC), "C first");
        assertEq(preview.reserveVaults[1], address(vaultD), "D second");
        uint256 cMint = preview.targetShares[0] - preview.currentShares[0];
        assertGt(cMint, 0, "C must be minted shares");
        assertLt(preview.targetShares[1], preview.currentShares[1], "D must be burned");
        assertEq(preview.targetShares[0], 10_000_000_002, "C target");
        assertEq(preview.targetShares[1], 10_000_000_002, "D target");

        // then: minting C first would overflow the supply, shown with the real PlasmaVaultBase in A's own storage
        uint256 snapshot = vm.snapshotState();
        address plasmaVaultBase = IReserveVaultMemberVault(address(vaultA)).PLASMA_VAULT_BASE();
        vm.etch(address(vaultA), address(new MemberVaultMintProbe()).code);
        vm.expectRevert(stdError.arithmeticError);
        MemberVaultMintProbe(address(vaultA)).mintShares(plasmaVaultBase, address(vaultC), cMint);
        vm.revertToState(snapshot);

        // when: a deposit of another account settles
        vm.recordLogs();
        uint256 triggererShares = _triggerSettlement(vaultA, 1_000_000);
        Vm.Log[] memory events = _settledEvents(vm.getRecordedLogs());

        // then: the burn went first, so the mint fits
        assertEq(vaultA.balanceOf(address(vaultC)), 10_000_000_002, "C got its shares");
        assertEq(vaultA.balanceOf(address(vaultD)), 10_000_000_002, "D was burned to its target");
        assertEq(vaultA.totalSupply(), others + 20_000_000_004 + triggererShares, "supply after the settlement");
        assertEq(_valueOf(address(vaultC)), 100_000_000, "C is worth its principal");
        assertEq(_valueOf(address(vaultD)), 100_000_000, "D is worth its principal");

        // and: one event per reserve vault, in the order of the substrates
        assertEq(events.length, 2, "two settlement events");
        (address reserveVault, , uint256 sharesBefore, uint256 sharesAfter, ) = _decodeSettled(events[0]);
        assertEq(reserveVault, address(vaultC), "event 0: C");
        assertEq(sharesBefore, 0, "event 0: shares before");
        assertEq(sharesAfter, 10_000_000_002, "event 0: shares after");
        (reserveVault, , sharesBefore, sharesAfter, ) = _decodeSettled(events[1]);
        assertEq(reserveVault, address(vaultD), "event 1: D");
        assertEq(sharesBefore, type(uint256).max - others, "event 1: shares before");
        assertEq(sharesAfter, 10_000_000_002, "event 1: shares after");
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {ReserveVaultSupplyFuse} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev A contract that prices a holder's position in a vault through `convertToAssets`, the way a parent vault or a
///      dispatcher that reports the net asset value of its position does.
contract ShareValueReader {
    function positionValue(PlasmaVault vault_, address holder_) external view returns (uint256) {
        return vault_.convertToAssets(vault_.balanceOf(holder_));
    }
}

/// @dev Between two settlements the ERC-4626 views of a member vault price shares on the share count of the last
///      settlement. The settlement runs only inside the six flow selectors and mints or burns the shares of the
///      reserve vault without `Deposit` and `Withdraw` events. Real clones, real settlement hook, real asset transfers.
///      Scenario: X and Y deposit 450 each into A, C enters 100, then A loses or gains 100.
contract ReserveVaultStaleViewsTest is ReserveVaultTestBase {
    uint256 internal constant DEPOSIT_EACH = 450_000_000;
    uint256 internal constant MOVE = 100_000_000;

    ShareValueReader internal reader;
    uint256 internal xShares;
    uint256 internal yShares;

    function setUp() public override {
        super.setUp();
        reader = new ShareValueReader();
        xShares = _deposit(vaultA, USER, DEPOSIT_EACH);
        yShares = _deposit(vaultA, USER_2, DEPOSIT_EACH);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        vm.warp(block.timestamp + 2 days);
    }

    function _cPosition() internal view returns (uint256) {
        return vaultA.convertToAssets(vaultA.balanceOf(address(vaultC)));
    }

    function testShouldShowOldPriceInPreviewAndPayLessOnRedeemAfterLoss() public {
        // given: A loses 100 and no flow selector has run since
        uint256 supplyBefore = vaultA.totalSupply();
        _loss(vaultA, MOVE);

        // then: the views price X's shares on the stale share count
        assertEq(vaultA.totalSupply(), supplyBefore, "supply is stale");
        assertEq(vaultA.previewRedeem(xShares), 405_000_000, "stale preview of X");
        assertEq(vaultA.maxWithdraw(USER), 405_000_000, "stale max withdraw of X");
        assertEq(_cPosition(), 90_000_000, "C's shares are worth less than the principal in the views");

        // when: X redeems
        vm.prank(USER);
        uint256 paid = vaultA.redeem(xShares, USER, USER);

        // then: the settlement ran first, so the payout is below the preview
        assertEq(paid, 400_000_000, "redeem pays");
        assertEq(usdc.balanceOf(USER), paid, "X received");
        assertLt(paid, 405_000_000, "execution is worse than the preview");
        assertGt(vaultA.totalSupply(), supplyBefore - xShares, "the settlement minted shares to C");
    }

    function testShouldRevertWithdrawOfMaxWithdrawAfterLoss() public {
        // given
        _loss(vaultA, MOVE);
        uint256 staleMax = vaultA.maxWithdraw(USER);
        assertEq(staleMax, 405_000_000, "stale max withdraw");

        // when / then: the hook settles first and the real maximum is below the stale one
        vm.expectRevert(
            abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector, USER, staleMax, 400_000_000)
        );
        vm.prank(USER);
        vaultA.withdraw(staleMax, USER, USER);

        // and: after the settlement the view shows the real maximum, which can be withdrawn
        _triggerSettlement(vaultA, 1_000_000);
        uint256 settledMax = vaultA.maxWithdraw(USER);
        assertLt(settledMax, staleMax, "max withdraw fell");
        vm.prank(USER);
        vaultA.withdraw(settledMax, USER, USER);
        assertEq(usdc.balanceOf(USER), settledMax, "X received the settled maximum");
    }

    function testShouldPayMoreThanPreviewOnRedeemAfterGain() public {
        // given: A gains 100 and no flow selector has run since
        _gain(vaultA, MOVE);
        uint256 preview = vaultA.previewRedeem(xShares);
        assertEq(preview, 494_999_999, "stale preview of X");

        // when
        vm.prank(USER);
        uint256 paid = vaultA.redeem(xShares, USER, USER);

        // then: C's excess shares were burned first, so the others are worth more
        assertEq(paid, 499_999_999, "redeem pays");
        assertGt(paid, preview, "execution is better than the preview");
    }

    function testShouldKeepOldPriceForReaderUntilNextDepositOrWithdrawal() public {
        // given
        uint256 before = reader.positionValue(vaultA, USER);
        assertEq(before, DEPOSIT_EACH, "price before the loss");
        _loss(vaultA, MOVE);

        // then: the reader still sees the old price
        uint256 stale = reader.positionValue(vaultA, USER);
        assertEq(stale, 405_000_000, "reader value is stale");
        assertEq(vaultA.totalAssets(), 900_000_000, "assets are fresh, shares are stale");

        // when: any flow selector runs
        _triggerSettlement(vaultA, 1_000_000);

        // then: the reader sees the settled price
        uint256 settled = reader.positionValue(vaultA, USER);
        assertEq(settled, 400_000_000, "reader value after a deposit");
        assertLt(settled, stale, "the position is worth less");

        // when: a loss again, then a withdrawal settles
        _loss(vaultA, MOVE / 2);
        uint256 staleAgain = reader.positionValue(vaultA, USER);
        assertEq(staleAgain, 377_802_441, "stale again, priced on the old share count");
        vm.prank(USER_2);
        vaultA.withdraw(1_000_000, USER_2, USER_2);
        assertLt(reader.positionValue(vaultA, USER), staleAgain, "settled by the withdrawal");
    }

    function testShouldChangeSupplyWithoutDepositAndWithdrawEventsOfC() public {
        // given
        _loss(vaultA, MOVE);
        uint256 cSharesBefore = vaultA.balanceOf(address(vaultC));
        uint256 supplyBefore = vaultA.totalSupply();

        // when: a deposit by another account runs the settlement
        vm.recordLogs();
        uint256 minted = _triggerSettlement(vaultA, 1_000_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: C's shares and the supply grew by more than the depositor's shares
        uint256 cSharesAfter = vaultA.balanceOf(address(vaultC));
        assertGt(cSharesAfter, cSharesBefore, "C got shares");
        assertEq(vaultA.totalSupply(), supplyBefore + minted + (cSharesAfter - cSharesBefore), "supply change");

        // and: the only Deposit is the depositor's, nothing is emitted for C and no Withdraw at all
        uint256 deposits;
        uint256 withdrawals;
        uint256 settled;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vaultA)) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic == keccak256("Deposit(address,address,uint256,uint256)")) {
                ++deposits;
                assertEq(logs[i].topics[1], bytes32(uint256(uint160(TRIGGERER))), "Deposit is the depositor's");
            } else if (topic == keccak256("Withdraw(address,address,address,uint256,uint256)")) {
                ++withdrawals;
            } else if (topic == IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled.selector) {
                ++settled;
            }
        }
        assertEq(deposits, 1, "one Deposit");
        assertEq(withdrawals, 0, "no Withdraw");
        assertEq(settled, 1, "one settlement event");
    }

    function testShouldBurnSupplyWithoutWithdrawEventsOfCAfterGain() public {
        // given
        _gain(vaultA, MOVE);
        uint256 cSharesBefore = vaultA.balanceOf(address(vaultC));

        // when: a withdrawal by another account runs the settlement
        vm.recordLogs();
        vm.prank(USER);
        vaultA.withdraw(1_000_000, USER, USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: C's excess shares were burned
        assertLt(vaultA.balanceOf(address(vaultC)), cSharesBefore, "C lost shares");

        // and: the only Withdraw is the withdrawer's, no Deposit at all
        uint256 deposits;
        uint256 withdrawals;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(vaultA)) continue;
            bytes32 topic = logs[i].topics[0];
            if (topic == keccak256("Deposit(address,address,uint256,uint256)")) {
                ++deposits;
            } else if (topic == keccak256("Withdraw(address,address,address,uint256,uint256)")) {
                ++withdrawals;
                assertEq(logs[i].topics[1], bytes32(uint256(uint160(USER))), "Withdraw is the withdrawer's");
            }
        }
        assertEq(deposits, 0, "no Deposit");
        assertEq(withdrawals, 1, "one Withdraw");
    }

    function testShouldPreviewSettledStateWithoutTransaction() public {
        // given
        _loss(vaultA, MOVE);
        uint256 cSharesBefore = vaultA.balanceOf(address(vaultC));
        uint256 supplyBefore = vaultA.totalSupply();

        // when: the preview is read without a transaction
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);

        // then: it shows the state that the next settlement writes, while the views are unchanged
        assertEq(preview.currentShares[0], cSharesBefore, "current shares");
        assertGt(preview.targetShares[0], preview.currentShares[0], "target shares");
        assertEq(preview.totalAssets, vaultA.totalAssets(), "total assets");
        assertEq(preview.totalPrincipal, PRINCIPAL, "principal");
        assertEq(vaultA.totalSupply(), supplyBefore, "supply unchanged by the read");
        assertEq(vaultA.balanceOf(address(vaultC)), cSharesBefore, "C shares unchanged by the read");

        // when: a flow selector runs
        _triggerSettlement(vaultA, 1_000_000);

        // then: the settlement wrote the previewed share count
        assertEq(vaultA.balanceOf(address(vaultC)), preview.targetShares[0], "settled to the preview");
        assertEq(_previewSettlement(vaultA).targetShares[0], _previewSettlement(vaultA).currentShares[0], "settled");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Insolvency: the redeem of another holder reverts and undoes the settlement
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev A falls to 80 against the principal of 100
    function _makeInsolvent() internal {
        _loss(vaultA, 920_000_000);
        assertTrue(_previewSettlement(vaultA).insolvent, "insolvent");
        assertEq(vaultA.totalAssets(), 80_000_000, "A holds 80");
    }

    function testShouldKeepViewsStaleWhenRedeemOfOtherHolderRevertsInInsolvency() public {
        // given
        _makeInsolvent();
        uint256 valueBefore = vaultA.convertToAssets(xShares);
        uint256 supplyBefore = vaultA.totalSupply();
        uint256 cSharesBefore = vaultA.balanceOf(address(vaultC));
        assertGt(valueBefore, 0, "the views still price X's shares");
        assertGt(_previewSettlement(vaultA).targetShares[0], cSharesBefore, "a settlement would move shares to C");

        // when: X redeems, the hook settles and then blocks the call, which undoes the settlement
        vm.expectRevert(
            abi.encodeWithSelector(
                IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookMemberInsolvent.selector,
                80_000_000,
                PRINCIPAL
            )
        );
        vm.prank(USER);
        vaultA.redeem(xShares, USER, USER);

        // then: nothing was persisted, the view of X is unchanged
        assertEq(vaultA.convertToAssets(xShares), valueBefore, "X's value is unchanged");
        assertEq(vaultA.totalSupply(), supplyBefore, "supply is unchanged");
        assertEq(vaultA.balanceOf(address(vaultC)), cSharesBefore, "C's shares are unchanged");
        assertEq(reader.positionValue(vaultA, USER), valueBefore, "the reader still sees the old price");
    }

    function testShouldAlignViewsWithOneWeiReserveExitInInsolvency() public {
        // given
        _makeInsolvent();
        uint256 valueBefore = vaultA.convertToAssets(xShares);
        uint256 target = _previewSettlement(vaultA).targetShares[0];
        assertGt(vaultA.maxWithdraw(address(vaultC)), 0, "C holds a position");
        assertGt(usdc.balanceOf(address(vaultA)), 11, "idle is above 11 wei");

        // when: C exits one wei through the fuse; the exit is a reserve vault withdraw, so the settlement persists
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 1);

        // then: the shares of C are the settled ones and the views price X on them
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 1, "C received one wei");
        uint256 cShares = vaultA.balanceOf(address(vaultC));
        assertLe(cShares, target, "C holds the settled shares minus those the exit burned");
        assertGt(cShares, target - target / 1_000_000, "the exit burned a negligible part of the settled shares");
        assertLt(vaultA.convertToAssets(xShares), valueBefore, "X's value fell");
        assertEq(vaultA.convertToAssets(xShares), 0, "X's shares are worth nothing after the settlement");
        assertEq(reader.positionValue(vaultA, USER), 0, "the reader sees the settled price");
    }

    function testShouldAlignViewsWithOneWeiWhitelistedDepositInInsolvency() public {
        // given
        _makeInsolvent();
        uint256 valueBefore = vaultA.convertToAssets(xShares);
        uint256 target = _previewSettlement(vaultA).targetShares[0];

        // when: a whitelisted account deposits one wei; the deposit is not blocked and the settlement persists
        uint256 depositorShares = _triggerSettlement(vaultA, 1);

        // then: C holds the settled shares and the views price X on them
        assertGt(depositorShares, 0, "the deposit minted shares");
        assertEq(vaultA.balanceOf(address(vaultC)), target, "C holds the settled shares");
        assertLt(vaultA.convertToAssets(xShares), valueBefore, "X's value fell");
        assertEq(vaultA.convertToAssets(xShares), 0, "X's shares are worth nothing after the settlement");
        assertEq(reader.positionValue(vaultA, USER), 0, "the reader sees the settled price");
    }

    function testShouldAlignViewsByBothOperatorActionsFromTheSameSnapshot() public {
        // given
        _makeInsolvent();
        uint256 snapshot = vm.snapshotState();

        // when: the exit path
        _reserveExit(vaultA, 1);
        uint256 viaExit = vaultA.convertToAssets(xShares);
        uint256 cViaExit = vaultA.convertToAssets(vaultA.balanceOf(address(vaultC)));

        // and: the deposit path from the same state
        vm.revertToState(snapshot);
        assertGt(vaultA.convertToAssets(xShares), 0, "stale again after the revert");
        _triggerSettlement(vaultA, 1);
        uint256 viaDeposit = vaultA.convertToAssets(xShares);
        uint256 cViaDeposit = vaultA.convertToAssets(vaultA.balanceOf(address(vaultC)));

        // then: both persist the settlement, X is worth nothing and C holds all that is left
        assertEq(viaExit, viaDeposit, "same view of X");
        assertEq(viaExit, 0, "X is worth nothing");
        assertEq(cViaExit, 79_999_999, "C's view after the exit");
        assertEq(cViaDeposit, 80_000_000, "C's view after the deposit");
    }

    function testShouldRejectOneWeiReserveExitWhenIdleIsNotAboveEleven() public {
        // given: A holds only 11 wei, all idle
        _loss(vaultA, 1_000_000_000 - 11);
        assertEq(vaultA.totalAssets(), 11, "A holds 11");
        assertTrue(_previewSettlement(vaultA).insolvent, "insolvent");

        // then: the exit needs more than 11 wei idle (one wei plus the ten wei pull offset), so it cannot run and a deposit is the only option
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector,
                address(vaultA),
                11,
                11
            )
        );
        _reserveExit(vaultA, 1);
    }
}

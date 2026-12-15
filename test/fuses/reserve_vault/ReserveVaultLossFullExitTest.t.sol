// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {ReserveVaultSupplyFuse} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Full exit of the reserve vault C from a member vault A that lost money. Real clones, real `C.execute`, real
///      settlement hook: the loss is a real asset transfer out of A, and the exit is one plain `withdraw` of A.
contract ReserveVaultLossFullExitTest is ReserveVaultTestBase {
    bytes32 internal constant SETTLED_EVENT =
        keccak256("ReserveVaultSettlementPreHookSettled(address,address,uint256,uint256,uint256,uint256,bool)");
    bytes32 internal constant EXIT_EVENT =
        keccak256("ReserveVaultSupplyFuseExit(address,address,address,uint256,uint256,uint256)");

    /// @dev Shares of C in A right after the enter: 100 USDC at a price of 1 USDC for 100 shares (offset 2)
    uint256 internal constant C_SHARES = 10_000_000_000;
    /// @dev Shares of C in A after the settlement that makes them worth the principal at the loss price
    uint256 internal constant C_SHARES_SETTLED = 11_234_567_899;

    /// @dev Vault formula with offset 2 (supply + 100), one virtual asset and zero fees
    function _assetsOf(uint256 shares_, PlasmaVault vault_) internal view returns (uint256) {
        return Math.mulDiv(shares_, vault_.totalAssets() + 1, vault_.totalSupply() + 100);
    }

    function testShouldPayFullPrincipalWithOneWithdrawWhenMemberVaultLost() public {
        // given: users deposit, C enters the principal
        uint256 usersShares = _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        uint256 cSupplyBefore = vaultC.totalSupply();
        assertEq(_sharePrice(vaultC), 1_000_000, "C price 1:1 before enter");

        _reserveEnter(vaultA, PRINCIPAL);

        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES, "C shares in A");
        assertEq(_principal(vaultA), PRINCIPAL, "principal recorded");
        assertEq(vaultC.totalAssets(), PRINCIPAL, "C total assets after enter");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), PRINCIPAL, "C market after enter");

        // and: A loses 111 111 111 of its assets, nothing runs in A yet
        _loss(vaultA, LOSS);

        assertEq(vaultA.totalAssets(), 1_000_000_000, "A total assets after loss");
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES, "C shares not settled yet");
        assertEq(vaultA.convertToAssets(C_SHARES), 90_000_000, "C position is below the principal until a settlement");
        assertEq(vaultA.convertToAssets(usersShares), 910_000_000, "others are overpriced until a settlement");

        // and: the settlement preview already shows the shares C will hold
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.totalAssets, 1_000_000_000, "preview: total assets");
        assertEq(preview.totalPrincipal, PRINCIPAL, "preview: principal");
        assertEq(preview.otherShares, usersShares, "preview: other shares");
        assertFalse(preview.insolvent, "preview: solvent");
        assertFalse(preview.limitReached, "preview: limit not reached");
        assertEq(preview.currentShares[0], C_SHARES, "preview: current shares");
        assertEq(preview.targetShares[0], C_SHARES_SETTLED, "preview: target shares");

        // and: independent model of the target: the smallest count that makes C's shares worth the principal while
        // the others stay priced at what is left (assets + 1, supply + 100, one reserve vault)
        uint256 assetsPlusOne = vaultA.totalAssets() + 1;
        uint256 others = assetsPlusOne - PRINCIPAL;
        uint256 total = Math.mulDiv(usersShares + 100 + 1, assetsPlusOne, others, Math.Rounding.Ceil);
        assertEq(
            Math.mulDiv(PRINCIPAL, total, assetsPlusOne, Math.Rounding.Ceil),
            C_SHARES_SETTLED,
            "model: target shares"
        );

        uint256 usdcBeforeC = usdc.balanceOf(address(vaultC));
        vm.recordLogs();

        // when: C exits the whole principal with one C.execute
        _reserveExit(vaultA, PRINCIPAL);

        // then: one settlement event and one exit event, with the numbers of the model
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 settledCount;
        uint256 exitCount;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vaultA) && logs[i].topics[0] == SETTLED_EVENT) {
                ++settledCount;
                (
                    address version,
                    address reserveVault,
                    uint256 principal,
                    uint256 sharesBefore,
                    uint256 sharesAfter,
                    uint256 totalAssets,
                    bool insolvent
                ) = abi.decode(logs[i].data, (address, address, uint256, uint256, uint256, uint256, bool));
                assertEq(version, settlementHook, "settled: version");
                assertEq(reserveVault, address(vaultC), "settled: reserve vault");
                assertEq(principal, PRINCIPAL, "settled: principal");
                assertEq(sharesBefore, C_SHARES, "settled: shares before");
                assertEq(sharesAfter, C_SHARES_SETTLED, "settled: shares after");
                assertEq(totalAssets, 1_000_000_000, "settled: total assets");
                assertFalse(insolvent, "settled: solvent");
            } else if (logs[i].emitter == address(vaultC) && logs[i].topics[0] == EXIT_EVENT) {
                ++exitCount;
                (
                    address version,
                    address vault,
                    address asset,
                    uint256 amount,
                    uint256 sharesBurned,
                    uint256 principalLeft
                ) = abi.decode(logs[i].data, (address, address, address, uint256, uint256, uint256));
                assertEq(version, address(supplyFuse), "exit: version");
                assertEq(vault, address(vaultA), "exit: vault");
                assertEq(asset, address(usdc), "exit: asset");
                assertEq(amount, PRINCIPAL, "exit: amount");
                assertEq(sharesBurned, C_SHARES_SETTLED, "exit: shares burned");
                assertEq(principalLeft, 0, "exit: principal left");
            }
        }
        assertEq(settledCount, 1, "one settlement");
        assertEq(exitCount, 1, "one exit event");

        // then: C got exactly its principal and all of its shares are gone
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBeforeC, PRINCIPAL, "C received exactly the principal");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "all C shares burned");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.totalSupply(), usersShares, "A supply is the users' shares");

        // then: the other holders cover the whole shortfall
        assertEq(vaultA.totalAssets(), 900_000_000, "A total assets after exit");
        assertEq(usdc.balanceOf(address(vaultA)), 900_000_000, "A idle assets after exit");
        assertEq(_sharePrice(vaultA), 890_109, "A price after exit");
        assertEq(vaultA.convertToAssets(usersShares), 900_000_000, "others after exit");
        assertEq(_assetsOf(usersShares, vaultA), 900_000_000, "model: others after exit");
        assertEq(vaultA.totalAssetsInMarket(SETTLEMENT_MARKET), 0, "settlement market holds no balance");

        // then: C stays 1:1 for its own investors
        assertEq(vaultC.totalAssets(), PRINCIPAL, "C total assets after exit");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 0, "C market after exit");
        assertEq(vaultC.totalSupply(), cSupplyBefore, "C supply after exit");
        assertEq(_sharePrice(vaultC), 1_000_000, "C price after exit");
    }

    function testShouldPayFullPrincipalAndSameTotalWhenOtherHolderLeavesFirst() public {
        // given
        uint256 usersShares = _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _loss(vaultA, LOSS);
        vm.warp(block.timestamp + DELAY + 1);

        // when: the user redeems half of the shares before C exits (the redeem settles first)
        vm.prank(USER);
        uint256 firstPayout = vaultA.redeem(usersShares / 2, USER, USER);

        // then: the user is paid at the settled price, C's shares were raised to the principal by that redeem
        assertEq(firstPayout, 450_000_000, "first payout");
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES_SETTLED, "C shares settled by the redeem");
        assertEq(vaultA.totalAssets(), 550_000_000, "A assets after the first payout");

        // when: C exits the whole principal, then the user redeems the rest
        _reserveExit(vaultA, PRINCIPAL);
        uint256 rest = vaultA.balanceOf(USER);
        vm.prank(USER);
        uint256 secondPayout = vaultA.redeem(rest, USER, USER);

        // then: C has its principal and the user got the same total as if C had left first
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "C idle assets");
        assertEq(secondPayout, 450_000_000, "second payout");
        assertEq(firstPayout + secondPayout, 900_000_000, "user total is the assets minus the principal");
        assertEq(vaultA.totalSupply(), 0, "no shares left");
        assertEq(vaultA.totalAssets(), 0, "no assets left");
        assertEq(_principal(vaultA), 0, "principal zero");
    }

    function testShouldLeaveSecondMemberVaultUntouchedWhenFullExitFromFirst() public {
        // given: C has principal in both A and B, only A loses
        uint256 usersShares = _userDeposit(USERS_DEPOSIT);
        uint256 usersSharesB = _userDepositB(500_000_000);
        _fundC(PRINCIPAL + 50_000_000);
        _reserveEnter(vaultA, PRINCIPAL);
        _reserveEnter(vaultB, 50_000_000);
        _loss(vaultA, LOSS);

        uint256 cSharesB = vaultB.balanceOf(address(vaultC));
        uint256 supplyB = vaultB.totalSupply();
        uint256 assetsB = vaultB.totalAssets();
        uint256 priceB = _sharePrice(vaultB);
        assertEq(cSharesB, 5_000_000_000, "C shares in B");
        assertEq(supplyB, 55_000_000_000, "B supply");
        assertEq(assetsB, 550_000_000, "B total assets");
        assertEq(_principal(vaultB), 50_000_000, "principal in B");

        // when
        _reserveExit(vaultA, PRINCIPAL);

        // then: A is settled as in the single vault case
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "C received the principal of A");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "no C shares in A");
        assertEq(vaultA.convertToAssets(usersShares), 900_000_000, "others in A");

        // and: B did not move
        assertEq(vaultB.balanceOf(address(vaultC)), cSharesB, "C shares in B");
        assertEq(vaultB.totalSupply(), supplyB, "B supply");
        assertEq(vaultB.totalAssets(), assetsB, "B total assets");
        assertEq(_sharePrice(vaultB), priceB, "B price");
        assertEq(_principal(vaultB), 50_000_000, "principal in B");
        assertEq(vaultB.convertToAssets(usersSharesB), 500_000_000, "B users' value");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 50_000_000, "C market holds only B");
    }

    function testShouldRevertBeforeAnySettlementWhenExitAboveRecordedPrincipalAndMemberVaultLost() public {
        // given
        _setUpPrincipalInA();
        _loss(vaultA, LOSS);

        // when: the exit asks for one more than the principal; the fuse refuses it before it calls `withdraw`, so no
        // settlement runs at all
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector,
                address(vaultA),
                PRINCIPAL + 1,
                PRINCIPAL
            )
        );
        _reserveExit(vaultA, PRINCIPAL + 1);

        // then: nothing moved
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES, "C shares unchanged");
        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
        assertEq(vaultA.totalAssets(), 1_000_000_000, "A assets unchanged");
        assertEq(usdc.balanceOf(address(vaultC)), 0, "C received nothing");
    }

    function testShouldRollBackSettlementWhenWithdrawRevertsAfterItRanInMemberVault() public {
        // given: A lost money, so the next flow of A raises C's shares from C_SHARES to C_SHARES_SETTLED
        uint256 usersShares = _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _loss(vaultA, LOSS);
        vm.warp(block.timestamp + DELAY + 1);

        uint256 supplyBefore = vaultA.totalSupply();
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES, "C shares before");
        assertEq(_previewSettlement(vaultA).targetShares[0], C_SHARES_SETTLED, "the settlement is pending");

        // when: the user withdraws more than the settled value of their shares. The settlement hook of `withdraw`
        // runs first and raises C's shares; the limit check of `withdraw` then reverts
        // The limit in the revert data is the settled value of the user's shares (900 000 000); before the settlement
        // the same shares are priced at 910 000 000, so the revert data proves the settlement ran before it
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector,
                USER,
                USERS_DEPOSIT,
                900_000_000
            )
        );
        vm.prank(USER);
        vaultA.withdraw(USERS_DEPOSIT, USER, USER);

        // then: the settlement did not survive the revert
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES, "C shares rolled back");
        assertEq(vaultA.totalSupply(), supplyBefore, "A supply rolled back");
        assertEq(vaultA.balanceOf(USER), usersShares, "user shares unchanged");
        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
        assertEq(_previewSettlement(vaultA).targetShares[0], C_SHARES_SETTLED, "the settlement is still pending");
    }
}

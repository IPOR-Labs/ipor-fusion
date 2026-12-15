// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";

import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";
import {ReserveVaultSupplyFuse} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Profit case: the reserve vault C lent PRINCIPAL to member vault A, A gained, so C's shares are worth more than
///      the principal. The settlement burns the C shares above the principal, the other holders are priced higher at
///      once, nothing is sent back by transfer, and the exit of C is a plain withdraw of at most the principal.
///      Real clones, `C.execute` for enter and exit, real deposits into A.
contract ReserveVaultProfitExitTest is ReserveVaultTestBase {
    bytes32 internal constant SETTLED_TOPIC =
        keccak256("ReserveVaultSettlementPreHookSettled(address,address,uint256,uint256,uint256,uint256,bool)");
    bytes32 internal constant EXIT_TOPIC =
        keccak256("ReserveVaultSupplyFuseExit(address,address,address,uint256,uint256,uint256)");
    bytes32 internal constant TRANSFER_TOPIC = keccak256("Transfer(address,address,uint256)");
    bytes32 internal constant WITHDRAW_TOPIC = keccak256("Withdraw(address,address,address,uint256,uint256)");

    /// @dev Shares of C in A right after the enter at the round share price
    uint256 internal constant C_SHARES = 10_000_000_000;
    /// @dev Shares of C in A after the settlement in the profit scenario (worth exactly the principal)
    uint256 internal constant C_SHARES_SETTLED = 9_009_900_992;
    uint256 internal constant TRIGGER_AMOUNT = 1_000_000;

    uint256 internal usersShares;

    function _setUpProfit() internal {
        usersShares = _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _gain(vaultA, GAIN);
    }

    function _cShares() internal view returns (uint256) {
        return vaultA.balanceOf(address(vaultC));
    }

    function _cPosition() internal view returns (uint256) {
        return vaultA.convertToAssets(_cShares());
    }

    struct Settled {
        uint256 principal;
        uint256 sharesBefore;
        uint256 sharesAfter;
        uint256 totalAssets;
        uint256 count;
    }

    /// @dev The settlement event of C in A found in `logs_`, and how many there were
    function _findSettled(Vm.Log[] memory logs_) internal view returns (Settled memory s) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultA) && logs_[i].topics[0] == SETTLED_TOPIC) {
                address version;
                address reserve;
                bool insolvent;
                (version, reserve, s.principal, s.sharesBefore, s.sharesAfter, s.totalAssets, insolvent) = abi.decode(
                    logs_[i].data,
                    (address, address, uint256, uint256, uint256, uint256, bool)
                );
                assertEq(version, settlementHook, "settled event: version");
                assertEq(reserve, address(vaultC), "settled event: reserve vault");
                assertFalse(insolvent, "settled event: solvent");
                ++s.count;
            }
        }
    }

    /// @dev USDC that moved to C in `logs_` (sum of Transfer events with C as the receiver)
    function _usdcReceivedByC(Vm.Log[] memory logs_) internal view returns (uint256 sum) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(usdc) &&
                logs_[i].topics[0] == TRANSFER_TOPIC &&
                address(uint160(uint256(logs_[i].topics[2]))) == address(vaultC)
            ) {
                sum += abi.decode(logs_[i].data, (uint256));
            }
        }
    }

    /// @dev Shares of A burned from C in `logs_` (Transfer events from C to the zero address)
    function _sharesBurnedFromC(Vm.Log[] memory logs_) internal view returns (uint256 sum) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(vaultA) &&
                logs_[i].topics[0] == TRANSFER_TOPIC &&
                address(uint160(uint256(logs_[i].topics[1]))) == address(vaultC) &&
                address(uint160(uint256(logs_[i].topics[2]))) == address(0)
            ) {
                sum += abi.decode(logs_[i].data, (uint256));
            }
        }
    }

    function _exitData(
        Vm.Log[] memory logs_
    ) internal view returns (uint256 amount, uint256 burned, uint256 principal) {
        uint256 count;
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultC) && logs_[i].topics[0] == EXIT_TOPIC) {
                address version;
                address vault;
                address asset;
                (version, vault, asset, amount, burned, principal) = abi.decode(
                    logs_[i].data,
                    (address, address, address, uint256, uint256, uint256)
                );
                assertEq(version, address(supplyFuse), "exit event: version");
                assertEq(vault, address(vaultA), "exit event: vault");
                assertEq(asset, address(usdc), "exit event: asset");
                ++count;
            }
        }
        assertEq(count, 1, "one exit event");
    }

    function _withdrawEventsOfC(Vm.Log[] memory logs_) internal view returns (uint256 count, uint256 assets) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(vaultA) &&
                logs_[i].topics[0] == WITHDRAW_TOPIC &&
                address(uint160(uint256(logs_[i].topics[3]))) == address(vaultC)
            ) {
                ++count;
                (uint256 a, ) = abi.decode(logs_[i].data, (uint256, uint256));
                assets += a;
            }
        }
    }

    function _assertBUntouched() internal view {
        assertEq(vaultB.totalAssets(), 0, "B total assets");
        assertEq(vaultB.totalSupply(), 0, "B supply");
        assertEq(_principal(vaultB), 0, "B principal");
    }

    function testShouldBurnCSharesAboveCapitalAtSettlementAndRaiseOthersPriceInProfit() public {
        // given: A gained 111.111111 after C entered, the views still show the old state
        _setUpProfit();
        assertEq(_sharePrice(vaultA), 1_099_999, "A price before the settlement");
        assertEq(_cShares(), C_SHARES, "C shares before the settlement");
        assertEq(_cPosition(), 109_999_999, "C position before the settlement");

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.totalAssets, 1_222_222_222, "preview: total assets");
        assertEq(preview.totalPrincipal, PRINCIPAL, "preview: total principal");
        assertEq(preview.otherShares, usersShares, "preview: other shares");
        assertFalse(preview.insolvent, "preview: solvent");
        assertFalse(preview.limitReached, "preview: limit not reached");

        uint256 supplyBefore = vaultA.totalSupply();
        uint256 usdcA = usdc.balanceOf(address(vaultA));
        uint256 usdcC = usdc.balanceOf(address(vaultC));

        // when: the next deposit into A settles first
        vm.recordLogs();
        uint256 triggerShares = _triggerSettlement(vaultA, TRIGGER_AMOUNT);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: one event, C's shares above the principal are burned
        Settled memory settled = _findSettled(logs);
        assertEq(settled.count, 1, "one settlement event");
        assertEq(settled.principal, PRINCIPAL, "event principal");
        assertEq(settled.sharesBefore, C_SHARES, "event shares before");
        assertEq(settled.sharesAfter, C_SHARES_SETTLED, "event shares after");
        assertEq(settled.totalAssets, 1_222_222_222, "event total assets");
        assertEq(_cShares(), C_SHARES_SETTLED, "C shares after the settlement");
        assertEq(_sharesBurnedFromC(logs), C_SHARES - C_SHARES_SETTLED, "burned from C");
        assertEq(vaultA.totalSupply(), supplyBefore - (C_SHARES - C_SHARES_SETTLED) + triggerShares, "A supply");

        // then: C is worth the principal, not more (bound: P + floor((N + 2) * E / (O + k)) + 2)
        assertEq(_cPosition(), PRINCIPAL, "C position equals the principal");
        assertLe(
            _cPosition(),
            PRINCIPAL + (3 * (1_222_222_222 - PRINCIPAL)) / (usersShares + 100) + 2,
            "C position within the upper bound"
        );

        // then: the others are priced higher at once
        assertEq(_sharePrice(vaultA), 1_109_890, "A price after the settlement");
        assertEq(vaultA.balanceOf(USER), usersShares, "the others keep their shares");

        // then: nothing came back by transfer, the surplus stayed in A as a higher price
        assertEq(_usdcReceivedByC(logs), 0, "no USDC sent to C");
        assertEq(usdc.balanceOf(address(vaultC)), usdcC, "C USDC unchanged");
        assertEq(usdc.balanceOf(address(vaultA)), usdcA + TRIGGER_AMOUNT, "A USDC grew only by the deposit");
        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
        assertEq(vaultC.totalAssets(), PRINCIPAL, "C total assets unchanged");

        // then: a second flow settles nothing more
        vm.recordLogs();
        _triggerSettlement(vaultA, TRIGGER_AMOUNT);
        assertEq(_findSettled(vm.getRecordedLogs()).count, 0, "no event on an unchanged state");
        assertEq(_cShares(), C_SHARES_SETTLED, "C shares unchanged");
    }

    function testShouldExitFullPrincipalInProfitWithOneWithdraw() public {
        // given
        _setUpProfit();
        uint256 usdcC = usdc.balanceOf(address(vaultC));
        uint256 usdcA = usdc.balanceOf(address(vaultA));
        uint256 priceC = _sharePrice(vaultC);
        uint256 usersValueBefore = vaultA.convertToAssets(usersShares);

        // when
        vm.recordLogs();
        _reserveExit(vaultA, PRINCIPAL);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: the settlement and the withdraw happened in one exit, the withdraw is one plain withdraw
        Settled memory settled = _findSettled(logs);
        assertEq(settled.count, 1, "one settlement event");
        assertEq(settled.sharesBefore, C_SHARES, "settlement: shares before");
        assertEq(settled.sharesAfter, C_SHARES_SETTLED, "settlement: shares after");
        (uint256 withdrawCount, uint256 withdrawn) = _withdrawEventsOfC(logs);
        assertEq(withdrawCount, 1, "one Withdraw event of A");
        assertEq(withdrawn, PRINCIPAL, "withdrawn assets");
        (uint256 amount, uint256 burned, uint256 principalAfter) = _exitData(logs);
        assertEq(amount, PRINCIPAL, "exit event amount");
        assertEq(burned, C_SHARES_SETTLED, "exit event: shares burned by the withdraw");
        assertEq(principalAfter, 0, "exit event principal");

        // then: C got exactly its principal by the withdraw and holds no A shares
        assertEq(usdc.balanceOf(address(vaultC)) - usdcC, PRINCIPAL, "C received the principal");
        assertEq(_usdcReceivedByC(logs), PRINCIPAL, "the only transfer to C is the withdraw");
        assertEq(_cShares(), 0, "C holds no A shares");
        assertEq(_principal(vaultA), 0, "principal zero");

        // then: the surplus stayed in A, the others' price rose
        assertEq(usdc.balanceOf(address(vaultA)), usdcA - PRINCIPAL, "A paid only the principal");
        assertEq(vaultA.totalSupply(), usersShares, "A supply is the others' shares");
        assertEq(vaultA.totalAssets(), 1_122_222_222, "A total assets after the exit");
        assertEq(_sharePrice(vaultA), 1_109_890, "A price after the exit");
        assertGt(vaultA.convertToAssets(usersShares), usersValueBefore, "the others are worth more");

        // then: C stays 1:1
        assertEq(vaultC.totalAssets(), PRINCIPAL, "C total assets");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 0, "C market is empty");
        assertEq(_sharePrice(vaultC), priceC, "C price unchanged");

        _assertBUntouched();
    }

    function testShouldExitInTwoStepsInProfit() public {
        // given
        _setUpProfit();
        uint256 usdcC = usdc.balanceOf(address(vaultC));

        // when: first exit
        _reserveExit(vaultA, 40_000_000);

        // then: C keeps the capital still lent, shares are worth it up to one rounded-up share price
        assertEq(usdc.balanceOf(address(vaultC)) - usdcC, 40_000_000, "first: C received 40");
        assertEq(_principal(vaultA), 60_000_000, "first: principal left");
        assertGe(_cPosition() + 1, 60_000_000, "first: C position covers the principal up to 1 wei");
        assertLe(_cPosition(), 60_000_000 + 1, "first: C position does not exceed the principal by more than 1 wei");
        assertEq(vaultC.totalAssets(), PRINCIPAL, "first: C total assets");

        // when: second exit
        vm.recordLogs();
        _reserveExit(vaultA, 60_000_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then
        (uint256 amount, , uint256 principalAfter) = _exitData(logs);
        assertEq(amount, 60_000_000, "second: exit event amount");
        assertEq(principalAfter, 0, "second: exit event principal");
        assertEq(usdc.balanceOf(address(vaultC)) - usdcC, PRINCIPAL, "C received the whole principal");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(_cShares(), 0, "C holds no A shares");
        assertEq(vaultA.totalSupply(), usersShares, "A supply is the others' shares");
        assertEq(vaultA.totalAssets(), 1_122_222_222, "A total assets after the exit");
        assertEq(_sharePrice(vaultA), 1_109_890, "A price after the exit");
        _assertBUntouched();
    }

    function testShouldRevertWhenExitAmountExceedsPrincipalInProfit() public {
        // given
        _setUpProfit();

        // when / then: C's shares are worth more than the principal, still no more than the principal can be taken;
        //              the fuse refuses the amount before it calls the member vault, so no settlement ran in this call
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector,
                address(vaultA),
                PRINCIPAL + 1,
                PRINCIPAL
            )
        );
        _reserveExit(vaultA, PRINCIPAL + 1);

        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
        assertEq(_cShares(), C_SHARES, "shares unchanged: the call reverted before the member vault was reached");
    }

    function testShouldRollBackSettlementWhenHolderWithdrawRevertsAfterHookSettled() public {
        // given: a settlement is pending, C holds more shares than its principal is worth
        _setUpProfit();
        uint256 supplyBefore = vaultA.totalSupply();
        uint256 totalAssetsBefore = vaultA.totalAssets();
        vm.warp(block.timestamp + DELAY);
        uint256 tooMuch = 2 * USERS_DEPOSIT;
        assertGt(_cPosition(), PRINCIPAL, "a settlement is pending");
        uint256 maxBefore = vaultA.convertToAssets(usersShares);
        assertLt(
            maxBefore,
            1_122_222_221,
            "before the settlement the holders are worth less than the limit in the error"
        );

        // when / then: the pre-hook settles inside the withdraw, the vault then refuses the amount above the holder's
        //              limit, and the whole call including the settlement is undone
        //              (the limit in the error is priced after the settlement: above the pre-settlement value)
        vm.expectRevert(
            abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector, USER, tooMuch, 1_122_222_221)
        );
        vm.prank(USER);
        vaultA.withdraw(tooMuch, USER, USER);

        assertEq(_cShares(), C_SHARES, "C shares unchanged: the settlement was rolled back");
        assertEq(vaultA.totalSupply(), supplyBefore, "A supply unchanged");
        assertEq(vaultA.totalAssets(), totalAssetsBefore, "A total assets unchanged");
        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
        assertEq(vaultA.convertToAssets(usersShares), maxBefore, "holders priced as before the call");
    }

    function testShouldRevertSecondExitBeyondRemainingPrincipalInProfit() public {
        // given
        _setUpProfit();
        _reserveExit(vaultA, 40_000_000);

        // when / then
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector,
                address(vaultA),
                60_000_001,
                60_000_000
            )
        );
        _reserveExit(vaultA, 60_000_001);

        assertEq(_principal(vaultA), 60_000_000, "principal unchanged");
    }

    /// @dev Any profit: the exit pays exactly the principal, C holds nothing afterwards and the others are never worth
    ///      less than before the exit
    function testFuzzShouldExitFullPrincipalInAnyProfit(uint256 gain_) public {
        // given
        gain_ = bound(gain_, 1, 1_000_000_000);
        usersShares = _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _gain(vaultA, gain_);
        uint256 usdcC = usdc.balanceOf(address(vaultC));
        uint256 usersValueBefore = vaultA.convertToAssets(usersShares);

        // when
        _reserveExit(vaultA, PRINCIPAL);

        // then
        assertEq(usdc.balanceOf(address(vaultC)) - usdcC, PRINCIPAL, "C received exactly the principal");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(_cShares(), 0, "C holds no A shares");
        assertEq(vaultA.totalSupply(), usersShares, "A supply is the others' shares");
        assertGe(vaultA.convertToAssets(usersShares), usersValueBefore, "the others are not worth less");
        assertEq(vaultA.totalAssets(), USERS_DEPOSIT + gain_, "A kept the whole gain");
    }
}

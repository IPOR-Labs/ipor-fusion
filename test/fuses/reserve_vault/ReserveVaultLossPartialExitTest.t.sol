// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Partial exits of the reserve vault C from a member vault A that lost money: 40 + 60 without dust, the rounding
///      right after an operation and its repair at the next settlement, ten equal exits, and a gain followed by a loss.
///      Real clones, real `C.execute`, real settlement hook; the loss and the gain are real asset transfers.
contract ReserveVaultLossPartialExitTest is ReserveVaultTestBase {
    /// @dev Shares of C in A after the first exit of 40 at the loss price
    uint256 internal constant C_SHARES_AFTER_FIRST = 6_740_740_739;

    /// @dev Price of one share of `vault_` rounded up, the most that the value of C's shares may be below the principal
    ///      right after an operation
    function _oneShareRoundedUp(PlasmaVault vault_) internal view returns (uint256) {
        return Math.ceilDiv(vault_.totalAssets() + 1, vault_.totalSupply() + 100);
    }

    function _cPosition() internal view returns (uint256) {
        return vaultA.convertToAssets(vaultA.balanceOf(address(vaultC)));
    }

    function testShouldPayPrincipalInTwoPartialExitsWithoutDustWhenMemberVaultLost() public {
        // given
        uint256 usersShares = _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _loss(vaultA, LOSS);

        // when: first exit of 40
        _reserveExit(vaultA, 40_000_000);

        // then: C got 40, the principal fell by 40 and the shares were burned at the settled price
        assertEq(usdc.balanceOf(address(vaultC)), 40_000_000, "first received");
        assertEq(_principal(vaultA), 60_000_000, "principal after first");
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES_AFTER_FIRST, "C shares after first");
        assertEq(vaultA.totalSupply(), 107_851_851_839, "A supply after first");
        assertEq(vaultA.totalAssets(), 960_000_000, "A assets after first");
        assertEq(_sharePrice(vaultA), 890_109, "A price after first");
        assertEq(vaultA.convertToAssets(usersShares), 900_000_000, "others after first");

        // and: the rounding of the withdrawal leaves C's shares one wei under the principal, within the price of one
        // share rounded up
        assertEq(_cPosition(), 59_999_999, "C position right after the first exit");
        assertGe(_cPosition() + _oneShareRoundedUp(vaultA), 60_000_000, "within the price of one share");
        assertEq(_oneShareRoundedUp(vaultA), 1, "price of one share rounded up");

        // when: second exit takes the rest
        _reserveExit(vaultA, 60_000_000);

        // then: no dust
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "total received equals the principal");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "no C shares left");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.totalSupply(), usersShares, "A supply is the users' shares");
        assertEq(vaultA.totalAssets(), 900_000_000, "A assets after second");
        assertEq(_sharePrice(vaultA), 890_109, "A price after second");
        assertEq(vaultA.convertToAssets(usersShares), 900_000_000, "others after second");
        assertEq(vaultC.totalAssets(), PRINCIPAL, "C total assets");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 0, "C market");
    }

    function testShouldRestoreCoverageAtNextSettlementAfterRoundingOnPartialExit() public {
        // given: the first exit of 40 leaves C's shares at 59 999 999 for a principal of 60 000 000
        _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _loss(vaultA, LOSS);
        _reserveExit(vaultA, 40_000_000);
        assertEq(_cPosition(), 59_999_999, "C position right after the first exit");

        // and: the preview shows the one share that the next settlement adds
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.currentShares[0], C_SHARES_AFTER_FIRST, "preview: current shares");
        assertEq(preview.targetShares[0], C_SHARES_AFTER_FIRST + 1, "preview: target shares");

        // when: another account deposits, which runs the settlement
        uint256 triggererShares = _triggerSettlement(vaultA, 1_000_000);

        // then: coverage is back
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES_AFTER_FIRST + 1, "C shares after the settlement");
        assertEq(_cPosition(), 60_000_000, "C position after the settlement");
        assertEq(_principal(vaultA), 60_000_000, "principal unchanged by the settlement");
        uint256 triggererValue = vaultA.convertToAssets(triggererShares);
        assertLe(triggererValue, 1_000_000, "the depositor is not paid above the deposit");
        assertGe(triggererValue + 1, 1_000_000, "the depositor loses at most one wei");

        // when: the rest exits
        _reserveExit(vaultA, 60_000_000);

        // then: C got the whole principal in two exits
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "total received equals the principal");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "no C shares left");
        assertEq(_principal(vaultA), 0, "principal zero");
    }

    function testShouldPayPrincipalInTenEqualExitsAndKeepRoundingWithinOneShare() public {
        // given
        _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _loss(vaultA, LOSS);

        // when: ten exits of 10
        uint256 roundedDown;
        for (uint256 i; i < 10; ++i) {
            uint256 principalAfter = PRINCIPAL - (i + 1) * 10_000_000;
            _reserveExit(vaultA, 10_000_000);

            // then: after every exit the principal is exact and the position is the principal minus at most the
            // price of one share rounded up
            assertEq(_principal(vaultA), principalAfter, "principal after exit");
            assertEq(usdc.balanceOf(address(vaultC)), (i + 1) * 10_000_000, "received after exit");
            uint256 position = _cPosition();
            assertLe(position, principalAfter, "position is not above the principal");
            assertGe(position + _oneShareRoundedUp(vaultA), principalAfter, "within the price of one share");
            if (position < principalAfter) {
                ++roundedDown;
            }
        }

        // then: the loop met the rounding at least once, and no dust is left
        assertGt(roundedDown, 0, "the rounding case was reached");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "no C shares left");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "total received equals the principal");
    }

    function testShouldExitRemainderInLossAfterPartialExitInProfit() public {
        // given: C enters, A gains, so the position is above the principal
        uint256 usersShares = _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _gain(vaultA, GAIN);
        assertEq(_cPosition(), 109_999_999, "position above the principal");

        // when: partial exit in profit
        _reserveExit(vaultA, 40_000_000);

        // then: the settlement burned the shares above the capital, C is worth the remaining principal
        assertEq(usdc.balanceOf(address(vaultC)), 40_000_000, "first received");
        assertEq(_principal(vaultA), 60_000_000, "principal after first");
        assertEq(vaultA.balanceOf(address(vaultC)), 5_405_940_595, "C shares after first");
        assertEq(vaultA.totalSupply(), 106_517_051_695, "A supply after first");
        assertEq(vaultA.totalAssets(), 1_182_222_222, "A assets after first");
        assertEq(_cPosition(), 59_999_999, "C position right after the first exit");
        assertGe(_cPosition() + _oneShareRoundedUp(vaultA), 60_000_000, "within the price of one share");
        assertEq(vaultA.convertToAssets(usersShares), 1_122_222_221, "others after first");

        // and: A then loses more than the gain, so C's shares are worth less than the remaining principal
        _loss(vaultA, 3 * GAIN);
        assertEq(vaultA.totalAssets(), 848_888_889, "A assets after the loss");
        assertEq(_cPosition(), 43_082_706, "C position is below the remaining principal");

        // when: the rest exits
        _reserveExit(vaultA, 60_000_000);

        // then: C got exactly the remaining principal, the other holders bear the loss
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "total received equals the principal");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "no C shares left");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.totalSupply(), usersShares, "A supply is the users' shares");
        assertEq(vaultA.totalAssets(), 788_888_889, "A assets after second");
        assertEq(vaultA.convertToAssets(usersShares), 788_888_889, "others after second");
    }
}

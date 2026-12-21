// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";
import {ValdoraNavCalculator} from "./ValdoraNavCalculator.sol";
import {IValdoraVaultTest, IValdoraVaultErrors} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraOverrideNavForkTest
/// @notice Fork test on the real Valdora vault on BNB Chain: a payout at a settlement NAV overridden by the redeem
///         manager (within the 2% bound of Valdora, and beyond it), and an AUM change while a request is pending.
///         Fork block offset 3, no `vm.warp`.
contract ValdoraOverrideNavForkTest is ValdoraForkTestBase {
    uint256 private constant DEPOSIT = 10_000e18;

    function _forkBlock() internal pure override returns (uint256) {
        return A.BLOCK_BASE + 3;
    }

    /// @dev The payout at a NAV 2% above the request time NAV is `shares * nav / 1e18` and is seen by the vault NAV only
    ///      after a refresh; until then the cache holds the recorded request amount.
    function testShouldPayOutAtNavRaisedByTwoPercent() external {
        uint256 requestValue = _depositAndRequestAll();
        uint64 id = _requestCounter() - 1;
        ValdoraRedemptionRequest memory record = _request(id);
        uint256 staleNav = vault.totalAssets();

        uint256 nav = (record.originalNav * 102) / 100;
        uint256 payout = (record.shares * nav) / 1e18;
        _approveWithOverride(id, nav);

        ValdoraRedemptionRequest memory settled = _request(id);
        assertEq(settled.status, 1, "fulfilled");
        assertTrue(settled.hasOverride, "override applied");
        assertEq(settled.overrideNav, nav, "override nav");
        assertEq(_executorAssetBalance(), payout, "payout = shares * nav / 1e18");
        assertGt(payout, requestValue, "payout above the recorded request amount");

        // the cache still holds the request amount, the calculator already sees the payout
        assertEq(vault.totalAssets(), staleNav, "cache is unchanged before the refresh");
        assertGt(_navCalculated(), staleNav + (payout - requestValue) / 2, "calculator sees the higher payout");

        _refreshAndAssertNav("after +2% approval, refreshed");
        assertApproxEqAbs(vault.totalAssets(), staleNav + (payout - requestValue), _navToleranceAbs(), "NAV gain");
        assertApproxEqAbs(
            vault.totalAssetsInMarket(VALDORA_MARKET_ID),
            payout,
            _navToleranceAbs(),
            "market 70 = payout"
        );

        _claimAndAssert(payout);
    }

    /// @dev The payout at a NAV 2% below the request time NAV is lower than the recorded request amount; the NAV falls
    ///      by the difference after a refresh and not before.
    function testShouldPayOutAtNavLoweredByTwoPercent() external {
        uint256 requestValue = _depositAndRequestAll();
        uint64 id = _requestCounter() - 1;
        ValdoraRedemptionRequest memory record = _request(id);
        uint256 staleNav = vault.totalAssets();

        uint256 nav = (record.originalNav * 98) / 100;
        uint256 payout = (record.shares * nav) / 1e18;
        _approveWithOverride(id, nav);

        assertEq(_request(id).status, 1, "fulfilled");
        assertEq(_executorAssetBalance(), payout, "payout = shares * nav / 1e18");
        assertLt(payout, requestValue, "payout below the recorded request amount");

        assertEq(vault.totalAssets(), staleNav, "cache is unchanged before the refresh");
        assertLt(_navCalculated(), staleNav - (requestValue - payout) / 2, "calculator sees the lower payout");

        _refreshAndAssertNav("after -2% approval, refreshed");
        assertApproxEqAbs(vault.totalAssets(), staleNav - (requestValue - payout), _navToleranceAbs(), "NAV loss");
        assertApproxEqAbs(
            vault.totalAssetsInMarket(VALDORA_MARKET_ID),
            payout,
            _navToleranceAbs(),
            "market 70 = payout"
        );

        _claimAndAssert(payout);
    }

    /// @dev An override beyond 2% reverts with the Valdora error and leaves the request pending and the NAV intact.
    function testShouldRevertWhenOverrideNavDeviatesBeyondTwoPercent() external {
        _depositAndRequestAll();
        uint64 id = _requestCounter() - 1;
        uint256 original = _request(id).originalNav;
        address manager = _redeemManager();

        uint256 high = (original * 103) / 100;
        vm.expectRevert(
            abi.encodeWithSelector(IValdoraVaultErrors.OverrideNavDeviationTooLarge.selector, original, high, 200)
        );
        vm.prank(manager);
        IValdoraVaultTest(valdora).approveRequest(id, high, true);

        uint256 low = (original * 97) / 100;
        vm.expectRevert(
            abi.encodeWithSelector(IValdoraVaultErrors.OverrideNavDeviationTooLarge.selector, original, low, 200)
        );
        vm.prank(manager);
        IValdoraVaultTest(valdora).approveRequest(id, low, true);

        assertEq(_request(id).status, 0, "request is still pending");
        assertEq(_executorAssetBalance(), 0, "nothing was paid out");
        _assertNav("after the rejected overrides");
    }

    /// @dev An AUM change while a request is pending leaves the pending request at the amount fixed at request time and
    ///      changes only the value of the remaining shares.
    function testShouldKeepPendingAmountWhenAumChanges() external {
        _execute(_actDeposit(DEPOSIT));
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(DEPOSIT / 2));

        ValdoraRedemptionRequest memory before_ = _request(id);
        uint256 remaining = _executorShares();
        assertEq(remaining, DEPOSIT / 2, "half of the shares remain");
        uint256 remainingBefore = ValdoraNavCalculator.sharesValue(valdora, remaining);
        uint256 navBefore = vault.totalAssets();
        _assertNav("after request");

        uint256 aum = IValdoraVaultTest(valdora).latestAum();
        _updateAum((aum * 101) / 100);

        ValdoraRedemptionRequest memory after_ = _request(id);
        assertEq(after_.status, 0, "request is still pending");
        assertEq(after_.assetAmount, before_.assetAmount, "pending amount is fixed at request time");
        assertEq(after_.shares, before_.shares, "pending shares are unchanged");

        uint256 remainingAfter = ValdoraNavCalculator.sharesValue(valdora, remaining);
        assertGt(remainingAfter, remainingBefore, "remaining shares are worth more");

        // the cache does not move before the refresh; after it only the shares part changed
        assertEq(vault.totalAssets(), navBefore, "cache is unchanged before the refresh");
        _refreshAndAssertNav("after AUM change, refreshed");
        assertApproxEqAbs(
            vault.totalAssets(),
            navBefore + (remainingAfter - remainingBefore),
            _navToleranceAbs(),
            "NAV grew by the shares part only"
        );
        assertApproxEqAbs(
            vault.totalAssetsInMarket(VALDORA_MARKET_ID),
            before_.assetAmount + remainingAfter,
            _navToleranceAbs(),
            "market 70 = pending amount + remaining shares"
        );
    }

    /// @dev Deposits, requests all the shares and returns the recorded request amount.
    function _depositAndRequestAll() private returns (uint256 requestValue_) {
        _execute(_actDeposit(DEPOSIT));
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(DEPOSIT));
        requestValue_ = _request(id).assetAmount;
        assertEq(_request(id).status, 0, "pending");
        _assertNav("after request");
    }

    /// @dev Claims the payout and checks that it reaches the vault and that the NAV still matches the calculator.
    function _claimAndAssert(uint256 payout_) private {
        uint256 vaultBefore = IERC20(A.USDT).balanceOf(address(vault));
        _execute(_actClaim());
        assertEq(_executorAssetBalance(), 0, "executor is empty after the claim");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultBefore + payout_, "payout is in the vault");
        _assertNav("after claim");
    }
}

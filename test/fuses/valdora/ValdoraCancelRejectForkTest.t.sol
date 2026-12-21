// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ValdoraClaimFuse} from "../../../contracts/fuses/valdora/ValdoraClaimFuse.sol";
import {ValdoraSupplyFuse} from "../../../contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";
import {ValdoraNavCalculator} from "./ValdoraNavCalculator.sol";
import {IValdoraVaultTest} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraCancelRejectForkTest
/// @notice Cancel and reject of redemption requests on the real Valdora vault on BNB Chain. A cancel through the fuse
///         or a reject by the redeem manager mints the shares back to the executor. With an unchanged AUM the value of
///         the vault returns to its value before the request; after an AUM change the restored shares are worth the
///         current price per share, which the test computes from numbers stored before the request. Also covers the
///         prune-only claim after a reject and the cancels that must revert. Fork block offset 2, no `vm.warp`.
/// @dev Tolerance: the default of the base (2 base units of the asset per comparison). Valdora rounds the recorded
///      payout down and the conversion to USD and back loses at most one unit; the value comparisons across a
///      request/cancel round trip pass within that default, so it is not widened.
contract ValdoraCancelRejectForkTest is ValdoraForkTestBase {
    /// @dev Base slot of the pending request lists of the vault (namespace of the pending requests library).
    bytes32 private constant PENDING_REQUESTS_SLOT = 0xb4f17e213770fefe08ac455a6007b3762a51e8af69b2e0583d316da2af93f400;

    uint256 private constant DEPOSIT = 10_000e18;
    uint256 private constant REQUESTED_SHARES = 4_000e18;

    function _forkBlock() internal pure override returns (uint256) {
        return A.BLOCK_BASE + 2;
    }

    /// @dev Cancel through the fuse with the AUM unchanged: the shares come back to the executor, the request is
    ///      cancelled on the Valdora side, the list is empty and the value of the vault returns to its value before
    ///      the request.
    function testShouldRestoreValueOnCancelWithUnchangedAum() external {
        _execute(_actDeposit(DEPOSIT));
        address executor = _executor();
        uint256 sharesBefore = _executorShares();
        uint256 navBefore = vault.totalAssets();
        _assertNav("after deposit");

        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        assertEq(_executorShares(), sharesBefore - REQUESTED_SHARES, "requested shares left the executor");
        assertEq(_pendingListLength(), 1, "request is tracked");
        _assertNav("after request");

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraSupplyFuse.ValdoraSupplyFuseCancel(address(supplyFuse), valdora, id);
        _execute(_actCancel(id));

        assertEq(_request(id).status, 3, "cancelled on the Valdora side");
        assertEq(_executorShares(), sharesBefore, "all shares are back on the executor");
        assertEq(_pendingListLength(), 0, "request is no longer tracked");
        assertEq(ValdoraNavCalculator.pendingCount(valdora, executor), 0, "nothing pending according to Valdora");
        _assertNav("after cancel");
        assertApproxEqAbs(vault.totalAssets(), navBefore, _navToleranceAbs(), "value is back to the value before");
    }

    /// @dev Cancel after the AUM went up by 1% while the request was pending. The restored shares are worth the
    ///      current price per share. The expected value is computed from the AUM and the supply stored before the
    ///      request and from the test's own inputs, not from any view of Valdora or of the fuses after the change.
    function testShouldValueRestoredSharesAtCurrentNavAfterAumChange() external {
        _execute(_actDeposit(DEPOSIT));
        uint256 sharesTotal = _executorShares();
        uint256 aumBefore = IValdoraVaultTest(valdora).latestAum();
        uint256 supplyBefore = IERC20(valdora).totalSupply();
        uint256 idleUnderlying = IERC20(A.USDT).balanceOf(address(vault));

        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));

        // Valdora takes the pending amount out of the AUM while the request is open, so the new AUM is 1% above the
        // AUM of the remaining shares
        uint256 pendingAmount = Math.mulDiv(REQUESTED_SHARES, aumBefore, supplyBefore);
        uint256 newAum = ((aumBefore - pendingAmount) * 101) / 100;
        _updateAum(newAum);
        _refreshAndAssertNav("after AUM change with the request pending");

        _execute(_actCancel(id));
        assertEq(_request(id).status, 3, "cancelled on the Valdora side");
        assertEq(_executorShares(), sharesTotal, "all shares are back on the executor");
        _assertNav("after cancel");

        // the supply is the one from before the request again, the AUM is the one set by the test; the vault is the
        // only holder of USDT besides the position, the price of USDT is read through the feed by the calculator
        assertEq(IERC20(valdora).totalSupply(), supplyBefore, "supply is back");
        // the cancelled request returns its recorded amount to the AUM unchanged, the rest of the AUM gained 1%
        uint256 expectedPosition = Math.mulDiv(sharesTotal, newAum + pendingAmount, supplyBefore);
        assertGt(expectedPosition, DEPOSIT, "the position gained value");
        uint256 expectedNav = idleUnderlying + expectedPosition;
        assertApproxEqAbs(
            vault.totalAssetsInMarket(VALDORA_MARKET_ID),
            expectedPosition,
            _navToleranceAbs(),
            "market 70 value equals shares times the new price"
        );
        assertApproxEqAbs(vault.totalAssets(), expectedNav, _navToleranceAbs(), "NAV equals idle plus position");
    }

    /// @dev Reject by the redeem manager with the AUM unchanged: the shares come back, the value returns to its value
    ///      before the request after a refresh. The vault did no action, so the entry stays tracked until the next
    ///      prune.
    function testShouldRestoreValueOnRejectWithUnchangedAum() external {
        _execute(_actDeposit(DEPOSIT));
        address executor = _executor();
        uint256 sharesBefore = _executorShares();
        uint256 navBefore = vault.totalAssets();

        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        _assertNav("after request");

        _reject(id);
        assertEq(_request(id).status, 2, "rejected on the Valdora side");
        assertEq(_executorShares(), sharesBefore, "all shares are back on the executor");
        assertEq(_executorAssetBalance(), 0, "no payout on the executor");
        assertEq(_pendingListLength(), 1, "the entry stays tracked until the next prune");
        assertEq(ValdoraNavCalculator.pendingCount(valdora, executor), 0, "nothing pending according to Valdora");

        _refreshAndAssertNav("after reject");
        assertApproxEqAbs(vault.totalAssets(), navBefore, _navToleranceAbs(), "value is back to the value before");
    }

    /// @dev After a reject a claim with a zero balance does not revert, reports amount zero, and prunes the rejected
    ///      request from the list.
    function testShouldPruneRejectedRequestOnZeroAmountClaim() external {
        _execute(_actDeposit(DEPOSIT));
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        _reject(id);
        assertEq(_pendingListLength(), 1, "rejected request is still tracked");
        uint256 vaultUsdt = IERC20(A.USDT).balanceOf(address(vault));

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraClaimFuse.ValdoraClaimFuseEnter(address(claimFuse), valdora, A.USDT, 0);
        _execute(_actClaim());

        assertEq(_pendingListLength(), 0, "rejected request is pruned");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultUsdt, "nothing moved to the vault");
        _assertNav("after the prune-only claim");

        // the id is gone from the list, so cancelling it is reported as unknown
        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseRequestNotFound.selector, valdora, id)
        );
        _execute(_actCancel(id));
    }

    /// @dev The foreign request with id 0 on the live vault does not belong to the executor: cancelling it reverts
    ///      with the not-found error before Valdora is called.
    function testShouldRevertCancelOfForeignRequestIdZero() external {
        _execute(_actDeposit(DEPOSIT));
        assertEq(_request(0).user != _executor(), true, "request 0 is not ours");
        assertEq(_request(0).status, 0, "request 0 is pending");

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseRequestNotFound.selector, valdora, uint64(0))
        );
        _execute(_actCancel(0));

        assertEq(_request(0).status, 0, "request 0 is untouched");
    }

    /// @dev A request that already finished (fulfilled, or cancelled before) cannot be cancelled: the finished entry
    ///      is pruned first, so the id is reported as not found.
    function testShouldRevertCancelOfFinishedRequest() external {
        _execute(_actDeposit(DEPOSIT));

        uint64 fulfilledId = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        uint64 cancelledId = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        _execute(_actCancel(cancelledId));
        _approve(fulfilledId);
        assertEq(_request(fulfilledId).status, 1, "fulfilled");
        assertEq(_request(cancelledId).status, 3, "cancelled");

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseRequestNotFound.selector, valdora, fulfilledId)
        );
        _execute(_actCancel(fulfilledId));

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseRequestNotFound.selector, valdora, cancelledId)
        );
        _execute(_actCancel(cancelledId));

        // the payout of the fulfilled request is intact and can still be claimed
        ValdoraRedemptionRequest memory record = _request(fulfilledId);
        assertEq(_executorAssetBalance(), record.assetAmount, "payout is on the executor");
        _execute(_actClaim());
        assertEq(_executorAssetBalance(), 0, "payout claimed");
        _assertNav("after claim");
    }

    /// @dev Length of the tracked request list of the Valdora vault in the Plasma Vault storage.
    function _pendingListLength() private view returns (uint256) {
        return uint256(vm.load(address(vault), keccak256(abi.encode(valdora, PENDING_REQUESTS_SLOT))));
    }
}

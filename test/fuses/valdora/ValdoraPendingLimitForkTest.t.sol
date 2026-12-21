// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";
import {ValdoraRequestLib} from "../../../contracts/fuses/valdora/lib/ValdoraRequestLib.sol";
import {ValdoraPendingRequestsStorageLib} from "../../../contracts/fuses/valdora/lib/ValdoraPendingRequestsStorageLib.sol";
import {VALDORA_MAX_PENDING_REQUESTS} from "../../../contracts/fuses/valdora/lib/ValdoraConstants.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";
import {ValdoraNavCalculator} from "./ValdoraNavCalculator.sol";

/// @title ValdoraPendingLimitForkTest
/// @notice Fork test on the real Valdora vault on BNB Chain: several pending requests are each counted once, the
///         eleventh request is refused by the limit of the tracked list and rolls back, a slot is freed once a request
///         is settled, and the request of another user (id 0 of the live vault) is not part of the value of the vault.
///         The last test measures the gas of a cold refresh of market 70 with the full list of ten requests.
///         Fork block offset 4, no `vm.warp`.
contract ValdoraPendingLimitForkTest is ValdoraForkTestBase {
    /// @dev Shares redeemed by one request; the deposit of the test is large enough for the limit plus one request.
    uint256 private constant REQUEST_SHARES = 100e18;
    uint256 private constant DEPOSIT = 10_000e18;

    /// @dev Operational ceiling of the gas of a cold `updateMarketsBalances([70])` with ten pending requests. Fixed
    ///      before the measurement; it is the budget this market may add to a transaction of a user or to `execute`
    ///      (about 6% of the 16_777_216 gas limit of one transaction), never derived from the measured value.
    uint256 private constant OPERATIONAL_GAS_CEILING = 1_000_000;

    /// @dev Regression baseline: the gas measured on the pinned block with the inline isolate configuration (every
    ///      call a separate transaction, cold storage), `forge test --match-test testShouldKeepColdRefreshWithTenRequestsWithinGasCeiling -vv`,
    ///      reading the logged `cold updateMarketsBalances([70]) gas`. It detects regressions of the refresh path; it
    ///      does not prove the budget, the ceiling above does. Measured with forge 1.10.1; cold-gas numbers have
    ///      differed between forge versions (`vm.cool` behaviour), so a red run on another version is diagnosed there
    ///      first.
    uint256 private constant GAS_BASELINE = 418_569;

    function _forkBlock() internal pure override returns (uint256) {
        return A.BLOCK_BASE + 4;
    }

    /// @dev Several requests are tracked one by one; the value counts each of them once and not the foreign request.
    function testShouldCountSeveralPendingRequestsOnce() external {
        _execute(_actDeposit(DEPOSIT));
        address executor = _executor();
        uint256 sharesBefore = _executorShares();

        uint64 first = _requestCounter();
        _requestRedeemTimes(4);

        assertEq(_requestCounter(), first + 4, "four requests created");
        assertEq(_executorShares(), sharesBefore - 4 * REQUEST_SHARES, "shares moved into the requests");
        assertEq(ValdoraNavCalculator.pendingCount(valdora, executor), 4, "four pending requests of ours");

        uint256 expected;
        for (uint64 i; i < 4; ++i) {
            ValdoraRedemptionRequest memory record = _request(first + i);
            assertEq(record.user, executor, "request belongs to the executor");
            assertEq(record.status, 0, "pending");
            expected += record.assetAmount;
        }
        assertEq(ValdoraNavCalculator.pendingAmount(valdora, executor), expected, "each request counted once");
        _assertNav("four pending requests");
    }

    /// @dev The eleventh request reverts with the limit error of our storage library and nothing of it survives: the
    ///      Valdora request is not created and the shares stay on the executor.
    function testShouldRevertEleventhRequestAndRollBack() external {
        _execute(_actDeposit(DEPOSIT));
        _requestRedeemTimes(VALDORA_MAX_PENDING_REQUESTS);

        uint64 counterBefore = _requestCounter();
        uint256 sharesBefore = _executorShares();
        uint256 navBefore = _navVault();
        assertEq(ValdoraNavCalculator.pendingCount(valdora, _executor()), VALDORA_MAX_PENDING_REQUESTS, "list is full");

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPendingRequestsStorageLib.ValdoraPendingRequestsStorageLibLimitExceeded.selector,
                valdora,
                VALDORA_MAX_PENDING_REQUESTS
            )
        );
        _execute(_actRequestRedeem(REQUEST_SHARES));

        assertEq(_requestCounter(), counterBefore, "the Valdora request was rolled back");
        assertEq(_executorShares(), sharesBefore, "shares stayed on the executor");
        assertEq(_navVault(), navBefore, "NAV unchanged");
        assertEq(
            ValdoraNavCalculator.pendingCount(valdora, _executor()),
            VALDORA_MAX_PENDING_REQUESTS,
            "still ten pending requests"
        );
        _assertNav("after the refused eleventh request");
    }

    /// @dev After an approval and a claim the settled request leaves the list and the next request succeeds.
    function testShouldFreeSlotAfterApproveAndClaim() external {
        _execute(_actDeposit(DEPOSIT));
        uint64 first = _requestCounter();
        _requestRedeemTimes(VALDORA_MAX_PENDING_REQUESTS);

        _approve(first);
        assertEq(_request(first).status, 1, "fulfilled");

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraRequestLib.ValdoraRequestPruned(valdora, first, 1);
        _execute(_actClaim());

        uint64 next = _requestCounter();
        _execute(_actRequestRedeem(REQUEST_SHARES));
        assertEq(_request(next).user, _executor(), "the eleventh request was created");
        assertEq(ValdoraNavCalculator.pendingCount(valdora, _executor()), VALDORA_MAX_PENDING_REQUESTS, "ten again");
        _assertNav("after the slot was freed by approve and claim");
    }

    /// @dev A rejected request is pruned by the next request itself, with the pruning event, and the request succeeds.
    function testShouldFreeSlotAfterRejectWithPruningEvent() external {
        _execute(_actDeposit(DEPOSIT));
        uint64 first = _requestCounter();
        _requestRedeemTimes(VALDORA_MAX_PENDING_REQUESTS);

        _reject(first);
        assertEq(_request(first).status, 2, "rejected");

        uint64 next = _requestCounter();
        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraRequestLib.ValdoraRequestPruned(valdora, first, 2);
        _execute(_actRequestRedeem(REQUEST_SHARES));

        assertEq(_request(next).user, _executor(), "the new request was created");
        assertEq(_request(next).status, 0, "pending");
        assertEq(ValdoraNavCalculator.pendingCount(valdora, _executor()), VALDORA_MAX_PENDING_REQUESTS, "ten again");
        _refreshAndAssertNav("after the slot was freed by reject");
    }

    /// @dev Request id 0 of the live vault belongs to another user: it is not in our list and not in our value.
    function testShouldNotCountForeignRequestInValue() external {
        _execute(_actDeposit(DEPOSIT));

        ValdoraRedemptionRequest memory foreign = _request(0);
        assertTrue(foreign.user != address(0), "the live vault has a request with id 0");
        assertTrue(foreign.user != _executor(), "request 0 belongs to another user");
        assertEq(foreign.status, 0, "the foreign request is pending");
        assertGt(foreign.assetAmount, 0, "the foreign request holds an amount");

        uint64 first = _requestCounter();
        _requestRedeemTimes(2);
        assertEq(ValdoraNavCalculator.pendingCount(valdora, _executor()), 2, "only our two requests");
        assertEq(
            ValdoraNavCalculator.pendingAmount(valdora, _executor()),
            _request(first).assetAmount + _request(first + 1).assetAmount,
            "foreign amount not in the pending amount"
        );

        _refreshAndAssertNav("with a foreign request on the vault");
        // the value agrees with the calculation that excludes the foreign request, not with one that includes it
        assertLt(_navVault(), _navCalculated() + foreign.assetAmount, "foreign amount is not in the value");
    }

    /// @dev Cold refresh of market 70 with one granted Valdora vault and ten pending requests, measured as one
    ///      transaction (isolate: every call at the top level is a separate transaction, so storage is cold).
    /// forge-config: default.isolate = true
    function testShouldKeepColdRefreshWithTenRequestsWithinGasCeiling() external {
        _execute(_actDeposit(DEPOSIT));
        _requestRedeemTimes(VALDORA_MAX_PENDING_REQUESTS);
        assertEq(ValdoraNavCalculator.pendingCount(valdora, _executor()), VALDORA_MAX_PENDING_REQUESTS, "full list");

        uint256[] memory ids = new uint256[](1);
        ids[0] = VALDORA_MARKET_ID;

        vm.prank(MARKETS_UPDATER);
        uint256 gasBefore = gasleft();
        vault.updateMarketsBalances(ids);
        uint256 gasUsed = gasBefore - gasleft();

        emit log_named_uint("cold updateMarketsBalances([70]) gas", gasUsed);
        assertLe(gasUsed, OPERATIONAL_GAS_CEILING, "above the operational ceiling");
        assertApproxEqRel(gasUsed, GAS_BASELINE, 0.01e18, "away from the regression baseline");
        _assertNav("after the measured refresh");
    }

    /// @dev Requests `REQUEST_SHARES` of the Valdora vault `count_` times, each as its own execute.
    function _requestRedeemTimes(uint256 count_) private {
        for (uint256 i; i < count_; ++i) {
            _execute(_actRequestRedeem(REQUEST_SHARES));
        }
    }
}

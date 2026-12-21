// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ValdoraClaimFuse} from "../../../contracts/fuses/valdora/ValdoraClaimFuse.sol";
import {ValdoraSupplyFuse} from "../../../contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";
import {ValdoraNavCalculator} from "./ValdoraNavCalculator.sol";
import {IValdoraVaultTest} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraLifecycleForkTest
/// @notice Full lifecycle of a position in the real Valdora vault on BNB Chain, driven through the real Plasma Vault:
///         deposit, partial redemption request, approval by Valdora, claim, request of the rest, approval, claim.
///         Every step checks our event, the Valdora state (request record, executor share balance, request count of
///         the executor) and `totalAssets()` against the independent calculator. Two further tests prove that an
///         approval by Valdora (payout lands on the executor outside `execute`) never double counts the payout, and
///         that a redemption request does not move the share price of the Plasma Vault.
///         Fork block offset 1, no `vm.warp`.
contract ValdoraLifecycleForkTest is ValdoraForkTestBase {
    uint256 private constant DEPOSIT = 10_000e18;

    function _forkBlock() internal pure override returns (uint256) {
        return A.BLOCK_BASE + 1;
    }

    /// @dev Tightened to exact equality: with 18 decimals for both the asset and the underlying and an exchange rate
    ///      of 1:1 at the pinned block, the vault and the calculator agree to the base unit (measured difference 0).
    function _navToleranceAbs() internal pure override returns (uint256) {
        return 0;
    }

    /// @dev Two redemptions with an approval and a claim each. Approval by Valdora is not a Fusion action, so the
    ///      state after it is checked without a refresh and with a refresh; the claim moves the payout to the vault.
    function testShouldKeepTotalAssetsThroughTwoRedemptions() external {
        uint256 idleBefore = IERC20(A.USDT).balanceOf(address(vault));

        // deposit
        vm.recordLogs();
        _execute(_actDeposit(DEPOSIT));
        (uint256 amount, uint256 received) = _decodeEnter(vm.getRecordedLogs());
        address executor = _executor();
        assertEq(amount, DEPOSIT, "enter event amount");
        assertEq(received, DEPOSIT, "enter event shares equal the share increase of the executor");
        assertEq(_executorShares(), received, "executor holds the shares");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), idleBefore - DEPOSIT, "USDT left the vault");
        assertEq(IValdoraVaultTest(valdora).userRequestCount(executor), 0, "no request yet");
        _assertNav("after deposit");

        // first request: a part of the shares
        uint256 firstShares = DEPOSIT / 4;
        uint64 firstId = _requestCounter();
        vm.recordLogs();
        _execute(_actRequestRedeem(firstShares));
        _assertExitEvent(vm.getRecordedLogs(), firstId, firstShares);
        ValdoraRedemptionRequest memory first = _request(firstId);
        assertEq(first.user, executor, "first request belongs to the executor");
        assertEq(first.status, 0, "first request is pending");
        assertEq(first.shares, firstShares, "first request shares");
        assertEq(_executorShares(), DEPOSIT - firstShares, "requested shares left the executor");
        assertEq(IValdoraVaultTest(valdora).userRequestCount(executor), 1, "one request of the executor");
        assertEq(ValdoraNavCalculator.pendingAmount(valdora, executor), first.assetAmount, "calculator sees request");
        _assertNav("after first request");

        // approval by Valdora: the payout lands on the executor
        _approve(firstId);
        assertEq(_request(firstId).status, 1, "first request fulfilled");
        assertEq(_executorAssetBalance(), first.assetAmount, "payout on the executor");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), idleBefore - DEPOSIT, "vault balance untouched by approval");
        _assertNav("after first approval, no refresh");
        _refreshAndAssertNav("after first approval, refreshed");

        // first claim
        uint256 vaultBefore = IERC20(A.USDT).balanceOf(address(vault));
        vm.recordLogs();
        _execute(_actClaim());
        assertEq(_decodeClaim(vm.getRecordedLogs()), first.assetAmount, "claim event amount");
        assertEq(_executorAssetBalance(), 0, "executor is empty after the first claim");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultBefore + first.assetAmount, "payout in the vault");
        _assertNav("after first claim");

        // second request: all the rest
        uint256 secondShares = DEPOSIT - firstShares;
        uint64 secondId = _requestCounter();
        vm.recordLogs();
        _execute(_actRequestRedeem(secondShares));
        _assertExitEvent(vm.getRecordedLogs(), secondId, secondShares);
        ValdoraRedemptionRequest memory second = _request(secondId);
        assertEq(second.user, executor, "second request belongs to the executor");
        assertEq(second.status, 0, "second request is pending");
        assertEq(_executorShares(), 0, "no shares left");
        assertEq(IValdoraVaultTest(valdora).userRequestCount(executor), 2, "two requests of the executor");
        _assertNav("after second request");

        // second approval and claim
        _approve(secondId);
        assertEq(_request(secondId).status, 1, "second request fulfilled");
        assertEq(_executorAssetBalance(), second.assetAmount, "second payout on the executor");
        _assertNav("after second approval, no refresh");
        _refreshAndAssertNav("after second approval, refreshed");

        vaultBefore = IERC20(A.USDT).balanceOf(address(vault));
        vm.recordLogs();
        _execute(_actClaim());
        assertEq(_decodeClaim(vm.getRecordedLogs()), second.assetAmount, "second claim event amount");
        assertEq(_executorAssetBalance(), 0, "executor is empty after the second claim");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultBefore + second.assetAmount, "second payout in vault");
        assertEq(vault.totalAssetsInMarket(VALDORA_MARKET_ID), 0, "nothing left in market 70");
        _assertNav("after second claim");

        // the whole position came back, the exchange rate of Valdora is 1:1 at this block
        assertApproxEqAbs(vault.totalAssets(), _initialDeposit(), _navToleranceAbs(), "NAV equals the initial value");
    }

    /// @dev After an approval by Valdora, with no action of Fusion, the payout is on the executor and not in the
    ///      vault, and the position is counted once: the cached `totalAssets()` stays equal to the value before the
    ///      approval, with no refresh and after a refresh (the pending amount leaves, the executor balance enters).
    function testShouldNotChangeTotalAssetsWhenValdoraApprovesWithoutFusionAction() external {
        _execute(_actDeposit(DEPOSIT));
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(DEPOSIT / 2));
        ValdoraRedemptionRequest memory record = _request(id);
        address executor = _executor();

        uint256 navBefore = vault.totalAssets();
        uint256 marketBefore = vault.totalAssetsInMarket(VALDORA_MARKET_ID);
        uint256 vaultUsdt = IERC20(A.USDT).balanceOf(address(vault));
        assertEq(IERC20(A.USDT).balanceOf(executor), 0, "nothing on the executor before the approval");
        _assertNav("before approval");

        _approve(id);

        // Valdora side: the record is closed and the payout is on the executor, not in the vault
        assertEq(_request(id).status, 1, "fulfilled");
        assertEq(IERC20(A.USDT).balanceOf(executor), record.assetAmount, "payout on the executor");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultUsdt, "vault USDT balance did not change");
        assertEq(IValdoraVaultTest(valdora).userRequestCount(executor), 1, "request count unchanged");
        assertEq(ValdoraNavCalculator.pendingAmount(valdora, executor), 0, "calculator: nothing pending any more");

        // no refresh: the cached value is exactly the old one
        assertEq(vault.totalAssets(), navBefore, "totalAssets unchanged by the approval, no refresh");
        assertEq(vault.totalAssetsInMarket(VALDORA_MARKET_ID), marketBefore, "market 70 cache unchanged");
        _assertNav("after approval, no refresh");

        // refresh: the pending amount is replaced by the balance of the executor, nothing is counted twice
        _refreshMarkets();
        assertApproxEqAbs(vault.totalAssets(), navBefore, _navToleranceAbs(), "totalAssets unchanged after refresh");
        assertApproxEqAbs(
            vault.totalAssetsInMarket(VALDORA_MARKET_ID),
            marketBefore,
            _navToleranceAbs(),
            "market 70 unchanged after refresh"
        );
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultUsdt, "vault USDT balance still unchanged");
        _assertNav("after approval, refreshed");

        // the claim moves the payout to the vault and the value stays the same
        vm.recordLogs();
        _execute(_actClaim());
        assertEq(_decodeClaim(vm.getRecordedLogs()), record.assetAmount, "claim event amount");
        assertEq(IERC20(A.USDT).balanceOf(executor), 0, "executor is empty after the claim");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultUsdt + record.assetAmount, "payout in the vault");
        assertApproxEqAbs(vault.totalAssets(), navBefore, _navToleranceAbs(), "totalAssets unchanged after claim");
        _assertNav("after claim");
    }

    /// @dev A redemption request moves value from the share balance of the executor to a pending request. Neither the
    ///      total assets nor the share price of the Plasma Vault change, and a user redeeming right after gets the
    ///      same amount per share.
    function testShouldNotMoveSharePriceOnRedeemRequest() external {
        _execute(_actDeposit(DEPOSIT));

        uint256 supply = vault.totalSupply();
        uint256 navBefore = vault.totalAssets();
        uint256 priceBefore = vault.convertToAssets(1e18);
        uint64 id = _requestCounter();

        vm.recordLogs();
        _execute(_actRequestRedeem(DEPOSIT / 2));
        _assertExitEvent(vm.getRecordedLogs(), id, DEPOSIT / 2);

        ValdoraRedemptionRequest memory record = _request(id);
        assertEq(record.status, 0, "pending");
        assertEq(record.shares, DEPOSIT / 2, "shares");
        assertEq(_executorShares(), DEPOSIT / 2, "half of the shares left the executor");
        assertEq(IValdoraVaultTest(valdora).userRequestCount(_executor()), 1, "one request");

        assertEq(vault.totalSupply(), supply, "Plasma Vault share supply unchanged");
        // Valdora rounds the recorded amount down, so the value can lose at most a few base units
        assertApproxEqAbs(vault.totalAssets(), navBefore, _navToleranceAbs(), "totalAssets unchanged by the request");
        assertApproxEqAbs(vault.convertToAssets(1e18), priceBefore, _navToleranceAbs(), "share price unchanged");
        _assertNav("after request");

        // same after a refresh: the request is valued at the recorded amount
        _refreshMarkets();
        assertApproxEqAbs(vault.totalAssets(), navBefore, _navToleranceAbs(), "totalAssets unchanged after refresh");
        assertApproxEqAbs(vault.convertToAssets(1e18), priceBefore, _navToleranceAbs(), "share price after refresh");
        _assertNav("after request, refreshed");
    }

    // ---
    // Event helpers
    // ---

    function _decodeEnter(Vm.Log[] memory logs_) private view returns (uint256 amount_, uint256 sharesReceived_) {
        Vm.Log memory log_ = _find(logs_, ValdoraSupplyFuse.ValdoraSupplyFuseEnter.selector);
        (address version, address valdoraVault, address asset, uint256 amount, uint256 shares) = abi.decode(
            log_.data,
            (address, address, address, uint256, uint256)
        );
        assertEq(version, address(supplyFuse), "enter event version");
        assertEq(valdoraVault, valdora, "enter event vault");
        assertEq(asset, A.USDT, "enter event asset");
        return (amount, shares);
    }

    function _assertExitEvent(Vm.Log[] memory logs_, uint64 id_, uint256 shares_) private view {
        Vm.Log memory log_ = _find(logs_, ValdoraSupplyFuse.ValdoraSupplyFuseExit.selector);
        (address version, address valdoraVault, uint64 id, uint256 shares, uint256 assetAmount) = abi.decode(
            log_.data,
            (address, address, uint64, uint256, uint256)
        );
        assertEq(version, address(supplyFuse), "exit event version");
        assertEq(valdoraVault, valdora, "exit event vault");
        assertEq(id, id_, "exit event request id");
        assertEq(shares, shares_, "exit event shares");
        assertEq(assetAmount, _request(id_).assetAmount, "exit event amount equals the Valdora record");
    }

    function _decodeClaim(Vm.Log[] memory logs_) private view returns (uint256 amount_) {
        Vm.Log memory log_ = _find(logs_, ValdoraClaimFuse.ValdoraClaimFuseEnter.selector);
        (address version, address valdoraVault, address asset, uint256 amount) = abi.decode(
            log_.data,
            (address, address, address, uint256)
        );
        assertEq(version, address(claimFuse), "claim event version");
        assertEq(valdoraVault, valdora, "claim event vault");
        assertEq(asset, A.USDT, "claim event asset");
        return amount;
    }

    function _find(Vm.Log[] memory logs_, bytes32 topic_) private view returns (Vm.Log memory) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics[0] == topic_) {
                return logs_[i];
            }
        }
        revert("event not found");
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ValdoraClaimFuse} from "../../../contracts/fuses/valdora/ValdoraClaimFuse.sol";
import {ValdoraSupplyFuse} from "../../../contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";
import {IValdoraVaultTest, IValdoraVaultErrors} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraRejectionsForkTest
/// @notice Refusals of the Valdora fuses on the real Valdora vault on BNB Chain: a vault that is not a granted
///         substrate (all four actions, and a substrate revoked after use), the lower limits of a deposit and of a
///         redemption request (checked against the amounts the chain records), actions that need an executor that
///         does not exist yet, and a paused Valdora (deposit and request refused, cancel and claim still work). Every
///         refusal is asserted with its complete revert data, leaves the Valdora state and the vault value unchanged
///         and the vault value equal to the independent calculation. Fork block offset 5, no `vm.warp`.
contract ValdoraRejectionsForkTest is ValdoraForkTestBase {
    uint256 private constant DEPOSIT = 10_000e18;
    uint256 private constant REQUESTED_SHARES = 4_000e18;

    function _forkBlock() internal pure override returns (uint256) {
        return A.BLOCK_BASE + 5;
    }

    // ---
    // SUBSTRATE NOT GRANTED
    // ---

    /// @dev A deposit into a Valdora vault that is not a substrate of market 70 reverts before any Valdora call.
    function testShouldRevertDepositWhenVaultNotGranted() external {
        address other = _deployFreshValdoraVault(A.USDT, 1);
        bytes32 before_ = _fingerprint(other);

        FuseAction memory action = _actDeposit(other, DEPOSIT, 0);
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVault.selector, other));
        _execute(action);

        assertEq(_fingerprint(other), before_, "state unchanged");
        assertEq(_executor(), address(0), "no executor was created");
        _assertNav("after refused deposit");
    }

    /// @dev A redemption request on a vault that is not a substrate reverts, although the executor exists.
    function testShouldRevertRequestWhenVaultNotGranted() external {
        address other = _deployFreshValdoraVault(A.USDT, 1);
        _execute(_actDeposit(DEPOSIT));
        bytes32 before_ = _fingerprint(other);

        FuseAction memory action = _actRequestRedeem(other, REQUESTED_SHARES, 0);
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVault.selector, other));
        _execute(action);

        assertEq(_fingerprint(other), before_, "state unchanged");
        _assertNav("after refused request");
    }

    /// @dev A cancel on a vault that is not a substrate reverts, although the executor exists.
    function testShouldRevertCancelWhenVaultNotGranted() external {
        address other = _deployFreshValdoraVault(A.USDT, 1);
        _execute(_actDeployExecutor());
        bytes32 before_ = _fingerprint(other);

        FuseAction memory action = _actCancel(other, 0);
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVault.selector, other));
        _execute(action);

        assertEq(_fingerprint(other), before_, "state unchanged");
        _assertNav("after refused cancel");
    }

    /// @dev A claim on a vault that is not a substrate reverts, although the executor exists and holds the payout of
    ///      a settled request of the granted vault: the payout stays on the executor.
    function testShouldRevertClaimWhenVaultNotGranted() external {
        address other = _deployFreshValdoraVault(A.USDT, 1);
        _execute(_actDeposit(DEPOSIT));
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        _approve(id);
        uint256 payout = _executorAssetBalance();
        assertGt(payout, 0, "payout is on the executor");
        bytes32 before_ = _fingerprint(other);

        FuseAction memory action = _actClaim(other);
        vm.expectRevert(abi.encodeWithSelector(ValdoraClaimFuse.ValdoraClaimFuseUnsupportedVault.selector, other));
        _execute(action);

        assertEq(_fingerprint(other), before_, "state unchanged");
        assertEq(_executorAssetBalance(), payout, "payout stays on the executor");
        _refreshAndAssertNav("after refused claim");
    }

    /// @dev A vault whose grant is revoked after use is refused by cancel, request and claim; the position stays on
    ///      the executor and is not valued any more (the market lists the granted vaults only).
    function testShouldRevertEveryActionWhenSubstrateRevoked() external {
        _execute(_actDeposit(DEPOSIT));
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        uint256 shares = _executorShares();
        bytes32 before_ = _fingerprint(valdora);

        address other = _deployFreshValdoraVault(A.USDT, 1);
        address[] memory granted = new address[](1);
        granted[0] = other;
        _grantValdoraSubstrates(granted);

        FuseAction memory cancel = _actCancel(id);
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVault.selector, valdora));
        _execute(cancel);

        FuseAction memory request = _actRequestRedeem(shares);
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVault.selector, valdora));
        _execute(request);

        FuseAction memory claim = _actClaim();
        vm.expectRevert(abi.encodeWithSelector(ValdoraClaimFuse.ValdoraClaimFuseUnsupportedVault.selector, valdora));
        _execute(claim);

        assertEq(_fingerprint(valdora), before_, "state unchanged");
        assertEq(_request(id).status, 0, "request is still pending");
    }

    // ---
    // MINIMUM LIMITS
    // ---

    /// @dev `minSharesOut` is compared with the share balance increase of the executor: one above the real increase
    ///      reverts with both numbers, the exact increase passes.
    function testShouldEnforceMinSharesOnDeposit() external {
        uint256 snapshot = vm.snapshotState();
        _execute(_actDeposit(DEPOSIT));
        uint256 received = _executorShares();
        assertGt(received, 0, "shares were minted");
        vm.revertToState(snapshot);
        bytes32 before_ = _fingerprint(valdora);

        FuseAction memory tooHigh = _actDeposit(valdora, DEPOSIT, received + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraSupplyFuse.ValdoraSupplyFuseInsufficientShares.selector,
                received,
                received + 1
            )
        );
        _execute(tooHigh);

        assertEq(_fingerprint(valdora), before_, "state unchanged by the refusal");
        assertEq(_executor(), address(0), "the executor was not created by the refused deposit");
        _assertNav("after refused deposit");

        _execute(_actDeposit(valdora, DEPOSIT, received));
        assertEq(_executorShares(), received, "exact limit passes");
        _assertNav("after deposit at the exact limit");
    }

    /// @dev `minAssetAmount` is compared with the `assetAmount` the chain records for the request: one above reverts
    ///      with both numbers and creates no request, the exact amount passes.
    function testShouldEnforceMinAssetAmountOnRequest() external {
        _execute(_actDeposit(DEPOSIT));
        uint64 id = _requestCounter();
        uint256 snapshot = vm.snapshotState();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        uint256 recorded = _request(id).assetAmount;
        assertGt(recorded, 0, "an amount was recorded");
        vm.revertToState(snapshot);
        bytes32 before_ = _fingerprint(valdora);
        uint256 sharesBefore = _executorShares();

        FuseAction memory tooHigh = _actRequestRedeem(valdora, REQUESTED_SHARES, recorded + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraSupplyFuse.ValdoraSupplyFuseInsufficientAssetAmount.selector,
                recorded,
                recorded + 1
            )
        );
        _execute(tooHigh);

        assertEq(_fingerprint(valdora), before_, "state unchanged by the refusal");
        assertEq(_requestCounter(), id, "no request was created");
        assertEq(_executorShares(), sharesBefore, "shares did not leave the executor");
        _assertNav("after refused request");

        _execute(_actRequestRedeem(valdora, REQUESTED_SHARES, recorded));
        assertEq(_request(id).assetAmount, recorded, "exact limit passes");
        assertEq(_request(id).status, 0, "request is pending");
        _assertNav("after request at the exact limit");
    }

    // ---
    // EXECUTOR NOT DEPLOYED
    // ---

    /// @dev Request and cancel before the executor exists revert with the supply fuse error, claim with the claim
    ///      fuse error; no executor appears and the value of the vault is unchanged.
    function testShouldRevertWhenExecutorNotDeployed() external {
        assertEq(_executor(), address(0), "no executor yet");
        bytes32 before_ = _fingerprint(valdora);
        uint256 navBefore = vault.totalAssets();

        FuseAction memory request = _actRequestRedeem(REQUESTED_SHARES);
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseExecutorNotDeployed.selector));
        _execute(request);

        FuseAction memory cancel = _actCancel(1);
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseExecutorNotDeployed.selector));
        _execute(cancel);

        FuseAction memory claim = _actClaim();
        vm.expectRevert(abi.encodeWithSelector(ValdoraClaimFuse.ValdoraClaimFuseExecutorNotDeployed.selector));
        _execute(claim);

        assertEq(_executor(), address(0), "refusals did not create the executor");
        assertEq(_fingerprint(valdora), before_, "state unchanged");
        assertEq(vault.totalAssets(), navBefore, "value unchanged");
        _assertNav("without an executor");
    }

    // ---
    // PAUSED VALDORA
    // ---

    /// @dev A paused Valdora refuses a deposit and a request with its own error; nothing moves, the value stays right.
    function testShouldRevertDepositAndRequestWhenValdoraPaused() external {
        _execute(_actDeposit(DEPOSIT));
        _pauseValdora();
        assertTrue(IValdoraVaultTest(valdora).paused(), "Valdora is paused");
        bytes32 before_ = _fingerprint(valdora);
        uint256 sharesBefore = _executorShares();
        _assertNav("while paused");

        FuseAction memory deposit = _actDeposit(DEPOSIT);
        vm.expectRevert(abi.encodeWithSelector(IValdoraVaultErrors.ContractPaused.selector));
        _execute(deposit);

        FuseAction memory request = _actRequestRedeem(REQUESTED_SHARES);
        vm.expectRevert(abi.encodeWithSelector(IValdoraVaultErrors.ContractPaused.selector));
        _execute(request);

        assertEq(_fingerprint(valdora), before_, "state unchanged");
        assertEq(_executorShares(), sharesBefore, "shares unchanged");
        _assertNav("after refusals while paused");
    }

    /// @dev While paused, a pending request can still be cancelled and a settled payout can still be claimed, and the
    ///      value follows the independent calculation after each step.
    function testShouldCancelClaimAndValueWhenValdoraPaused() external {
        _execute(_actDeposit(DEPOSIT));
        uint64 settledId = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        uint64 cancelledId = _requestCounter();
        _execute(_actRequestRedeem(REQUESTED_SHARES));
        _approve(settledId);
        uint256 payout = _executorAssetBalance();
        assertGt(payout, 0, "payout is on the executor");
        uint256 sharesBefore = _executorShares();

        _pauseValdora();
        assertTrue(IValdoraVaultTest(valdora).paused(), "Valdora is paused");
        _refreshAndAssertNav("paused, before the actions");

        _execute(_actCancel(cancelledId));
        assertEq(_request(cancelledId).status, 3, "cancelled on the Valdora side");
        assertEq(_executorShares(), sharesBefore + REQUESTED_SHARES, "shares are back on the executor");
        _assertNav("cancel while paused");

        uint256 vaultBefore = IERC20(A.USDT).balanceOf(address(vault));
        _execute(_actClaim());
        assertEq(_executorAssetBalance(), 0, "executor is empty");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultBefore + payout, "payout reached the vault");
        _assertNav("claim while paused");
    }

    // ---
    // HELPERS
    // ---

    /// @dev Hash of the Valdora state a refused action must not change, plus the value of the vault.
    function _fingerprint(address valdoraVault_) private view returns (bytes32) {
        IValdoraVaultTest v = IValdoraVaultTest(valdoraVault_);
        address executor = _executor();
        return
            keccak256(
                abi.encode(
                    v.requestCounter(),
                    IERC20(valdoraVault_).totalSupply(),
                    v.latestAum(),
                    v.pendingRedemptionShares(),
                    v.pendingRedemptionAum(),
                    v.userRequestCount(executor),
                    executor == address(0) ? 0 : IERC20(valdoraVault_).balanceOf(executor),
                    IERC20(v.asset()).balanceOf(valdoraVault_),
                    vault.totalAssets()
                )
            );
    }
}

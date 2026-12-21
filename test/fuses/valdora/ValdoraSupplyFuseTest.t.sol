// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    ValdoraSupplyFuse,
    ValdoraSupplyFuseEnterData,
    ValdoraSupplyFuseExitData,
    ValdoraSupplyFuseCancelData
} from "contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {ValdoraExecutor} from "contracts/fuses/valdora/ValdoraExecutor.sol";
import {ValdoraRequestLib} from "contracts/fuses/valdora/lib/ValdoraRequestLib.sol";
import {ValdoraPendingRequestsStorageLib} from "contracts/fuses/valdora/lib/ValdoraPendingRequestsStorageLib.sol";
import {ValdoraRedemptionRequest} from "contracts/fuses/valdora/ext/IValdoraVault.sol";
import {MockERC20} from "test/test_helpers/MockERC20.sol";
import {ValdoraVaultMock} from "./mocks/ValdoraVaultMock.sol";
import {ValdoraFuseVault} from "./mocks/fuses/ValdoraFuseVault.sol";

contract ValdoraSupplyFuseTest is Test {
    uint256 private constant MARKET_ID = 70;
    address private constant OTHER_USER = address(0xBEEF);

    MockERC20 private asset;
    ValdoraVaultMock private valdora;
    ValdoraVaultMock private ungranted;
    ValdoraSupplyFuse private fuse;
    ValdoraFuseVault private vault;

    function setUp() public {
        asset = new MockERC20("Asset", "AST", 6);
        valdora = new ValdoraVaultMock(address(asset), 6);
        ungranted = new ValdoraVaultMock(address(asset), 6);
        fuse = new ValdoraSupplyFuse(MARKET_ID);
        vault = new ValdoraFuseVault();

        address[] memory granted = new address[](1);
        granted[0] = address(valdora);
        vault.grantAssetsToMarket(MARKET_ID, granted);
    }

    // ============ enter ============

    function testShouldRevertEnterWhenVaultIsNotGranted() public {
        asset.mint(address(vault), 1_000);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVault.selector, address(ungranted))
        );
        _enter(address(ungranted), 1_000, 0);
    }

    function testShouldRevertEnterWhenVaultTypeIsNotExternallyManaged() public {
        asset.mint(address(vault), 1_000);
        valdora.setVaultType(2);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVaultType.selector,
                address(valdora),
                uint8(2)
            )
        );
        _enter(address(valdora), 1_000, 0);
    }

    function testShouldDoNothingOnEnterWithZeroAmount() public {
        asset.mint(address(vault), 1_000);

        _enter(address(valdora), 0, 0);

        assertEq(vault.executorAddress(), address(0), "no executor");
        assertEq(asset.balanceOf(address(vault)), 1_000, "asset untouched");
    }

    function testShouldDoNothingOnEnterWhenVaultHoldsNoAsset() public {
        _enter(address(valdora), 1_000, 0);

        assertEq(vault.executorAddress(), address(0), "no executor");
    }

    function testShouldClampEnterAmountToVaultBalance() public {
        asset.mint(address(vault), 500);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraSupplyFuse.ValdoraSupplyFuseEnter(address(fuse), address(valdora), address(asset), 500, 500);
        _enter(address(valdora), 1_000, 0);

        address executor = vault.executorAddress();
        assertEq(asset.balanceOf(address(vault)), 0, "vault drained");
        assertEq(asset.balanceOf(address(valdora)), 500, "deposited amount is the clamped one");
        assertEq(valdora.balanceOf(executor), 500, "shares go to executor");
        assertEq(valdora.balanceOf(address(vault)), 0, "no shares on the vault");
    }

    function testShouldRevertEnterWhenSharesDeltaBelowMinimumOnFirstDeposit() public {
        valdora.setFirstDepositMode(true);
        asset.mint(address(vault), 10_000);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseInsufficientShares.selector, 9_000, 10_000)
        );
        _enter(address(valdora), 10_000, 10_000);
    }

    function testShouldEnterWithDeltaAsMinimumAndEmitDeltaOnFirstDeposit() public {
        valdora.setFirstDepositMode(true);
        asset.mint(address(vault), 10_000);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraSupplyFuse.ValdoraSupplyFuseEnter(address(fuse), address(valdora), address(asset), 10_000, 9_000);
        _enter(address(valdora), 10_000, 9_000);

        assertEq(valdora.balanceOf(vault.executorAddress()), 9_000, "minted delta, not the reported shares");
    }

    function testShouldLeaveZeroApprovalAfterDepositWhenValdoraPullsLessThanApproved() public {
        valdora.setLeftoverApprovalMode(true);
        asset.mint(address(vault), 1_000);

        _enter(address(valdora), 1_000, 0);

        address executor = vault.executorAddress();
        assertEq(IERC20(address(asset)).allowance(executor, address(valdora)), 0, "approval reset to zero");
        assertEq(asset.balanceOf(executor), 500, "unpulled half stays on the executor");
        assertEq(valdora.balanceOf(executor), 500, "shares for the pulled half");
    }

    // ============ exit ============

    function testShouldRevertExitWhenVaultIsNotGranted() public {
        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVault.selector, address(ungranted))
        );
        _exit(address(ungranted), 100, 0);
    }

    function testShouldRevertExitWhenExecutorIsNotDeployed() public {
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseExecutorNotDeployed.selector));
        _exit(address(valdora), 100, 0);
    }

    function testShouldRevertExitWhenVaultTypeIsNotExternallyManaged() public {
        _deposit(1_000);
        valdora.setVaultType(3);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVaultType.selector,
                address(valdora),
                uint8(3)
            )
        );
        _exit(address(valdora), 100, 0);
    }

    function testShouldDoNothingOnExitWithZeroShares() public {
        _deposit(1_000);

        _exit(address(valdora), 0, 0);

        assertEq(vault.trackedRequestIds(address(valdora)).length, 0, "no request tracked");
        assertEq(valdora.nextRequestId(), 0, "no request created");
    }

    function testShouldPruneClosedRequestOnExitWithZeroShares() public {
        _deposit(1_000);
        _exit(address(valdora), 100, 0);
        asset.mint(address(valdora), 100);
        valdora.approveWithPayout(0);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraRequestLib.ValdoraRequestPruned(address(valdora), 0, 1);
        _exit(address(valdora), 0, 0);

        assertEq(vault.trackedRequestIds(address(valdora)).length, 0, "closed request pruned on early return");
        assertEq(valdora.nextRequestId(), 1, "no new request created");
    }

    function testShouldPruneClosedRequestOnExitWhenExecutorHoldsNoShares() public {
        _deposit(1_000);
        _exit(address(valdora), 1_000, 0);
        assertEq(valdora.balanceOf(vault.executorAddress()), 0, "executor holds no shares");
        asset.mint(address(valdora), 1_000);
        valdora.approveWithPayout(0);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraRequestLib.ValdoraRequestPruned(address(valdora), 0, 1);
        _exit(address(valdora), 500, 0);

        assertEq(vault.trackedRequestIds(address(valdora)).length, 0, "closed request pruned on early return");
        assertEq(valdora.nextRequestId(), 1, "no new request created");
    }

    function testShouldClampExitSharesToExecutorBalance() public {
        _deposit(1_000);
        address executor = vault.executorAddress();

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraSupplyFuse.ValdoraSupplyFuseExit(address(fuse), address(valdora), 0, 1_000, 1_000);
        _exit(address(valdora), 5_000, 0);

        ValdoraRedemptionRequest memory record = valdora.request(0);
        assertEq(record.shares, 1_000, "request covers the executor balance only");
        assertEq(record.user, executor, "executor is the requester");
        assertEq(valdora.balanceOf(executor), 0, "all shares burned");
        assertTrue(vault.isTracked(address(valdora), 0), "request tracked");
    }

    function testShouldRevertExitWhenRecordUserIsNotExecutor() public {
        _prepareForeignRecordZero(100);
        valdora.setRecordUser(0, OTHER_USER);
        valdora.setReturnedId(true, 0);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseInvalidRequest.selector, address(valdora), 0)
        );
        _exit(address(valdora), 100, 0);
    }

    function testShouldRevertExitWhenRecordStatusIsNotPending() public {
        _prepareForeignRecordZero(100);
        valdora.setStatus(0, 3);
        valdora.setReturnedId(true, 0);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseInvalidRequest.selector, address(valdora), 0)
        );
        _exit(address(valdora), 100, 0);
    }

    function testShouldRevertExitWhenRecordSharesDifferFromRequested() public {
        _prepareForeignRecordZero(100);
        valdora.setRecordShares(0, 101);
        valdora.setReturnedId(true, 0);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseInvalidRequest.selector, address(valdora), 0)
        );
        _exit(address(valdora), 100, 0);
    }

    function testShouldAcceptExitWhenRecordMatchesInAllThreeConditions() public {
        // Same arrangement as the three rejections above, with the record left untouched: proves each of them
        // fails because of its own mutated field.
        _prepareForeignRecordZero(100);
        valdora.setReturnedId(true, 0);

        _exit(address(valdora), 100, 0);

        assertTrue(vault.isTracked(address(valdora), 0), "record 0 accepted and tracked");
    }

    function testShouldRevertExitWhenInstantPayoutReturnsIdZeroWithoutRecord() public {
        _deposit(1_000);
        valdora.setInstantPayoutMode(true);
        asset.mint(address(valdora), 1_000);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseInvalidRequest.selector, address(valdora), 0)
        );
        _exit(address(valdora), 1_000, 0);
    }

    function testShouldCheckMinAssetAmountAgainstRecordedAmountNotReturnedAmount() public {
        _deposit(1_000);
        // The mock stores assetAmount 1000 but returns 5000 from requestRedeem.
        valdora.setReturnedAssetAmount(true, 5_000);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseInsufficientAssetAmount.selector, 1_000, 1_001)
        );
        _exit(address(valdora), 1_000, 1_001);
    }

    function testShouldAcceptExitWhenMinAssetAmountEqualsRecordedAmount() public {
        _deposit(1_000);
        valdora.setReturnedAssetAmount(true, 5_000);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraSupplyFuse.ValdoraSupplyFuseExit(address(fuse), address(valdora), 0, 1_000, 1_000);
        _exit(address(valdora), 1_000, 1_000);
    }

    function testShouldRevertEleventhRequest() public {
        _deposit(1_100);
        for (uint256 i; i < 10; ++i) {
            _exit(address(valdora), 100, 0);
        }
        assertEq(vault.trackedRequestIds(address(valdora)).length, 10, "ten tracked");

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPendingRequestsStorageLib.ValdoraPendingRequestsStorageLibLimitExceeded.selector,
                address(valdora),
                10
            )
        );
        _exit(address(valdora), 100, 0);

        assertEq(valdora.balanceOf(vault.executorAddress()), 100, "the eleventh request rolled back");
    }

    function testShouldPruneClosedRequestBeforeAddingNewOne() public {
        _deposit(1_100);
        for (uint256 i; i < 10; ++i) {
            _exit(address(valdora), 100, 0);
        }
        asset.mint(address(valdora), 100);
        valdora.approveWithPayout(0);

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraRequestLib.ValdoraRequestPruned(address(valdora), 0, 1);
        _exit(address(valdora), 100, 0);

        uint64[] memory ids = vault.trackedRequestIds(address(valdora));
        assertEq(ids.length, 10, "still ten tracked");
        assertFalse(vault.isTracked(address(valdora), 0), "closed request pruned");
        assertTrue(vault.isTracked(address(valdora), 10), "new request tracked");
    }

    function testShouldRevertExitOnUnknownStatusAndKeepList() public {
        _deposit(300);
        _exit(address(valdora), 100, 0);
        valdora.setStatus(0, 9);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibUnknownRequestStatus.selector,
                address(valdora),
                0,
                uint8(9)
            )
        );
        _exit(address(valdora), 100, 0);

        _assertListIsOnlyZero();
    }

    // ============ cancel ============

    function testShouldRevertCancelWhenVaultIsNotGranted() public {
        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVault.selector, address(ungranted))
        );
        _cancel(address(ungranted), 0);
    }

    function testShouldRevertCancelWhenExecutorIsNotDeployed() public {
        vm.expectRevert(abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseExecutorNotDeployed.selector));
        _cancel(address(valdora), 0);
    }

    function testShouldRevertCancelWhenIdIsNotInList() public {
        _deposit(1_000);
        _exit(address(valdora), 100, 0);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseRequestNotFound.selector, address(valdora), 77)
        );
        _cancel(address(valdora), 77);
    }

    function testShouldRevertCancelWhenRequestIsAlreadyFinished() public {
        _deposit(1_000);
        _exit(address(valdora), 100, 0);
        asset.mint(address(valdora), 100);
        valdora.approveWithPayout(0);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseRequestNotFound.selector, address(valdora), 0)
        );
        _cancel(address(valdora), 0);
    }

    function testShouldCancelPendingRequest() public {
        _deposit(1_000);
        _exit(address(valdora), 400, 0);
        address executor = vault.executorAddress();
        assertEq(valdora.balanceOf(executor), 600, "shares burned by the request");

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraSupplyFuse.ValdoraSupplyFuseCancel(address(fuse), address(valdora), 0);
        _cancel(address(valdora), 0);

        assertEq(valdora.balanceOf(executor), 1_000, "shares minted back to the executor");
        assertEq(valdora.request(0).status, 3, "cancelled in Valdora");
        assertEq(vault.trackedRequestIds(address(valdora)).length, 0, "removed from the list");
    }

    function testShouldRevertCancelWhenValdoraDoesNotCancelAndKeepList() public {
        _deposit(1_000);
        _exit(address(valdora), 400, 0);
        valdora.setCancelNoOpMode(true);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraSupplyFuse.ValdoraSupplyFuseCancelNotApplied.selector,
                address(valdora),
                uint64(0),
                uint8(0)
            )
        );
        _cancel(address(valdora), 0);

        _assertListIsOnlyZero();
        assertEq(valdora.request(0).status, 0, "request still pending");
    }

    function testShouldRevertCancelOnUnknownStatusAndKeepList() public {
        _deposit(300);
        _exit(address(valdora), 100, 0);
        valdora.setStatus(0, 9);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibUnknownRequestStatus.selector,
                address(valdora),
                0,
                uint8(9)
            )
        );
        _cancel(address(valdora), 0);

        _assertListIsOnlyZero();
    }

    // ============ helpers ============

    function _enter(address valdoraVault_, uint256 amount_, uint256 minSharesOut_) private {
        vault.execute(
            address(fuse),
            abi.encodeCall(ValdoraSupplyFuse.enter, (ValdoraSupplyFuseEnterData(valdoraVault_, amount_, minSharesOut_)))
        );
    }

    function _exit(address valdoraVault_, uint256 shares_, uint256 minAssetAmount_) private {
        vault.execute(
            address(fuse),
            abi.encodeCall(ValdoraSupplyFuse.exit, (ValdoraSupplyFuseExitData(valdoraVault_, shares_, minAssetAmount_)))
        );
    }

    function _cancel(address valdoraVault_, uint64 requestId_) private {
        vault.execute(
            address(fuse),
            abi.encodeCall(ValdoraSupplyFuse.cancel, (ValdoraSupplyFuseCancelData(valdoraVault_, requestId_)))
        );
    }

    function _deposit(uint256 amount_) private {
        asset.mint(address(vault), amount_);
        _enter(address(valdora), amount_, 0);
    }

    /// @dev Deposits twice `shares_`, then creates request id 0 for `shares_` directly through the executor, so it is
    ///      owned by the executor, pending, and not in the tracked list. The next fuse request then gets id 1 and the
    ///      test makes the mock return id 0 for it.
    function _prepareForeignRecordZero(uint256 shares_) private {
        _deposit(shares_ * 2);
        ValdoraExecutor executor = ValdoraExecutor(vault.executorAddress());
        vm.prank(address(vault));
        executor.requestRedeem(address(valdora), shares_);
    }

    function _assertListIsOnlyZero() private view {
        uint64[] memory ids = vault.trackedRequestIds(address(valdora));
        assertEq(ids.length, 1, "list unchanged");
        assertEq(ids[0], 0, "list unchanged");
    }
}

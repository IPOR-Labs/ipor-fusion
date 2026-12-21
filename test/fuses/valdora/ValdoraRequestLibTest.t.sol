// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ValdoraRequestLib} from "contracts/fuses/valdora/lib/ValdoraRequestLib.sol";
import {ValdoraVaultMock} from "./mocks/ValdoraVaultMock.sol";
import {ValdoraRequestLibHarness} from "./mocks/balance/ValdoraRequestLibHarness.sol";
import {ValdoraTestToken} from "./mocks/balance/ValdoraTestToken.sol";

contract ValdoraRequestLibTest is Test {
    address private constant EXECUTOR = address(0xE0E0);
    uint8 private constant STATUS_PENDING = 0;
    uint8 private constant STATUS_FULFILLED = 1;
    uint8 private constant STATUS_REJECTED = 2;
    uint8 private constant STATUS_CANCELLED = 3;

    ValdoraRequestLibHarness private harness;
    ValdoraVaultMock private vault;

    function setUp() public {
        harness = new ValdoraRequestLibHarness();
        ValdoraTestToken token = new ValdoraTestToken("T", 18);
        vault = new ValdoraVaultMock(address(token), 18);
    }

    function _track(uint64 id_, address user_, uint8 status_, uint256 assetAmount_) private {
        vault.setRecordUser(id_, user_);
        vault.setStatus(id_, status_);
        vault.setRecordAssetAmount(id_, assetAmount_);
        harness.addRequest(address(vault), id_);
    }

    // ============ getOpenAssetAmount ============

    function testShouldReportPendingAsOpenWithRecordedAmount() public {
        _track(1, EXECUTOR, STATUS_PENDING, 42e18);
        (bool isOpen, uint256 amount) = harness.getOpenAssetAmount(address(vault), 1, EXECUTOR);
        assertTrue(isOpen);
        assertEq(amount, 42e18);
    }

    function testShouldReportClosedStatusesAsNotOpenWithZeroAmount() public {
        _track(1, EXECUTOR, STATUS_FULFILLED, 1e18);
        _track(2, EXECUTOR, STATUS_REJECTED, 2e18);
        _track(3, EXECUTOR, STATUS_CANCELLED, 3e18);
        for (uint64 id = 1; id <= 3; ++id) {
            (bool isOpen, uint256 amount) = harness.getOpenAssetAmount(address(vault), id, EXECUTOR);
            assertFalse(isOpen);
            assertEq(amount, 0);
        }
    }

    function testShouldRevertGetOpenAssetAmountOnUnknownStatus() public {
        _track(4, EXECUTOR, 4, 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibUnknownRequestStatus.selector,
                address(vault),
                uint64(4),
                uint8(4)
            )
        );
        harness.getOpenAssetAmount(address(vault), 4, EXECUTOR);
    }

    function testShouldRevertGetOpenAssetAmountOnMaxUnknownStatus() public {
        _track(4, EXECUTOR, type(uint8).max, 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibUnknownRequestStatus.selector,
                address(vault),
                uint64(4),
                type(uint8).max
            )
        );
        harness.getOpenAssetAmount(address(vault), 4, EXECUTOR);
    }

    function testShouldRevertGetOpenAssetAmountOnForeignUser() public {
        _track(5, address(0xF00D), STATUS_PENDING, 1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibRequestNotOwned.selector,
                address(vault),
                uint64(5),
                address(0xF00D)
            )
        );
        harness.getOpenAssetAmount(address(vault), 5, EXECUTOR);
    }

    function testShouldRevertGetOpenAssetAmountOnAllZeroRecord() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibRequestNotOwned.selector,
                address(vault),
                uint64(99),
                address(0)
            )
        );
        harness.getOpenAssetAmount(address(vault), 99, EXECUTOR);
    }

    function testShouldRevertForForeignUserEvenWhenStatusIsClosed() public {
        _track(6, address(0xF00D), STATUS_FULFILLED, 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibRequestNotOwned.selector,
                address(vault),
                uint64(6),
                address(0xF00D)
            )
        );
        harness.getOpenAssetAmount(address(vault), 6, EXECUTOR);
    }

    // ============ prune ============

    function testShouldPruneEmptyList() public {
        harness.prune(address(vault), EXECUTOR);
        assertEq(harness.getRequestIds(address(vault)).length, 0);
    }

    function testShouldPruneClosedEntriesWithEventsAndKeepPending() public {
        _track(10, EXECUTOR, STATUS_PENDING, 1e18);
        _track(11, EXECUTOR, STATUS_FULFILLED, 1e18);
        _track(12, EXECUTOR, STATUS_REJECTED, 1e18);
        _track(13, EXECUTOR, STATUS_CANCELLED, 1e18);

        // the list is walked from the end
        vm.expectEmit(address(harness));
        emit ValdoraRequestLib.ValdoraRequestPruned(address(vault), 13, STATUS_CANCELLED);
        vm.expectEmit(address(harness));
        emit ValdoraRequestLib.ValdoraRequestPruned(address(vault), 12, STATUS_REJECTED);
        vm.expectEmit(address(harness));
        emit ValdoraRequestLib.ValdoraRequestPruned(address(vault), 11, STATUS_FULFILLED);
        harness.prune(address(vault), EXECUTOR);

        uint64[] memory ids = harness.getRequestIds(address(vault));
        assertEq(ids.length, 1);
        assertEq(ids[0], 10);
    }

    function testShouldKeepAllPendingEntriesAndEmitNothing() public {
        _track(20, EXECUTOR, STATUS_PENDING, 1e18);
        _track(21, EXECUTOR, STATUS_PENDING, 1e18);

        vm.recordLogs();
        harness.prune(address(vault), EXECUTOR);
        assertEq(vm.getRecordedLogs().length, 0);

        uint64[] memory ids = harness.getRequestIds(address(vault));
        assertEq(ids.length, 2);
        assertEq(ids[0], 20);
        assertEq(ids[1], 21);
    }

    function testShouldRevertPruneOnUnknownStatusAndLeaveListUnchanged() public {
        _track(30, EXECUTOR, STATUS_FULFILLED, 1e18);
        _track(31, EXECUTOR, 4, 1e18);
        _track(32, EXECUTOR, STATUS_REJECTED, 1e18);
        uint64[] memory before = harness.getRequestIds(address(vault));

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibUnknownRequestStatus.selector,
                address(vault),
                uint64(31),
                uint8(4)
            )
        );
        harness.prune(address(vault), EXECUTOR);

        uint64[] memory afterList = harness.getRequestIds(address(vault));
        assertEq(afterList.length, before.length);
        for (uint256 i; i < before.length; ++i) {
            assertEq(afterList[i], before[i]);
        }
    }

    function testShouldRevertPruneOnForeignUserAndLeaveListUnchanged() public {
        _track(40, EXECUTOR, STATUS_CANCELLED, 1e18);
        _track(41, address(0xF00D), STATUS_PENDING, 1e18);
        _track(42, EXECUTOR, STATUS_FULFILLED, 1e18);
        uint64[] memory before = harness.getRequestIds(address(vault));

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibRequestNotOwned.selector,
                address(vault),
                uint64(41),
                address(0xF00D)
            )
        );
        harness.prune(address(vault), EXECUTOR);

        uint64[] memory afterList = harness.getRequestIds(address(vault));
        assertEq(afterList.length, before.length);
        for (uint256 i; i < before.length; ++i) {
            assertEq(afterList[i], before[i]);
        }
    }

    function testShouldRevertPruneOnAllZeroRecordAndLeaveListUnchanged() public {
        _track(50, EXECUTOR, STATUS_FULFILLED, 1e18);
        harness.addRequest(address(vault), 51); // unknown id, all-zero record
        uint64[] memory before = harness.getRequestIds(address(vault));

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibRequestNotOwned.selector,
                address(vault),
                uint64(51),
                address(0)
            )
        );
        harness.prune(address(vault), EXECUTOR);

        uint64[] memory afterList = harness.getRequestIds(address(vault));
        assertEq(afterList.length, before.length);
        assertEq(afterList[0], before[0]);
        assertEq(afterList[1], before[1]);
    }

    function testShouldPruneOnlyTheGivenVault() public {
        ValdoraVaultMock other = new ValdoraVaultMock(address(0xA55E7), 18);
        _track(60, EXECUTOR, STATUS_FULFILLED, 0);
        other.setRecordUser(60, EXECUTOR);
        other.setStatus(60, STATUS_FULFILLED);
        harness.addRequest(address(other), 60);

        harness.prune(address(vault), EXECUTOR);

        assertEq(harness.getRequestIds(address(vault)).length, 0);
        assertEq(harness.getRequestIds(address(other)).length, 1);
    }
}

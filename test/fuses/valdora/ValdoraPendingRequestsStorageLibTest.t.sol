// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ValdoraPendingRequestsStorageLib} from "contracts/fuses/valdora/lib/ValdoraPendingRequestsStorageLib.sol";
import {VALDORA_MAX_PENDING_REQUESTS} from "contracts/fuses/valdora/lib/ValdoraConstants.sol";
import {ValdoraStorageHarness} from "./mocks/ValdoraStorageHarness.sol";

contract ValdoraPendingRequestsStorageLibTest is Test {
    address private constant VAULT_A = address(0xA1);
    address private constant VAULT_B = address(0xB2);

    ValdoraStorageHarness private harness;

    function setUp() public {
        harness = new ValdoraStorageHarness();
    }

    function testShouldStartEmpty() public view {
        assertEq(harness.getRequestIds(VAULT_A).length, 0);
        assertFalse(harness.containsRequest(VAULT_A, 0));
    }

    function testShouldAddRequestIdIncludingZero() public {
        harness.addRequest(VAULT_A, 0);
        harness.addRequest(VAULT_A, 7);

        uint64[] memory ids = harness.getRequestIds(VAULT_A);
        assertEq(ids.length, 2);
        assertEq(ids[0], 0);
        assertEq(ids[1], 7);
        assertTrue(harness.containsRequest(VAULT_A, 0));
        assertTrue(harness.containsRequest(VAULT_A, 7));
        assertFalse(harness.containsRequest(VAULT_A, 8));
    }

    function testShouldRevertWhenAddingDuplicate() public {
        harness.addRequest(VAULT_A, 5);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPendingRequestsStorageLib.ValdoraPendingRequestsStorageLibRequestAlreadyExists.selector,
                VAULT_A,
                uint64(5)
            )
        );
        harness.addRequest(VAULT_A, 5);

        assertEq(harness.getRequestIds(VAULT_A).length, 1);
    }

    function testShouldRemoveRequestIdWithSwapAndPop() public {
        harness.addRequest(VAULT_A, 1);
        harness.addRequest(VAULT_A, 2);
        harness.addRequest(VAULT_A, 3);

        harness.removeRequest(VAULT_A, 1);

        uint64[] memory ids = harness.getRequestIds(VAULT_A);
        assertEq(ids.length, 2);
        assertEq(ids[0], 3);
        assertEq(ids[1], 2);
        assertFalse(harness.containsRequest(VAULT_A, 1));
    }

    function testShouldRemoveLastAndOnlyEntry() public {
        harness.addRequest(VAULT_A, 9);
        harness.removeRequest(VAULT_A, 9);
        assertEq(harness.getRequestIds(VAULT_A).length, 0);
    }

    function testShouldRevertWhenRemovingMissingId() public {
        harness.addRequest(VAULT_A, 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPendingRequestsStorageLib.ValdoraPendingRequestsStorageLibRequestNotFound.selector,
                VAULT_A,
                uint64(2)
            )
        );
        harness.removeRequest(VAULT_A, 2);
    }

    function testShouldRevertWhenRemovingFromEmptyList() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPendingRequestsStorageLib.ValdoraPendingRequestsStorageLibRequestNotFound.selector,
                VAULT_A,
                uint64(0)
            )
        );
        harness.removeRequest(VAULT_A, 0);
    }

    function testShouldAcceptTenAndRejectEleventhEntry() public {
        assertEq(VALDORA_MAX_PENDING_REQUESTS, 10);
        for (uint64 i; i < 10; ++i) {
            harness.addRequest(VAULT_A, i);
        }
        assertEq(harness.getRequestIds(VAULT_A).length, 10);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPendingRequestsStorageLib.ValdoraPendingRequestsStorageLibLimitExceeded.selector,
                VAULT_A,
                uint256(10)
            )
        );
        harness.addRequest(VAULT_A, 10);
        assertEq(harness.getRequestIds(VAULT_A).length, 10);
    }

    function testShouldReportDuplicateBeforeLimitWhenListIsFull() public {
        for (uint64 i; i < 10; ++i) {
            harness.addRequest(VAULT_A, i);
        }

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPendingRequestsStorageLib.ValdoraPendingRequestsStorageLibRequestAlreadyExists.selector,
                VAULT_A,
                uint64(3)
            )
        );
        harness.addRequest(VAULT_A, 3);
    }

    function testShouldAllowAddingAfterRemovalFromFullList() public {
        for (uint64 i; i < 10; ++i) {
            harness.addRequest(VAULT_A, i);
        }
        harness.removeRequest(VAULT_A, 4);
        harness.addRequest(VAULT_A, 10);
        assertEq(harness.getRequestIds(VAULT_A).length, 10);
        assertTrue(harness.containsRequest(VAULT_A, 10));
    }

    function testShouldIsolateListsBetweenVaults() public {
        for (uint64 i; i < 10; ++i) {
            harness.addRequest(VAULT_A, i);
        }

        // same ids and a full list of another vault do not interfere
        harness.addRequest(VAULT_B, 3);
        assertEq(harness.getRequestIds(VAULT_B).length, 1);
        assertFalse(harness.containsRequest(VAULT_B, 4));

        harness.removeRequest(VAULT_B, 3);
        assertEq(harness.getRequestIds(VAULT_A).length, 10);
        assertTrue(harness.containsRequest(VAULT_A, 3));
    }

    function testShouldUseErc7201SlotFromFormula() public {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("io.ipor.valdora.PendingRequests")) - 1)) &
            ~bytes32(uint256(0xff));
        assertEq(slot, 0xb4f17e213770fefe08ac455a6007b3762a51e8af69b2e0583d316da2af93f400);

        harness.addRequest(VAULT_A, 42);

        // mapping at the base slot: the dynamic array length lives at keccak256(key . slot), data at keccak256 of that
        bytes32 lengthSlot = keccak256(abi.encode(VAULT_A, slot));
        assertEq(uint256(vm.load(address(harness), lengthSlot)), 1);
        bytes32 dataSlot = keccak256(abi.encode(lengthSlot));
        assertEq(uint256(vm.load(address(harness), dataSlot)), 42);
    }
}

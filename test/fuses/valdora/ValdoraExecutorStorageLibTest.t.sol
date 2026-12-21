// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {ValdoraExecutor} from "contracts/fuses/valdora/ValdoraExecutor.sol";
import {ValdoraExecutorStorageLib} from "contracts/fuses/valdora/lib/ValdoraExecutorStorageLib.sol";
import {ValdoraStorageHarness} from "./mocks/ValdoraStorageHarness.sol";

contract ValdoraExecutorStorageLibTest is Test {
    ValdoraStorageHarness private harness;

    function setUp() public {
        harness = new ValdoraStorageHarness();
    }

    function testShouldUseErc7201SlotFromFormula() public {
        bytes32 slot = keccak256(abi.encode(uint256(keccak256("io.ipor.valdora.Executor")) - 1)) &
            ~bytes32(uint256(0xff));
        assertEq(slot, 0x321fc3f8036b7d47ea1a54e296646e2a2e9f00b587552c031a3bc8732fb09b00);

        address executor = harness.getOrCreateExecutor(address(harness));
        assertEq(address(uint160(uint256(vm.load(address(harness), slot)))), executor);
    }

    function testShouldReturnZeroBeforeCreation() public view {
        assertEq(harness.getExecutor(), address(0));
    }

    function testShouldCreateExecutorWithHostAsPlasmaVaultAndEmitEvent() public {
        address expected = vm.computeCreateAddress(address(harness), vm.getNonce(address(harness)));

        vm.expectEmit(address(harness));
        emit ValdoraExecutorStorageLib.ValdoraExecutorCreated(expected, address(harness));
        address executor = harness.getOrCreateExecutor(address(harness));

        assertEq(executor, expected);
        assertEq(harness.getExecutor(), executor);
        assertEq(ValdoraExecutor(executor).PLASMA_VAULT(), address(harness));
    }

    function testShouldCreateExecutorOnlyOnce() public {
        address first = harness.getOrCreateExecutor(address(harness));

        vm.recordLogs();
        address second = harness.getOrCreateExecutor(address(harness));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(second, first);
        assertEq(logs.length, 0, "no second creation event");
        assertEq(harness.getExecutor(), first);
    }

    function testShouldKeepFirstPlasmaVaultWhenCalledAgainWithOtherAddress() public {
        address first = harness.getOrCreateExecutor(address(harness));
        address second = harness.getOrCreateExecutor(address(0xBEEF));

        assertEq(second, first);
        assertEq(ValdoraExecutor(first).PLASMA_VAULT(), address(harness));
    }

    function testShouldRevertCreatingExecutorForZeroPlasmaVault() public {
        vm.expectRevert(ValdoraExecutor.ValdoraExecutorInvalidPlasmaVaultAddress.selector);
        harness.getOrCreateExecutor(address(0));
        assertEq(harness.getExecutor(), address(0));
    }
}

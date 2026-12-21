// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ValdoraExecutor} from "contracts/fuses/valdora/ValdoraExecutor.sol";
import {ValdoraRedemptionRequest} from "contracts/fuses/valdora/ext/IValdoraVault.sol";
import {MockERC20} from "test/test_helpers/MockERC20.sol";
import {ValdoraVaultMock} from "./mocks/ValdoraVaultMock.sol";

contract ValdoraExecutorTest is Test {
    address private constant PLASMA_VAULT = address(0xFA17);
    address private constant ATTACKER = address(0xBAD);

    MockERC20 private asset;
    ValdoraVaultMock private valdora;
    ValdoraExecutor private executor;

    function setUp() public {
        asset = new MockERC20("Asset", "AST", 6);
        valdora = new ValdoraVaultMock(address(asset), 6);
        executor = new ValdoraExecutor(PLASMA_VAULT);
    }

    // ============ Constructor ============

    function testShouldStorePlasmaVault() public view {
        assertEq(executor.PLASMA_VAULT(), PLASMA_VAULT);
    }

    function testShouldRevertWhenPlasmaVaultIsZero() public {
        vm.expectRevert(ValdoraExecutor.ValdoraExecutorInvalidPlasmaVaultAddress.selector);
        new ValdoraExecutor(address(0));
    }

    // ============ Access control (full revert data) ============

    function testShouldRevertDepositFromForeignCaller() public {
        vm.expectRevert(abi.encodeWithSelector(ValdoraExecutor.ValdoraExecutorUnauthorizedCaller.selector, ATTACKER));
        vm.prank(ATTACKER);
        executor.deposit(address(valdora), 1);
    }

    function testShouldRevertRequestRedeemFromForeignCaller() public {
        vm.expectRevert(abi.encodeWithSelector(ValdoraExecutor.ValdoraExecutorUnauthorizedCaller.selector, ATTACKER));
        vm.prank(ATTACKER);
        executor.requestRedeem(address(valdora), 1);
    }

    function testShouldRevertCancelRedeemFromForeignCaller() public {
        vm.expectRevert(abi.encodeWithSelector(ValdoraExecutor.ValdoraExecutorUnauthorizedCaller.selector, ATTACKER));
        vm.prank(ATTACKER);
        executor.cancelRedeem(address(valdora), 0);
    }

    function testShouldRevertClaimFromForeignCaller() public {
        asset.mint(address(executor), 100);

        vm.expectRevert(abi.encodeWithSelector(ValdoraExecutor.ValdoraExecutorUnauthorizedCaller.selector, ATTACKER));
        vm.prank(ATTACKER);
        executor.claim(address(valdora));

        assertEq(asset.balanceOf(address(executor)), 100);
        assertEq(asset.balanceOf(ATTACKER), 0);
    }

    // ============ deposit ============

    function testShouldDepositAndReturnShareDelta() public {
        asset.mint(address(executor), 1_000);

        vm.prank(PLASMA_VAULT);
        uint256 received = executor.deposit(address(valdora), 1_000);

        assertEq(received, 1_000);
        assertEq(valdora.balanceOf(address(executor)), 1_000);
        assertEq(asset.balanceOf(address(executor)), 0);
        assertEq(asset.balanceOf(address(valdora)), 1_000);
    }

    function testShouldReturnMintedDeltaNotReportedSharesOnFirstDeposit() public {
        valdora.setFirstDepositMode(true);
        asset.mint(address(executor), 10_000);

        vm.prank(PLASMA_VAULT);
        uint256 received = executor.deposit(address(valdora), 10_000);

        assertEq(received, 10_000 - 1_000, "minted amount, not the reported 10_000");
        assertEq(valdora.balanceOf(address(executor)), 9_000);
    }

    function testShouldReturnOnlyDeltaWhenExecutorAlreadyHoldsShares() public {
        valdora.mintTo(address(executor), 5_000);
        asset.mint(address(executor), 700);

        vm.prank(PLASMA_VAULT);
        uint256 received = executor.deposit(address(valdora), 700);

        assertEq(received, 700);
        assertEq(valdora.balanceOf(address(executor)), 5_700);
    }

    function testShouldApproveExactAmountThenResetApprovalToZero() public {
        asset.mint(address(executor), 1_000);

        vm.expectCall(address(asset), abi.encodeCall(IERC20.approve, (address(valdora), 1_000)));
        vm.expectCall(address(asset), abi.encodeCall(IERC20.approve, (address(valdora), 0)));
        vm.prank(PLASMA_VAULT);
        executor.deposit(address(valdora), 1_000);
    }

    function testShouldResetApprovalToZeroWhenValdoraPullsLessThanApproved() public {
        valdora.setLeftoverApprovalMode(true);
        asset.mint(address(executor), 1_000);

        vm.expectCall(address(asset), abi.encodeCall(IERC20.approve, (address(valdora), 0)));
        vm.prank(PLASMA_VAULT);
        executor.deposit(address(valdora), 1_000);

        assertEq(asset.balanceOf(address(valdora)), 500, "mock pulled only half");
        assertEq(asset.allowance(address(executor), address(valdora)), 0, "approval reset despite the leftover");
    }

    function testShouldLeaveNonZeroApprovalInLeftoverModeWithoutExecutorReset() public {
        // Sanity check of the mode itself: a direct approve + deposit (no reset) leaves a non-zero allowance, so
        // the final-allowance assertion above is only satisfied thanks to the explicit reset in the executor.
        valdora.setLeftoverApprovalMode(true);
        asset.mint(address(this), 1_000);
        asset.approve(address(valdora), 1_000);
        valdora.deposit(1_000);

        assertEq(asset.allowance(address(this), address(valdora)), 500);
    }

    // ============ requestRedeem / cancelRedeem ============

    function testShouldRequestRedeemAndReturnIdAndAssetAmount() public {
        valdora.setFirstRequestId(4);
        valdora.setRate(3, 2);
        valdora.mintTo(address(executor), 1_000);

        vm.prank(PLASMA_VAULT);
        (uint64 requestId, uint256 assetAmount) = executor.requestRedeem(address(valdora), 600);

        assertEq(requestId, 4);
        assertEq(assetAmount, 900);
        assertEq(valdora.balanceOf(address(executor)), 400);

        ValdoraRedemptionRequest memory record = valdora.request(4);
        assertEq(record.user, address(executor));
        assertEq(record.shares, 600);
        assertEq(record.assetAmount, 900);
        assertEq(record.status, 0);
    }

    function testShouldCancelRedeemAndGetSharesBack() public {
        valdora.mintTo(address(executor), 1_000);
        vm.startPrank(PLASMA_VAULT);
        (uint64 requestId, ) = executor.requestRedeem(address(valdora), 1_000);
        assertEq(valdora.balanceOf(address(executor)), 0);

        executor.cancelRedeem(address(valdora), requestId);
        vm.stopPrank();

        assertEq(valdora.balanceOf(address(executor)), 1_000);
        assertEq(valdora.request(requestId).status, 3);
    }

    // ============ claim ============

    function testShouldClaimWholeBalanceOnlyToPlasmaVault() public {
        asset.mint(address(executor), 1_234);

        vm.prank(PLASMA_VAULT);
        (address claimedAsset, uint256 amount) = executor.claim(address(valdora));

        assertEq(claimedAsset, address(asset));
        assertEq(amount, 1_234);
        assertEq(asset.balanceOf(PLASMA_VAULT), 1_234);
        assertEq(asset.balanceOf(address(executor)), 0);
        assertEq(asset.balanceOf(address(this)), 0);
    }

    function testShouldClaimPayoutOfApprovedRequest() public {
        valdora.mintTo(address(executor), 1_000);
        asset.mint(address(valdora), 1_000);
        vm.prank(PLASMA_VAULT);
        (uint64 requestId, ) = executor.requestRedeem(address(valdora), 1_000);
        valdora.approveWithPayout(requestId);
        assertEq(asset.balanceOf(address(executor)), 1_000);

        vm.prank(PLASMA_VAULT);
        (, uint256 amount) = executor.claim(address(valdora));

        assertEq(amount, 1_000);
        assertEq(asset.balanceOf(PLASMA_VAULT), 1_000);
    }

    function testShouldClaimZeroWithoutTransferOrRevert() public {
        vm.expectCall(address(asset), abi.encodeWithSelector(IERC20.transfer.selector), 0);
        vm.prank(PLASMA_VAULT);
        (address claimedAsset, uint256 amount) = executor.claim(address(valdora));

        assertEq(claimedAsset, address(asset));
        assertEq(amount, 0);
        assertEq(asset.balanceOf(PLASMA_VAULT), 0);
    }

    // ============ ABI surface ============

    function testShouldExposeExactlyFiveFunctionSignatures() public view {
        string memory json = vm.readFile("out/ValdoraExecutor.sol/ValdoraExecutor.json");
        string[] memory keys = vm.parseJsonKeys(json, ".methodIdentifiers");

        string[5] memory expected = [
            "PLASMA_VAULT()",
            "deposit(address,uint256)",
            "requestRedeem(address,uint256)",
            "cancelRedeem(address,uint64)",
            "claim(address)"
        ];

        assertEq(keys.length, expected.length, "number of exposed functions");
        for (uint256 i; i < expected.length; ++i) {
            bool found;
            for (uint256 j; j < keys.length; ++j) {
                if (keccak256(bytes(keys[j])) == keccak256(bytes(expected[i]))) {
                    found = true;
                    break;
                }
            }
            assertTrue(found, string.concat("missing signature ", expected[i]));
        }
    }

    function testShouldHaveNoReceiveOrFallbackInArtifactAbi() public view {
        string memory json = vm.readFile("out/ValdoraExecutor.sol/ValdoraExecutor.json");
        string[] memory entryTypes = abi.decode(vm.parseJson(json, ".abi[*].type"), (string[]));

        assertGt(entryTypes.length, 0);
        for (uint256 i; i < entryTypes.length; ++i) {
            assertTrue(keccak256(bytes(entryTypes[i])) != keccak256("receive"), "receive entry");
            assertTrue(keccak256(bytes(entryTypes[i])) != keccak256("fallback"), "fallback entry");
        }
    }

    function testShouldRevertOnNativeCoinTransfer() public {
        vm.deal(PLASMA_VAULT, 1 ether);
        vm.prank(PLASMA_VAULT);
        (bool success, ) = address(executor).call{value: 1 ether}("");

        assertFalse(success);
        assertEq(address(executor).balance, 0);
    }

    function testShouldRevertOnUnknownSelector() public {
        vm.prank(PLASMA_VAULT);
        (bool success, bytes memory data) = address(executor).call(abi.encodeWithSelector(bytes4(0xdeadbeef), 1));

        assertFalse(success);
        assertEq(data.length, 0);
    }
}

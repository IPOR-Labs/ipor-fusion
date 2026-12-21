// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {
    ValdoraSupplyFuse,
    ValdoraSupplyFuseEnterData,
    ValdoraSupplyFuseExitData
} from "contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {ValdoraClaimFuse, ValdoraClaimFuseEnterData} from "contracts/fuses/valdora/ValdoraClaimFuse.sol";
import {ValdoraRequestLib} from "contracts/fuses/valdora/lib/ValdoraRequestLib.sol";
import {MockERC20} from "test/test_helpers/MockERC20.sol";
import {ValdoraVaultMock} from "./mocks/ValdoraVaultMock.sol";
import {ValdoraFuseVault} from "./mocks/fuses/ValdoraFuseVault.sol";

contract ValdoraClaimFuseTest is Test {
    uint256 private constant MARKET_ID = 70;

    MockERC20 private asset;
    ValdoraVaultMock private valdora;
    ValdoraVaultMock private ungranted;
    ValdoraSupplyFuse private supplyFuse;
    ValdoraClaimFuse private claimFuse;
    ValdoraFuseVault private vault;

    function setUp() public {
        asset = new MockERC20("Asset", "AST", 6);
        valdora = new ValdoraVaultMock(address(asset), 6);
        ungranted = new ValdoraVaultMock(address(asset), 6);
        supplyFuse = new ValdoraSupplyFuse(MARKET_ID);
        claimFuse = new ValdoraClaimFuse(MARKET_ID);
        vault = new ValdoraFuseVault();

        address[] memory granted = new address[](1);
        granted[0] = address(valdora);
        vault.grantAssetsToMarket(MARKET_ID, granted);
    }

    // ============ enter (claim) ============

    function testShouldRevertClaimWhenVaultIsNotGranted() public {
        vm.expectRevert(
            abi.encodeWithSelector(ValdoraClaimFuse.ValdoraClaimFuseUnsupportedVault.selector, address(ungranted))
        );
        _claim(address(ungranted));
    }

    function testShouldRevertClaimWhenExecutorIsNotDeployed() public {
        vm.expectRevert(abi.encodeWithSelector(ValdoraClaimFuse.ValdoraClaimFuseExecutorNotDeployed.selector));
        _claim(address(valdora));
    }

    function testShouldClaimZeroWithoutRevert() public {
        vault.execute(address(claimFuse), abi.encodeCall(ValdoraClaimFuse.deployExecutor, ()));

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraClaimFuse.ValdoraClaimFuseEnter(address(claimFuse), address(valdora), address(asset), 0);
        _claim(address(valdora));

        assertEq(asset.balanceOf(address(vault)), 0, "nothing moved");
    }

    function testShouldClaimPayoutAndPruneClosedRequest() public {
        _depositAndRequest(1_000, 400);
        address executor = vault.executorAddress();
        asset.mint(address(valdora), 400);
        valdora.approveWithPayout(0);
        assertEq(asset.balanceOf(executor), 400, "payout waits on the executor");
        assertTrue(vault.isTracked(address(valdora), 0), "still tracked before the claim");

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraRequestLib.ValdoraRequestPruned(address(valdora), 0, 1);
        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraClaimFuse.ValdoraClaimFuseEnter(address(claimFuse), address(valdora), address(asset), 400);
        _claim(address(valdora));

        assertEq(asset.balanceOf(address(vault)), 400, "payout moved to the vault");
        assertEq(asset.balanceOf(executor), 0, "executor emptied");
        assertEq(vault.trackedRequestIds(address(valdora)).length, 0, "closed request pruned");
    }

    function testShouldPruneRejectedRequestWithZeroClaim() public {
        _depositAndRequest(1_000, 400);
        valdora.reject(0);

        _claim(address(valdora));

        assertEq(vault.trackedRequestIds(address(valdora)).length, 0, "rejected request pruned");
        assertEq(asset.balanceOf(address(vault)), 0, "nothing paid");
    }

    function testShouldKeepPendingRequestOnClaim() public {
        _depositAndRequest(1_000, 400);

        _claim(address(valdora));

        assertTrue(vault.isTracked(address(valdora), 0), "pending request stays");
    }

    function testShouldRevertClaimOnUnknownStatusAndKeepList() public {
        _depositAndRequest(1_000, 400);
        asset.mint(vault.executorAddress(), 50);
        valdora.setStatus(0, 9);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibUnknownRequestStatus.selector,
                address(valdora),
                0,
                uint8(9)
            )
        );
        _claim(address(valdora));

        uint64[] memory ids = vault.trackedRequestIds(address(valdora));
        assertEq(ids.length, 1, "list unchanged");
        assertEq(ids[0], 0, "list unchanged");
        assertEq(asset.balanceOf(vault.executorAddress()), 50, "nothing claimed");
    }

    // ============ deployExecutor ============

    function testShouldDeployExecutorOnce() public {
        assertEq(vault.executorAddress(), address(0), "none at start");

        vault.execute(address(claimFuse), abi.encodeCall(ValdoraClaimFuse.deployExecutor, ()));
        address first = vault.executorAddress();
        assertTrue(first != address(0), "executor created");

        vm.expectEmit(false, false, false, true, address(vault));
        emit ValdoraClaimFuse.ValdoraClaimFuseExecutorCreated(address(claimFuse), first);
        vault.execute(address(claimFuse), abi.encodeCall(ValdoraClaimFuse.deployExecutor, ()));

        assertEq(vault.executorAddress(), first, "same executor on the second call");
    }

    // ============ helpers ============

    function _claim(address valdoraVault_) private {
        vault.execute(
            address(claimFuse),
            abi.encodeCall(ValdoraClaimFuse.enter, (ValdoraClaimFuseEnterData(valdoraVault_)))
        );
    }

    function _depositAndRequest(uint256 depositAmount_, uint256 shares_) private {
        asset.mint(address(vault), depositAmount_);
        vault.execute(
            address(supplyFuse),
            abi.encodeCall(ValdoraSupplyFuse.enter, (ValdoraSupplyFuseEnterData(address(valdora), depositAmount_, 0)))
        );
        vault.execute(
            address(supplyFuse),
            abi.encodeCall(ValdoraSupplyFuse.exit, (ValdoraSupplyFuseExitData(address(valdora), shares_, 0)))
        );
    }
}

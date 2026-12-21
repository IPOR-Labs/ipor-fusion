// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ValdoraBalanceFuse} from "contracts/fuses/valdora/ValdoraBalanceFuse.sol";
import {ValdoraRequestLib} from "contracts/fuses/valdora/lib/ValdoraRequestLib.sol";
import {Errors} from "contracts/libraries/errors/Errors.sol";
import {ValdoraVaultMock} from "./mocks/ValdoraVaultMock.sol";
import {ValdoraBalanceFuseHarness} from "./mocks/balance/ValdoraBalanceFuseHarness.sol";
import {ValdoraPriceOracleMock} from "./mocks/balance/ValdoraPriceOracleMock.sol";
import {ValdoraTestToken} from "./mocks/balance/ValdoraTestToken.sol";

contract ValdoraBalanceFuseTest is Test {
    uint256 private constant MARKET_ID = 70;
    uint8 private constant STATUS_PENDING = 0;
    uint8 private constant STATUS_FULFILLED = 1;
    uint8 private constant STATUS_REJECTED = 2;
    uint8 private constant STATUS_CANCELLED = 3;

    ValdoraBalanceFuseHarness private fuse;
    ValdoraPriceOracleMock private oracle;
    ValdoraTestToken private asset18;
    ValdoraTestToken private asset6;
    ValdoraVaultMock private vaultA; // asset18
    ValdoraVaultMock private vaultB; // asset18
    ValdoraVaultMock private vaultC; // asset6

    function setUp() public {
        fuse = new ValdoraBalanceFuseHarness(MARKET_ID);
        oracle = new ValdoraPriceOracleMock();
        asset18 = new ValdoraTestToken("A18", 18);
        asset6 = new ValdoraTestToken("A6", 6);
        vaultA = new ValdoraVaultMock(address(asset18), 18);
        vaultB = new ValdoraVaultMock(address(asset18), 18);
        vaultC = new ValdoraVaultMock(address(asset6), 6);

        oracle.setPrice(address(asset18), 2e8, 8);
        oracle.setPrice(address(asset6), 1e8, 8);
        fuse.setPriceOracle(address(oracle));
    }

    // ============ helpers ============

    function _grant(address v1_) private {
        address[] memory vaults = new address[](1);
        vaults[0] = v1_;
        fuse.setSubstrateVaults(vaults);
    }

    function _grant(address v1_, address v2_) private {
        address[] memory vaults = new address[](2);
        vaults[0] = v1_;
        vaults[1] = v2_;
        fuse.setSubstrateVaults(vaults);
    }

    function _grant(address v1_, address v2_, address v3_) private {
        address[] memory vaults = new address[](3);
        vaults[0] = v1_;
        vaults[1] = v2_;
        vaults[2] = v3_;
        fuse.setSubstrateVaults(vaults);
    }

    function _track(ValdoraVaultMock vault_, uint64 id_, address user_, uint8 status_, uint256 assetAmount_) private {
        vault_.setRecordUser(id_, user_);
        vault_.setStatus(id_, status_);
        vault_.setRecordAssetAmount(id_, assetAmount_);
        fuse.addRequest(address(vault_), id_);
    }

    // ============ constructor ============

    function testShouldRevertWhenMarketIdIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ValdoraBalanceFuseHarness(0);
    }

    function testShouldStoreMarketIdAndVersion() public view {
        assertEq(fuse.MARKET_ID(), MARKET_ID);
        assertEq(fuse.VERSION(), address(fuse));
    }

    // ============ empty states ============

    function testShouldReturnZeroWhenNoSubstrates() public {
        fuse.createExecutor();
        assertEq(fuse.balanceOf(), 0);
    }

    function testShouldReturnZeroWhenNoExecutor() public {
        _grant(address(vaultA));
        vaultA.mintTo(address(fuse), 100e18);
        asset18.mint(address(fuse), 100e18);
        assertEq(fuse.balanceOf(), 0, "holdings of the PlasmaVault itself are not part of the market");
    }

    // ============ valuation ============

    function testShouldValueExecutorSharesOnly() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA));
        vaultA.setRate(3, 2);
        vaultA.mintTo(executor, 100e18);

        // 100e18 shares * 3 / 2 = 150e18 asset, price 2 USD
        assertEq(fuse.balanceOf(), 300e18);
    }

    function testShouldValueSharesPlusPendingRequest() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA));
        vaultA.mintTo(executor, 100e18);
        _track(vaultA, 7, executor, STATUS_PENDING, 40e18);

        assertEq(fuse.balanceOf(), 280e18);
    }

    function testShouldValuePayoutHeldByExecutor() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA));
        asset18.mint(executor, 10e18);

        assertEq(fuse.balanceOf(), 20e18);
    }

    function testShouldCountExecutorBalanceOnceWhenTwoVaultsShareAsset() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA), address(vaultB));
        asset18.mint(executor, 10e18);
        vaultA.mintTo(executor, 5e18);
        vaultB.mintTo(executor, 7e18);

        // (10 + 5 + 7) * 2; counting the payout per vault would give (10 + 5 + 10 + 7) * 2
        assertEq(fuse.balanceOf(), 44e18);
    }

    function testShouldValueTwoVaultsWithDifferentAssetsAndDecimals() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA), address(vaultC));
        vaultA.mintTo(executor, 100e18); // 200 USD
        vaultC.mintTo(executor, 50e6); // 50 USD
        asset6.mint(executor, 10e6); // 10 USD payout
        _track(vaultC, 1, executor, STATUS_PENDING, 5e6); // 5 USD

        assertEq(fuse.balanceOf(), 265e18);
    }

    function testShouldSkipFulfilledRejectedAndCancelledRequests() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA));
        _track(vaultA, 1, executor, STATUS_FULFILLED, 100e18);
        _track(vaultA, 2, executor, STATUS_REJECTED, 200e18);
        _track(vaultA, 3, executor, STATUS_CANCELLED, 400e18);
        _track(vaultA, 4, executor, STATUS_PENDING, 3e18);

        assertEq(fuse.balanceOf(), 6e18, "only the pending request is counted");
    }

    function testShouldRevertWithUnknownStatusError() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA));
        _track(vaultA, 9, executor, 4, 1e18);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibUnknownRequestStatus.selector,
                address(vaultA),
                uint64(9),
                uint8(4)
            )
        );
        fuse.balanceOf();
    }

    function testShouldRevertWhenRecordBelongsToOtherUser() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA));
        _track(vaultA, 5, address(0xBAD), STATUS_PENDING, 1e18);
        assertTrue(executor != address(0xBAD));

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibRequestNotOwned.selector,
                address(vaultA),
                uint64(5),
                address(0xBAD)
            )
        );
        fuse.balanceOf();
    }

    function testShouldRevertWhenTrackedRecordIsAllZero() public {
        fuse.createExecutor();
        _grant(address(vaultA));
        fuse.addRequest(address(vaultA), 77); // the vault returns an all-zero record for an unknown id

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraRequestLib.ValdoraRequestLibRequestNotOwned.selector,
                address(vaultA),
                uint64(77),
                address(0)
            )
        );
        fuse.balanceOf();
    }

    function testShouldNotCallAssetForSharesWhenNoShares() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA));
        asset18.mint(executor, 1e18);
        vaultA.setAssetForSharesReverts(true);

        assertEq(fuse.balanceOf(), 2e18);
    }

    function testShouldRevertWhenAssetForSharesRevertsWithShares() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA));
        vaultA.mintTo(executor, 1e18);
        vaultA.setAssetForSharesReverts(true);

        vm.expectRevert(abi.encodeWithSelector(ValdoraVaultMock.ValdoraVaultMockAssetForSharesReverted.selector));
        fuse.balanceOf();
    }

    // ============ prices ============

    function testShouldRevertWhenPriceMissingForNonZeroAmount() public {
        address executor = fuse.createExecutor();
        ValdoraTestToken unpriced = new ValdoraTestToken("NP", 18);
        ValdoraVaultMock vault = new ValdoraVaultMock(address(unpriced), 18);
        _grant(address(vault));
        vault.mintTo(executor, 1e18);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPriceOracleMock.ValdoraPriceOracleMockUnknownAsset.selector,
                address(unpriced)
            )
        );
        fuse.balanceOf();
    }

    function testShouldNotQueryPriceWhenAmountIsZero() public {
        address executor = fuse.createExecutor();
        ValdoraTestToken unpriced = new ValdoraTestToken("NP", 18);
        ValdoraVaultMock unusedVault = new ValdoraVaultMock(address(unpriced), 18);
        _grant(address(vaultA), address(unusedVault));
        vaultA.mintTo(executor, 1e18);

        // the oracle mock reverts for the unpriced asset, so a query would make this call revert
        assertEq(fuse.balanceOf(), 2e18);
    }

    function testShouldRevertWhenAssetDonatedToExecutorOfGrantedVaultWithoutPrice() public {
        address executor = fuse.createExecutor();
        ValdoraTestToken unpriced = new ValdoraTestToken("NP", 18);
        ValdoraVaultMock unusedVault = new ValdoraVaultMock(address(unpriced), 18);
        _grant(address(vaultA), address(unusedVault));
        vaultA.mintTo(executor, 1e18);

        // before the donation the unused vault is skipped and the market is valued
        assertEq(fuse.balanceOf(), 2e18);

        // anyone can send 1 wei of the asset to the public executor address
        unpriced.mint(address(0xD0), 1);
        vm.prank(address(0xD0));
        unpriced.transfer(executor, 1);

        // the amount is now non-zero, so the price is asked for and the refresh of the whole market reverts
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPriceOracleMock.ValdoraPriceOracleMockUnknownAsset.selector,
                address(unpriced)
            )
        );
        fuse.balanceOf();

        // the Atomist adds a price source and the market is valued again
        oracle.setPrice(address(unpriced), 1e8, 8);
        assertEq(fuse.balanceOf(), 2e18 + 1);
    }

    function testShouldRevertWhenShareDonatedToExecutorOfGrantedVaultWithoutPrice() public {
        address executor = fuse.createExecutor();
        ValdoraTestToken unpriced = new ValdoraTestToken("NP", 18);
        ValdoraVaultMock unusedVault = new ValdoraVaultMock(address(unpriced), 18);
        _grant(address(vaultA), address(unusedVault));
        vaultA.mintTo(executor, 1e18);
        assertEq(fuse.balanceOf(), 2e18);

        // one Valdora share minted to the executor by a third party
        unusedVault.mintTo(executor, 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraPriceOracleMock.ValdoraPriceOracleMockUnknownAsset.selector,
                address(unpriced)
            )
        );
        fuse.balanceOf();
    }

    function testShouldRevertWhenPriceIsZero() public {
        address executor = fuse.createExecutor();
        oracle.setPrice(address(asset18), 0, 8);
        _grant(address(vaultA));
        vaultA.mintTo(executor, 1e18);

        vm.expectRevert(
            abi.encodeWithSelector(ValdoraBalanceFuse.ValdoraBalanceFuseAssetPriceIsZero.selector, address(asset18))
        );
        fuse.balanceOf();
    }

    function testShouldRevertWhenOracleNotSetAndAmountNonZero() public {
        ValdoraBalanceFuseHarness bare = new ValdoraBalanceFuseHarness(MARKET_ID);
        address executor = bare.createExecutor();
        address[] memory vaults = new address[](1);
        vaults[0] = address(vaultA);
        bare.setSubstrateVaults(vaults);
        vaultA.mintTo(executor, 1e18);

        vm.expectRevert(abi.encodeWithSelector(ValdoraBalanceFuse.ValdoraBalanceFusePriceOracleNotSet.selector));
        bare.balanceOf();
    }

    function testShouldReturnZeroWithoutOracleWhenAllAmountsAreZero() public {
        ValdoraBalanceFuseHarness bare = new ValdoraBalanceFuseHarness(MARKET_ID);
        bare.createExecutor();
        address[] memory vaults = new address[](1);
        vaults[0] = address(vaultA);
        bare.setSubstrateVaults(vaults);

        assertEq(bare.balanceOf(), 0);
    }

    // ============ substrates ============

    function testShouldHideRevokedSubstratePosition() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA), address(vaultC));
        vaultA.mintTo(executor, 1e18);
        vaultC.mintTo(executor, 10e6);
        assertEq(fuse.balanceOf(), 12e18);

        // Documenting: revoking the substrate removes the position (and its payout) from the market value
        _grant(address(vaultA));
        assertEq(fuse.balanceOf(), 2e18);
    }

    function testShouldValueThreeSubstratesAcrossAssets() public {
        address executor = fuse.createExecutor();
        _grant(address(vaultA), address(vaultC), address(vaultB));
        vaultA.mintTo(executor, 1e18);
        vaultB.mintTo(executor, 2e18);
        vaultC.mintTo(executor, 3e6);

        assertEq(fuse.balanceOf(), 6e18 + 3e18);
    }
}

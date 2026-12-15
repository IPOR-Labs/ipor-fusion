// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {Erc4626SupplyFuse, Erc4626SupplyFuseEnterData} from "../../../contracts/fuses/erc4626/Erc4626SupplyFuse.sol";
import {Erc4626BalanceFuse} from "../../../contracts/fuses/erc4626/Erc4626BalanceFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {FeeManager} from "../../../contracts/managers/fee/FeeManager.sol";
import {FeeAccount} from "../../../contracts/managers/fee/FeeAccount.sol";
import {HighWaterMarkPerformanceFeeStorage} from "../../../contracts/managers/fee/FeeManagerStorageLib.sol";

import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockERC4626} from "../../test_helpers/MockErc4626.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {HyperCoreGatedHookTestBase} from "./HyperCoreGatedHookTestBase.sol";

/// @title HyperCoreGatedHookRefreshTest
/// @notice IL-9777 (D-028, audit gaps C-009 and C-016): the reference-price-gated capital-flow hooks refresh the
///         market 55 cache before every share-priced flow, and the full-refresh variant refreshes the other active
///         markets in the same batch so that offsetting moves of disconnected markets do not mint a phantom
///         performance fee.
contract HyperCoreGatedHookRefreshTest is HyperCoreGatedHookTestBase {
    uint256 internal constant MARKET_VENUE = IporFusionMarkets.ERC4626_0001;

    /// @dev Live Core equity (USDC, 6 decimals) the refresh tests move market 55 to.
    int64 internal constant LIVE_EQUITY = 50_000e6;
    /// @dev Equity cached in market 55 before the fee scenario moves it.
    int64 internal constant EQUITY_BEFORE = 100_000e6;
    /// @dev Amount market 55 gains and the venue loses in the fee scenario.
    int64 internal constant SWING = 20_000e6;
    uint256 internal constant IN_VENUE = 100_000e6;
    uint256 internal constant PERFORMANCE_FEE_BPS = 1000;

    // ---------------------------------------------------------------------------------------------------------
    // C-009: the gated hooks refresh market 55 before the flow
    // ---------------------------------------------------------------------------------------------------------

    function testPlainGatedHookRefreshesMarket55OnDeposit() public {
        _assertFlowRefreshesMarket55(HookVariant.Gated, Flow.Deposit);
    }

    function testPlainGatedHookRefreshesMarket55OnMint() public {
        _assertFlowRefreshesMarket55(HookVariant.Gated, Flow.Mint);
    }

    function testPlainGatedHookRefreshesMarket55OnWithdraw() public {
        _assertFlowRefreshesMarket55(HookVariant.Gated, Flow.Withdraw);
    }

    function testPlainGatedHookRefreshesMarket55OnRedeem() public {
        _assertFlowRefreshesMarket55(HookVariant.Gated, Flow.Redeem);
    }

    function testPlainGatedHookRefreshesMarket55OnRedeemFromRequest() public {
        _assertFlowRefreshesMarket55(HookVariant.Gated, Flow.RedeemFromRequest);
    }

    function testPlainGatedHookRefreshesMarket55OnDepositWithPermit() public {
        _assertFlowRefreshesMarket55(HookVariant.Gated, Flow.DepositWithPermit);
    }

    function testFullRefreshGatedHookRefreshesMarket55OnDeposit() public {
        _assertFlowRefreshesMarket55(HookVariant.FullRefreshGated, Flow.Deposit);
    }

    function testFullRefreshGatedHookRefreshesMarket55OnRedeem() public {
        _assertFlowRefreshesMarket55(HookVariant.FullRefreshGated, Flow.Redeem);
    }

    function testFullRefreshGatedHookRefreshesMarket55OnMint() public {
        _assertFlowRefreshesMarket55(HookVariant.FullRefreshGated, Flow.Mint);
    }

    function testFullRefreshGatedHookRefreshesMarket55OnWithdraw() public {
        _assertFlowRefreshesMarket55(HookVariant.FullRefreshGated, Flow.Withdraw);
    }

    function testFullRefreshGatedHookRefreshesMarket55OnRedeemFromRequest() public {
        _assertFlowRefreshesMarket55(HookVariant.FullRefreshGated, Flow.RedeemFromRequest);
    }

    function testFullRefreshGatedHookRefreshesMarket55OnDepositWithPermit() public {
        _assertFlowRefreshesMarket55(HookVariant.FullRefreshGated, Flow.DepositWithPermit);
    }

    // ---------------------------------------------------------------------------------------------------------
    // C-016: no phantom performance fee from offsetting moves of disconnected markets
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Market 55 gains `SWING` and the venue market loses the same amount; no dependency edge between them. The
    ///      full-refresh hook refreshes both markets before the share price is read, so the vault value is unchanged:
    ///      no fee shares are minted and the high-water mark stays.
    function testFullRefreshGatedHookMintsNoPhantomPerformanceFee() public {
        GatedVault memory v = _deployGatedVault(HookVariant.FullRefreshGated);
        MockERC4626 venue = _prepareFeeScenario(v);
        FeeManager feeManager = _feeManagerOf(v);
        address feeAccount = feeManager.PERFORMANCE_FEE_ACCOUNT();

        uint256 hwmBefore = feeManager.getPlasmaVaultHighWaterMarkPerformanceFee().highWaterMark;
        assertGt(hwmBefore, 0, "high-water mark initialised");
        uint256 feeSharesBefore = v.vault.balanceOf(feeAccount);
        uint256 venueCacheBefore = v.vault.totalAssetsInMarket(MARKET_VENUE);

        _swing(v, venue);
        assertEq(v.vault.totalAssetsInMarket(MARKET_ID), uint256(uint64(EQUITY_BEFORE)), "market 55 cache is stale");
        assertEq(v.vault.totalAssetsInMarket(MARKET_VENUE), venueCacheBefore, "venue cache is stale");

        assertGt(_runFlow(v, Flow.Deposit), 0, "deposit passes");

        assertEq(
            v.vault.totalAssetsInMarket(MARKET_ID),
            uint256(uint64(EQUITY_BEFORE + SWING)),
            "market 55 refreshed to the live equity"
        );
        assertEq(
            v.vault.totalAssetsInMarket(MARKET_VENUE),
            venueCacheBefore - uint256(uint64(SWING)),
            "venue market refreshed to the live value"
        );
        assertEq(v.vault.balanceOf(feeAccount), feeSharesBefore, "no performance fee shares minted");
        assertEq(
            feeManager.getPlasmaVaultHighWaterMarkPerformanceFee().highWaterMark,
            hwmBefore,
            "high-water mark unchanged"
        );
    }

    /// @dev Negative control: the same scenario through the plain gated hook, which refreshes market 55 only. The
    ///      venue loss is not seen yet, so the gain of market 55 is charged: fee shares are minted and the
    ///      high-water mark moves up. Shows that the test above can detect a phantom fee.
    function testPlainGatedHookMintsPhantomPerformanceFeeOnOffsettingMoves() public {
        GatedVault memory v = _deployGatedVault(HookVariant.Gated);
        MockERC4626 venue = _prepareFeeScenario(v);
        FeeManager feeManager = _feeManagerOf(v);
        address feeAccount = feeManager.PERFORMANCE_FEE_ACCOUNT();

        uint256 hwmBefore = feeManager.getPlasmaVaultHighWaterMarkPerformanceFee().highWaterMark;
        uint256 feeSharesBefore = v.vault.balanceOf(feeAccount);

        _swing(v, venue);
        assertGt(_runFlow(v, Flow.Deposit), 0, "deposit passes");

        assertGt(v.vault.balanceOf(feeAccount), feeSharesBefore, "phantom fee shares minted");
        assertGt(
            feeManager.getPlasmaVaultHighWaterMarkPerformanceFee().highWaterMark,
            hwmBefore,
            "high-water mark raised on the gain alone"
        );
    }

    // ---------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Sets a live Core equity that differs from the cached market 55 value, checks the cache is stale, runs
    ///      `flow_` and checks the cache now equals the live equity exactly.
    function _assertFlowRefreshesMarket55(HookVariant variant_, Flow flow_) private {
        GatedVault memory v = _deployGatedVault(variant_);
        _activateCoreAccount(v);
        _setLiveEquity(v, LIVE_EQUITY);

        assertEq(v.vault.totalAssetsInMarket(MARKET_ID), 0, "market 55 cache is stale before the flow");

        assertGt(_runFlow(v, flow_), 0, "flow passes");

        assertEq(
            v.vault.totalAssetsInMarket(MARKET_ID),
            uint256(uint64(LIVE_EQUITY)),
            "market 55 cache equals the live equity after the flow"
        );
    }

    function _setLiveEquity(GatedVault memory v, int64 equity_) private {
        core.setAccountMarginSummary(
            HyperCoreLib.NATIVE_PERP_DEX,
            address(v.vault),
            HyperCoreMockState.AccountMarginSummary({accountValue: equity_, marginUsed: 0, ntlPos: 0, rawUsd: equity_})
        );
    }

    /// @dev Adds the venue market, parks `IN_VENUE` in it, caches `EQUITY_BEFORE` in market 55, turns on a 10%
    ///      performance fee and stores the high-water mark with every market in sync.
    function _prepareFeeScenario(GatedVault memory v) private returns (MockERC4626 venue) {
        _activateCoreAccount(v);
        venue = _addVenueMarket(v);

        PlasmaVaultGovernance governance = PlasmaVaultGovernance(address(v.vault));
        address feeAccount = governance.getPerformanceFeeData().feeAccount;
        address feeManagerAddress = FeeAccount(feeAccount).FEE_MANAGER();
        vm.prank(feeManagerAddress);
        governance.configurePerformanceFee(feeAccount, PERFORMANCE_FEE_BPS);

        _setLiveEquity(v, EQUITY_BEFORE);
        _refreshAll(v);
        // the first crystallisation after the fee is configured stores the high-water mark
        _refreshAll(v);
    }

    /// @dev Market 55 gains `SWING` (live Core equity) and the venue loses `SWING` (assets leave the venue).
    function _swing(GatedVault memory v, MockERC4626 venue) private {
        _setLiveEquity(v, EQUITY_BEFORE + SWING);
        vm.prank(address(venue));
        v.usdc.transfer(address(0xdead), uint256(uint64(SWING)));
    }

    function _refreshAll(GatedVault memory v) private {
        uint256[] memory ids = new uint256[](2);
        ids[0] = MARKET_ID;
        ids[1] = MARKET_VENUE;
        vm.prank(TestAddresses.ATOMIST);
        v.vault.updateMarketsBalances(ids);
    }

    function _feeManagerOf(GatedVault memory v) private view returns (FeeManager) {
        address feeAccount = PlasmaVaultGovernance(address(v.vault)).getPerformanceFeeData().feeAccount;
        return FeeManager(FeeAccount(feeAccount).FEE_MANAGER());
    }

    function _addVenueMarket(GatedVault memory v) private returns (MockERC4626 venue) {
        venue = new MockERC4626(v.usdc, "Venue", "V");
        Erc4626SupplyFuse supplyFuse = new Erc4626SupplyFuse(MARKET_VENUE);

        address[] memory fuses = new address[](1);
        fuses[0] = address(supplyFuse);
        bytes32[] memory substrates = new bytes32[](1);
        substrates[0] = bytes32(uint256(uint160(address(venue))));

        PlasmaVaultGovernance governance = PlasmaVaultGovernance(address(v.vault));
        vm.startPrank(TestAddresses.FUSE_MANAGER);
        governance.addFuses(fuses);
        governance.addBalanceFuse(MARKET_VENUE, address(new Erc4626BalanceFuse(MARKET_VENUE)));
        governance.grantMarketSubstrates(MARKET_VENUE, substrates);
        vm.stopPrank();

        FuseAction[] memory enter = new FuseAction[](1);
        enter[0] = FuseAction(
            address(supplyFuse),
            abi.encodeCall(Erc4626SupplyFuse.enter, (Erc4626SupplyFuseEnterData(address(venue), IN_VENUE, 0)))
        );
        vm.prank(TestAddresses.ALPHA);
        v.vault.execute(enter);
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {Erc4626SupplyFuse, Erc4626SupplyFuseEnterData} from "../../../contracts/fuses/erc4626/Erc4626SupplyFuse.sol";
import {Erc4626BalanceFuse} from "../../../contracts/fuses/erc4626/Erc4626BalanceFuse.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreHookWiringLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";
import {HyperCoreCapitalFlowPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowPreHook.sol";
import {HyperCoreCapitalFlowFullRefreshPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowFullRefreshPreHook.sol";
import {HyperCoreReferencePriceGateLib} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreReferencePriceGateLib.sol";

import {HyperCoreCapitalFlowGatedPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowGatedPreHook.sol";
import {HyperCoreCapitalFlowFullRefreshGatedPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowFullRefreshGatedPreHook.sol";

import {MockReferencePriceFeed} from "./mocks/MockReferencePriceFeed.sol";
import {MockERC4626} from "../../test_helpers/MockErc4626.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {HyperCoreGatedHookTestBase} from "./HyperCoreGatedHookTestBase.sol";

/// @title HyperCoreGatedHookWiringTest
/// @notice IL-9777 (K6, K7): wiring of factory-created reference-price-gated hooks. The HyperCore action fuses and
///         `PlasmaVaultGovernance.setPreHookImplementations` accept a gated hook of either variant on the six flow
///         selectors and refuse partial wiring exactly as for the ungated hooks; hooks can be swapped between ungated
///         and gated (and between gated instances with other parameters) in one governance call; two vaults with
///         hooks of different parameters react differently to the same price move; the exclusion list of the
///         full-refresh variant is keyed by the instance address; a hook wired on a vault without market 55 breaks the
///         wired flows (installer responsibility).
contract HyperCoreGatedHookWiringTest is HyperCoreGatedHookTestBase {
    /// @dev `CFG_PLASMA_VAULT_BALANCE_FUSES` (base slot of `BalanceFuses.fuseAddresses`).
    bytes32 internal constant BALANCE_FUSES_SLOT = 0x150144dd6af711bac4392499881ec6649090601bd196a5ece5174c1400b1f700;

    uint256 internal constant MARKET_VENUE = IporFusionMarkets.ERC4626_0001;
    uint256 internal constant MARKET_VENUE_EXCLUDED = IporFusionMarkets.ERC4626_0002;
    uint256 internal constant IN_VENUE = 200_000e6;
    uint256 internal constant GAIN = 50_000e6;

    // ---------------------------------------------------------------------------------------------------------
    // K7: the action fuses accept a factory-created hook of each variant
    // ---------------------------------------------------------------------------------------------------------

    /// @dev A real `HyperCoreDepositFuse.enter` and an opening order go through the fuses' wiring check with a gated
    ///      hook of either variant on the six flow selectors.
    function testActionFusesAcceptFactoryHooksOfBothVariants() public {
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = _deployGatedVault(HookVariant(i));
            _assertSixWiredTo(v, v.hook);

            _activateCoreAccount(v);
            // a pending Core action blocks the next one, so each action runs on its own snapshot
            uint256 snapshot = vm.snapshotState();
            _executeDepositToCore(v, 100e6);
            assertEq(v.usdc.balanceOf(address(v.depositWallet)), 100e6, "deposit fuse moved USDC to the Core wallet");
            vm.revertToState(snapshot);

            // opening order (not reduce-only) on market 159
            _executeOrder(v, PERP_INDEX, false, 1, 1e6, false, 7);
            assertGt(coreWriter.lastAction().length, 0, "opening order reached CoreWriter");
        }
    }

    /// @dev With the six selectors not all wired to one marker hook the fuses refuse to create Core exposure, with a
    ///      gated hook as the neighbour exactly as for the ungated hooks. Partial wiring is reached on a vault whose
    ///      market-55 balance fuse is temporarily removed (the governance setter is free then).
    function testActionFusesRefuseExposureOnPartialWiring() public {
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = _deployGatedVault(HookVariant(i));
            address fuse = _balanceFuseOf(v);
            _activateCoreAccount(v);

            vm.prank(TestAddresses.FUSE_MANAGER);
            PlasmaVaultGovernance(address(v.vault)).removeBalanceFuse(MARKET_ID, fuse);

            // five selectors keep the gated hook, `withdraw` is unhooked
            _setOne(v, PlasmaVault.withdraw.selector, address(0));
            vm.prank(TestAddresses.FUSE_MANAGER);
            PlasmaVaultGovernance(address(v.vault)).addBalanceFuse(MARKET_ID, fuse);

            vm.expectRevert(_notWired(PlasmaVault.withdraw.selector, address(0)));
            _executeDepositToCore(v, 100e6);
            vm.expectRevert(_notWired(PlasmaVault.withdraw.selector, address(0)));
            _executeOrder(v, PERP_INDEX, false, 1, 1e6, false, 7);
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // K7: governance accepts six selectors and rejects partial wiring
    // ---------------------------------------------------------------------------------------------------------

    /// @dev All six moved to a second factory-created hook in one call pass; five of six, a different hook on one
    ///      selector, or an unhooked selector revert with `HyperCorePreHooksNotWired` and leave the wiring untouched.
    function testGovernanceAcceptsSixAndRejectsPartialWiring() public {
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = _deployGatedVault(HookVariant(i));
            address second = _createHook(HookVariant(i), 300, 2 hours, address(v.feed));
            bytes4[6] memory flows = _flowSelectors();

            // five of six moved: the sixth (`redeemFromRequest`) keeps the first hook
            bytes4[] memory five = new bytes4[](5);
            address[] memory fiveImpl = new address[](5);
            for (uint256 j; j < 5; ++j) {
                five[j] = flows[j];
                fiveImpl[j] = second;
            }
            vm.expectRevert(_notWired(PlasmaVault.redeemFromRequest.selector, v.hook));
            _set(v, five, fiveImpl);
            _assertSixWiredTo(v, v.hook);

            // each selector on its own: unhooked, or another marker hook while the other five keep the first one
            for (uint256 j; j < 6; ++j) {
                vm.expectRevert(_notWired(flows[j], address(0)));
                _setOne(v, flows[j], address(0));

                // `deposit` is read first: a new hook there makes `depositWithPermit` the first mismatch
                if (flows[j] == PlasmaVault.deposit.selector) {
                    vm.expectRevert(_notWired(PlasmaVault.depositWithPermit.selector, v.hook));
                } else {
                    vm.expectRevert(_notWired(flows[j], second));
                }
                _setOne(v, flows[j], second);
            }
            _assertSixWiredTo(v, v.hook);

            // the two gated variants are different hooks: three selectors on each is partial wiring too
            address otherVariant = _createHook(HookVariant(1 - i), 300, 2 hours, address(v.feed));
            bytes4[] memory three = new bytes4[](3);
            address[] memory threeImpl = new address[](3);
            for (uint256 j; j < 3; ++j) {
                three[j] = flows[3 + j];
                threeImpl[j] = otherVariant;
            }
            vm.expectRevert(_notWired(PlasmaVault.withdraw.selector, otherVariant));
            _set(v, three, threeImpl);
            _assertSixWiredTo(v, v.hook);

            // all six in one call: passes and the flows (and the fuses) keep working
            _setSix(v, second, new bytes32[](0));
            _assertSixWiredTo(v, second);
            assertGt(_runFlow(v, Flow.Deposit), 0, "deposit through the second hook");
            _activateCoreAccount(v);
            _probeDepositToCore(v);
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // K7: replacing hooks in one call keeps the fuses working
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Gated -> ungated -> gated with other parameters, each in one `setPreHookImplementations` call. With the
    ///      ungated hook the same out-of-band price passes, with a gated instance it is judged by that instance's band.
    function testReplaceGatedByUngatedAndByGatedWithOtherParameters() public {
        GatedVault memory v = _deployGatedVault(HookVariant.Gated);
        _activateCoreAccount(v);
        uint64 mark300 = _markAtDeviation(300, true);
        _moveMarkWithOracle(mark300);

        _expectFlowRevert(v, Flow.Deposit, _deviationError(mark300, 200));

        // gated (200 bps) -> ungated: the reference gate is gone
        address ungated = address(new HyperCoreCapitalFlowPreHook());
        _setSix(v, ungated, new bytes32[](0));
        _assertSixWiredTo(v, ungated);
        assertGt(_runFlow(v, Flow.Deposit), 0, "ungated hook does not look at the reference feed");
        _probeDepositToCore(v);

        // ungated -> gated with a 500 bps band: 300 bps passes, 600 bps does not
        address wide = _createHook(HookVariant.Gated, 500, DEFAULT_MAX_AGE, address(v.feed));
        _setSix(v, wide, new bytes32[](0));
        _assertSixWiredTo(v, wide);
        assertGt(_runFlow(v, Flow.Deposit), 0, "300 bps is inside the 500 bps band");
        _probeDepositToCore(v);
        uint64 mark600 = _markAtDeviation(600, true);
        _moveMarkWithOracle(mark600);
        _expectFlowRevert(v, Flow.Deposit, _deviationError(mark600, 500));

        // gated (500) -> gated (100 bps): even 300 bps back in range is out of the narrower band
        address narrow = _createHook(HookVariant.Gated, 100, DEFAULT_MAX_AGE, address(v.feed));
        _setSix(v, narrow, new bytes32[](0));
        _assertSixWiredTo(v, narrow);
        _moveMarkWithOracle(mark300);
        _expectFlowRevert(v, Flow.Deposit, _deviationError(mark300, 100));
        _executeDepositToCore(v, 100e6);
    }

    /// @dev Same swap for the full-refresh family: gated full-refresh -> ungated full-refresh -> gated full-refresh
    ///      with another age, plus a swap to the gated hook of the other variant (both carry the marker).
    function testReplaceFullRefreshGatedByUngatedFullRefreshAndBack() public {
        GatedVault memory v = _deployGatedVault(HookVariant.FullRefreshGated);
        _activateCoreAccount(v);
        uint64 mark300 = _markAtDeviation(300, true);
        _moveMarkWithOracle(mark300);
        _expectFlowRevert(v, Flow.Deposit, _deviationError(mark300, 200));

        address ungated = address(new HyperCoreCapitalFlowFullRefreshPreHook());
        _setSix(v, ungated, new bytes32[](0));
        assertGt(_runFlow(v, Flow.Deposit), 0, "ungated full-refresh hook passes");
        _probeDepositToCore(v);

        // back to a gated hook of the other variant with a wider band
        address gated = _createHook(HookVariant.Gated, 400, DEFAULT_MAX_AGE, address(v.feed));
        _setSix(v, gated, new bytes32[](0));
        assertGt(_runFlow(v, Flow.Deposit), 0, "300 bps is inside the 400 bps band");
        _probeDepositToCore(v);

        // and to a full-refresh gated hook with another band
        address full = _createHook(HookVariant.FullRefreshGated, 250, DEFAULT_MAX_AGE, address(v.feed));
        _setSix(v, full, new bytes32[](0));
        uint64 mark280 = _markAtDeviation(280, true);
        _moveMarkWithOracle(mark280);
        _expectFlowRevert(v, Flow.Deposit, _deviationError(mark280, 250));
        _executeDepositToCore(v, 100e6);
    }

    // ---------------------------------------------------------------------------------------------------------
    // K6: two vaults, hooks with different parameters, the same price move
    // ---------------------------------------------------------------------------------------------------------

    /// @dev 100 bps and 300 bps hooks on two vaults, the mark 200 bps off the reference (the Core oracle moves with
    ///      it): the narrow vault reverts with its own band, the wide one passes. Both variants.
    function testTwoVaultsDifferentBandsSamePriceMove() public {
        for (uint256 i; i < 2; ++i) {
            HookVariant variant = HookVariant(i);
            GatedVault memory narrow = _deployGatedVault(variant, 100, DEFAULT_MAX_AGE);
            GatedVault memory wide = _deployGatedVault(variant, 300, DEFAULT_MAX_AGE);
            assertTrue(narrow.hook != wide.hook, "two instances");

            uint64 mark = _markAtDeviation(200, true);
            _moveMarkWithOracle(mark);

            _expectFlowRevert(narrow, Flow.Deposit, _deviationError(mark, 100));
            assertGt(_runFlow(wide, Flow.Deposit), 0, "wide band passes the same move");

            // downwards as well
            mark = _markAtDeviation(200, false);
            _moveMarkWithOracle(mark);
            _expectFlowRevert(narrow, Flow.Redeem, _deviationError(mark, 100));
            assertGt(_runFlow(wide, Flow.Redeem), 0, "wide band passes the same move downwards");
        }
    }

    /// @dev 1 h and 25 h maximum age, both feeds answered 2 h ago: the short-age vault reverts stale, the long-age
    ///      vault passes.
    function testTwoVaultsDifferentMaxAgeSameAnswerAge() public {
        for (uint256 i; i < 2; ++i) {
            HookVariant variant = HookVariant(i);
            GatedVault memory shortAge = _deployGatedVault(variant, DEFAULT_MAX_DEVIATION_BPS, 1 hours);
            GatedVault memory longAge = _deployGatedVault(variant, DEFAULT_MAX_DEVIATION_BPS, 25 hours);

            uint256 answeredAt = block.timestamp - 2 hours;
            shortAge.feed.setUpdatedAt(answeredAt);
            longAge.feed.setUpdatedAt(answeredAt);

            _expectFlowRevert(
                shortAge,
                Flow.Deposit,
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                    answeredAt,
                    block.timestamp,
                    1 hours
                )
            );
            assertGt(_runFlow(longAge, Flow.Deposit), 0, "25 h maximum age accepts a 2 h old answer");
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // K7: exclusion list of the full-refresh variant lives under the instance address
    // ---------------------------------------------------------------------------------------------------------

    /// @dev A list registered with the instance on the six selectors is honoured: the excluded market keeps its cache
    ///      on a flow, the other market is refreshed.
    function testExclusionListRegisteredUnderInstanceIsHonoured() public {
        GatedVault memory v = _deployGatedVault(HookVariant.FullRefreshGated);
        (MockERC4626 venue, MockERC4626 venueExcluded) = _addVenueMarkets(v);

        bytes32[] memory excluded = new bytes32[](1);
        excluded[0] = bytes32(MARKET_VENUE_EXCLUDED);
        _setSix(v, v.hook, excluded);

        _gainInBothVenues(v, venue, venueExcluded);
        uint256 cachedExcluded = v.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED);
        uint256 cachedIncluded = v.vault.totalAssetsInMarket(MARKET_VENUE);

        assertGt(_runFlow(v, Flow.Deposit), 0, "deposit passes");

        assertEq(v.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED), cachedExcluded, "excluded market keeps its cache");
        assertGt(v.vault.totalAssetsInMarket(MARKET_VENUE), cachedIncluded, "other market refreshed");
    }

    /// @dev The list belongs to the instance. After a swap to a second instance with no list the formerly excluded
    ///      market is refreshed again (the old list is not read); registering the list for the new instance excludes
    ///      it once more.
    function testExclusionListDoesNotSurviveHookSwapAndMustBeReRegistered() public {
        GatedVault memory v = _deployGatedVault(HookVariant.FullRefreshGated);
        (MockERC4626 venue, MockERC4626 venueExcluded) = _addVenueMarkets(v);

        bytes32[] memory excluded = new bytes32[](1);
        excluded[0] = bytes32(MARKET_VENUE_EXCLUDED);
        _setSix(v, v.hook, excluded);

        // sanity: the first instance excludes
        _gainInBothVenues(v, venue, venueExcluded);
        uint256 cachedExcluded = v.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED);
        _runFlow(v, Flow.Deposit);
        assertEq(v.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED), cachedExcluded, "first instance: excluded");

        // swap to a second instance (same parameters), the list is not carried over
        address second = _createHook(HookVariant.FullRefreshGated, v.maxDeviationBps, v.maxAge, address(v.feed));
        assertTrue(second != v.hook, "second instance");
        _setSix(v, second, new bytes32[](0));
        _gainInBothVenues(v, venue, venueExcluded);
        uint256 cachedBefore = v.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED);
        _runFlow(v, Flow.Deposit);
        uint256 cachedAfter = v.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED);
        assertGt(cachedAfter, cachedBefore, "second instance without a list refreshes the market again");

        // re-register the list for the second instance: excluded again
        _setSix(v, second, excluded);
        _gainInBothVenues(v, venue, venueExcluded);
        cachedBefore = v.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED);
        _runFlow(v, Flow.Deposit);
        assertEq(v.vault.totalAssetsInMarket(MARKET_VENUE_EXCLUDED), cachedBefore, "re-registered list applies");
    }

    // ---------------------------------------------------------------------------------------------------------
    // Installer responsibility: a hook on a vault without market 55
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Documented consequence 1 of the hook NatSpec: on a vault without a market-55 balance fuse the wired flows
    ///      revert (the refresh of market 55 has no balance fuse). The governance setter is free on such a vault, so
    ///      nothing stops the installer.
    function testHookOnVaultWithoutMarket55MakesFlowsRevert() public {
        for (uint256 i; i < 2; ++i) {
            GatedVault memory v = _deployGatedVault(HookVariant(i));
            assertGt(_runFlow(v, Flow.Deposit), 0, "flows work with market 55");

            address fuse = _balanceFuseOf(v);
            vm.prank(TestAddresses.FUSE_MANAGER);
            PlasmaVaultGovernance(address(v.vault)).removeBalanceFuse(MARKET_ID, fuse);

            _expectFlowRevert(
                v,
                Flow.Deposit,
                abi.encodeWithSelector(PlasmaVault.MarketWithoutBalanceFuse.selector, MARKET_ID)
            );
            _expectFlowRevert(
                v,
                Flow.Redeem,
                abi.encodeWithSelector(PlasmaVault.MarketWithoutBalanceFuse.selector, MARKET_ID)
            );
        }
    }

    // ---------------------------------------------------------------------------------------------------------
    // C-004: a reference feed without a timestamp is refused at creation
    // ---------------------------------------------------------------------------------------------------------

    /// @dev A feed answering with `updatedAt == 0` (like `HyperCorePerpMarkPriceFeed`) cannot back a hook of either
    ///      variant, created through the factory; the same feed with a non-zero timestamp creates both.
    function testFactoryRefusesReferenceFeedWithoutTimestamp() public {
        MockReferencePriceFeed feed = new MockReferencePriceFeed(REFERENCE_DECIMALS, REFERENCE_ANSWER);
        feed.setUpdatedAt(0);
        for (uint256 i; i < 2; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                    uint256(0),
                    block.timestamp,
                    DEFAULT_MAX_AGE
                )
            );
            _createHook(HookVariant(i), DEFAULT_MAX_DEVIATION_BPS, DEFAULT_MAX_AGE, address(feed));
        }

        feed.setUpdatedAt(block.timestamp);
        for (uint256 i; i < 2; ++i) {
            assertTrue(
                _createHook(HookVariant(i), DEFAULT_MAX_DEVIATION_BPS, DEFAULT_MAX_AGE, address(feed)) != address(0),
                "feed with a timestamp creates the hook"
            );
        }
    }

    /// @dev Direct constructors have the same guarantee as the factory.
    function testDirectConstructorsRefuseReferenceFeedWithoutTimestamp() public {
        MockReferencePriceFeed feed = new MockReferencePriceFeed(REFERENCE_DECIMALS, REFERENCE_ANSWER);
        feed.setUpdatedAt(0);
        bytes memory expected = abi.encodeWithSelector(
            HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
            uint256(0),
            block.timestamp,
            DEFAULT_MAX_AGE
        );
        vm.expectRevert(expected);
        new HyperCoreCapitalFlowGatedPreHook(
            PERP_INDEX,
            SZ_DECIMALS,
            address(feed),
            DEFAULT_MAX_DEVIATION_BPS,
            DEFAULT_MAX_AGE
        );
        vm.expectRevert(expected);
        new HyperCoreCapitalFlowFullRefreshGatedPreHook(
            PERP_INDEX,
            SZ_DECIMALS,
            address(feed),
            DEFAULT_MAX_DEVIATION_BPS,
            DEFAULT_MAX_AGE
        );
    }

    // ---------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------

    function _flowSelectors() private pure returns (bytes4[6] memory flows) {
        flows[0] = PlasmaVault.deposit.selector;
        flows[1] = PlasmaVault.depositWithPermit.selector;
        flows[2] = PlasmaVault.mint.selector;
        flows[3] = PlasmaVault.withdraw.selector;
        flows[4] = PlasmaVault.redeem.selector;
        flows[5] = PlasmaVault.redeemFromRequest.selector;
    }

    function _assertSixWiredTo(GatedVault memory v, address hook_) private view {
        bytes4[6] memory flows = _flowSelectors();
        for (uint256 i; i < 6; ++i) {
            assertEq(
                PlasmaVaultGovernance(address(v.vault)).getPreHookImplementation(flows[i]),
                hook_,
                "share-priced selector wiring"
            );
        }
    }

    function _notWired(bytes4 selector_, address implementation_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                selector_,
                implementation_
            );
    }

    /// @dev Deviation error of the gate for a mark of `markRaw_` against the default reference answer.
    function _deviationError(uint64 markRaw_, uint256 band_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                uint256(markRaw_) * 1e14,
                uint256(REFERENCE_ANSWER) * 1e10,
                band_
            );
    }

    /// @dev Reads the market-55 balance fuse of the vault from storage (`fuseAddresses[55]`).
    function _balanceFuseOf(GatedVault memory v) private view returns (address fuse) {
        fuse = address(
            uint160(uint256(vm.load(address(v.vault), keccak256(abi.encode(MARKET_ID, BALANCE_FUSES_SLOT)))))
        );
        assertTrue(fuse != address(0), "balance fuse found");
        assertTrue(PlasmaVaultGovernance(address(v.vault)).isBalanceFuseSupported(MARKET_ID, fuse), "balance fuse");
    }

    function _setSix(GatedVault memory v, address hook_, bytes32[] memory excluded_) private {
        bytes4[6] memory flows = _flowSelectors();
        bytes4[] memory selectors = new bytes4[](6);
        address[] memory implementations = new address[](6);
        bytes32[][] memory substrates = new bytes32[][](6);
        for (uint256 i; i < 6; ++i) {
            selectors[i] = flows[i];
            implementations[i] = hook_;
            substrates[i] = excluded_;
        }
        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(v.vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _setOne(GatedVault memory v, bytes4 selector_, address hook_) private {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = selector_;
        address[] memory implementations = new address[](1);
        implementations[0] = hook_;
        _set(v, selectors, implementations);
    }

    function _set(GatedVault memory v, bytes4[] memory selectors_, address[] memory implementations_) private {
        bytes32[][] memory substrates = new bytes32[][](selectors_.length);
        for (uint256 i; i < selectors_.length; ++i) {
            substrates[i] = new bytes32[](0);
        }
        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(v.vault)).setPreHookImplementations(selectors_, implementations_, substrates);
    }

    /// @dev Runs a deposit-to-Core action on a snapshot and rolls it back (a pending Core action would block the rest of
    ///      the test); a revert of the fuse (wiring check) fails the test.
    function _probeDepositToCore(GatedVault memory v) private {
        uint256 snapshot = vm.snapshotState();
        _executeDepositToCore(v, 100e6);
        vm.revertToState(snapshot);
    }

    /// @dev `HyperCoreDepositFuse.enter` of USDC (token 0) as ALPHA through `execute`.
    function _executeDepositToCore(GatedVault memory v, uint256 amount_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(v.depositFuse),
            abi.encodeCall(
                HyperCoreDepositFuse.enter,
                (HyperCoreDepositFuseEnterData({tokenIndex: HyperCoreLib.USDC_TOKEN, amount: amount_}))
            )
        );
        vm.prank(TestAddresses.ALPHA);
        v.vault.execute(actions);
    }

    /// @dev Adds two ERC4626 markets (0001, 0002) to the vault and supplies `IN_VENUE` of idle USDC into each, so the
    ///      full-refresh hook has markets besides 55 to refresh or exclude.
    function _addVenueMarkets(GatedVault memory v) private returns (MockERC4626 venue, MockERC4626 venueExcluded) {
        venue = new MockERC4626(v.usdc, "Venue", "V");
        venueExcluded = new MockERC4626(v.usdc, "Venue excluded", "VX");
        Erc4626SupplyFuse supplyFuse = new Erc4626SupplyFuse(MARKET_VENUE);
        Erc4626SupplyFuse supplyFuseExcluded = new Erc4626SupplyFuse(MARKET_VENUE_EXCLUDED);

        address[] memory fuses = new address[](2);
        fuses[0] = address(supplyFuse);
        fuses[1] = address(supplyFuseExcluded);
        bytes32[] memory venueSubstrate = new bytes32[](1);
        venueSubstrate[0] = bytes32(uint256(uint160(address(venue))));
        bytes32[] memory excludedSubstrate = new bytes32[](1);
        excludedSubstrate[0] = bytes32(uint256(uint160(address(venueExcluded))));

        PlasmaVaultGovernance governance = PlasmaVaultGovernance(address(v.vault));
        vm.startPrank(TestAddresses.FUSE_MANAGER);
        governance.addFuses(fuses);
        governance.addBalanceFuse(MARKET_VENUE, address(new Erc4626BalanceFuse(MARKET_VENUE)));
        governance.addBalanceFuse(MARKET_VENUE_EXCLUDED, address(new Erc4626BalanceFuse(MARKET_VENUE_EXCLUDED)));
        governance.grantMarketSubstrates(MARKET_VENUE, venueSubstrate);
        governance.grantMarketSubstrates(MARKET_VENUE_EXCLUDED, excludedSubstrate);
        vm.stopPrank();

        FuseAction[] memory enter = new FuseAction[](2);
        enter[0] = FuseAction(
            address(supplyFuse),
            abi.encodeCall(Erc4626SupplyFuse.enter, (Erc4626SupplyFuseEnterData(address(venue), IN_VENUE, 0)))
        );
        enter[1] = FuseAction(
            address(supplyFuseExcluded),
            abi.encodeCall(Erc4626SupplyFuse.enter, (Erc4626SupplyFuseEnterData(address(venueExcluded), IN_VENUE, 0)))
        );
        vm.prank(TestAddresses.ALPHA);
        v.vault.execute(enter);
    }

    function _gainInBothVenues(GatedVault memory v, MockERC4626 venue, MockERC4626 venueExcluded) private {
        v.usdc.mint(address(venue), GAIN);
        v.usdc.mint(address(venueExcluded), GAIN);
    }
}

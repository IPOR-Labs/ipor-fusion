// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {PriceOracleMiddlewareManager} from "../../../contracts/managers/price/PriceOracleMiddlewareManager.sol";
import {FusionFactoryLogicLib} from "../../../contracts/factory/lib/FusionFactoryLogicLib.sol";
import {ReadResult} from "../../../contracts/universal_reader/UniversalReader.sol";
import {IPreHook} from "../../../contracts/handlers/pre_hooks/IPreHook.sol";
import {ReserveVaultSettlementPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/ReserveVaultSettlementPreHook.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";
import {ReserveVaultHookWiringLib} from "../../../contracts/fuses/reserve_vault/lib/ReserveVaultHookWiringLib.sol";
import {
    ReserveVaultSupplyFuse,
    ReserveVaultSupplyFuseEnterData,
    ReserveVaultSupplyFuseExitData
} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {ReserveVaultBalanceFuse} from "../../../contracts/fuses/reserve_vault/ReserveVaultBalanceFuse.sol";
import {HyperCorePendingReader} from "../../../contracts/fuses/hypercore/HyperCorePendingReader.sol";
import {HyperCoreHookWiringLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreValuationLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {
    HyperCoreOrderFuse,
    HyperCoreOrderFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";

import {
    HyperCoreEffectSettlementBase,
    MockEffectSettlementChainlinkFeed
} from "../hypercore/HyperCoreEffectSettlementBase.sol";
import {CoreSimulatorLib} from "../hypercore/simulation/CoreSimulatorLib.sol";

/// @dev Pre-hook with no HyperCore marker at all
contract CompositionHookWithoutMarker is IPreHook {
    function run(bytes4) external {}
}

/// @dev Pre-hook that answers the HyperCore marker with a foreign value
contract CompositionHookWithForeignMarker is IPreHook {
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external pure returns (bytes32) {
        return keccak256("foreign marker");
    }

    function run(bytes4) external {}
}

/// @dev The reserve vault settlement pre-hook wrapped around the real HyperCore capital-flow hook, on the vault built
///      by `HyperCoreEffectSettlementBase` (factory clone, market 55, offline HyperCore simulator). The member vault is
///      the fixture vault. The reserve vault is a second factory clone that lends to it through the real supply fuse.
///      Nothing is mocked: the setter gate, the action fuses, the pricing gates and the refresh of market 55 are the
///      production code, and the Core loss is a real position marked down in the simulator.
contract ReserveVaultSettlementHyperCoreTest is HyperCoreEffectSettlementBase {
    uint256 internal constant PRINCIPAL = 100_000e6;
    uint256 internal constant RESERVE_FUNDING = 150_000e6;
    uint64 internal constant LONG_SIZE = 1000e8;
    uint64 internal constant MARK_START = 400_000;
    uint64 internal constant MARK_HALVED = 200_000;

    struct State {
        uint256 reserveShares;
        uint256 totalSupply;
        uint256 principal;
        uint256 reserveUnderlying;
        uint256 totalAssets;
    }

    PlasmaVault internal _reserve;
    ReserveVaultSupplyFuse internal _supplyFuse;
    ReserveVaultBalanceFuse internal _reserveBalanceFuse;
    address internal _flowHook;
    address internal _wrapper;
    HyperCorePendingReader internal _pendingReader = new HyperCorePendingReader();
    address internal _investor = makeAddr("RESERVE_INVESTOR");

    function setUp() public override {
        super.setUp();
        _flowHook = PlasmaVaultGovernance(address(_vault)).getPreHookImplementation(PlasmaVault.deposit.selector);

        _deployReserveVault();

        // The member vault: the reserve vault is a whitelisted holder and the only substrate of the settlement market.
        vm.prank(_atomist);
        _accessManager.grantRole(Roles.WHITELIST_ROLE, address(_reserve), 0);
        address[] memory reserveVaults = new address[](1);
        reserveVaults[0] = address(_reserve);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(
            IporFusionMarkets.RESERVE_VAULT_BOOST,
            _toSubstrates(reserveVaults)
        );

        // The wrapper takes the HyperCore capital-flow hook of the fixture as its inner hook.
        _wrapper = address(new ReserveVaultSettlementPreHook(IporFusionMarkets.RESERVE_VAULT_BOOST, _flowHook));
        _setFlowHooks(_wrapper);

        // The reserve vault lends its principal to the member vault.
        _usdc.mint(_investor, RESERVE_FUNDING);
        vm.startPrank(_investor);
        _usdc.approve(address(_reserve), RESERVE_FUNDING);
        _reserve.deposit(RESERVE_FUNDING, _investor);
        vm.stopPrank();
        _reserveEnter(PRINCIPAL);

        _usdc.mint(_secondUser, 1_000_000e6);
        vm.prank(_secondUser);
        _usdc.approve(address(_vault), type(uint256).max);
    }

    // ------------------------------------------------------------------
    // Setter gate of the member vault (it has the market 55 balance fuse)
    // ------------------------------------------------------------------

    function testSetterAcceptsWrapperWithHyperCoreHookInside() public view {
        bytes4[] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            assertEq(
                PlasmaVaultGovernance(address(_vault)).getPreHookImplementation(selectors[i]),
                _wrapper,
                "flow selector wired to the wrapper"
            );
        }
        assertEq(
            ReserveVaultSettlementPreHook(_wrapper).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID,
            "the HyperCore marker comes from the inner hook"
        );
        assertEq(
            ReserveVaultSettlementPreHook(_wrapper).RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID(),
            ReserveVaultHookWiringLib.SETTLEMENT_PRE_HOOK_ID,
            "the settlement marker is its own"
        );
        assertEq(
            ReserveVaultSettlementPreHook(_wrapper).INNER_PRE_HOOK(),
            _flowHook,
            "inner hook is the HyperCore hook"
        );

        // The hooks on `execute` and `updateMarketsBalances` are not touched by the wrapper.
        address executeHook = PlasmaVaultGovernance(address(_vault)).getPreHookImplementation(
            PlasmaVault.execute.selector
        );
        assertTrue(executeHook != address(0) && executeHook != _wrapper, "action-in-progress hook stays on execute");
    }

    function testSetterRejectsWrapperWhoseInnerHookHasNoMarker() public {
        address badWrapper = address(
            new ReserveVaultSettlementPreHook(
                IporFusionMarkets.RESERVE_VAULT_BOOST,
                address(new CompositionHookWithoutMarker())
            )
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                PlasmaVault.deposit.selector,
                badWrapper
            )
        );
        _setFlowHooks(badWrapper);

        assertEq(
            PlasmaVaultGovernance(address(_vault)).getPreHookImplementation(PlasmaVault.deposit.selector),
            _wrapper,
            "the rejected call left the wiring unchanged"
        );
    }

    function testSetterRejectsWrapperWhoseInnerHookAnswersAForeignMarker() public {
        address badWrapper = address(
            new ReserveVaultSettlementPreHook(
                IporFusionMarkets.RESERVE_VAULT_BOOST,
                address(new CompositionHookWithForeignMarker())
            )
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                PlasmaVault.deposit.selector,
                badWrapper
            )
        );
        _setFlowHooks(badWrapper);
    }

    function testSetterRejectsWrapperWithoutInnerHook() public {
        address badWrapper = address(
            new ReserveVaultSettlementPreHook(IporFusionMarkets.RESERVE_VAULT_BOOST, address(0))
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                PlasmaVault.deposit.selector,
                badWrapper
            )
        );
        _setFlowHooks(badWrapper);

        assertEq(
            PlasmaVaultGovernance(address(_vault)).getPreHookImplementation(PlasmaVault.deposit.selector),
            _wrapper,
            "the rejected call left the wiring unchanged"
        );
    }

    /// @dev The wrapper has to sit on all six selectors: a partial move leaves the other five on the old hook
    function testSetterRejectsWrapperOnOneSelectorOnly() public {
        address second = address(new ReserveVaultSettlementPreHook(IporFusionMarkets.RESERVE_VAULT_BOOST, _flowHook));
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = PlasmaVault.deposit.selector;
        address[] memory implementations = new address[](1);
        implementations[0] = second;
        bytes32[][] memory substrates = new bytes32[][](1);
        substrates[0] = new bytes32[](0);

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                PlasmaVault.depositWithPermit.selector,
                _wrapper
            )
        );
        vm.prank(_atomist);
        PlasmaVaultGovernance(address(_vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    // ------------------------------------------------------------------
    // HyperCore action fuses on a vault wired to the wrapper
    // ------------------------------------------------------------------

    /// @dev The deposit fuse and the (not reduce-only) order fuse run `requireCapitalFlowWired` before they create Core
    ///      exposure; they only succeed because the wrapper answers the HyperCore marker on all six selectors.
    function testHyperCoreActionFusesPassWiringCheckThroughWrapper() public {
        assertEq(
            PlasmaVaultGovernance(address(_vault)).getPreHookImplementation(PlasmaVault.redeemFromRequest.selector),
            _wrapper,
            "wired to the wrapper"
        );

        _openLong();

        assertGt(HyperCoreLib.position(address(_vault), HYPE_PERP).szi, 0, "the order fuse opened a position");
    }

    // ------------------------------------------------------------------
    // Pricing gates run before the settlement
    // ------------------------------------------------------------------

    function testActionInProgressRevertsBeforeSettlementAndSharesStayUnchanged() public {
        _openLong();
        _halveMarkAndOracle();
        _execute(
            _vault,
            address(_depositFuse),
            abi.encodeCall(HyperCoreDepositFuse.enter, (HyperCoreDepositFuseEnterData(USDC_TOKEN, 10_000e6)))
        );
        assertTrue(_isPending(), "a Core deposit is in progress");
        uint64 pendingUntil = uint64(uint256(vm.load(address(_vault), PENDING_SLOT)));

        _assertBlocked(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));

        // The same call passes once the action has landed, and it settles the loss that it was blocked on.
        _settle(2);
        assertFalse(_isActionPending(), "the action has settled");
        State memory beforeCall = _state();
        _deposit(1_000e6);
        assertGt(
            _vault.balanceOf(address(_reserve)),
            beforeCall.reserveShares,
            "the loss is settled once the gate opens"
        );
    }

    function testOrderInFlightRevertsBeforeSettlementAndSharesStayUnchanged() public {
        _openLong();
        _execute(
            _vault,
            address(_orderFuse),
            abi.encodeCall(
                HyperCoreOrderFuse.enter,
                (HyperCoreOrderFuseEnterData(HYPE_PERP, false, 45e8, 1e8, false, HyperCoreLib.TIF_GTC, CLOID_2))
            )
        );
        uint64 orderBlock = uint64(block.number);
        _halveMarkAndOracle();

        _assertBlocked(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderInFlight.selector, orderBlock));

        // One Core block later the gate is open and the same call settles the loss.
        CoreSimulatorLib.nextBlock();
        State memory beforeCall = _state();
        _deposit(1_000e6);
        assertGt(
            _vault.balanceOf(address(_reserve)),
            beforeCall.reserveShares,
            "the loss is settled once the gate opens"
        );
    }

    function testPriceBandRevertsBeforeSettlementAndSharesStayUnchanged() public {
        _openLong();
        _halveMarkAndOracle();
        // Mark 30% above the Core oracle, far outside the default 5% band
        CoreSimulatorLib.setMarkPx(HYPE_PERP, 260_000);

        _assertBlocked(
            abi.encodeWithSelector(
                HyperCoreValuationLib.HyperCoreMarkOracleDeviation.selector,
                HYPE_PERP,
                uint64(260_000),
                MARK_HALVED
            )
        );

        // The mark comes back to the oracle: the same call passes and settles the loss.
        CoreSimulatorLib.setMarkPx(HYPE_PERP, MARK_HALVED);
        State memory beforeCall = _state();
        _deposit(1_000e6);
        assertGt(
            _vault.balanceOf(address(_reserve)),
            beforeCall.reserveShares,
            "the loss is settled once the gate opens"
        );
    }

    // ------------------------------------------------------------------
    // Core loss and exit
    // ------------------------------------------------------------------

    /// @dev The inner hook refreshes market 55 first, so a loss on Core reaches the settlement of the same call: the
    ///      reserve vault gets shares worth its principal again and the other holders carry the loss.
    function testCoreLossIsSettledInTheSameCallThatRefreshesIt() public {
        _openLong();
        uint256 reserveSharesBefore = _vault.balanceOf(address(_reserve));
        uint256 userValueBefore = _vault.convertToAssets(_vault.balanceOf(_user));

        _halveMarkAndOracle();

        // The cached market balances do not know the loss yet, so a settlement on them would change nothing.
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _preview();
        assertApproxEqRel(
            preview.targetShares[0],
            preview.currentShares[0],
            0.0001e18,
            "stale cache: nothing material to settle"
        );

        vm.recordLogs();
        _deposit(1_000e6);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 reserveSharesAfter = _vault.balanceOf(address(_reserve));
        assertGt(reserveSharesAfter * 100, reserveSharesBefore * 101, "the reserve vault got shares for the loss");
        assertApproxEqAbs(
            _vault.convertToAssets(reserveSharesAfter),
            PRINCIPAL,
            10,
            "the reserve vault position is the principal again"
        );

        uint256 userValueAfter = _vault.convertToAssets(_vault.balanceOf(_user));
        assertApproxEqAbs(userValueBefore - userValueAfter, 20_000e6, 2_000e6, "the other holders carry the Core loss");

        (uint256 found, bytes memory data) = _findSettledEvent(logs);
        assertEq(found, 1, "one settlement event, from the member vault");
        (, address reserveVault, uint256 principal, uint256 sharesBefore, uint256 sharesAfter, , ) = abi.decode(
            data,
            (address, address, uint256, uint256, uint256, uint256, bool)
        );
        assertEq(reserveVault, address(_reserve), "event names the reserve vault");
        assertEq(principal, PRINCIPAL, "event carries the principal");
        assertEq(sharesBefore, reserveSharesBefore, "event carries the shares before");
        assertEq(sharesAfter, reserveSharesAfter, "event carries the shares after");
    }

    function testReserveVaultExitsWithOneCallAfterCoreLoss() public {
        _openLong();
        _halveMarkAndOracle();
        uint256 reserveUnderlyingBefore = _usdc.balanceOf(address(_reserve));

        vm.expectCall(
            address(_vault),
            abi.encodeWithSelector(PlasmaVault.withdraw.selector, PRINCIPAL, address(_reserve), address(_reserve)),
            1
        );
        _reserveExit(PRINCIPAL);

        assertEq(_usdc.balanceOf(address(_reserve)), reserveUnderlyingBefore + PRINCIPAL, "the principal came back");
        assertEq(_principal(), 0, "no principal left");
        assertEq(_vault.balanceOf(address(_reserve)), 0, "no shares left");
        assertApproxEqAbs(_reserve.totalAssets(), RESERVE_FUNDING, 1, "the reserve vault carries no part of the loss");
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    /// @dev Every way into the member vault that settles reverts with `err_`, and nothing moves: not the shares of the
    ///      reserve vault, not the supply, not the principal, not the assets
    function _assertBlocked(bytes memory err_) internal {
        State memory beforeCalls = _state();
        assertGt(beforeCalls.reserveShares, 0, "the reserve vault holds shares");

        vm.expectRevert(err_);
        vm.prank(_secondUser);
        _vault.deposit(1_000e6, _secondUser);

        vm.expectRevert(err_);
        _reserveEnter(1_000e6);

        vm.expectRevert(err_);
        _reserveExit(PRINCIPAL / 2);

        State memory afterCalls = _state();
        assertEq(afterCalls.reserveShares, beforeCalls.reserveShares, "reserve vault shares unchanged");
        assertEq(afterCalls.totalSupply, beforeCalls.totalSupply, "supply unchanged");
        assertEq(afterCalls.principal, beforeCalls.principal, "principal unchanged");
        assertEq(afterCalls.reserveUnderlying, beforeCalls.reserveUnderlying, "reserve vault underlying unchanged");
        assertEq(afterCalls.totalAssets, beforeCalls.totalAssets, "total assets unchanged");
    }

    function _state() internal view returns (State memory) {
        return
            State({
                reserveShares: _vault.balanceOf(address(_reserve)),
                totalSupply: _vault.totalSupply(),
                principal: _principal(),
                reserveUnderlying: _usdc.balanceOf(address(_reserve)),
                totalAssets: _vault.totalAssets()
            });
    }

    function _principal() internal view returns (uint256) {
        ReadResult memory result = _reserve.read(
            address(_supplyFuse),
            abi.encodeCall(ReserveVaultSupplyFuse.getPrincipal, (address(_vault)))
        );
        return abi.decode(result.data, (uint256));
    }

    function _preview() internal view returns (IReserveVaultSettlementPreHook.SettlementPreview memory) {
        ReadResult memory result = _vault.read(
            _wrapper,
            abi.encodeCall(IReserveVaultSettlementPreHook.previewSettlement, ())
        );
        return abi.decode(result.data, (IReserveVaultSettlementPreHook.SettlementPreview));
    }

    function _findSettledEvent(Vm.Log[] memory logs_) internal view returns (uint256 found, bytes memory data) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(_vault) &&
                logs_[i].topics[0] == IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled.selector
            ) {
                ++found;
                data = logs_[i].data;
            }
        }
    }

    function _isActionPending() internal view returns (bool) {
        ReadResult memory result = _vault.read(
            address(_pendingReader),
            abi.encodeCall(HyperCorePendingReader.isActionPending, ())
        );
        return abi.decode(result.data, (bool));
    }

    function _deposit(uint256 assets_) internal returns (uint256) {
        vm.prank(_secondUser);
        return _vault.deposit(assets_, _secondUser);
    }

    function _halveMarkAndOracle() internal {
        CoreSimulatorLib.setMarkPx(HYPE_PERP, MARK_HALVED);
        CoreSimulatorLib.setOraclePx(HYPE_PERP, MARK_HALVED);
    }

    /// @dev Activates the Core account, funds perp margin and opens a long of 1000 HYPE through the real action fuses
    function _openLong() internal {
        _execute(
            _vault,
            address(_depositFuse),
            abi.encodeCall(HyperCoreDepositFuse.enter, (HyperCoreDepositFuseEnterData(USDC_TOKEN, 100_000e6)))
        );
        _settle(2);
        _refreshAndTotalAssets();
        _execute(
            _vault,
            address(_marginFuse),
            abi.encodeCall(HyperCoreMarginFuse.enter, (HyperCoreMarginFuseEnterData(50_000e6, true)))
        );
        _settle(2);
        _refreshAndTotalAssets();
        CoreSimulatorLib.forcePerpLeverage(address(_vault), HYPE_PERP, 1);
        CoreSimulatorLib.setMarkPx(HYPE_PERP, MARK_START);
        CoreSimulatorLib.setOraclePx(HYPE_PERP, MARK_START);

        _execute(
            _vault,
            address(_orderFuse),
            abi.encodeCall(
                HyperCoreOrderFuse.enter,
                (HyperCoreOrderFuseEnterData(HYPE_PERP, true, 45e8, LONG_SIZE, false, HyperCoreLib.TIF_IOC, CLOID_1))
            )
        );
        _settle(10);
        _refreshAndTotalAssets();
    }

    function _reserveEnter(uint256 amount_) internal {
        _execute(
            _reserve,
            address(_supplyFuse),
            abi.encodeCall(ReserveVaultSupplyFuse.enter, (ReserveVaultSupplyFuseEnterData(address(_vault), amount_)))
        );
    }

    function _reserveExit(uint256 amount_) internal {
        _execute(
            _reserve,
            address(_supplyFuse),
            abi.encodeCall(ReserveVaultSupplyFuse.exit, (ReserveVaultSupplyFuseExitData(address(_vault), amount_)))
        );
    }

    /// @dev Runs one fuse action as the alpha of `vault_` (this contract holds the alpha role on both vaults)
    function _execute(PlasmaVault vault_, address fuse_, bytes memory data_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(fuse_, data_);
        vault_.execute(actions);
    }

    function _flowSelectors() internal pure returns (bytes4[] memory selectors) {
        selectors = new bytes4[](6);
        selectors[0] = PlasmaVault.deposit.selector;
        selectors[1] = PlasmaVault.depositWithPermit.selector;
        selectors[2] = PlasmaVault.mint.selector;
        selectors[3] = PlasmaVault.withdraw.selector;
        selectors[4] = PlasmaVault.redeem.selector;
        selectors[5] = PlasmaVault.redeemFromRequest.selector;
    }

    /// @dev Sets `hook_` on the six share-priced selectors of the member vault in one call
    function _setFlowHooks(address hook_) internal {
        bytes4[] memory selectors = _flowSelectors();
        address[] memory implementations = new address[](selectors.length);
        bytes32[][] memory substrates = new bytes32[][](selectors.length);
        for (uint256 i; i < selectors.length; ++i) {
            implementations[i] = hook_;
            substrates[i] = new bytes32[](0);
        }
        vm.prank(_atomist);
        PlasmaVaultGovernance(address(_vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _toSubstrates(address[] memory addresses_) internal pure returns (bytes32[] memory substrates) {
        substrates = new bytes32[](addresses_.length);
        for (uint256 i; i < addresses_.length; ++i) {
            substrates[i] = PlasmaVaultConfigLib.addressToBytes32(addresses_[i]);
        }
    }

    /// @dev The reserve vault: a second factory clone with the supply fuse, the balance fuse and the member vault as the
    ///      only substrate of market 61. This contract is its alpha; the investor is whitelisted.
    function _deployReserveVault() internal {
        FusionFactoryLogicLib.FusionInstance memory instance = _fusionFactory.clone(
            "Reserve Vault",
            "rvUSDC",
            address(_usdc),
            0,
            _owner,
            0
        );
        _reserve = PlasmaVault(instance.plasmaVault);
        IporFusionAccessManager reserveAccessManager = IporFusionAccessManager(instance.accessManager);

        vm.prank(_owner);
        reserveAccessManager.grantRole(Roles.ATOMIST_ROLE, _atomist, 0);
        vm.startPrank(_atomist);
        reserveAccessManager.grantRole(Roles.FUSE_MANAGER_ROLE, _fuseManager, 0);
        reserveAccessManager.grantRole(Roles.ALPHA_ROLE, address(this), 0);
        reserveAccessManager.grantRole(Roles.PRICE_ORACLE_MIDDLEWARE_MANAGER_ROLE, _atomist, 0);
        reserveAccessManager.grantRole(Roles.WHITELIST_ROLE, _investor, 0);
        vm.stopPrank();

        MockEffectSettlementChainlinkFeed usdcFeed = new MockEffectSettlementChainlinkFeed(1e8, 8);
        address[] memory assets = new address[](1);
        assets[0] = address(_usdc);
        address[] memory sources = new address[](1);
        sources[0] = address(usdcFeed);
        vm.prank(_atomist);
        PriceOracleMiddlewareManager(instance.priceManager).setAssetsPriceSources(assets, sources);

        _supplyFuse = new ReserveVaultSupplyFuse(IporFusionMarkets.RESERVE_VAULT);
        _reserveBalanceFuse = new ReserveVaultBalanceFuse(IporFusionMarkets.RESERVE_VAULT);
        address[] memory fuses = new address[](1);
        fuses[0] = address(_supplyFuse);
        address[] memory members = new address[](1);
        members[0] = address(_vault);
        vm.startPrank(_fuseManager);
        PlasmaVaultGovernance(address(_reserve)).addFuses(fuses);
        PlasmaVaultGovernance(address(_reserve)).addBalanceFuse(
            IporFusionMarkets.RESERVE_VAULT,
            address(_reserveBalanceFuse)
        );
        PlasmaVaultGovernance(address(_reserve)).grantMarketSubstrates(
            IporFusionMarkets.RESERVE_VAULT,
            _toSubstrates(members)
        );
        vm.stopPrank();
    }
}

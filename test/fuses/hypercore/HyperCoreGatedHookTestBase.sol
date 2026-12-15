// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";

import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {WithdrawManager} from "../../../contracts/managers/withdraw/WithdrawManager.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";

import {HyperCoreDepositFuse} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreOrderFuse,
    HyperCoreOrderFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {HyperCoreBalanceFuse} from "../../../contracts/fuses/hypercore/HyperCoreBalanceFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingActionPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingActionPreHook.sol";
import {HyperCoreCapitalFlowPreHookFactory} from "../../../contracts/factory/pre_hooks/HyperCoreCapitalFlowPreHookFactory.sol";

import {HyperCoreTestHelper, HyperCoreMockUsdc} from "./HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "./mocks/MockCoreWriter.sol";
import {MockCoreDepositWallet} from "./mocks/MockCoreDepositWallet.sol";
import {MockReferencePriceFeed} from "./mocks/MockReferencePriceFeed.sol";
import {NavJumpFloorFixture} from "./HyperCoreNavJumpFloorFixture.sol";

import {PlasmaVaultHelper} from "../../test_helpers/PlasmaVaultHelper.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @dev Fixed 1 USD (8-decimal) price for every asset; USDC is the only priced asset in these suites.
contract HyperCoreGatedHookFlatOracle is IPriceOracleMiddleware {
    function getAssetPrice(address) external pure returns (uint256 assetPrice, uint256 decimals) {
        return (1e8, 8);
    }

    function getAssetsPrices(
        address[] calldata assets_
    ) external pure returns (uint256[] memory assetPrices, uint256[] memory decimalsList) {
        assetPrices = new uint256[](assets_.length);
        decimalsList = new uint256[](assets_.length);
        for (uint256 i; i < assets_.length; ++i) {
            assetPrices[i] = 1e8;
            decimalsList[i] = 8;
        }
    }

    function getSourceOfAssetPrice(address) external pure returns (address) {
        return address(0);
    }

    function setAssetsPricesSources(address[] calldata, address[] calldata) external {}

    // solhint-disable-next-line func-name-mixedcase
    function QUOTE_CURRENCY() external pure returns (address) {
        return address(0x0000000000000000000000000000000000000348);
    }

    // solhint-disable-next-line func-name-mixedcase
    function QUOTE_CURRENCY_DECIMALS() external pure returns (uint256) {
        return 18;
    }
}

/// @title HyperCoreGatedHookTestBase
/// @notice Shared base for the flow tests of the HyperCore reference-price-gated capital-flow hooks (IL-9777).
///         Everything runs on the HyperCore precompile mocks (no vendored simulator): market 159 (HYPE perp,
///         `szDecimals` 2) with raw mark 687150 and raw Core oracle 687145, a settable `MockReferencePriceFeed`,
///         a `HyperCoreCapitalFlowPreHookFactory` behind an `ERC1967Proxy`, and complete vaults (market 55) whose six
///         share-priced selectors point at a hook created by the factory.
/// @dev Usage in a test contract: inherit, keep or extend `setUp()` (call `super.setUp()`), then
///      `GatedVault memory v = _deployGatedVault(HookVariant.Gated, 200, 1 hours);`. Several vaults can live in one
///      test (each has its own feed and hook). Chain id is 999, the time starts at `START_TIME`; every
///      `_deployGatedVault` advances the time by a few seconds (request/release of the `redeemFromRequest` flow), so
///      read `block.timestamp` instead of assuming `START_TIME` when setting `updatedAt`.
///      Reverts are asserted with `vm.expectRevert(bytes)`, which applies to the next external call; the flow
///      helpers therefore compute every argument before arming it (`_expectFlowRevert`).
abstract contract HyperCoreGatedHookTestBase is Test {
    /// @notice The two factory-created hook variants.
    enum HookVariant {
        Gated,
        FullRefreshGated
    }

    /// @notice The six share-priced vault flows that carry the capital-flow hook.
    enum Flow {
        Deposit,
        Mint,
        Withdraw,
        Redeem,
        RedeemFromRequest,
        DepositWithPermit
    }

    /// @notice Everything a test needs about one gated vault.
    struct GatedVault {
        PlasmaVault vault;
        IporFusionAccessManager accessManager;
        address withdrawManager;
        HyperCoreMockUsdc usdc;
        HyperCoreOrderFuse orderFuse;
        HyperCoreDepositFuse depositFuse;
        MockCoreDepositWallet depositWallet;
        MockReferencePriceFeed feed;
        address hook;
        HookVariant variant;
        uint256 maxDeviationBps;
        uint256 maxAge;
    }

    /// @dev Calldata of one flow call, computed before `vm.expectRevert` is armed.
    struct FlowCall {
        Flow flow;
        uint256 amount;
    }

    uint256 internal constant MARKET_ID = IporFusionMarkets.HYPERCORE;

    /// @dev Fixed start time of every test (set in `setUp`).
    uint256 internal constant START_TIME = 1_800_000_000;

    uint32 internal constant PERP_INDEX = 159;
    uint8 internal constant SZ_DECIMALS = 2;
    /// @dev Raw 0x806 mark and 0x807 oracle of market 159 (scale 10^(6 - szDecimals)): 68.7150 and 68.7145 USD.
    uint64 internal constant MARK_RAW = 687150;
    uint64 internal constant ORACLE_RAW = 687145;
    /// @dev The reference answer (8 decimals) that equals `MARK_RAW` after scaling to 18 decimals.
    int256 internal constant REFERENCE_ANSWER = 6_871_500_000;
    uint8 internal constant REFERENCE_DECIMALS = 8;

    uint256 internal constant DEFAULT_MAX_DEVIATION_BPS = 200;
    uint256 internal constant DEFAULT_MAX_AGE = 1 hours;

    /// @dev USDC (6 decimals) the vault user deposits at creation, before the hooks are wired.
    uint256 internal constant INITIAL_DEPOSIT = 1_000_000e6;
    /// @dev Asset amount moved by every flow helper.
    uint256 internal constant FLOW_ASSETS = 1_000e6;
    /// @dev Withdraw window configured on the vault's `WithdrawManager` (the released request stays valid this long).
    uint256 internal constant WITHDRAW_WINDOW = 1 days;
    /// @dev Position size (in 10^-szDecimals units) opened by `_openPosition` when a test passes it.
    int64 internal constant DEFAULT_SHORT_SZI = -1000;

    HyperCoreMockState internal core;
    MockCoreWriter internal coreWriter;
    HyperCoreCapitalFlowPreHookFactory internal factory;
    address internal factoryAdmin;
    address internal hookCreator;

    function setUp() public virtual {
        vm.chainId(999);
        vm.warp(START_TIME);

        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(100);
        coreWriter = HyperCoreTestHelper.etchCoreWriter(vm);

        core.setPerpAssetInfo(
            PERP_INDEX,
            HyperCoreMockState.PerpAssetInfo({
                coin: "HYPE",
                marginTableId: 1,
                szDecimals: SZ_DECIMALS,
                maxLeverage: 10,
                onlyIsolated: false
            })
        );
        _setMarkAndOracle(MARK_RAW, ORACLE_RAW);

        factoryAdmin = makeAddr("HOOK_FACTORY_ADMIN");
        hookCreator = makeAddr("HOOK_CREATOR");
        HyperCoreCapitalFlowPreHookFactory implementation = new HyperCoreCapitalFlowPreHookFactory();
        factory = HyperCoreCapitalFlowPreHookFactory(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(HyperCoreCapitalFlowPreHookFactory.initialize, (factoryAdmin))
                )
            )
        );
    }

    // ---------------------------------------------------------------------------------------------------------
    // Prices
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Sets the raw 0x806 mark and the raw 0x807 Core oracle of market 159 independently.
    function _setMarkAndOracle(uint64 markRaw_, uint64 oracleRaw_) internal {
        core.setMarkPx(PERP_INDEX, markRaw_);
        core.setOraclePx(PERP_INDEX, oracleRaw_);
    }

    /// @dev Moves the mark and the Core oracle together (oracle == mark), so the existing mark vs Core oracle band
    ///      (which runs before the new gate) never trips while a test moves the mark against the reference feed.
    function _moveMarkWithOracle(uint64 markRaw_) internal {
        _setMarkAndOracle(markRaw_, markRaw_);
    }

    /// @dev Raw mark that deviates from `REFERENCE_ANSWER` by `bps_` basis points, upwards (up_ = true) or downwards.
    ///      Exact only for bps_ values that divide the raw mark evenly (the base mark is 687150 = 100 bps * 6871.5).
    function _markAtDeviation(uint256 bps_, bool up_) internal pure returns (uint64) {
        uint256 delta = (uint256(MARK_RAW) * bps_) / 10_000;
        return uint64(up_ ? uint256(MARK_RAW) + delta : uint256(MARK_RAW) - delta);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Vault deployment
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Deploys a vault with a fresh `MockReferencePriceFeed` (8 decimals, `REFERENCE_ANSWER`, `updatedAt` now)
    ///      and a hook of `variant_` created by the factory with the given band and age.
    function _deployGatedVault(
        HookVariant variant_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) internal returns (GatedVault memory v) {
        MockReferencePriceFeed feed = new MockReferencePriceFeed(REFERENCE_DECIMALS, REFERENCE_ANSWER);
        return _deployGatedVaultWithFeed(variant_, maxDeviationBps_, maxAge_, feed);
    }

    /// @dev Same as `_deployGatedVault` with the default band (200 bps) and age (1 hour).
    function _deployGatedVault(HookVariant variant_) internal returns (GatedVault memory v) {
        return _deployGatedVault(variant_, DEFAULT_MAX_DEVIATION_BPS, DEFAULT_MAX_AGE);
    }

    /// @dev Deploys a vault around an existing feed (lets one feed back several vaults).
    function _deployGatedVaultWithFeed(
        HookVariant variant_,
        uint256 maxDeviationBps_,
        uint256 maxAge_,
        MockReferencePriceFeed feed_
    ) internal returns (GatedVault memory v) {
        v.variant = variant_;
        v.maxDeviationBps = maxDeviationBps_;
        v.maxAge = maxAge_;
        v.feed = feed_;

        _deployVaultCore(v);
        _addFusesAndSubstrates(v);

        _fundUser(v);
        // Fund the vault and file a released withdraw request before the gated hook is wired.
        vm.prank(TestAddresses.USER);
        v.vault.deposit(INITIAL_DEPOSIT, TestAddresses.USER);
        _requestAndRelease(v);

        v.hook = _createHook(variant_, maxDeviationBps_, maxAge_, address(feed_));
        _wireHooks(v, v.hook, new bytes32[](0));
        // The feed answer is stamped now, after the time moved in `_requestAndRelease`.
        feed_.setUpdatedAt(block.timestamp);
    }

    function _fundUser(GatedVault memory v) private {
        v.usdc.mint(TestAddresses.USER, INITIAL_DEPOSIT * 10);
        vm.prank(TestAddresses.USER);
        v.usdc.approve(address(v.vault), type(uint256).max);
    }

    function _deployVaultCore(GatedVault memory v) private {
        vm.startPrank(TestAddresses.ATOMIST);
        (PlasmaVault vault_, address withdrawManager_, HyperCoreMockUsdc usdc_, ) = HyperCoreTestHelper
            .deployVaultWithHyperCoreMarket(TestAddresses.ATOMIST);
        v.vault = vault_;
        v.withdrawManager = withdrawManager_;
        v.usdc = usdc_;
        v.accessManager = PlasmaVaultHelper.accessManagerOf(vault_);
        IporFusionAccessManagerHelper.setupInitRoles(
            v.accessManager,
            vault_,
            withdrawManager_,
            address(new RewardsClaimManager(address(v.accessManager), address(vault_)))
        );
        PlasmaVaultGovernance(address(vault_)).setPriceOracleMiddleware(address(new HyperCoreGatedHookFlatOracle()));
        WithdrawManager(withdrawManager_).updatePlasmaVaultAddress(address(vault_));
        WithdrawManager(withdrawManager_).updateWithdrawWindow(WITHDRAW_WINDOW);
        vm.stopPrank();
    }

    function _addFusesAndSubstrates(GatedVault memory v) private {
        v.depositFuse = new HyperCoreDepositFuse(MARKET_ID);
        v.orderFuse = new HyperCoreOrderFuse(MARKET_ID);
        HyperCoreBalanceFuse balanceFuse = new HyperCoreBalanceFuse(MARKET_ID);

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        address[] memory fuses = new address[](2);
        fuses[0] = address(v.depositFuse);
        fuses[1] = address(v.orderFuse);
        PlasmaVaultHelper.addFusesToVault(v.vault, fuses);
        PlasmaVaultHelper.addBalanceFusesToVault(v.vault, MARKET_ID, address(balanceFuse));
        vm.stopPrank();

        v.depositWallet = new MockCoreDepositWallet(address(v.usdc));
        core.setTokenInfo(
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.TokenInfo({
                name: "USDC",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(v.depositWallet),
                szDecimals: 8,
                weiDecimals: 8,
                evmExtraWeiDecimals: -2
            })
        );

        _grantSubstrates(v, 0);
    }

    /// @dev Replaces the market 55 substrate list: USDC spot token, send cap, destinations, the HYPE perp (asset 159)
    ///      and the required NAV jump floor. `maxMarkOracleBps_` != 0 also grants
    ///      `Config{MaxMarkOracleDeviationBps}` (default of the repo is 500 bps when it is absent).
    function _grantSubstrates(GatedVault memory v, uint240 maxMarkOracleBps_) internal {
        bytes32[] memory subs = new bytes32[](maxMarkOracleBps_ == 0 ? 6 : 7);
        subs[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, address(v.usdc));
        subs[1] = HyperCoreSubstrateLib.encodeSendCap(HyperCoreLib.USDC_TOKEN, type(uint128).max);
        subs[2] = HyperCoreSubstrateLib.encodeDestination(HyperCoreLib.systemAddress(HyperCoreLib.USDC_TOKEN));
        subs[3] = HyperCoreSubstrateLib.encodeDestination(address(v.vault));
        subs[4] = HyperCoreSubstrateLib.encodePerpMarket(PERP_INDEX, 1_000_000e6, false);
        subs[5] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.SpotSendBridgeEnabled, 1);
        if (maxMarkOracleBps_ != 0) {
            subs[6] = HyperCoreSubstrateLib.encodeConfig(
                HyperCoreSubstrateLib.ConfigKey.MaxMarkOracleDeviationBps,
                maxMarkOracleBps_
            );
        }
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addSubstratesToMarket(v.vault, MARKET_ID, NavJumpFloorFixture.withFloor(subs));
    }

    // ---------------------------------------------------------------------------------------------------------
    // Hooks
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Creates a hook through the factory proxy (permissionless; `hookCreator` is the creator).
    function _createHook(
        HookVariant variant_,
        uint256 maxDeviationBps_,
        uint256 maxAge_,
        address referenceFeed_
    ) internal returns (address hook) {
        vm.prank(hookCreator);
        if (variant_ == HookVariant.Gated) {
            hook = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, referenceFeed_, maxDeviationBps_, maxAge_);
        } else {
            hook = factory.createFullRefreshGatedPreHook(
                PERP_INDEX,
                SZ_DECIMALS,
                referenceFeed_,
                maxDeviationBps_,
                maxAge_
            );
        }
    }

    /// @dev Points the six flow selectors at `capitalFlowHook_` (with `excludedMarkets_` as the pre-hook substrates of
    ///      every flow selector, used by the full-refresh variant under the instance address) and
    ///      `execute` / `updateMarketsBalances` at `HyperCorePendingActionPreHook`.
    function _wireHooks(GatedVault memory v, address capitalFlowHook_, bytes32[] memory excludedMarkets_) internal {
        address pendingHook = address(new HyperCorePendingActionPreHook());

        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = PlasmaVault.execute.selector;
        selectors[1] = PlasmaVault.updateMarketsBalances.selector;
        selectors[2] = PlasmaVault.deposit.selector;
        selectors[3] = PlasmaVault.depositWithPermit.selector;
        selectors[4] = PlasmaVault.mint.selector;
        selectors[5] = PlasmaVault.withdraw.selector;
        selectors[6] = PlasmaVault.redeem.selector;
        selectors[7] = PlasmaVault.redeemFromRequest.selector;

        address[] memory implementations = new address[](8);
        implementations[0] = pendingHook;
        implementations[1] = pendingHook;
        bytes32[][] memory substrates = new bytes32[][](8);
        substrates[0] = new bytes32[](0);
        substrates[1] = new bytes32[](0);
        for (uint256 i = 2; i < 8; ++i) {
            implementations[i] = capitalFlowHook_;
            substrates[i] = excludedMarkets_;
        }

        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(v.vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    // ---------------------------------------------------------------------------------------------------------
    // Core account and positions
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Marks the vault as an existing Core account (no position, zero equity).
    function _activateCoreAccount(GatedVault memory v) internal {
        core.setCoreUserExists(address(v.vault), true);
    }

    /// @dev Gives the vault a Core account and a position on market 159 (negative `szi_` = short, in 10^-szDecimals).
    function _openPosition(GatedVault memory v, int64 szi_) internal {
        core.setCoreUserExists(address(v.vault), true);
        core.setPosition(
            address(v.vault),
            PERP_INDEX,
            HyperCoreMockState.Position({szi: szi_, entryNtl: 1e6, isolatedRawUsd: 0, leverage: 1, isIsolated: false})
        );
    }

    // ---------------------------------------------------------------------------------------------------------
    // Flows
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Files a `requestShares` for `FLOW_ASSETS` worth of shares by the user and lets ALPHA release exactly that
    ///      amount, so a later `redeemFromRequest` of `FLOW_ASSETS` worth of shares succeeds. Advances the time by 2 s
    ///      (the release timestamp must lie strictly between the request and now). Call it again after a successful
    ///      `RedeemFromRequest` flow consumed the request.
    function _requestAndRelease(GatedVault memory v) internal {
        uint256 shares = v.vault.convertToShares(FLOW_ASSETS);
        vm.prank(TestAddresses.USER);
        WithdrawManager(v.withdrawManager).requestShares(shares);
        vm.warp(block.timestamp + 2);
        vm.prank(TestAddresses.ALPHA);
        WithdrawManager(v.withdrawManager).releaseFunds(block.timestamp - 1, shares);
    }

    /// @dev Computes the amount of `flow_` (assets for deposit, withdraw and permit deposit; shares for mint, redeem
    ///      and redeemFromRequest), all worth `FLOW_ASSETS`.
    function _flowCall(GatedVault memory v, Flow flow_) internal view returns (FlowCall memory c) {
        c.flow = flow_;
        if (flow_ == Flow.Mint || flow_ == Flow.Redeem || flow_ == Flow.RedeemFromRequest) {
            c.amount = v.vault.convertToShares(FLOW_ASSETS);
        } else {
            c.amount = FLOW_ASSETS;
        }
    }

    /// @dev Runs `flow_` as `TestAddresses.USER` and returns the shares or assets the vault call returned.
    function _runFlow(GatedVault memory v, Flow flow_) internal returns (uint256 result) {
        FlowCall memory c = _flowCall(v, flow_);
        return _dispatchFlow(v, c);
    }

    /// @dev Expects the next `flow_` call to revert with exactly `revertData_` (selector and arguments).
    function _expectFlowRevert(GatedVault memory v, Flow flow_, bytes memory revertData_) internal {
        FlowCall memory c = _flowCall(v, flow_);
        vm.expectRevert(revertData_);
        _dispatchFlow(v, c);
    }

    /// @dev The single external call of a flow. It is the first external call after `vm.prank`, so it can be the
    ///      target of `vm.expectRevert`.
    function _dispatchFlow(GatedVault memory v, FlowCall memory c) private returns (uint256) {
        PlasmaVault vault = v.vault;
        vm.prank(TestAddresses.USER);
        if (c.flow == Flow.Deposit) {
            return vault.deposit(c.amount, TestAddresses.USER);
        } else if (c.flow == Flow.Mint) {
            return vault.mint(c.amount, TestAddresses.USER);
        } else if (c.flow == Flow.Withdraw) {
            return vault.withdraw(c.amount, TestAddresses.USER, TestAddresses.USER);
        } else if (c.flow == Flow.Redeem) {
            return vault.redeem(c.amount, TestAddresses.USER, TestAddresses.USER);
        } else if (c.flow == Flow.RedeemFromRequest) {
            return vault.redeemFromRequest(c.amount, TestAddresses.USER, TestAddresses.USER);
        }
        // DepositWithPermit: the mock USDC has no permit, so the call falls back to the standing allowance given by
        // `_deployGatedVault` (the existing-allowance path of PlasmaVault.depositWithPermit).
        return
            vault.depositWithPermit(c.amount, TestAddresses.USER, block.timestamp + 1 days, 0, bytes32(0), bytes32(0));
    }

    // ---------------------------------------------------------------------------------------------------------
    // Alpha actions
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Executes one `HyperCoreOrderFuse.enter` as ALPHA through the vault (`execute` hook: pending-action only).
    function _executeOrder(
        GatedVault memory v,
        uint32 asset_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint128 cloid_
    ) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: address(v.orderFuse),
            data: abi.encodeCall(
                HyperCoreOrderFuse.enter,
                (
                    HyperCoreOrderFuseEnterData({
                        asset: asset_,
                        isBuy: isBuy_,
                        limitPx: limitPx_,
                        sz: sz_,
                        reduceOnly: reduceOnly_,
                        tif: HyperCoreLib.TIF_IOC,
                        cloid: cloid_
                    })
                )
            )
        });
        vm.prank(TestAddresses.ALPHA);
        v.vault.execute(actions);
    }

    /// @dev Reduce-only IOC buy of 0.01 units of market 159 at a limit of 1.5x the base mark (a close of the short opened by
    ///      `_openPosition`), through `HyperCoreOrderFuse`.
    function _executeReduceOnlyOrder(GatedVault memory v, uint128 cloid_) internal {
        _executeOrder(v, PERP_INDEX, true, 10_307_250_000, 1e6, true, cloid_);
    }

    /// @dev `updateMarketsBalances([55])` as the atomist (the `updateMarketsBalances` hook: pending-action only).
    function _updateMarketsBalances(GatedVault memory v) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = MARKET_ID;
        vm.prank(TestAddresses.ATOMIST);
        v.vault.updateMarketsBalances(ids);
    }
}

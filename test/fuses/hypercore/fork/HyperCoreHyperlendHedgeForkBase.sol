// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {PlasmaVault} from "../../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../../contracts/managers/access/IporFusionAccessManager.sol";
import {PriceOracleMiddlewareManager} from "../../../../contracts/managers/price/PriceOracleMiddlewareManager.sol";
import {IPriceFeed} from "../../../../contracts/price_oracle/price_feed/IPriceFeed.sol";
import {HyperCorePerpMarkPriceFeed} from "../../../../contracts/price_oracle/price_feed/HyperCorePerpMarkPriceFeed.sol";
import {IporFusionMarkets} from "../../../../contracts/libraries/IporFusionMarkets.sol";
import {Roles} from "../../../../contracts/libraries/Roles.sol";
import {HyperCoreBalanceFuse} from "../../../../contracts/fuses/hypercore/HyperCoreBalanceFuse.sol";
import {HyperCoreLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingActionPreHook} from "../../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingActionPreHook.sol";
import {HyperCoreCapitalFlowPreHookFactory} from "../../../../contracts/factory/pre_hooks/HyperCoreCapitalFlowPreHookFactory.sol";
import {HyperlendForkTestBase} from "../../hyperlend/HyperlendForkTestBase.sol";
import {HyperlendForkConstants as C} from "../../hyperlend/HyperlendForkConstants.sol";
import {HyperCoreTestHelper} from "../HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../mocks/MockHyperCorePrecompiles.sol";

/// @dev Price source used by the negative control: returns a settable price (18 decimals) with a fresh timestamp.
///      It stands in for "the long is priced at the Core oracle price instead of the perp mark price".
contract HyperCoreHedgeControlPriceFeed is IPriceFeed {
    int256 public price;

    function setPrice(int256 price_) external {
        price = price_;
    }

    function decimals() external pure override returns (uint8) {
        return 18;
    }

    function latestRoundData() external view override returns (uint80, int256, uint256, uint256, uint80) {
        return (1, price, block.timestamp, block.timestamp, 1);
    }
}

/// @title HyperCoreHyperlendHedgeForkBase
/// @notice IL-9777 fork base of the hedged strategy vault: a USDC PlasmaVault that holds a long (WHYPE supplied on the
///         real Hyperlend pool, market 63, with a real USDC loan of 30% of the notional) and an equal short (HYPE perp 159 on HyperCore, market 55).
/// @dev Real on the fork: the Hyperlend pool and fuses, the Chainlink HYPE/USD aggregator, the fixed 1 USD feed, a real
///      `PriceOracleMiddlewareManager` that prices WHYPE with the new perp mark feed, and the `FullRefresh` gated
///      hook created by the factory behind a proxy. Mocked: the HyperCore read precompiles (they do not answer on
///      the archive RPC), the account state of the vault on Core (set from the identity
///      `accountValue = rawUsd + szi * markRaw`) and, when a price moves, the Chainlink answer (`vm.mockCall`).
///      The fork block comes from the concrete suite (`_forkBlock()`); no `vm.warp` or `vm.roll` is used.
///      Scale: 1,000 HYPE long, 1,000 HYPE short at 65.40 USD, Core margin of half the notional (the NAV jump
///      breaker of market 55 allows 50% of the stored value, a +-20% move of a leveraged short is about 40%).
abstract contract HyperCoreHyperlendHedgeForkBase is HyperlendForkTestBase {
    // ------------------------------------------------------------------ constants

    uint256 internal constant CORE_MARKET_ID = IporFusionMarkets.HYPERCORE;
    uint32 internal constant PERP_INDEX = 159;
    uint8 internal constant SZ_DECIMALS = 2;

    /// @dev Chainlink HYPE/USD aggregator on HyperEVM (8 decimals), the reference feed of the hook
    address internal constant CHAINLINK_HYPE_USD = 0xa5a72eF19F82A579431186402425593a559ed352;
    /// @dev Fixed 1 USD feed (8 decimals), the vault price source of USDC
    address internal constant FIXED_USD_FEED = 0x15794119c5D99Ed7997D1CE80DE8599e188547c5;

    /// @dev Hook configuration of the recipe: band 200 bp, answer age 25 h (Chainlink heartbeat 24 h)
    uint256 internal constant HOOK_MAX_DEVIATION_BPS = 200;
    uint256 internal constant HOOK_MAX_AGE = 25 hours;
    /// @dev Existing mark vs Core oracle band of market 55 (HyperCoreValuationLib), basis points
    uint256 internal constant CORE_MARK_ORACLE_BAND_BPS = 100;

    /// @dev Base HYPE price, raw HyperCore scale (price * 10^(6 - szDecimals)): 65.40 USD
    uint256 internal constant BASE_PRICE_RAW = 654_000;
    /// @dev Whole HYPE of the long and of the short
    uint256 internal constant HYPE_COUNT = 1_000;
    uint256 internal constant HYPE_WEI = HYPE_COUNT * 1e18;
    /// @dev Short size in the Core unit 10^-szDecimals (1,000 HYPE)
    int64 internal constant SHORT_SZI = -100_000;
    /// @dev USD6 value of one raw price unit times one szi unit: raw (1e-4 USD) * szi (1e-2 HYPE) = 1e-6 USD
    uint256 internal constant USD6_PER_HYPE_PER_RAW = 100;
    /// @dev Notional of the short at the base price (USD6) and its Core margin (half of it)
    uint256 internal constant NOTIONAL_USD6 = HYPE_COUNT * BASE_PRICE_RAW * USD6_PER_HYPE_PER_RAW;
    uint256 internal constant CORE_MARGIN_USD6 = NOTIONAL_USD6 / 2;
    /// @dev USDC borrowed on Hyperlend against the WHYPE: 30% of the long notional (USDC, 6 decimals)
    uint256 internal constant DEBT_USDC = (NOTIONAL_USD6 * 3) / 10;
    /// @dev Capital deposited into the vault (USDC, 6 decimals)
    uint256 internal constant VAULT_CAPITAL = 100_000e6;
    /// @dev Acceptance tolerance of the hedged value in underlying units (USDC, 6 decimals): 0.00001 USDC
    uint256 internal constant NAV_TOLERANCE = 10;

    address internal constant PRE_HOOKS_MANAGER = address(1313131);
    address internal constant PRICE_MANAGER = address(1414141);

    // ------------------------------------------------------------------ deployed state

    HyperCoreMockState internal core;
    PriceOracleMiddlewareManager internal priceManager;
    HyperCorePerpMarkPriceFeed internal markFeed;
    HyperCoreBalanceFuse internal coreBalanceFuse;
    HyperCoreCapitalFlowPreHookFactory internal hookFactory;
    HyperCorePendingActionPreHook internal pendingHook;
    /// @dev The `FullRefresh` gated hook wired by `setUp`
    address internal gatedHook;
    /// @dev Vault NAV after the hedge is opened, underlying units
    uint256 internal baseNav;

    // ------------------------------------------------------------------ setUp

    function setUp() public virtual override {
        super.setUp();
        _installCoreMocks();
        _installPriceManager();
        _configureCoreMarket();
        _deployHookAndWire();
        _openHedge();
    }

    // ------------------------------------------------------------------ setUp steps

    /// @dev HyperCore read precompiles are not served by the archive RPC at the fork blocks: etch the mocks
    function _installCoreMocks() internal {
        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(100);
        core.setPerpAssetInfo(
            PERP_INDEX,
            HyperCoreMockState.PerpAssetInfo({
                coin: "HYPE",
                marginTableId: 52,
                szDecimals: SZ_DECIMALS,
                maxLeverage: 10,
                onlyIsolated: false
            })
        );
        _setCorePrices(BASE_PRICE_RAW, BASE_PRICE_RAW);
    }

    /// @dev Real PriceOracleMiddlewareManager in front of the base middleware: WHYPE -> mark feed, USDC -> 1 USD feed
    function _installPriceManager() internal {
        priceManager = new PriceOracleMiddlewareManager(accessManager, address(oracle));
        markFeed = new HyperCorePerpMarkPriceFeed(PERP_INDEX, SZ_DECIMALS, C.USDC);

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = PriceOracleMiddlewareManager.setAssetsPriceSources.selector;
        vm.prank(ADMIN);
        IporFusionAccessManager(accessManager).setTargetFunctionRole(
            address(priceManager),
            selectors,
            Roles.PRICE_ORACLE_MIDDLEWARE_MANAGER_ROLE
        );
        vm.prank(ATOMIST);
        IporFusionAccessManager(accessManager).grantRole(Roles.PRICE_ORACLE_MIDDLEWARE_MANAGER_ROLE, PRICE_MANAGER, 0);

        require(FIXED_USD_FEED.code.length > 0, "fixed USD feed has no code");
        (, int256 fixedAnswer, , , ) = IPriceFeed(FIXED_USD_FEED).latestRoundData();
        require(fixedAnswer == 1e8 && IPriceFeed(FIXED_USD_FEED).decimals() == 8, "fixed USD feed is not 1 USD");

        _setPriceSources(address(markFeed));

        vm.prank(ATOMIST);
        PlasmaVaultGovernance(address(vault)).setPriceOracleMiddleware(address(priceManager));
    }

    /// @dev Registers the WHYPE source (`whypeSource_`) and the USDC source (the fixed 1 USD feed) in the manager
    function _setPriceSources(address whypeSource_) internal {
        address[] memory assets = new address[](2);
        assets[0] = C.WHYPE;
        assets[1] = C.USDC;
        address[] memory sources = new address[](2);
        sources[0] = whypeSource_;
        sources[1] = FIXED_USD_FEED;
        vm.prank(PRICE_MANAGER);
        priceManager.setAssetsPriceSources(assets, sources);
    }

    /// @dev Market 55 (balance fuse, substrates, band 100 bp) and the dependency graph 55 <-> 63 (63 also keeps 7)
    function _configureCoreMarket() internal {
        coreBalanceFuse = new HyperCoreBalanceFuse(CORE_MARKET_ID);

        bytes32[] memory substrates = new bytes32[](4);
        substrates[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, C.USDC);
        substrates[1] = HyperCoreSubstrateLib.encodePerpMarket(PERP_INDEX, 1_000_000e6, false);
        substrates[2] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxMarkOracleDeviationBps,
            uint240(CORE_MARK_ORACLE_BAND_BPS)
        );
        substrates[3] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.NavJumpFloorUsd6, 0);

        PlasmaVaultGovernance gov = PlasmaVaultGovernance(address(vault));
        vm.startPrank(FUSE_MANAGER);
        gov.addBalanceFuse(CORE_MARKET_ID, address(coreBalanceFuse));
        gov.grantMarketSubstrates(CORE_MARKET_ID, substrates);
        vm.stopPrank();

        _setGraph(true);
    }

    /// @dev `withCoreEdges_` true: 63 -> [7, 55] and 55 -> [63]; false: only the base edge 63 -> [7]
    function _setGraph(bool withCoreEdges_) internal {
        uint256[] memory marketIds = new uint256[](2);
        marketIds[0] = HYPERLEND_MARKET_ID;
        marketIds[1] = CORE_MARKET_ID;
        uint256[][] memory deps = new uint256[][](2);
        if (withCoreEdges_) {
            deps[0] = new uint256[](2);
            deps[0][0] = ERC20_MARKET_ID;
            deps[0][1] = CORE_MARKET_ID;
            deps[1] = new uint256[](1);
            deps[1][0] = HYPERLEND_MARKET_ID;
        } else {
            deps[0] = new uint256[](1);
            deps[0][0] = ERC20_MARKET_ID;
            deps[1] = new uint256[](0);
        }
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).updateDependencyBalanceGraphs(marketIds, deps);
    }

    /// @dev Creates the `FullRefresh` gated hook through the factory (behind a proxy) and wires it
    function _deployHookAndWire() internal {
        HyperCoreCapitalFlowPreHookFactory implementation = new HyperCoreCapitalFlowPreHookFactory();
        hookFactory = HyperCoreCapitalFlowPreHookFactory(
            address(
                new ERC1967Proxy(
                    address(implementation),
                    abi.encodeCall(HyperCoreCapitalFlowPreHookFactory.initialize, (OWNER))
                )
            )
        );
        pendingHook = new HyperCorePendingActionPreHook();
        gatedHook = hookFactory.createFullRefreshGatedPreHook(
            PERP_INDEX,
            SZ_DECIMALS,
            CHAINLINK_HYPE_USD,
            HOOK_MAX_DEVIATION_BPS,
            HOOK_MAX_AGE
        );

        vm.prank(OWNER);
        IporFusionAccessManager(accessManager).grantRole(Roles.PRE_HOOKS_MANAGER_ROLE, PRE_HOOKS_MANAGER, 0);
        _wireCapitalFlowHook(gatedHook);
    }

    /// @notice Points the six share-priced selectors at `hook_` and `execute` / `updateMarketsBalances` at the pending
    ///         action hook, in one call (empty exclusion lists). T14 uses it to switch the hook variant.
    function _wireCapitalFlowHook(address hook_) internal {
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
        implementations[0] = address(pendingHook);
        implementations[1] = address(pendingHook);
        for (uint256 i = 2; i < 8; ++i) {
            implementations[i] = hook_;
        }

        bytes32[][] memory substrates = new bytes32[][](8);
        for (uint256 i; i < 8; ++i) {
            substrates[i] = new bytes32[](0);
        }

        vm.prank(PRE_HOOKS_MANAGER);
        PlasmaVaultGovernance(address(vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    /// @dev Opens the hedge: capital deposited through the hook, the short on Core (state set by the test), the long on
    ///      Hyperlend. The purchase of WHYPE and the margin transfer to Core are modelled with `deal` so that the vault
    ///      value does not change; the supply itself goes through the real Hyperlend fuse.
    function _openHedge() internal {
        _depositUsdc(VAULT_CAPITAL);

        // Core: the vault has an account with the short and its margin
        core.setCoreUserExists(address(vault), true);
        core.setPosition(
            address(vault),
            PERP_INDEX,
            HyperCoreMockState.Position({
                szi: SHORT_SZI,
                entryNtl: uint64(NOTIONAL_USD6),
                isolatedRawUsd: 0,
                leverage: 2,
                isIsolated: false
            })
        );
        _setCorePrices(BASE_PRICE_RAW, BASE_PRICE_RAW);
        _setUsdcBalance(vault.totalAssets() - CORE_MARGIN_USD6);

        // Hyperlend: pay for the WHYPE at the mark price, supply it as collateral and borrow USDC against it through
        // the real borrow fuse (the LTV cap check reads the WHYPE mark price). The loan proceeds stay in the vault
        // wallet; the long notional equals the short notional, so the vault value is still the deposited capital.
        _setUsdcBalance(_usdcBalance() - NOTIONAL_USD6);
        _openWhypeCollateralUsdcDebt(HYPE_WEI, DEBT_USDC);

        baseNav = vault.totalAssets();
    }

    // ------------------------------------------------------------------ Core state and price helpers

    /// @notice Sets the Core mark and oracle prices (raw scale) and the account value of the vault from the identity
    ///         `accountValue = rawUsd + szi * markRaw`, where `rawUsd` is the margin plus the short sale proceeds
    function _setCorePrices(uint256 markRaw_, uint256 oracleRaw_) internal {
        core.setMarkPx(PERP_INDEX, uint64(markRaw_));
        core.setOraclePx(PERP_INDEX, uint64(oracleRaw_));
        int256 rawUsd = int256(CORE_MARGIN_USD6 + NOTIONAL_USD6);
        int256 accountValue = rawUsd + int256(SHORT_SZI) * int256(markRaw_);
        core.setAccountMarginSummary(
            0,
            address(vault),
            HyperCoreMockState.AccountMarginSummary({
                accountValue: int64(accountValue),
                marginUsed: uint64(NOTIONAL_USD6 / 10),
                ntlPos: uint64(NOTIONAL_USD6),
                rawUsd: int64(rawUsd)
            })
        );
    }

    /// @notice Moves the reference price to `refRaw_` (raw scale) and the perp mark to `refRaw_` plus `premiumBps_`;
    ///         the Core oracle price follows the reference, so the existing mark vs oracle band sees the premium only
    function _setMarket(uint256 refRaw_, int256 premiumBps_) internal returns (uint256 markRaw_) {
        markRaw_ = (refRaw_ * uint256(int256(10_000) + premiumBps_)) / 10_000;
        _setCorePrices(markRaw_, refRaw_);
        _mockReference(refRaw_);
    }

    /// @notice Mocks the Chainlink aggregator answer (raw scale -> 8 decimals), fresh at the current block timestamp
    function _mockReference(uint256 refRaw_) internal {
        _mockReferenceRaw(int256(refRaw_ * 1e4), block.timestamp);
    }

    /// @notice Mocks an arbitrary Chainlink answer and update time (8 decimals)
    function _mockReferenceRaw(int256 answer_, uint256 updatedAt_) internal {
        vm.mockCall(
            CHAINLINK_HYPE_USD,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), answer_, updatedAt_, updatedAt_, uint80(1))
        );
    }

    /// @notice Refreshes market 63 as the markets updater; the graph pulls in market 55 (and 7)
    function _refreshHyperlend() internal {
        vm.prank(MARKETS_UPDATER);
        vault.updateMarketsBalances(_one(HYPERLEND_MARKET_ID));
    }

    function _one(uint256 marketId_) internal pure returns (uint256[] memory ids_) {
        ids_ = new uint256[](1);
        ids_[0] = marketId_;
    }

    function _usdcBalance() internal view returns (uint256) {
        return _balanceOf(C.USDC, address(vault));
    }

    function _balanceOf(address token_, address account_) internal view returns (uint256 balance_) {
        (bool ok, bytes memory data) = token_.staticcall(abi.encodeWithSignature("balanceOf(address)", account_));
        require(ok && data.length == 32, "balanceOf failed");
        balance_ = abi.decode(data, (uint256));
    }

    function _setUsdcBalance(uint256 amount_) internal {
        deal(C.USDC, address(vault), amount_);
    }

    /// @notice USDC value (6 decimals) of `hypeCount_` HYPE at the raw price `raw_`
    function _hypeValueUsd6(uint256 hypeCount_, uint256 raw_) internal pure returns (uint256) {
        return hypeCount_ * raw_ * USD6_PER_HYPE_PER_RAW;
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";

import {
    HyperCoreSpotOrderFuse,
    HyperCoreSpotOrderFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCoreMultiMarketOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
import {HyperCoreOrderFuseEnterData} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {HyperCoreBalanceFuse} from "../../../contracts/fuses/hypercore/HyperCoreBalanceFuse.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreSpotSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCoreHookWiringLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";

import {HyperCoreTestHelper, HyperCoreMockUsdc, HyperCoreMarkerOnlyCapitalFlowPreHook} from "./HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "./mocks/MockCoreWriter.sol";
import {MockCoreDepositWallet} from "./mocks/MockCoreDepositWallet.sol";
import {NavJumpFloorFixture} from "./HyperCoreNavJumpFloorFixture.sol";

import {PlasmaVaultHelper} from "../../test_helpers/PlasmaVaultHelper.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @title HyperCoreMockWhype
/// @notice Stand-in for WHYPE: only its address is used, as the vault oracle price key of the HYPE spot token.
contract HyperCoreMockWhype is ERC20 {
    constructor() ERC20("Mock WHYPE", "mWHYPE") {}
}

/// @title HyperCoreSpotOrderOracle
/// @notice Vault price oracle double for the spot order suites: one settable USD price per asset, with a zero-price
///         mode and a revert mode per asset and a global revert mode.
/// @dev An asset without a configured price answers `(0, 0)` only in zero mode; otherwise it must be configured, and
///      the test base configures USDC and WHYPE in `setUp`. `getAssetsPrices` mirrors `getAssetPrice`.
contract HyperCoreSpotOrderOracle is IPriceOracleMiddleware {
    /// @dev Thrown by an asset whose revert mode is on, or by every asset when the global revert mode is on.
    error HyperCoreSpotOrderOracleReverted(address asset);

    struct Quote {
        uint256 price;
        uint256 decimals;
        bool zero;
        bool reverts;
    }

    mapping(address asset => Quote quote) private _quotes;
    bool private _allRevert;

    /// @notice Sets the USD price of `asset_`; clears zero and revert modes of that asset.
    function setPrice(address asset_, uint256 price_, uint256 decimals_) external {
        _quotes[asset_] = Quote({price: price_, decimals: decimals_, zero: false, reverts: false});
    }

    /// @notice While on, `asset_` answers a zero price (the decimals stay as configured).
    function setZero(address asset_, bool enabled_) external {
        _quotes[asset_].zero = enabled_;
    }

    /// @notice While on, reading `asset_` reverts with `HyperCoreSpotOrderOracleReverted`.
    function setReverts(address asset_, bool enabled_) external {
        _quotes[asset_].reverts = enabled_;
    }

    /// @notice While on, reading any asset reverts.
    function setAllRevert(bool enabled_) external {
        _allRevert = enabled_;
    }

    function getAssetPrice(address asset_) public view returns (uint256 assetPrice, uint256 decimals) {
        Quote memory quote = _quotes[asset_];
        if (_allRevert || quote.reverts) {
            revert HyperCoreSpotOrderOracleReverted(asset_);
        }
        return (quote.zero ? 0 : quote.price, quote.decimals);
    }

    function getAssetsPrices(
        address[] calldata assets_
    ) external view returns (uint256[] memory assetPrices, uint256[] memory decimalsList) {
        assetPrices = new uint256[](assets_.length);
        decimalsList = new uint256[](assets_.length);
        for (uint256 i; i < assets_.length; ++i) {
            (assetPrices[i], decimalsList[i]) = getAssetPrice(assets_[i]);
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

/// @title HyperCoreSpotOrderTestBase
/// @notice Shared environment of the HyperCore spot order suites (mock level): chain id 999, the HyperCore mocks, a
///         real PlasmaVault in bare mode (no hook on `execute`; the six share-priced selectors wired to a marker-only
///         CapitalFlow hook), the balance fuse of market 55, the spot order fuse and the perp multi-market order fuse
///         (for the Core-block order counter shared by both).
/// @dev Default fixture, the one the HYPE/USDC pair 107 has on mainnet (`HyperCoreSpotRawFixtures`):
///      - Core: pair 107 = (base 150 HYPE, quote 0 USDC); HYPE `szDecimals` 2 (lot `1e6` in the 1e8 order scale),
///        `weiDecimals` 8; USDC `weiDecimals` 8; Core block `100`; the vault account exists.
///      - Oracle: WHYPE (the HYPE `SpotToken` evm asset) $40, USDC $1, both with 8 decimals, so the reference price is
///        `40e8` (1e8 scale).
///      - Grants: `SpotToken(0, USDC)`, `SpotToken(150, WHYPE)`, `SpotMarket(107, cap 1000 USD, 100 bps, window 60 s)`,
///        `SpotBalanceCap(150, 10000 USD)` and `NavJumpFloorUsd6 = 0`.
///      - Balances: none; fund with `_setUsdc` and `_setHype`.
///      Helper surface (all `internal`): `_grants` / `_grantsWithoutCap` / `_buildGrants` / `_applyGrants` /
///      `_applyDefaultGrants` for substrates, `_spotOrder` / `_spotOrderCalldata` / `_perpOrder` for orders,
///      `_expectedPayload`, `_setUsdc` / `_setHype` / `_setSpot` for Core balances, `_setHypePrice` /
///      `_setUsdcPrice` for the oracle, `_nextCoreBlock`, `_pending` / `_isPending` / `_lastOrderL1Block` for the
///      pending record, `_writerCallCount`, `_refresh` / `_marketAssetsUsd6`, `_wireCapitalFlow` / `_unwireFlow` /
///      `_wireFlowTo` / `_notWiredRevertData`, `_setTransferPendingRecord`.
abstract contract HyperCoreSpotOrderTestBase is Test {
    uint256 internal constant MARKET_ID = IporFusionMarkets.HYPERCORE;
    bytes32 internal constant PENDING_SLOT = 0xff3841d45e92b4b113213ebf16e5e18527d87d1b739008d460c4a8565edaf200;

    /// @dev Pre-hook implementations of the six share-priced selectors are stored at
    ///      `keccak256(abi.encode(bytes32(selector), PRE_HOOKS_SLOT))` (see `HyperCoreTestHelper.wireFlows`).
    bytes32 internal constant PRE_HOOKS_SLOT = HyperCoreTestHelper.PRE_HOOKS_SLOT;

    uint32 internal constant SPOT_INDEX = 107;
    uint32 internal constant SPOT_ASSET = 10107;
    uint64 internal constant HYPE_TOKEN = 150;
    uint64 internal constant USDC_TOKEN = 0;
    /// @dev HYPE `szDecimals` 2: one lot in the 1e8 order scale.
    uint64 internal constant HYPE_LOT = 1e6;
    uint8 internal constant TIF_IOC = 3;

    /// @dev Default grant values.
    uint88 internal constant DEFAULT_MAX_NOTIONAL_USD6 = 1_000e6;
    uint16 internal constant DEFAULT_BAND_BPS = 100;
    uint32 internal constant DEFAULT_WINDOW = 60;
    uint128 internal constant DEFAULT_CAP_USD6 = 10_000e6;

    /// @dev Default order: 5 HYPE at $40 (200 USD).
    uint64 internal constant PX_40 = 40e8;
    uint64 internal constant SZ_5 = 5e8;
    uint128 internal constant CLOID = 0xC0FFEE;

    /// @dev Substrate list description. `extra` words are appended last by `_buildGrants`.
    struct SpotGrants {
        bool usdcToken;
        bool baseToken;
        bool market;
        uint32 spotIndex;
        uint88 maxNotionalUsd6;
        uint16 bps;
        uint32 windowSeconds;
        bool cap;
        uint128 capUsd6;
        bool navFloor;
    }

    /// @dev The pending record fields the spot suites read (storage layout of `HyperCorePendingLib.PendingAction`).
    struct PendingRecord {
        uint64 pendingUntil;
        uint64 enqueuedL1Block;
        uint64 enqueuedEvmBlock;
        uint8 actionClass;
        uint24 actionId;
        bytes32 payloadHash;
        uint256 cachedValueWad;
        uint256 actionNonce;
        uint8 effectKind;
        uint64 lastOrderL1Block;
    }

    HyperCoreMockState internal core;
    MockCoreWriter internal coreWriter;
    PlasmaVault internal vault;
    HyperCoreMockUsdc internal usdc;
    HyperCoreMockWhype internal whype;
    IporFusionAccessManager internal accessManager;
    HyperCoreSpotOrderOracle internal oracle;
    MockCoreDepositWallet internal depositWallet;
    HyperCoreBalanceFuse internal balanceFuse;
    HyperCoreSpotOrderFuse internal spotFuse;
    HyperCoreMultiMarketOrderFuse internal perpFuse;

    function setUp() public virtual {
        vm.chainId(999);
        core = HyperCoreTestHelper.etchPrecompiles(vm);
        core.setL1BlockNumber(100);
        coreWriter = HyperCoreTestHelper.etchCoreWriter(vm);

        vm.startPrank(TestAddresses.ATOMIST);
        address withdrawManager;
        (vault, withdrawManager, usdc, ) = HyperCoreTestHelper.deployVaultWithHyperCoreMarket(TestAddresses.ATOMIST);
        accessManager = PlasmaVaultHelper.accessManagerOf(vault);
        IporFusionAccessManagerHelper.setupInitRoles(
            accessManager,
            vault,
            withdrawManager,
            address(new RewardsClaimManager(address(accessManager), address(vault)))
        );
        vm.stopPrank();

        whype = new HyperCoreMockWhype();
        oracle = new HyperCoreSpotOrderOracle();
        oracle.setPrice(address(whype), 40e8, 8);
        oracle.setPrice(address(usdc), 1e8, 8);
        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(vault)).setPriceOracleMiddleware(address(oracle));

        balanceFuse = new HyperCoreBalanceFuse(MARKET_ID);
        spotFuse = new HyperCoreSpotOrderFuse(MARKET_ID);
        perpFuse = new HyperCoreMultiMarketOrderFuse(MARKET_ID);

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        address[] memory fuses = new address[](2);
        fuses[0] = address(spotFuse);
        fuses[1] = address(perpFuse);
        PlasmaVaultHelper.addFusesToVault(vault, fuses);
        PlasmaVaultHelper.addBalanceFusesToVault(vault, MARKET_ID, address(balanceFuse));
        vm.stopPrank();

        depositWallet = new MockCoreDepositWallet(address(usdc));
        core.setTokenInfo(
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.TokenInfo({
                name: "USDC",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: address(depositWallet),
                szDecimals: 8,
                weiDecimals: 8,
                evmExtraWeiDecimals: -2
            })
        );
        // Native market 0 (BTC in the mock: szDecimals 5, lot 1000) for the perp leg of the Core-block counter tests.
        core.setMarkPx(0, 400);
        core.setOraclePx(0, 400);
        core.setCoreUserExists(address(vault), true);

        _applyDefaultGrants();
    }

    // ---------------------------------------------------------------------
    // Grants
    // ---------------------------------------------------------------------

    /// @notice The default grant description (see the contract NatSpec).
    function _grants() internal pure returns (SpotGrants memory) {
        return
            SpotGrants({
                usdcToken: true,
                baseToken: true,
                market: true,
                spotIndex: SPOT_INDEX,
                maxNotionalUsd6: DEFAULT_MAX_NOTIONAL_USD6,
                bps: DEFAULT_BAND_BPS,
                windowSeconds: DEFAULT_WINDOW,
                cap: true,
                capUsd6: DEFAULT_CAP_USD6,
                navFloor: true
            });
    }

    /// @notice The default grants without the base token balance cap (a sell-only fixture).
    function _grantsWithoutCap() internal pure returns (SpotGrants memory grants_) {
        grants_ = _grants();
        grants_.cap = false;
    }

    /// @notice Encodes `grants_` into a substrate list: `SpotToken(0, USDC)`, `SpotToken(150, WHYPE)`,
    ///         `SpotMarket`, `SpotBalanceCap(150)` and `NavJumpFloorUsd6 = 0` (each when switched on), then `extra_`.
    function _buildGrants(SpotGrants memory grants_, bytes32[] memory extra_) internal view returns (bytes32[] memory) {
        bytes32[] memory words = new bytes32[](5 + extra_.length);
        uint256 n;
        if (grants_.usdcToken) {
            words[n++] = HyperCoreSubstrateLib.encodeSpotToken(USDC_TOKEN, address(usdc));
        }
        if (grants_.baseToken) {
            words[n++] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_TOKEN, address(whype));
        }
        if (grants_.market) {
            words[n++] = HyperCoreSpotSubstrateLib.encodeSpotMarket(
                grants_.spotIndex,
                grants_.maxNotionalUsd6,
                grants_.bps,
                grants_.windowSeconds
            );
        }
        if (grants_.cap) {
            words[n++] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(HYPE_TOKEN, grants_.capUsd6);
        }
        if (grants_.navFloor) {
            words[n++] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.NavJumpFloorUsd6, 0);
        }
        for (uint256 i; i < extra_.length; ++i) {
            words[n++] = extra_[i];
        }
        bytes32[] memory out = new bytes32[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = words[i];
        }
        return out;
    }

    /// @notice Replaces the whole substrate list of market 55 with `_buildGrants(grants_, extra_)`.
    function _applyGrants(SpotGrants memory grants_, bytes32[] memory extra_) internal {
        bytes32[] memory words = _buildGrants(grants_, extra_);
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultHelper.addSubstratesToMarket(vault, MARKET_ID, words);
    }

    function _applyGrants(SpotGrants memory grants_) internal {
        _applyGrants(grants_, new bytes32[](0));
    }

    function _applyDefaultGrants() internal {
        _applyGrants(_grants());
    }

    /// @dev A single extra substrate word list helper for call sites.
    function _words(bytes32 a_) internal pure returns (bytes32[] memory words_) {
        words_ = new bytes32[](1);
        words_[0] = a_;
    }

    // ---------------------------------------------------------------------
    // Orders
    // ---------------------------------------------------------------------

    /// @notice ALPHA sends a spot order through `vault.execute` (a revert bubbles up unchanged).
    function _spotOrder(uint32 spotIndex_, bool isBuy_, uint64 limitPx_, uint64 sz_, uint128 cloid_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: address(spotFuse),
            data: _spotOrderCalldata(spotIndex_, isBuy_, limitPx_, sz_, cloid_)
        });
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    /// @notice The default order on pair 107 with the default `CLOID`.
    function _spotOrder(bool isBuy_, uint64 limitPx_, uint64 sz_) internal {
        _spotOrder(SPOT_INDEX, isBuy_, limitPx_, sz_, CLOID);
    }

    function _spotOrderCalldata(
        uint32 spotIndex_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        uint128 cloid_
    ) internal pure returns (bytes memory) {
        return
            abi.encodeCall(
                HyperCoreSpotOrderFuse.enter,
                (
                    HyperCoreSpotOrderFuseEnterData({
                        spotIndex: spotIndex_,
                        isBuy: isBuy_,
                        limitPx: limitPx_,
                        sz: sz_,
                        cloid: cloid_
                    })
                )
            );
    }

    /// @notice ALPHA sends a perp GTC order on native market 0 through the multi-market order fuse (grant it first
    ///         with `_perpGrantWord`).
    function _perpOrder(bool isBuy_, uint64 limitPx_, uint64 sz_, uint128 cloid_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: address(perpFuse),
            data: abi.encodeCall(
                HyperCoreMultiMarketOrderFuse.enter,
                (
                    HyperCoreOrderFuseEnterData({
                        asset: 0,
                        isBuy: isBuy_,
                        limitPx: limitPx_,
                        sz: sz_,
                        reduceOnly: false,
                        tif: 2,
                        cloid: cloid_
                    })
                )
            )
        });
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    /// @notice `PerpMarket` word of native market 0 (cap 1000 USD, not reduce-only) to append as an extra grant.
    function _perpGrantWord() internal pure returns (bytes32) {
        return HyperCoreSubstrateLib.encodePerpMarket(0, 1_000e6, false);
    }

    /// @notice The CoreWriter bytes of a spot order: `0x01 ++ 0x000001 ++ abi.encode(10000 + spotIndex, isBuy,
    ///         limitPx, sz, false, IOC, cloid)`.
    function _expectedPayload(
        uint32 spotIndex_,
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        uint128 cloid_
    ) internal pure returns (bytes memory) {
        return
            abi.encodePacked(
                bytes1(uint8(1)),
                bytes3(uint24(1)),
                abi.encode(uint32(10000) + spotIndex_, isBuy_, limitPx_, sz_, false, TIF_IOC, cloid_)
            );
    }

    // ---------------------------------------------------------------------
    // Core state and oracle
    // ---------------------------------------------------------------------

    /// @notice Sets the vault's Core spot balance of `token_` (Core wei) and its `hold`.
    function _setSpot(uint64 token_, uint64 total_, uint64 hold_) internal {
        core.setSpotBalance(
            address(vault),
            token_,
            HyperCoreMockState.SpotBalance({total: total_, hold: hold_, entryNtl: 0})
        );
    }

    function _setUsdc(uint64 totalWei_) internal {
        _setSpot(USDC_TOKEN, totalWei_, 0);
    }

    function _setHype(uint64 totalWei_) internal {
        _setSpot(HYPE_TOKEN, totalWei_, 0);
    }

    /// @notice Sets the oracle USD price of WHYPE (the HYPE price key) with 8 decimals.
    function _setHypePrice(uint256 price8_) internal {
        oracle.setPrice(address(whype), price8_, 8);
    }

    /// @notice Sets the oracle USD price of USDC (the USDC price key) with 8 decimals.
    function _setUsdcPrice(uint256 price8_) internal {
        oracle.setPrice(address(usdc), price8_, 8);
    }

    /// @notice Sets the oracle USD prices of WHYPE and USDC with their own decimals (the 8-decimal helpers above keep
    ///         every other suite on 8 decimals).
    function _setPricesWithDecimals(
        uint256 basePrice_,
        uint256 baseDecimals_,
        uint256 usdcPrice_,
        uint256 usdcDecimals_
    ) internal {
        oracle.setPrice(address(whype), basePrice_, baseDecimals_);
        oracle.setPrice(address(usdc), usdcPrice_, usdcDecimals_);
    }

    function _nextCoreBlock() internal {
        core.setL1BlockNumber(core.getL1BlockNumber() + 1);
    }

    // ---------------------------------------------------------------------
    // Pending record and market value
    // ---------------------------------------------------------------------

    /// @notice Reads the pending record from the vault's storage.
    function _pending() internal view returns (PendingRecord memory record_) {
        uint256 slot0 = uint256(vm.load(address(vault), PENDING_SLOT));
        record_.pendingUntil = uint64(slot0);
        record_.enqueuedL1Block = uint64(slot0 >> 64);
        record_.enqueuedEvmBlock = uint64(slot0 >> 128);
        record_.actionClass = uint8(slot0 >> 192);
        record_.actionId = uint24(uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 1))) >> 64);
        record_.payloadHash = vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 2));
        record_.cachedValueWad = uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 4)));
        record_.actionNonce = uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 5)));
        record_.effectKind = uint8(uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 6))));
        record_.lastOrderL1Block = _lastOrderL1Block();
    }

    /// @notice True when a record is present (class or deadline set); says nothing about whether it has settled.
    function _isPending() internal view returns (bool) {
        PendingRecord memory record = _pending();
        return record.pendingUntil != 0 || record.actionClass != 0;
    }

    /// @notice The persistent one-order-per-Core-block field (slot 9 of the pending struct).
    function _lastOrderL1Block() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 9))));
    }

    /// @notice Writes a Transfer record (pending for 100 s, no effect) straight into the vault's pending slot.
    function _setTransferPendingRecord() internal {
        vm.store(address(vault), PENDING_SLOT, bytes32(uint256(uint64(block.timestamp + 100)) | (uint256(1) << 192)));
    }

    function _writerCallCount() internal view returns (uint256) {
        return coreWriter.callCount();
    }

    /// @notice Refreshes market 55 (ATOMIST, bare mode: no hook on `updateMarketsBalances`).
    function _refresh() internal {
        uint256[] memory markets = new uint256[](1);
        markets[0] = MARKET_ID;
        vm.prank(TestAddresses.ATOMIST);
        vault.updateMarketsBalances(markets);
    }

    /// @notice Refreshes market 55 and returns its stored value in underlying units (USDC, 6 decimals).
    function _marketAssetsUsd6() internal returns (uint256) {
        _refresh();
        return vault.totalAssetsInMarket(MARKET_ID);
    }

    // ---------------------------------------------------------------------
    // Capital flow wiring
    // ---------------------------------------------------------------------

    function _flowSelectors() internal pure returns (bytes4[6] memory) {
        return
            [
                PlasmaVault.deposit.selector,
                PlasmaVault.depositWithPermit.selector,
                PlasmaVault.mint.selector,
                PlasmaVault.withdraw.selector,
                PlasmaVault.redeem.selector,
                PlasmaVault.redeemFromRequest.selector
            ];
    }

    /// @notice Points all six share-priced selectors at one fresh marker-only CapitalFlow hook (the wired state).
    function _wireCapitalFlow() internal {
        HyperCoreTestHelper.wireFlows(address(vault), address(new HyperCoreMarkerOnlyCapitalFlowPreHook()));
    }

    /// @notice Points one selector at `implementation_` (a different hook, a non-hook, or `address(0)`).
    function _wireFlowTo(bytes4 selector_, address implementation_) internal {
        vm.store(
            address(vault),
            keccak256(abi.encode(bytes32(selector_), PRE_HOOKS_SLOT)),
            bytes32(uint256(uint160(implementation_)))
        );
    }

    /// @notice Removes the hook of one selector.
    function _unwireFlow(bytes4 selector_) internal {
        _wireFlowTo(selector_, address(0));
    }

    /// @notice Revert data of the wiring gate: `HyperCorePreHooksNotWired(selector, implementation)`.
    function _notWiredRevertData(bytes4 selector_, address implementation_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreHookWiringLib.HyperCorePreHooksNotWired.selector,
                selector_,
                implementation_
            );
    }
}

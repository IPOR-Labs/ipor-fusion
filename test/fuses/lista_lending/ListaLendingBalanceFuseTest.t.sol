// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {Id, MarketParams, Market} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "@morpho-org/morpho-blue/src/libraries/MarketParamsLib.sol";

import {ListaLendingBalanceFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBalanceFuse.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";

import {ListaLendingMoolahMock} from "./mocks/ListaLendingMoolahMock.sol";
import {ListaLendingRevertingIrmMock} from "./mocks/ListaLendingRevertingIrmMock.sol";
import {ListaLendingPriceOracleMiddlewareMock} from "./mocks/ListaLendingPriceOracleMiddlewareMock.sol";
import {ListaLendingDecimalsTokenMock} from "./mocks/ListaLendingDecimalsTokenMock.sol";
import {ListaLendingBalanceFuseHarness} from "./mocks/ListaLendingBalanceFuseHarness.sol";

/// @title ListaLendingBalanceFuseTest
/// @notice Mock-based unit and fuzz tests of ListaLendingBalanceFuse (IL-9834 T09, K8, DA-04, DA-06, DA-11).
/// @dev Every valuation runs the real fuse code by delegatecall from ListaLendingBalanceFuseHarness, which keeps the
///      market substrates and the price oracle middleware in its own storage (it stands in for the Plasma Vault).
///      Expected values are hard-coded or computed in the test with its own share math (OpenZeppelin `Math.mulDiv`),
///      never by calling the fuse. Prices use 8 decimals. Unless a test says otherwise, markets have no IRM
///      (`irm = address(0)`), so no interest accrues.
contract ListaLendingBalanceFuseTest is Test {
    using SafeCast for uint256;
    using MarketParamsLib for MarketParams;

    /// @dev Raw fuzz input of one market, bounded into the documented domain by `_boundCase`
    struct FuzzMarketInput {
        uint256 loanDecimalsSeed;
        uint256 collateralDecimalsSeed;
        uint256 loanPrice;
        uint256 collateralPrice;
        uint256 totalSupplyAssets;
        uint256 totalSupplyShares;
        uint256 totalBorrowAssets;
        uint256 totalBorrowShares;
        uint256 supplyShares;
        uint256 borrowShares;
        uint256 collateral;
        bool collateralGranted;
    }

    /// @dev A bounded market case of the fuzz domain
    struct MarketCase {
        uint8 loanDecimals;
        uint8 collateralDecimals;
        uint256 loanPrice;
        uint256 collateralPrice;
        uint256 totalSupplyAssets;
        uint256 totalSupplyShares;
        uint256 totalBorrowAssets;
        uint256 totalBorrowShares;
        uint256 supplyShares;
        uint256 borrowShares;
        uint256 collateral;
        bool collateralGranted;
    }

    /// @dev Market state for the liquidation computed with the Moolah formula
    struct LiquidationState {
        uint256 totalSupplyAssets;
        uint256 totalSupplyShares;
        uint256 totalBorrowAssets;
        uint256 totalBorrowShares;
        uint256 borrowShares;
        uint256 collateral;
        uint256 repaidShares;
        uint256 repaidAssets;
        uint256 badDebtAssets;
    }

    uint256 private constant MARKET_ID = IporFusionMarkets.LISTA_LENDING;
    uint256 private constant PRICE_DECIMALS = 8;
    uint256 private constant ONE_USD = 1e8;
    uint256 private constant WAD = 1e18;

    /// @dev Morpho Blue / Moolah share math constants (SharesMathLib)
    uint256 private constant VIRTUAL_SHARES = 1e6;
    uint256 private constant VIRTUAL_ASSETS = 1;

    /// @dev Moolah ConstantsLib
    uint256 private constant ORACLE_PRICE_SCALE = 1e36;
    uint256 private constant LIQUIDATION_CURSOR = 0.3e18;
    uint256 private constant MAX_LIQUIDATION_INCENTIVE_FACTOR = 1.15e18;

    uint256 private constant DEFAULT_LLTV = 0.86e18;

    /// @dev Fuzz domain: up to 1e12 whole tokens, prices up to 1e9 USD at 8 decimals
    uint256 private constant MAX_WHOLE_TOKENS = 1e12;
    uint256 private constant MAX_PRICE = 1e9 * 1e8;

    address private constant PROVIDER = address(0x00000000000000000000000000000000000000B1);

    ListaLendingMoolahMock private moolah;
    ListaLendingPriceOracleMiddlewareMock private middleware;
    ListaLendingRevertingIrmMock private revertingIrm;
    ListaLendingBalanceFuse private fuse;
    ListaLendingBalanceFuseHarness private harness;

    ListaLendingDecimalsTokenMock private usd1;
    ListaLendingDecimalsTokenMock private btcb;
    ListaLendingDecimalsTokenMock private usdt;
    ListaLendingDecimalsTokenMock private xaut;
    ListaLendingDecimalsTokenMock private oneDollarCollateral;
    ListaLendingDecimalsTokenMock private unpriced;

    uint160 private marketCount;

    function setUp() public {
        vm.warp(30 days);

        moolah = new ListaLendingMoolahMock();
        middleware = new ListaLendingPriceOracleMiddlewareMock();
        revertingIrm = new ListaLendingRevertingIrmMock();
        fuse = new ListaLendingBalanceFuse(MARKET_ID, address(moolah));
        harness = new ListaLendingBalanceFuseHarness(address(fuse));
        harness.setPriceOracleMiddleware(address(middleware));

        usd1 = new ListaLendingDecimalsTokenMock(18);
        btcb = new ListaLendingDecimalsTokenMock(18);
        usdt = new ListaLendingDecimalsTokenMock(6);
        xaut = new ListaLendingDecimalsTokenMock(6);
        oneDollarCollateral = new ListaLendingDecimalsTokenMock(18);
        unpriced = new ListaLendingDecimalsTokenMock(18);

        middleware.setAssetPrice(address(usd1), ONE_USD, PRICE_DECIMALS);
        middleware.setAssetPrice(address(btcb), 90_000 * ONE_USD, PRICE_DECIMALS);
        middleware.setAssetPrice(address(usdt), ONE_USD, PRICE_DECIMALS);
        middleware.setAssetPrice(address(xaut), 2_650 * ONE_USD, PRICE_DECIMALS);
        middleware.setAssetPrice(address(oneDollarCollateral), ONE_USD, PRICE_DECIMALS);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Per-market floor (K8)
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldValueOnlyHealthyMarketWhenOtherMarketIsUnderwater() public {
        // given: market A worth 90_000 - 30_000 = 60_000 USD, market B worth 9_000 - 10_000 = -1_000 USD
        Id healthy = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(healthy, 0, 30_000e18, 1e18);
        Id underwater = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(underwater, 0, 10_000e18, 0.1e18);
        _grant(_words3(Id.unwrap(healthy), Id.unwrap(underwater), _collateralWord(address(btcb))));

        // when
        uint256 balance = harness.balanceOf();

        // then: the underwater market contributes 0, its shortfall does not lower the healthy market
        assertEq(balance, 60_000e18, "only the healthy market is valued");
        int256 unflooredSum = int256(60_000e18) - int256(1_000e18);
        assertEq(unflooredSum, 59_000e18, "the floor matters in this scenario");
    }

    function testShouldReturnZeroWhenOnlyMarketIsUnderwater() public {
        // given: debt 10_000 USD against collateral worth 9_000 USD
        Id underwater = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(underwater, 0, 10_000e18, 0.1e18);
        _grant(_words2(Id.unwrap(underwater), _collateralWord(address(btcb))));

        // when
        uint256 balance = harness.balanceOf();

        // then: zero, no revert
        assertEq(balance, 0, "underwater market is worth zero");
    }

    function testShouldKeepValueOfHealthyConfiguration() public {
        // given: borrow market worth 60_000 USD and a supply-only market worth 5_000 USD
        Id borrowMarket = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(borrowMarket, 0, 30_000e18, 1e18);
        Id supplyMarket = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(supplyMarket, 5_000e18, 0, 0);
        _grant(_words3(Id.unwrap(borrowMarket), Id.unwrap(supplyMarket), _collateralWord(address(btcb))));

        // when
        uint256 balance = harness.balanceOf();

        // then: the floor changes nothing, the sum equals the unfloored sum
        assertEq(balance, 65_000e18, "healthy configuration keeps its value");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Rounding and conversion
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRoundSupplyDownOnOddValues() public {
        // given: odd market totals so that the supply shares do not convert to whole assets; USD1 at 1 USD with
        // 18 decimals, so the USD value equals the asset amount and the rounding of S is visible directly
        uint256 totalSupplyAssets = 1_000_000e18 + 7;
        uint256 totalSupplyShares = 999_999e24 + 3;
        uint256 supplyShares = 333_333e24 + 1;
        Id id = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setMarketTotals(id, totalSupplyAssets, totalSupplyShares, 0, 0, block.timestamp);
        moolah.setPosition(id, address(harness), supplyShares, 0, 0);
        _grant(_words1(Id.unwrap(id)));

        uint256 expectedDown = 333_333_333_333_333_333_333_335;
        assertEq(
            Math.mulDiv(supplyShares, totalSupplyAssets + VIRTUAL_ASSETS, totalSupplyShares + VIRTUAL_SHARES),
            expectedDown,
            "fixture: floor of the supply conversion"
        );
        assertEq(
            Math.mulDiv(
                supplyShares,
                totalSupplyAssets + VIRTUAL_ASSETS,
                totalSupplyShares + VIRTUAL_SHARES,
                Math.Rounding.Ceil
            ),
            expectedDown + 1,
            "fixture: the conversion is not exact"
        );

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, expectedDown, "supply rounded down");
    }

    function testShouldRoundDebtUpOnOddValues() public {
        // given: odd borrow totals so that the borrow shares do not convert to whole assets; the debt is backed by
        // 1_000_000 units of a 1 USD collateral with 18 decimals
        uint256 totalBorrowAssets = 500_000e18 + 11;
        uint256 totalBorrowShares = 499_999e24 + 5;
        uint256 borrowShares = 123_456e24 + 7;
        Id id = _createMarket(address(usd1), address(oneDollarCollateral), address(0), DEFAULT_LLTV);
        _setMarketTotals(id, 1_000_000e18, 1_000_000e24, totalBorrowAssets, totalBorrowShares, block.timestamp);
        moolah.setPosition(id, address(harness), 0, borrowShares.toUint128(), uint128(1_000_000e18));
        _grant(_words2(Id.unwrap(id), _collateralWord(address(oneDollarCollateral))));

        uint256 expectedDebtUp = 123_456_246_912_493_824_987_653;
        assertEq(
            Math.mulDiv(
                borrowShares,
                totalBorrowAssets + VIRTUAL_ASSETS,
                totalBorrowShares + VIRTUAL_SHARES,
                Math.Rounding.Ceil
            ),
            expectedDebtUp,
            "fixture: ceiling of the borrow conversion"
        );
        assertEq(
            Math.mulDiv(borrowShares, totalBorrowAssets + VIRTUAL_ASSETS, totalBorrowShares + VIRTUAL_SHARES),
            expectedDebtUp - 1,
            "fixture: the conversion is not exact"
        );

        // when
        uint256 balance = harness.balanceOf();

        // then: 1_000_000e18 - 123_456_246_912_493_824_987_653
        assertEq(balance, 876_543_753_087_506_175_012_347, "debt rounded up");
    }

    function testShouldConvertNetOfSupplyAndDebtOnce() public {
        // given: loan token price 1.23456789 USD, so every USD conversion of a non-round amount truncates
        middleware.setAssetPrice(address(usd1), 123_456_789, PRICE_DECIMALS);
        Id id = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _grant(_words1(Id.unwrap(id)));

        // case 1: S = 1000e18 + 1, D = 1 (exact share conversions); one conversion of S - D = 1000e18
        _setMarketTotals(id, 1_000e18 + 1, (1_000e18 + 1) * VIRTUAL_SHARES, 1, VIRTUAL_SHARES, block.timestamp);
        moolah.setPosition(id, address(harness), (1_000e18 + 1) * VIRTUAL_SHARES, uint128(VIRTUAL_SHARES), 0);

        uint256 balanceCase1 = harness.balanceOf();

        assertEq(balanceCase1, 1_234_567_890_000_000_000_000, "case 1: one conversion of S - D");
        // converting S down and D up separately would give one wei less
        assertEq(
            _usd(1_000e18 + 1, 123_456_789, 18) - Math.mulDiv(1, 123_456_789, 1e8, Math.Rounding.Ceil),
            balanceCase1 - 1,
            "case 1: differs from S down minus D up"
        );

        // case 2: S = 1000e18, D = 3; one conversion of S - D = 1000e18 - 3
        _setMarketTotals(id, 1_000e18, 1_000e18 * VIRTUAL_SHARES, 3, 3 * VIRTUAL_SHARES, block.timestamp);
        moolah.setPosition(id, address(harness), 1_000e18 * VIRTUAL_SHARES, uint128(3 * VIRTUAL_SHARES), 0);

        uint256 balanceCase2 = harness.balanceOf();

        assertEq(balanceCase2, 1_234_567_889_999_999_999_996, "case 2: one conversion of S - D");
        // converting S and D separately, both rounded down, would give one wei more
        assertEq(
            _usd(1_000e18, 123_456_789, 18) - _usd(3, 123_456_789, 18),
            balanceCase2 + 1,
            "case 2: differs from S down minus D down"
        );
    }

    function testShouldNotPriceZeroNet() public {
        // given: supply equals debt, the loan token has no price source
        Id id = _createMarket(address(unpriced), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 1_000e18, 0);
        _grant(_words1(Id.unwrap(id)));
        vm.expectCall(
            address(middleware),
            abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector, address(unpriced)),
            0
        );

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, 0, "zero net is not priced");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Skipped reads and skipped words (DA-06, DA-11)
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldNotReadCollateralPriceWhenCollateralWordNotGranted() public {
        // given: supply of 1_000 USD1 plus collateral of an unpriced token whose collateral word is not granted
        Id id = _createMarket(address(usd1), address(unpriced), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 0, 5e18);
        _grant(_words1(Id.unwrap(id)));
        vm.expectCall(
            address(middleware),
            abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector, address(unpriced)),
            0
        );

        // when
        uint256 balance = harness.balanceOf();

        // then: only the supply is valued
        assertEq(balance, 1_000e18, "collateral without its word is worth zero");
    }

    function testShouldRevertWhenGrantedCollateralPriceMissing() public {
        // given: the same position as above, now with the collateral word granted
        Id id = _createMarket(address(usd1), address(unpriced), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 0, 5e18);
        _grant(_words2(Id.unwrap(id), _collateralWord(address(unpriced))));

        // then
        vm.expectRevert(abi.encodeWithSelector(IPriceOracleMiddleware.UnsupportedAsset.selector));
        // when
        harness.balanceOf();
    }

    function testShouldNotReadPriceForEmptyPosition() public {
        // given: a granted market without a vault position; every price read and the market totals would revert
        Id id = _createMarket(address(unpriced), address(unpriced), address(revertingIrm), DEFAULT_LLTV);
        _grant(_words2(Id.unwrap(id), _collateralWord(address(unpriced))));
        middleware.setReverts(true);
        moolah.setMarketReverts(true);
        vm.expectCall(address(middleware), abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector), 0);
        vm.expectCall(address(moolah), abi.encodeWithSelector(ListaLendingMoolahMock.idToMarketParams.selector), 0);
        vm.expectCall(address(moolah), abi.encodeWithSelector(ListaLendingMoolahMock.market.selector), 0);

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, 0, "empty position is worth zero without reads");
    }

    function testShouldSkipCollateralAndProviderWords() public {
        // given: a real market worth 1_000 USD; the collateral and provider words would be worth a lot if they were
        // read as market ids, because the mock holds a position under those ids
        Id id = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 0, 0);
        bytes32 collateralWord = _collateralWord(address(btcb));
        bytes32 providerWord = ListaLendingSubstrateLib.encodeProvider(PROVIDER);
        _mirrorMarketUnderWord(id, collateralWord);
        _mirrorMarketUnderWord(id, providerWord);
        _grant(_words3(collateralWord, providerWord, Id.unwrap(id)));
        vm.expectCall(
            address(moolah),
            abi.encodeWithSelector(ListaLendingMoolahMock.position.selector, collateralWord, address(harness)),
            0
        );
        vm.expectCall(
            address(moolah),
            abi.encodeWithSelector(ListaLendingMoolahMock.position.selector, providerWord, address(harness)),
            0
        );

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, 1_000e18, "collateral and provider words are not valued as markets");
    }

    function testShouldValueMirroredPositionWhenWordIsMarketWord() public {
        // given: twin of the test above: the same mirrored position under a word that IS a market word (type byte
        // 0x01 with non-zero bits 247..160), so the mirror setup is shown to be valued when the fuse reads it
        Id id = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 0, 0);
        bytes32 dirtyWord = _collateralWord(address(btcb)) | bytes32(uint256(1) << 200);
        assertTrue(ListaLendingSubstrateLib.isMarketWord(dirtyWord), "fixture: a dirty prefix is a market word");
        _mirrorMarketUnderWord(id, dirtyWord);
        _grant(_words1(dirtyWord));

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, 1_000e18, "a market word is valued");
    }

    function testShouldReturnZeroForEmptySubstrateList() public {
        // given: a position exists, but nothing is granted
        Id id = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 0, 0);
        vm.expectCall(address(moolah), abi.encodeWithSelector(ListaLendingMoolahMock.position.selector), 0);

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, 0, "empty substrate list is worth zero");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Missing prices
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRevertWhenLoanTokenPriceMissingForPosition() public {
        // given: supply of a loan token without a price source
        Id id = _createMarket(address(unpriced), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 0, 0);
        _grant(_words1(Id.unwrap(id)));

        // then
        vm.expectRevert(abi.encodeWithSelector(IPriceOracleMiddleware.UnsupportedAsset.selector));
        // when
        harness.balanceOf();
    }

    function testShouldRevertWhenMiddlewareRevertsForPosition() public {
        // given: a supply position and a failing middleware; there is no try/catch, the failure is loud
        Id id = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 0, 0);
        _grant(_words1(Id.unwrap(id)));
        middleware.setReverts(true);

        // then
        vm.expectRevert(
            abi.encodeWithSelector(
                ListaLendingPriceOracleMiddlewareMock.ListaLendingPriceOracleMiddlewareMockReverted.selector
            )
        );
        // when
        harness.balanceOf();
    }

    /// @dev C-012: the README and NatSpec promise `UnexpectedPriceResult` for a zero price of a valued token.
    function testShouldRevertWithUnexpectedPriceResultWhenLoanTokenPriceIsZero() public {
        // given: a deposit position of 1_000 USD1
        Id id = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(id, 1_000e18, 0, 0);
        _grant(_words1(Id.unwrap(id)));

        // control: with the price of 1 USD the valuation passes
        assertEq(harness.balanceOf(), 1_000e18, "fixture: the deposit is valued at 1 USD per USD1");

        // given: the price of the loan token drops to zero
        middleware.setAssetPrice(address(usd1), 0, PRICE_DECIMALS);

        // then
        vm.expectRevert(abi.encodeWithSelector(IPriceOracleMiddleware.UnexpectedPriceResult.selector));
        // when
        harness.balanceOf();
    }

    /// @dev C-012 twin: a zero price is read only when a position exists, an empty position never reads the price.
    function testShouldNotReadZeroPriceForEmptyPosition() public {
        // given: a granted market without a vault position and a zero loan token price
        Id id = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _grant(_words1(Id.unwrap(id)));
        middleware.setAssetPrice(address(usd1), 0, PRICE_DECIMALS);
        vm.expectCall(address(middleware), abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector), 0);

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, 0, "an empty position is worth zero and its price is not read");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Token decimals
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldValueSixDecimalTokens() public {
        // given: USDT (6) loan token at 1 USD and XAUt (6) collateral at 2_650 USD
        Id borrowMarket = _createMarket(address(usdt), address(xaut), address(0), DEFAULT_LLTV);
        _setSimpleMarket(borrowMarket, 0, 1_500_500_000, 2e6);
        Id supplyMarket = _createMarket(address(usdt), address(xaut), address(0), DEFAULT_LLTV);
        _setSimpleMarket(supplyMarket, 1_234_567_891, 0, 0);
        _grant(_words3(Id.unwrap(borrowMarket), Id.unwrap(supplyMarket), _collateralWord(address(xaut))));

        // when
        uint256 balance = harness.balanceOf();

        // then: (5_300 - 1_500.5) + 1_234.567891 USD
        assertEq(balance, 5_034_067_891_000_000_000_000, "6-decimal tokens");
    }

    function testShouldValueEighteenDecimalTokens() public {
        // given: USD1 (18) loan token at 0.9998 USD and BTCB (18) collateral at 91_234.56789012 USD
        middleware.setAssetPrice(address(usd1), 99_980_000, PRICE_DECIMALS);
        middleware.setAssetPrice(address(btcb), 9_123_456_789_012, PRICE_DECIMALS);
        Id borrowMarket = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(borrowMarket, 0, 20_000e18, 0.5e18);
        Id supplyMarket = _createMarket(address(usd1), address(btcb), address(0), DEFAULT_LLTV);
        _setSimpleMarket(supplyMarket, 1_000e18, 0, 0);
        _grant(_words3(Id.unwrap(borrowMarket), Id.unwrap(supplyMarket), _collateralWord(address(btcb))));

        // when
        uint256 balance = harness.balanceOf();

        // then: (45_617.28394506 - 19_996) + 999.8 USD
        assertEq(balance, 26_621_083_945_060_000_000_000, "18-decimal tokens");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Collateral-only positions do not read the market totals nor the IRM (DA-11)
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldValueCollateralOnlyPositionWithoutReadingMarketTotalsOrIrm() public {
        // given: a market whose totals and IRM both revert (debt in the market, last update a day ago), and a vault
        // position holding only approved collateral
        Id id = _createMarket(address(usd1), address(btcb), address(revertingIrm), DEFAULT_LLTV);
        _setMarketTotals(id, 1_000_000e18, 1_000_000e24, 500_000e18, 500_000e24, block.timestamp - 1 days);
        moolah.setPosition(id, address(harness), 0, 0, uint128(2e18));
        moolah.setMarketReverts(true);
        _grant(_words2(Id.unwrap(id), _collateralWord(address(btcb))));
        vm.expectCall(address(moolah), abi.encodeWithSelector(ListaLendingMoolahMock.market.selector), 0);
        vm.expectCall(
            address(revertingIrm),
            abi.encodeWithSelector(ListaLendingRevertingIrmMock.borrowRateView.selector),
            0
        );

        // when
        uint256 balance = harness.balanceOf();

        // then: 2 BTCB at 90_000 USD
        assertEq(balance, 180_000e18, "collateral-only position valued without market totals");
    }

    function testShouldValueDonatedUnapprovedCollateralAtZeroWithoutReads() public {
        // given: a donation of an unpriced token without a collateral word, in a market whose totals and IRM revert
        Id id = _createMarket(address(usd1), address(unpriced), address(revertingIrm), DEFAULT_LLTV);
        _setMarketTotals(id, 1_000_000e18, 1_000_000e24, 500_000e18, 500_000e24, block.timestamp - 1 days);
        moolah.setPosition(id, address(harness), 0, 0, uint128(7e18));
        moolah.setMarketReverts(true);
        _grant(_words1(Id.unwrap(id)));
        vm.expectCall(address(moolah), abi.encodeWithSelector(ListaLendingMoolahMock.market.selector), 0);
        vm.expectCall(address(middleware), abi.encodeWithSelector(IPriceOracleMiddleware.getAssetPrice.selector), 0);

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, 0, "unapproved donation is worth zero and blocks nothing");
    }

    function testShouldRevertWhenMarketTotalsRevertForSupplyPosition() public {
        // given: the collateral-only setup above plus one supply share, so the market totals are read
        Id id = _createMarket(address(usd1), address(btcb), address(revertingIrm), DEFAULT_LLTV);
        _setMarketTotals(id, 1_000_000e18, 1_000_000e24, 500_000e18, 500_000e24, block.timestamp - 1 days);
        moolah.setPosition(id, address(harness), 1, 0, uint128(2e18));
        moolah.setMarketReverts(true);
        _grant(_words2(Id.unwrap(id), _collateralWord(address(btcb))));

        // then
        vm.expectRevert(abi.encodeWithSelector(ListaLendingMoolahMock.ListaLendingMoolahMockMarketReverted.selector));
        // when
        harness.balanceOf();
    }

    function testShouldRevertWhenIrmRevertsForBorrowPosition() public {
        // given: readable market totals with debt, last update a day ago, an IRM that reverts and a vault with debt
        Id id = _createMarket(address(usd1), address(btcb), address(revertingIrm), DEFAULT_LLTV);
        _setMarketTotals(id, 1_000_000e18, 1_000_000e24, 500_000e18, 500_000e24, block.timestamp - 1 days);
        moolah.setPosition(id, address(harness), 0, uint128(1_000e24), uint128(2e18));
        _grant(_words2(Id.unwrap(id), _collateralWord(address(btcb))));

        // then
        vm.expectRevert(
            abi.encodeWithSelector(ListaLendingRevertingIrmMock.ListaLendingRevertingIrmMockReverted.selector)
        );
        // when
        harness.balanceOf();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Mixed market boundary (DA-04)
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice Documents the boundary of the plain floor: in a market where the vault both supplies and borrows, the
    ///         valuation (95 USD) is above what the vault keeps after a liquidation (about 93 USD), computed here with
    ///         the Moolah liquidation formula (LLTV 0.70, market supply 200, vault supply 100, vault debt 105,
    ///         collateral worth 100).
    function testShouldValueMixedMarketAboveWhatIsLeftAfterLiquidation() public {
        // given
        uint256 lltv = 0.7e18;
        Id id = _createMarket(address(usd1), address(oneDollarCollateral), address(0), lltv);
        LiquidationState memory state = LiquidationState({
            totalSupplyAssets: 200e18,
            totalSupplyShares: 200e18 * VIRTUAL_SHARES,
            totalBorrowAssets: 105e18,
            totalBorrowShares: 105e18 * VIRTUAL_SHARES,
            borrowShares: 105e18 * VIRTUAL_SHARES,
            collateral: 100e18,
            repaidShares: 0,
            repaidAssets: 0,
            badDebtAssets: 0
        });
        uint256 vaultSupplyShares = 100e18 * VIRTUAL_SHARES;
        _applyLiquidationState(id, state, vaultSupplyShares);
        _grant(_words2(Id.unwrap(id), _collateralWord(address(oneDollarCollateral))));

        // both tokens at 1 USD with 18 decimals: the Moolah oracle price is 1e36
        uint256 collateralPrice = ORACLE_PRICE_SCALE;
        uint256 maxBorrow = Math.mulDiv(Math.mulDiv(state.collateral, collateralPrice, ORACLE_PRICE_SCALE), lltv, WAD);
        assertLt(maxBorrow, 105e18, "fixture: the position is liquidatable");

        uint256 valueBefore = harness.balanceOf();
        assertEq(valueBefore, 95e18, "plain floor: 100 - 105 + 100");

        // when: a liquidator seizes the whole collateral (Moolah liquidate with seizedAssets = collateral)
        _liquidateWholeCollateral(state, collateralPrice, lltv);
        _applyLiquidationState(id, state, vaultSupplyShares);

        uint256 valueAfter = harness.balanceOf();

        // then
        assertApproxEqAbs(state.repaidAssets, 91e18, 1e3, "liquidation repays about 91");
        assertApproxEqAbs(state.badDebtAssets, 14e18, 1e3, "about 14 is written off");
        assertEq(state.borrowShares, 0, "no debt left");
        assertEq(
            valueAfter,
            Math.mulDiv(
                vaultSupplyShares,
                state.totalSupplyAssets + VIRTUAL_ASSETS,
                state.totalSupplyShares + VIRTUAL_SHARES
            ),
            "after the liquidation only the vault's share of the written-down supply is left"
        );
        assertApproxEqAbs(valueAfter, 93e18, 1e3, "about 93 is left");
        assertGt(valueBefore, valueAfter, "the plain floor overstates the mixed market against the liquidation");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Fuzz in the documented domain
    // ---------------------------------------------------------------------------------------------------------------

    /// @notice Domain: decimals from {6, 8, 18}, amounts up to 1e12 whole tokens, prices up to 1e9 USD at 8 decimals,
    ///         position shares not larger than the market shares, consistent market totals within uint128
    ///         (borrow assets not above supply assets, share price between 0.5e-6 and 2e-6 assets per share). In this
    ///         domain `balanceOf` does not revert, also with a negative net, and equals the sum of the floored values.
    function testFuzzShouldEqualSumOfFlooredMarketValues(
        FuzzMarketInput memory first_,
        FuzzMarketInput memory second_
    ) public {
        // given
        MarketCase memory first = _boundCase(first_, false);
        MarketCase memory second = _boundCase(second_, false);
        (Id firstId, address firstCollateral) = _applyCase(first);
        (Id secondId, address secondCollateral) = _applyCase(second);
        _grantCases(firstId, firstCollateral, first, secondId, secondCollateral, second);

        uint256 expected = _floor(_expectedSignedValue(first)) + _floor(_expectedSignedValue(second));

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, expected, "sum of max(0, market value)");
    }

    /// @notice The same domain with the second market forced underwater (debt, no supply, collateral hidden)
    function testFuzzShouldNotRevertWhenMarketIsUnderwater(
        FuzzMarketInput memory other_,
        FuzzMarketInput memory underwater_
    ) public {
        // given
        MarketCase memory other = _boundCase(other_, false);
        MarketCase memory underwater = _boundCase(underwater_, true);
        assertLt(_expectedSignedValue(underwater), 0, "fixture: negative net");
        (Id otherId, address otherCollateral) = _applyCase(other);
        (Id underwaterId, address underwaterCollateral) = _applyCase(underwater);
        _grantCases(otherId, otherCollateral, other, underwaterId, underwaterCollateral, underwater);

        // when
        uint256 balance = harness.balanceOf();

        // then
        assertEq(balance, _floor(_expectedSignedValue(other)), "the underwater market contributes zero");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers: markets and substrates
    // ---------------------------------------------------------------------------------------------------------------

    function _createMarket(
        address loanToken_,
        address collateralToken_,
        address irm_,
        uint256 lltv_
    ) private returns (Id id) {
        ++marketCount;
        MarketParams memory params = MarketParams({
            loanToken: loanToken_,
            collateralToken: collateralToken_,
            oracle: address(uint160(0x0A00000000) + marketCount),
            irm: irm_,
            lltv: lltv_
        });
        id = params.id();
        moolah.setMarketParams(id, params);
    }

    /// @dev Market with exact share conversions (1 asset = 1e6 shares): the vault's supply, debt and collateral equal
    ///      the given amounts; other lenders supply as much as the vault plus its debt
    function _setSimpleMarket(Id id_, uint256 vaultSupply_, uint256 vaultDebt_, uint256 vaultCollateral_) private {
        uint256 totalSupplyAssets = 2 * vaultSupply_ + vaultDebt_;
        _setMarketTotals(
            id_,
            totalSupplyAssets,
            totalSupplyAssets * VIRTUAL_SHARES,
            vaultDebt_,
            vaultDebt_ * VIRTUAL_SHARES,
            block.timestamp
        );
        moolah.setPosition(
            id_,
            address(harness),
            vaultSupply_ * VIRTUAL_SHARES,
            (vaultDebt_ * VIRTUAL_SHARES).toUint128(),
            vaultCollateral_.toUint128()
        );
    }

    function _setMarketTotals(
        Id id_,
        uint256 totalSupplyAssets_,
        uint256 totalSupplyShares_,
        uint256 totalBorrowAssets_,
        uint256 totalBorrowShares_,
        uint256 lastUpdate_
    ) private {
        Market memory market;
        market.totalSupplyAssets = totalSupplyAssets_.toUint128();
        market.totalSupplyShares = totalSupplyShares_.toUint128();
        market.totalBorrowAssets = totalBorrowAssets_.toUint128();
        market.totalBorrowShares = totalBorrowShares_.toUint128();
        market.lastUpdate = lastUpdate_.toUint128();
        moolah.setMarket(id_, market);
    }

    /// @dev Stores, under `word_` as a market id, the same params, totals and vault position as market `id_`
    function _mirrorMarketUnderWord(Id id_, bytes32 word_) private {
        Id mirror = Id.wrap(word_);
        moolah.setMarketParams(mirror, moolah.idToMarketParams(id_));
        moolah.setMarket(mirror, moolah.market(id_));
        // the fuse computes the totals key from the params, so the mirrored params resolve to `id_` totals
        moolah.setPosition(
            mirror,
            address(harness),
            moolah.position(id_, address(harness)).supplyShares,
            moolah.position(id_, address(harness)).borrowShares,
            moolah.position(id_, address(harness)).collateral
        );
    }

    function _grant(bytes32[] memory words_) private {
        harness.grantMarketSubstrates(MARKET_ID, words_);
    }

    function _collateralWord(address token_) private pure returns (bytes32) {
        return ListaLendingSubstrateLib.encodeCollateral(token_);
    }

    function _words1(bytes32 a_) private pure returns (bytes32[] memory words) {
        words = new bytes32[](1);
        words[0] = a_;
    }

    function _words2(bytes32 a_, bytes32 b_) private pure returns (bytes32[] memory words) {
        words = new bytes32[](2);
        words[0] = a_;
        words[1] = b_;
    }

    function _words3(bytes32 a_, bytes32 b_, bytes32 c_) private pure returns (bytes32[] memory words) {
        words = new bytes32[](3);
        words[0] = a_;
        words[1] = b_;
        words[2] = c_;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers: Moolah liquidation formula (Moolah.liquidate with seizedAssets = whole collateral)
    // ---------------------------------------------------------------------------------------------------------------

    function _liquidateWholeCollateral(
        LiquidationState memory s_,
        uint256 collateralPrice_,
        uint256 lltv_
    ) private pure {
        uint256 liquidationIncentiveFactor = Math.min(
            MAX_LIQUIDATION_INCENTIVE_FACTOR,
            Math.mulDiv(WAD, WAD, WAD - Math.mulDiv(LIQUIDATION_CURSOR, WAD - lltv_, WAD))
        );
        uint256 seizedAssets = s_.collateral;
        uint256 seizedAssetsQuoted = Math.mulDiv(
            seizedAssets,
            collateralPrice_,
            ORACLE_PRICE_SCALE,
            Math.Rounding.Ceil
        );
        uint256 repaidQuoted = Math.mulDiv(seizedAssetsQuoted, WAD, liquidationIncentiveFactor, Math.Rounding.Ceil);

        s_.repaidShares = _toSharesUp(repaidQuoted, s_.totalBorrowAssets, s_.totalBorrowShares);
        s_.repaidAssets = _toAssetsUp(s_.repaidShares, s_.totalBorrowAssets, s_.totalBorrowShares);
        s_.borrowShares -= s_.repaidShares;
        s_.totalBorrowShares -= s_.repaidShares;
        s_.totalBorrowAssets = s_.totalBorrowAssets > s_.repaidAssets ? s_.totalBorrowAssets - s_.repaidAssets : 0;
        s_.collateral -= seizedAssets;

        // the whole collateral is gone: the remaining debt is bad debt written off against the lenders
        uint256 badDebtShares = s_.borrowShares;
        s_.badDebtAssets = Math.min(
            s_.totalBorrowAssets,
            _toAssetsUp(badDebtShares, s_.totalBorrowAssets, s_.totalBorrowShares)
        );
        s_.totalBorrowAssets -= s_.badDebtAssets;
        s_.totalSupplyAssets -= s_.badDebtAssets;
        s_.totalBorrowShares -= badDebtShares;
        s_.borrowShares = 0;
    }

    function _applyLiquidationState(Id id_, LiquidationState memory s_, uint256 vaultSupplyShares_) private {
        _setMarketTotals(
            id_,
            s_.totalSupplyAssets,
            s_.totalSupplyShares,
            s_.totalBorrowAssets,
            s_.totalBorrowShares,
            block.timestamp
        );
        moolah.setPosition(
            id_,
            address(harness),
            vaultSupplyShares_,
            s_.borrowShares.toUint128(),
            s_.collateral.toUint128()
        );
    }

    function _toSharesUp(uint256 assets_, uint256 totalAssets_, uint256 totalShares_) private pure returns (uint256) {
        return Math.mulDiv(assets_, totalShares_ + VIRTUAL_SHARES, totalAssets_ + VIRTUAL_ASSETS, Math.Rounding.Ceil);
    }

    function _toAssetsUp(uint256 shares_, uint256 totalAssets_, uint256 totalShares_) private pure returns (uint256) {
        return Math.mulDiv(shares_, totalAssets_ + VIRTUAL_ASSETS, totalShares_ + VIRTUAL_SHARES, Math.Rounding.Ceil);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers: fuzz domain and the expected value computed in the test
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev With `forceUnderwater_` the market has at least one whole token of debt, the vault holds at least half of
    ///      the borrow shares, no supply and no approved collateral, so its USD net is strictly negative
    function _boundCase(FuzzMarketInput memory in_, bool forceUnderwater_) private pure returns (MarketCase memory c) {
        c.loanDecimals = _decimalsFromSeed(in_.loanDecimalsSeed);
        c.collateralDecimals = _decimalsFromSeed(in_.collateralDecimalsSeed);
        c.loanPrice = bound(in_.loanPrice, 1, MAX_PRICE);
        c.collateralPrice = bound(in_.collateralPrice, 1, MAX_PRICE);

        uint256 oneToken = 10 ** c.loanDecimals;
        c.totalSupplyAssets = bound(
            in_.totalSupplyAssets,
            forceUnderwater_ ? oneToken : 0,
            MAX_WHOLE_TOKENS * oneToken
        );
        c.totalSupplyShares = bound(
            in_.totalSupplyShares,
            (c.totalSupplyAssets * VIRTUAL_SHARES) / 2,
            c.totalSupplyAssets * VIRTUAL_SHARES * 2
        );
        c.totalBorrowAssets = bound(in_.totalBorrowAssets, forceUnderwater_ ? oneToken : 0, c.totalSupplyAssets);
        c.totalBorrowShares = bound(
            in_.totalBorrowShares,
            (c.totalBorrowAssets * VIRTUAL_SHARES) / 2,
            c.totalBorrowAssets * VIRTUAL_SHARES * 2
        );
        c.collateral = bound(in_.collateral, 0, MAX_WHOLE_TOKENS * 10 ** c.collateralDecimals);

        if (forceUnderwater_) {
            c.supplyShares = 0;
            c.borrowShares = bound(in_.borrowShares, c.totalBorrowShares / 2, c.totalBorrowShares);
            c.collateralGranted = false;
        } else {
            c.supplyShares = bound(in_.supplyShares, 0, c.totalSupplyShares);
            c.borrowShares = bound(in_.borrowShares, 0, c.totalBorrowShares);
            c.collateralGranted = in_.collateralGranted;
        }
    }

    function _decimalsFromSeed(uint256 seed_) private pure returns (uint8) {
        uint256 pick = seed_ % 3;
        if (pick == 0) {
            return 6;
        }
        if (pick == 1) {
            return 8;
        }
        return 18;
    }

    /// @dev Deploys fresh loan and collateral tokens for the case, prices them and writes the market and the position
    function _applyCase(MarketCase memory c_) private returns (Id id, address collateralToken) {
        ListaLendingDecimalsTokenMock loanToken = new ListaLendingDecimalsTokenMock(c_.loanDecimals);
        ListaLendingDecimalsTokenMock collateral = new ListaLendingDecimalsTokenMock(c_.collateralDecimals);
        collateralToken = address(collateral);
        middleware.setAssetPrice(address(loanToken), c_.loanPrice, PRICE_DECIMALS);
        middleware.setAssetPrice(collateralToken, c_.collateralPrice, PRICE_DECIMALS);

        id = _createMarket(address(loanToken), collateralToken, address(0), DEFAULT_LLTV);
        _setMarketTotals(
            id,
            c_.totalSupplyAssets,
            c_.totalSupplyShares,
            c_.totalBorrowAssets,
            c_.totalBorrowShares,
            block.timestamp
        );
        moolah.setPosition(
            id,
            address(harness),
            c_.supplyShares,
            c_.borrowShares.toUint128(),
            c_.collateral.toUint128()
        );
    }

    function _grantCases(
        Id firstId_,
        address firstCollateral_,
        MarketCase memory first_,
        Id secondId_,
        address secondCollateral_,
        MarketCase memory second_
    ) private {
        uint256 count = 2 + (first_.collateralGranted ? 1 : 0) + (second_.collateralGranted ? 1 : 0);
        bytes32[] memory words = new bytes32[](count);
        words[0] = Id.unwrap(firstId_);
        words[1] = Id.unwrap(secondId_);
        uint256 next = 2;
        if (first_.collateralGranted) {
            words[next] = _collateralWord(firstCollateral_);
            ++next;
        }
        if (second_.collateralGranted) {
            words[next] = _collateralWord(secondCollateral_);
        }
        _grant(words);
    }

    /// @dev Signed USD value of one market computed in the test: S rounded down, D rounded up, one conversion of
    ///      S - D, approved collateral added
    function _expectedSignedValue(MarketCase memory c_) private pure returns (int256 value) {
        if (c_.supplyShares != 0 || c_.borrowShares != 0) {
            uint256 supplyAssets = Math.mulDiv(
                c_.supplyShares,
                c_.totalSupplyAssets + VIRTUAL_ASSETS,
                c_.totalSupplyShares + VIRTUAL_SHARES
            );
            uint256 borrowAssets = Math.mulDiv(
                c_.borrowShares,
                c_.totalBorrowAssets + VIRTUAL_ASSETS,
                c_.totalBorrowShares + VIRTUAL_SHARES,
                Math.Rounding.Ceil
            );
            if (supplyAssets > borrowAssets) {
                value = int256(_usd(supplyAssets - borrowAssets, c_.loanPrice, c_.loanDecimals));
            } else if (borrowAssets > supplyAssets) {
                value = -int256(_usd(borrowAssets - supplyAssets, c_.loanPrice, c_.loanDecimals));
            }
        }
        if (c_.collateral != 0 && c_.collateralGranted) {
            value += int256(_usd(c_.collateral, c_.collateralPrice, c_.collateralDecimals));
        }
    }

    /// @dev USD value with 18 decimals of `amount_` (token decimals `decimals_`) at `price_` with 8 decimals
    function _usd(uint256 amount_, uint256 price_, uint256 decimals_) private pure returns (uint256) {
        uint256 combined = decimals_ + PRICE_DECIMALS;
        if (combined >= 18) {
            return (amount_ * price_) / 10 ** (combined - 18);
        }
        return amount_ * price_ * 10 ** (18 - combined);
    }

    function _floor(int256 value_) private pure returns (uint256) {
        return value_ > 0 ? uint256(value_) : 0;
    }
}

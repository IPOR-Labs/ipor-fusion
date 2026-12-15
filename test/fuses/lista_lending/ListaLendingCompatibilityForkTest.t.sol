// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IMorpho, MarketParams, Market, Position, Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "@morpho-org/morpho-blue/src/libraries/MarketParamsLib.sol";

import {IMoolah} from "../../../contracts/fuses/lista_lending/ext/IMoolah.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";

import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";
import {
    IMoolahTest,
    IListaOracleTest,
    IListaProviderTest,
    IChainlinkFeedTest,
    IMoolahFlashLoanReceiverTest,
    IERC20DecimalsTest
} from "./ListaLendingTestInterfaces.sol";

/// @dev Flash loan receiver that approves Moolah for exactly the borrowed amount and records what Moolah passed.
contract ListaLendingFlashLoanProbe is IMoolahFlashLoanReceiverTest {
    address public immutable MOOLAH_ADDRESS;
    address public caller;
    uint256 public receivedAssets;
    bytes public receivedData;
    uint256 public balanceInCallback;

    constructor(address moolah_) {
        MOOLAH_ADDRESS = moolah_;
    }

    function run(address token_, uint256 amount_, bytes calldata data_) external {
        IMorpho(MOOLAH_ADDRESS).flashLoan(token_, amount_, data_);
    }

    function onMoolahFlashLoan(uint256 assets_, bytes calldata data_) external override {
        caller = msg.sender;
        receivedAssets = assets_;
        receivedData = data_;
        (address token_, ) = abi.decode(data_, (address, uint256));
        balanceInCallback = IERC20(token_).balanceOf(address(this));
        IERC20(token_).approve(MOOLAH_ADDRESS, assets_);
    }
}

/// @title ListaLendingCompatibilityForkTest
/// @notice Proves on a BNB Chain fork that Moolah (Lista Lending) behaves as the Lista Lending fuse family assumes
///         (assumptions Z1-Z11 of IL-9834). Fork block offset 0, no `vm.warp`.
contract ListaLendingCompatibilityForkTest is Test {
    using MarketParamsLib for MarketParams;

    uint256 internal constant FORK_BLOCK_OFFSET = 0;

    IMorpho internal moolah = IMorpho(A.MOOLAH);

    function setUp() public {
        vm.createSelectFork(
            vm.envString("BSC_PROVIDER_URL"),
            vm.envOr("BSC_FORK_BLOCK_BASE", A.BLOCK_BASE) + FORK_BLOCK_OFFSET
        );
    }

    function _mp(bytes32 id_) internal view returns (MarketParams memory) {
        return moolah.idToMarketParams(Id.wrap(id_));
    }

    /// @dev Z1: Moolah has no extSloads(bytes32[]), so any code that reads positions through it must fail.
    function testZ1MoolahHasNoExtSloads() external view {
        bytes4 selector = bytes4(keccak256(abi.encodePacked("extSlo", "ads(bytes32[])")));
        bytes32[] memory slots = new bytes32[](1);
        (bool ok, ) = A.MOOLAH.staticcall(abi.encodeWithSelector(selector, slots));
        assertFalse(ok, "extSloads must revert on Moolah");

        // control: the same low-level path works for a function Moolah has
        (bool okPosition, bytes memory ret) = A.MOOLAH.staticcall(
            abi.encodeWithSelector(IMorpho.position.selector, Id.wrap(A.ID_BTCB_USD1), address(this))
        );
        assertTrue(okPosition, "control call to position must work");
        assertEq(ret.length, 96, "position returns three words");
    }

    /// @dev Z2: position, market and idToMarketParams decode to the Morpho types and the five ids are keccak of the params.
    function testZ2MorphoTypedGettersAndMarketIds() external view {
        bytes32[5] memory ids = [
            A.ID_BTCB_USD1,
            A.ID_XAUT_USD1,
            A.ID_SLISBNB_WBNB,
            A.ID_SLISBNB_WBNB_BROKER,
            A.ID_BNB_USD1
        ];
        address[5] memory loanTokens = [A.USD1, A.USD1, A.WBNB, A.WBNB, A.USD1];
        address[5] memory collateralTokens = [A.BTCB, A.XAUT, A.SLISBNB, A.SLISBNB, A.WBNB];
        uint256[5] memory lltvs = [uint256(0.7e18), 0.77e18, 0.965e18, 0.965e18, 0.7e18];

        for (uint256 i; i < 5; ++i) {
            MarketParams memory params = _mp(ids[i]);
            assertEq(Id.unwrap(params.id()), ids[i], "id equals keccak of the market params");
            assertEq(params.loanToken, loanTokens[i], "loan token");
            assertEq(params.collateralToken, collateralTokens[i], "collateral token");
            assertEq(params.lltv, lltvs[i], "lltv");
            assertTrue(params.irm != address(0), "irm is set");
            assertTrue(params.oracle != address(0), "oracle is set");

            Market memory m = moolah.market(Id.wrap(ids[i]));
            assertGt(m.lastUpdate, 0, "market is created");
            assertGt(uint256(m.totalSupplyAssets), 0, "market has supply");
            assertGt(uint256(m.totalSupplyShares), 0, "market has supply shares");

            Position memory p = moolah.position(Id.wrap(ids[i]), address(this));
            assertEq(p.supplyShares, 0, "empty position: supply shares");
            assertEq(uint256(p.borrowShares), 0, "empty position: borrow shares");
            assertEq(uint256(p.collateral), 0, "empty position: collateral");
        }
    }

    /// @dev Z3: providers and brokers of the markets used by the family.
    function testZ3ProvidersAndBrokers() external view {
        IMoolah core = IMoolah(A.MOOLAH);

        // plain markets: no provider, no broker
        assertEq(core.providers(Id.wrap(A.ID_BTCB_USD1), A.BTCB), address(0), "BTCB provider");
        assertEq(core.brokers(Id.wrap(A.ID_BTCB_USD1)), address(0), "BTCB broker");
        assertEq(core.providers(Id.wrap(A.ID_XAUT_USD1), A.XAUT), address(0), "XAUt provider");
        assertEq(core.brokers(Id.wrap(A.ID_XAUT_USD1)), address(0), "XAUt broker");

        // slisBNB -> WBNB (0x2bb6...c5ec): provider for slisBNB, no broker
        assertEq(core.providers(Id.wrap(A.ID_SLISBNB_WBNB), A.SLISBNB), A.SLISBNB_PROVIDER, "slisBNB provider");
        assertEq(core.brokers(Id.wrap(A.ID_SLISBNB_WBNB)), address(0), "slisBNB market has no broker");

        // slisBNB -> WBNB with a broker (0x2269...3cac)
        assertTrue(core.brokers(Id.wrap(A.ID_SLISBNB_WBNB_BROKER)) != address(0), "broker market has a broker");

        // BNB -> USD1: provider for WBNB collateral
        assertEq(core.providers(Id.wrap(A.ID_BNB_USD1), A.WBNB), A.BNB_PROVIDER, "WBNB provider");
        assertEq(core.brokers(Id.wrap(A.ID_BNB_USD1)), address(0), "BNB market has no broker");
    }

    /// @dev Z4: the providers handle the expected token and point at Moolah.
    function testZ4ProviderTokens() external view {
        assertEq(IListaProviderTest(A.SLISBNB_PROVIDER).TOKEN(), A.SLISBNB, "slisBNB provider token");
        assertEq(IListaProviderTest(A.SLISBNB_PROVIDER).MOOLAH(), A.MOOLAH, "slisBNB provider moolah");
        assertEq(IListaProviderTest(A.BNB_PROVIDER).TOKEN(), A.WBNB, "BNB provider token");
        assertEq(IListaProviderTest(A.BNB_PROVIDER).MOOLAH(), A.MOOLAH, "BNB provider moolah");
    }

    /// @dev Z5: the plain market BTCB -> USD1 serves the six Morpho Blue calls through IMorpho from a plain address.
    function testZ5PlainMarketBtcbUsd1FullLifecycle() external {
        MarketParams memory params = _mp(A.ID_BTCB_USD1);
        Id id = Id.wrap(A.ID_BTCB_USD1);

        deal(A.USD1, address(this), 100_000e18);
        deal(A.BTCB, address(this), 1e18);
        IERC20(A.USD1).approve(A.MOOLAH, type(uint256).max);
        IERC20(A.BTCB).approve(A.MOOLAH, type(uint256).max);

        // supply
        moolah.supply(params, 10_000e18, 0, address(this), "");
        Position memory p = moolah.position(id, address(this));
        assertGt(p.supplyShares, 0, "supply credited");

        // supplyCollateral
        moolah.supplyCollateral(params, 1e18, address(this), "");
        p = moolah.position(id, address(this));
        assertEq(uint256(p.collateral), 1e18, "collateral credited");

        // borrow
        uint256 usd1Before = IERC20(A.USD1).balanceOf(address(this));
        moolah.borrow(params, 1_000e18, 0, address(this), address(this));
        p = moolah.position(id, address(this));
        assertGt(uint256(p.borrowShares), 0, "debt recorded");
        assertEq(IERC20(A.USD1).balanceOf(address(this)) - usd1Before, 1_000e18, "borrowed assets received");

        // repay everything by shares
        moolah.repay(params, 0, uint256(p.borrowShares), address(this), "");
        p = moolah.position(id, address(this));
        assertEq(uint256(p.borrowShares), 0, "debt repaid");

        // withdrawCollateral
        uint256 btcbBefore = IERC20(A.BTCB).balanceOf(address(this));
        moolah.withdrawCollateral(params, 1e18, address(this), address(this));
        assertEq(IERC20(A.BTCB).balanceOf(address(this)) - btcbBefore, 1e18, "collateral returned");
        p = moolah.position(id, address(this));
        assertEq(uint256(p.collateral), 0, "collateral gone");

        // withdraw everything by shares
        moolah.withdraw(params, 0, p.supplyShares, address(this), address(this));
        p = moolah.position(id, address(this));
        assertEq(p.supplyShares, 0, "supply withdrawn");
    }

    /// @dev Z6: flashLoan calls onMoolahFlashLoan(uint256,bytes) on the caller and pulls exactly the borrowed amount back.
    function testZ6FlashLoanCallbackAndExactRepayment() external {
        assertEq(IMoolahFlashLoanReceiverTest.onMoolahFlashLoan.selector, bytes4(0x13a1a562), "callback selector");

        ListaLendingFlashLoanProbe probe = new ListaLendingFlashLoanProbe(A.MOOLAH);
        uint256 amount = 1_000e18;
        uint256 moolahBefore = IERC20(A.USD1).balanceOf(A.MOOLAH);
        bytes memory data = abi.encode(A.USD1, uint256(7));

        probe.run(A.USD1, amount, data);

        assertEq(probe.caller(), A.MOOLAH, "callback comes from Moolah");
        assertEq(probe.receivedAssets(), amount, "callback receives the borrowed amount");
        assertEq(probe.receivedData(), data, "callback receives the caller data");
        assertEq(probe.balanceInCallback(), amount, "receiver holds the loan inside the callback");
        assertEq(IERC20(A.USD1).balanceOf(address(probe)), 0, "exactly the loan was pulled back, no fee");
        assertEq(IERC20(A.USD1).balanceOf(A.MOOLAH), moolahBefore, "Moolah balance unchanged");
        assertEq(IERC20(A.USD1).allowance(address(probe), A.MOOLAH), 0, "allowance fully consumed");
    }

    /// @dev Z7: minimum loan of the USD1 markets is about 15 USD.
    function testZ7MinLoanAboutFifteenUsd() external view {
        uint256 btcbMarket = IMoolahTest(A.MOOLAH).minLoan(_mp(A.ID_BTCB_USD1));
        uint256 xautMarket = IMoolahTest(A.MOOLAH).minLoan(_mp(A.ID_XAUT_USD1));
        assertGe(btcbMarket, 14e18, "BTCB market minLoan lower bound");
        assertLe(btcbMarket, 16e18, "BTCB market minLoan upper bound");
        assertGe(xautMarket, 14e18, "XAUt market minLoan lower bound");
        assertLe(xautMarket, 16e18, "XAUt market minLoan upper bound");
    }

    /// @dev Z8: the manager and pauser Safes hold their Moolah roles.
    function testZ8SafesHoldRoles() external view {
        assertTrue(IMoolahTest(A.MOOLAH).hasRole(keccak256("MANAGER"), A.MANAGER_SAFE), "MANAGER_SAFE has MANAGER");
        assertTrue(IMoolahTest(A.MOOLAH).hasRole(keccak256("PAUSER"), A.PAUSER_SAFE), "PAUSER_SAFE has PAUSER");
        assertFalse(IMoolahTest(A.MOOLAH).hasRole(keccak256("MANAGER"), address(this)), "test contract has no role");
    }

    /// @dev Z9: `deal` works for the six tokens used by the family tests.
    function testZ9DealWorksForAllTokens() external {
        address[6] memory tokens = [A.USD1, A.BTCB, A.WBNB, A.SLISBNB, A.XAUT, A.USDT];
        for (uint256 i; i < 6; ++i) {
            uint256 amount = 123 * 10 ** IERC20DecimalsTest(tokens[i]).decimals();
            address to = address(uint160(0xD3A100 + i));
            deal(tokens[i], to, amount);
            assertEq(IERC20(tokens[i]).balanceOf(to), amount, "deal credited the balance");
        }
    }

    /// @dev Z10: the four price feeds answer with a positive price and work as PriceOracleMiddleware sources; the
    ///      Chainlink XAU / USD feed for XAUt is confirmed by its description.
    function testZ10FeedsWorkAsOracleSources() external {
        address[5] memory feeds = [A.USD1_FEED, A.BTC_FEED, A.BNB_FEED, A.SLISBNB_FEED, A.XAU_FEED];
        for (uint256 i; i < 5; ++i) {
            (, int256 answer, , uint256 updatedAt, ) = IChainlinkFeedTest(feeds[i]).latestRoundData();
            assertGt(answer, 0, "feed answers a positive price");
            assertGt(updatedAt, 0, "feed has an update time");
            assertEq(IChainlinkFeedTest(feeds[i]).decimals(), 8, "feed has 8 decimals");
        }
        assertEq(IChainlinkFeedTest(A.XAU_FEED).description(), "XAU / USD", "XAU feed description");

        PriceOracleMiddleware middleware = PriceOracleMiddleware(
            address(
                new ERC1967Proxy(
                    address(new PriceOracleMiddleware(address(0))),
                    abi.encodeWithSignature("initialize(address)", address(this))
                )
            )
        );
        address[] memory assets = new address[](5);
        assets[0] = A.USD1;
        assets[1] = A.BTCB;
        assets[2] = A.WBNB;
        assets[3] = A.SLISBNB;
        assets[4] = A.XAUT;
        address[] memory sources = new address[](5);
        for (uint256 i; i < 5; ++i) {
            sources[i] = feeds[i];
        }
        middleware.setAssetsPricesSources(assets, sources);

        for (uint256 i; i < 5; ++i) {
            (uint256 price, uint256 priceDecimals) = middleware.getAssetPrice(assets[i]);
            assertGt(price, 0, "middleware returns a positive price");
            assertEq(priceDecimals, 18, "middleware normalizes prices to 18 decimals");
        }

        // sanity: the Lista oracle (8 decimals) used by the BTCB market agrees with the Chainlink BTC feed (middleware, 18 decimals) within 5%
        uint256 listaBtc = IListaOracleTest(A.LISTA_RESILIENT_ORACLE).peek(A.BTCB);
        (uint256 chainlinkBtc, ) = middleware.getAssetPrice(A.BTCB);
        assertApproxEqRel(listaBtc * 1e10, chainlinkBtc, 0.05e18, "Lista oracle ~ Chainlink for BTC");
    }

    /// @dev Z11: Moolah is not paused at the base block.
    function testZ11MoolahNotPaused() external view {
        assertFalse(IMoolahTest(A.MOOLAH).paused(), "Moolah is not paused");
    }
}

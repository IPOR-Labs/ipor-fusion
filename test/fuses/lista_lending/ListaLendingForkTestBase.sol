// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IMorpho, MarketParams, Position, Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {FeeAccount} from "../../../contracts/managers/fee/FeeAccount.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {FixedValuePriceFeed} from "../../../contracts/price_oracle/price_feed/FixedValuePriceFeed.sol";
import {ERC20BalanceFuse} from "../../../contracts/fuses/erc20/Erc20BalanceFuse.sol";
import {ZeroBalanceFuse} from "../../../contracts/fuses/ZeroBalanceFuse.sol";
import {CallbackHandlerMoolah} from "../../../contracts/handlers/callbacks/CallbackHandlerMoolah.sol";
import {
    IporFusionAccessManagerInitializerLibV1,
    InitializationData,
    DataForInitialization,
    PlasmaVaultAddress
} from "../../../contracts/vaults/initializers/IporFusionAccessManagerInitializerLibV1.sol";
import {
    ListaLendingSupplyFuse,
    ListaLendingSupplyFuseEnterData,
    ListaLendingSupplyFuseExitData
} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {
    ListaLendingCollateralFuse,
    ListaLendingCollateralFuseEnterData,
    ListaLendingCollateralFuseExitData
} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {
    ListaLendingBorrowFuse,
    ListaLendingBorrowFuseEnterData,
    ListaLendingBorrowFuseExitData
} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {
    ListaLendingFlashLoanFuse,
    ListaLendingFlashLoanFuseEnterData
} from "../../../contracts/fuses/lista_lending/ListaLendingFlashLoanFuse.sol";
import {ListaLendingBalanceFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBalanceFuse.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";
import {IMoolah} from "../../../contracts/fuses/lista_lending/ext/IMoolah.sol";

import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {ListaLendingBscAddresses as A} from "./ListaLendingBscAddresses.sol";
import {ListaLendingNavCalculator} from "./ListaLendingNavCalculator.sol";
import {IMoolahTest, IListaOracleTest} from "./ListaLendingTestInterfaces.sol";

/// @title ListaLendingForkTestBase
/// @notice Base of every Lista Lending fork suite of IL-9834 (tasks T10, T12-T18, T20). It forks BNB Chain at
///         `vm.envOr("BSC_FORK_BLOCK_BASE", A.BLOCK_BASE) + _forkBlockOffset()`, deploys a USD1 PlasmaVault (real
///         PlasmaVault, own `PriceOracleMiddleware`) wired to the REAL Lista Lending core (Moolah) and to the real
///         markets, deposits `_initialDeposit()` and gives the suites action builders, Lista role helpers, price
///         helpers, position reads and an independent NAV check.
///
/// @dev ============================== HOW TO USE ==============================
///      ```
///      contract ListaLendingXyzForkTest is ListaLendingForkTestBase {
///          function _forkBlockOffset() internal pure override returns (uint256) { return 2; }
///
///          function testShouldSupply() external {
///              _execute(_one(_actSupply(A.ID_BTCB_USD1, 1_000e18)));
///              _assertNav("after supply");
///          }
///      }
///      ```
///      Rules
///       - `setUp` is inherited. `BSC_PROVIDER_URL` is read with `vm.envString`: a missing variable FAILS the suite
///         (no `vm.skip`). The block is `vm.envOr("BSC_FORK_BLOCK_BASE", A.BLOCK_BASE) + _forkBlockOffset()`; the
///         override variable serves only local runs on a public node without archive state, CI never sets it.
///       - A suite that needs extra setup overrides `setUp` and calls `super.setUp()` first.
///       - A contract that calls `vm.warp` / `vm.roll` (also through `_warp`) has exactly ONE test: forge shares the
///         fork backend between suites with the same URL and block, and a warp leaks into them.
///       - Tests must not depend on the block number: compute block dependent amounts from Moolah views.
///       - The vault: market 65 (`LISTA_LENDING`, `ListaLendingBalanceFuse`), market 66 (`LISTA_LENDING_FLASH_LOAN`,
///         `ZeroBalanceFuse`), market 7 (`ERC20_VAULT_BALANCE`, `ERC20BalanceFuse`), dependency graph 65 -> 7 and
///         66 -> 7, the four action fuses, `CallbackHandlerMoolah` registered for (Moolah, `onMoolahFlashLoan`).
///       - The vault is public. `USER` deposits `_initialDeposit()` in `setUp`; `ALPHA` runs `execute`; the other
///         roles are the constants below (all granted in `setUp`).
///
///      ============================== BLOCK OFFSET TABLE (binding) ============
///      Lista Lending uses ONLY offsets 0-39. Offsets 40-59 belong to the Venus suites (IL-9833) that read the same
///      `BSC_FORK_BLOCK_BASE`; they are FORBIDDEN here. Offsets are pairwise different, so no two contracts share a
///      fork backend.
///        0   ListaLendingCompatibilityForkTest      (T05)
///        1   ListaLendingForkSmokeTest              (T10)
///        2   ListaLendingSupplyForkTest             (T12)
///        3   ListaLendingSupplyAccruedForkTest      (T12, warp, ONE test)
///        4   ListaLendingInstantWithdrawForkTest    (T13)
///        5   ListaLendingCollateralBorrowForkTest   (T14)
///        6   ListaLendingBorrowEdgesForkTest        (T14)
///        7   ListaLendingBalanceFuseForkTest        (T15)
///        8   ListaLendingBalanceFuseFloorForkTest   (T15)
///        9   ListaLendingDonationForkTest           (T16)
///        10  ListaLendingSubstrateRulesForkTest     (T16)
///        11  ListaLendingFlashLoanForkTest          (T17)
///        12  ListaLendingMoolahRulesForkTest        (T18)
///        13  ListaLendingProviderForkTest           (T20)
///        14  ListaLendingMoolahIrmRateForkTest     (T27, warp, ONE test)
///        15  ListaLendingOracleStalenessForkTest   (IL-9834 round 2, C-008, warp, ONE test)
///        16-19 free
///        20-21 extra single-test warp contracts of T12, 22-23 T13, 24-25 T14 (24 = repay after accrual),
///        26-27 T15, 28 T18, 29 T20
///        30-39 free
///        40-59 FORBIDDEN (Venus, IL-9833)
///
///      ============================== OVERRIDABLE HOOKS ========================
///       - `_forkBlockOffset()` (required): offset of the suite from the table above.
///       - `_market65Substrates()`: market 65 words, default: the BTCB -> USD1 and XAUt -> USD1 market words plus the
///         BTCB and XAUt collateral words.
///       - `_market66Substrates()`: market 66 words (flash loan tokens), default USD1, BTCB, WBNB, slisBNB, XAUt.
///       - `_market7Substrates()`: market 7 tokens, default BTCB, WBNB, slisBNB, XAUt (never USD1, the vault asset).
///         A token granted here MUST have a price (the market 7 balance fuse prices every held token). The donation
///         suite (T16) drops XAUt here and from `_pricedTokens()`; the graph 65 -> 7 stays.
///       - `_pricedTokens()`: tokens that get a middleware source in `setUp`, default USD1, BTCB, WBNB, slisBNB, XAUt.
///       - `_initialDeposit()`: USD1 deposited by `USER` in `setUp`, default 100_000e18.
///
///      ============================== API ======================================
///      State: `vault`, `accessManager`, `withdrawManager`, `oracle`, `supplyFuse`, `collateralFuse`, `borrowFuse`,
///      `flashLoanFuse`, `balanceFuse`, `flashLoanBalanceFuse`, `erc20BalanceFuse`, `callbackHandler`; role
///      constants `DAO OWNER ADMIN ATOMIST ALPHA USER GUARDIAN FUSE_MANAGER CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER
///      MARKETS_UPDATER`; `_moolah()`, `_params(market)`, `_id(market)`.
///      Execution
///       - `_execute(FuseAction[])`: `vault.execute` as ALPHA; `_execute(FuseAction)` single action.
///       - `_one(a)`, `_two(a, b)`, `_three(a, b, c)`: build an action array; `_concat(a, b)`.
///       - `_refreshMarkets()`: `updateMarketsBalances([65, 7])` as MARKETS_UPDATER.
///      Action builders (all return one `FuseAction`; `market_` is the raw Lista market id word)
///       - supply fuse: `_actSupply(market, amount)`, `_actWithdraw(market, amount)` (`type(uint256).max` = all).
///       - collateral fuse: `_actDepositCollateral(market, amount)`, `_actWithdrawCollateral(market, amount)`.
///       - borrow fuse: `_actBorrow(market, assets)`, `_actBorrowShares(market, shares)`, `_actRepay(market, assets)`,
///         `_actRepayShares(market, shares)`, `_actBorrowIn(market, assets, shares)`, `_actRepayIn(market, assets,
///         shares)`.
///       - flash loan fuse: `_actFlashLoan(token, amount, FuseAction[] callbackActions)`; the callback actions are
///         ordinary fuse actions run inside the Moolah callback.
///      Governance (FUSE_MANAGER / CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER pranks; grant REPLACES the whole list)
///       - `_grantSubstrates(marketId, words)`, `_grantMarket65(words)`, `_grantMarket7(words)`,
///         `_grantMarket66(words)`, `_configureInstantWithdraw(bytes32[] markets)` (order matters; each entry is the
///         supply fuse with `[0, marketId]`).
///      Funding: `_fund(token, to, amount)` (adds with `deal`), `_deposit(amount)` (USER deposits USD1),
///      `_userWithdraw(assets)`, `_userRedeem(shares)` (USER).
///      Lista roles (pranks on the live Safes: MANAGER_SAFE and PAUSER_SAFE)
///       - `_pauseMoolah()` (PAUSER), `_unpauseMoolah()` (MANAGER), `_setWhiteList(market, account, on)`,
///         `_setVaultBlacklist(account, on)`, `_setFlashLoanTokenBlacklist(token, on)`,
///         `_setProvider(market, provider, on)`, `_setMarketBroker(market, broker, on)` (all MANAGER).
///      Prices (the source of a token is replaced in the vault's own middleware, owner OWNER; prices are 8 decimals)
///       - `_setPrice8(token, price8)` middleware only, `_setPriceBoth(token, price8)` middleware and a
///         `vm.mockCall` on the Lista oracle `peek`, `_mockListaPrice(token, price8)` Lista oracle only,
///         `_removePriceSource(token)` (the middleware then reverts `UnsupportedAsset`), `_priceOf(token)` (18
///         decimals, from the vault middleware), `_listaPrice(token)` (8 decimals, Lista oracle).
///      Position reads: `_position(market)` raw Moolah `Position` of the vault, `_assetsOf(market)` supply, borrow
///      (with accrued interest) and collateral, `_allowance(token)` of the vault to Moolah,
///      `_assertAllowanceZero(token)` (after every action).
///      Time: `_warp(dt)` warps `dt` seconds and rolls the matching blocks (ONE warp test per contract).
///      NAV
///       - `_assertNav(step)`: `vault.totalAssets()` as left by `execute` (no extra refresh) against
///         `_navCalculated()`; catches a wrong dependency graph or a skipped refresh.
///       - `_refreshAndAssertNav(step)`: `_refreshMarkets()` first, for external events (warp, donation).
///       - `_navVault()`, `_navCalculated()`, `_marketValueUsd(market)` (signed, WAD, as in the NAV calculator, the
///         collateral counts only when its word is granted), `_grantedMarketIds()`. The calculator is
///         `ListaLendingNavCalculator`, it never calls a fuse; each market is floored at zero IN THE TEST, and the
///         price of a token is asked only when the position needs it: the collateral price only with a granted
///         collateral word and non-zero collateral, the price of a market 7 token only for a non-zero balance and
///         only for tokens granted in market 7. Tolerance `NAV_TOLERANCE_REL` (1e-6 relative).
abstract contract ListaLendingForkTestBase is Test {
    // ---
    // CONSTANTS
    // ---

    uint256 internal constant LISTA_LENDING_MARKET_ID = IporFusionMarkets.LISTA_LENDING;
    uint256 internal constant LISTA_LENDING_FLASH_LOAN_MARKET_ID = IporFusionMarkets.LISTA_LENDING_FLASH_LOAN;
    uint256 internal constant ERC20_MARKET_ID = IporFusionMarkets.ERC20_VAULT_BALANCE;

    /// @dev Relative NAV tolerance for `assertApproxEqRel` (1e18 = 100%), i.e. 1e-6.
    uint256 internal constant NAV_TOLERANCE_REL = 1e12;

    /// @dev Block time of BNB Chain used by `_warp`, in milliseconds.
    uint256 internal constant BLOCK_TIME_MS = 450;

    /// @dev Base slot of `PriceOracleMiddlewareStorageLib.ASSETS_PRICES_SOURCES` (private there, mirrored here).
    bytes32 private constant PRICE_SOURCES_SLOT = 0xefe839ce0caa5648581e30daa19dcc84419e945902cc17f7f481f056193edd00;

    // roles
    address internal constant DAO = address(1111111);
    address internal constant OWNER = address(2222222);
    address internal constant ADMIN = address(3333333);
    address internal constant ATOMIST = address(4444444);
    address internal constant ALPHA = address(5555555);
    address internal constant USER = address(6666666);
    address internal constant GUARDIAN = address(7777777);
    address internal constant FUSE_MANAGER = address(8888888);
    address internal constant CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER = address(9999999);
    address internal constant MARKETS_UPDATER = address(1212121);

    // ---
    // DEPLOYED STATE
    // ---

    PlasmaVault internal vault;
    address internal accessManager;
    address internal withdrawManager;
    PriceOracleMiddleware internal oracle;

    ListaLendingSupplyFuse internal supplyFuse;
    ListaLendingCollateralFuse internal collateralFuse;
    ListaLendingBorrowFuse internal borrowFuse;
    ListaLendingFlashLoanFuse internal flashLoanFuse;
    ListaLendingBalanceFuse internal balanceFuse;
    ZeroBalanceFuse internal flashLoanBalanceFuse;
    ERC20BalanceFuse internal erc20BalanceFuse;
    CallbackHandlerMoolah internal callbackHandler;

    // ---
    // HOOKS
    // ---

    /// @notice Offset added to the block base; every suite returns its own value from the table in the contract
    ///         NatSpec. Offsets 40-59 are forbidden (Venus, IL-9833).
    function _forkBlockOffset() internal view virtual returns (uint256);

    /// @notice Substrates of market 65: market words and collateral words (default: BTCB and XAUt markets and
    ///         collateral words).
    function _market65Substrates() internal view virtual returns (bytes32[] memory words_) {
        words_ = new bytes32[](4);
        words_[0] = A.ID_BTCB_USD1;
        words_[1] = A.ID_XAUT_USD1;
        words_[2] = ListaLendingSubstrateLib.encodeCollateral(A.BTCB);
        words_[3] = ListaLendingSubstrateLib.encodeCollateral(A.XAUT);
    }

    /// @notice Substrates of market 66: tokens allowed in the flash loan fuse.
    function _market66Substrates() internal view virtual returns (bytes32[] memory words_) {
        words_ = new bytes32[](5);
        words_[0] = PlasmaVaultConfigLib.addressToBytes32(A.USD1);
        words_[1] = PlasmaVaultConfigLib.addressToBytes32(A.BTCB);
        words_[2] = PlasmaVaultConfigLib.addressToBytes32(A.WBNB);
        words_[3] = PlasmaVaultConfigLib.addressToBytes32(A.SLISBNB);
        words_[4] = PlasmaVaultConfigLib.addressToBytes32(A.XAUT);
    }

    /// @notice Substrates of market 7 (ERC20 balance fuse); every granted token must be priced.
    function _market7Substrates() internal view virtual returns (bytes32[] memory words_) {
        words_ = new bytes32[](4);
        words_[0] = PlasmaVaultConfigLib.addressToBytes32(A.BTCB);
        words_[1] = PlasmaVaultConfigLib.addressToBytes32(A.WBNB);
        words_[2] = PlasmaVaultConfigLib.addressToBytes32(A.SLISBNB);
        words_[3] = PlasmaVaultConfigLib.addressToBytes32(A.XAUT);
    }

    /// @notice Tokens that get a middleware price source in `setUp`.
    function _pricedTokens() internal view virtual returns (address[] memory tokens_) {
        tokens_ = new address[](5);
        tokens_[0] = A.USD1;
        tokens_[1] = A.BTCB;
        tokens_[2] = A.WBNB;
        tokens_[3] = A.SLISBNB;
        tokens_[4] = A.XAUT;
    }

    /// @notice USD1 deposited by `USER` in `setUp` (18 decimals).
    function _initialDeposit() internal view virtual returns (uint256) {
        return 100_000e18;
    }

    // ---
    // SETUP
    // ---

    /// @notice Forks BNB Chain, checks the preconditions, deploys the vault and deposits `_initialDeposit()`.
    function setUp() public virtual {
        vm.createSelectFork(
            vm.envString("BSC_PROVIDER_URL"),
            vm.envOr("BSC_FORK_BLOCK_BASE", A.BLOCK_BASE) + _forkBlockOffset()
        );
        _checkPreconditions();

        _deployOracle();
        _deployVault();
        _setupRoles();
        _deployFuses();
        _configureVault();

        uint256 amount = _initialDeposit();
        if (amount > 0) {
            _deposit(amount);
        }
    }

    function _checkPreconditions() private view {
        require(block.chainid == 56, "Lista fork: BSC_PROVIDER_URL must point to BNB Chain (56)");
        require(!IMoolahTest(A.MOOLAH).paused(), "Lista fork: Moolah is paused at the fork block");

        bytes32[2] memory plain = [A.ID_BTCB_USD1, A.ID_XAUT_USD1];
        for (uint256 i; i < 2; ++i) {
            MarketParams memory p = _moolah().idToMarketParams(Id.wrap(plain[i]));
            require(p.loanToken == A.USD1, "Lista fork: plain market does not exist or its loan token is not USD1");
            require(
                IMoolah(A.MOOLAH).providers(Id.wrap(plain[i]), p.collateralToken) == address(0),
                "Lista fork: plain market has a collateral provider"
            );
            require(
                IMoolah(A.MOOLAH).brokers(Id.wrap(plain[i])) == address(0),
                "Lista fork: plain market has a broker"
            );
        }
    }

    function _deployOracle() private {
        oracle = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(OWNER, address(0));
        address[] memory tokens = _pricedTokens();
        vm.startPrank(OWNER);
        for (uint256 i; i < tokens.length; ++i) {
            PriceOracleMiddlewareHelper.addSource(oracle, tokens[i], _feedOf(tokens[i]));
        }
        vm.stopPrank();
    }

    function _deployVault() private {
        (vault, withdrawManager) = PlasmaVaultHelper.deployMinimalPlasmaVault(
            DeployMinimalPlasmaVaultParams({
                underlyingToken: A.USD1,
                underlyingTokenName: "USD1",
                priceOracleMiddleware: address(oracle),
                atomist: ATOMIST
            })
        );
        accessManager = vault.authority();
    }

    function _setupRoles() private {
        DataForInitialization memory data;
        data.isPublic = true;
        data.iporDaos = _addr(DAO);
        data.admins = _addr(ADMIN);
        data.owners = _addr(OWNER);
        data.atomists = _addr(ATOMIST);
        data.alphas = _addr(ALPHA);
        data.whitelist = new address[](0);
        data.guardians = _addr(GUARDIAN);
        data.fuseManagers = _addr(FUSE_MANAGER);
        data.claimRewards = new address[](0);
        data.transferRewardsManagers = new address[](0);
        data.configInstantWithdrawalFusesManagers = _addr(CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        data.updateMarketsBalancesAccounts = _addr(MARKETS_UPDATER);
        data.updateRewardsBalanceAccounts = new address[](0);
        data.withdrawManagerRequestFeeManagers = new address[](0);
        data.withdrawManagerWithdrawFeeManagers = new address[](0);
        data.priceOracleMiddlewareManagers = new address[](0);
        data.preHooksManagers = new address[](0);
        data.plasmaVaultAddress = PlasmaVaultAddress({
            plasmaVault: address(vault),
            accessManager: accessManager,
            rewardsClaimManager: address(0x123),
            withdrawManager: withdrawManager,
            feeManager: FeeAccount(PlasmaVaultGovernance(address(vault)).getPerformanceFeeData().feeAccount)
                .FEE_MANAGER(),
            contextManager: address(0x123),
            priceOracleMiddlewareManager: address(0x123)
        });

        InitializationData memory init = IporFusionAccessManagerInitializerLibV1.generateInitializeIporPlasmaVault(
            data
        );
        vm.prank(ATOMIST);
        IporFusionAccessManager(accessManager).initialize(init);
    }

    function _deployFuses() private {
        supplyFuse = new ListaLendingSupplyFuse(LISTA_LENDING_MARKET_ID, A.MOOLAH);
        collateralFuse = new ListaLendingCollateralFuse(LISTA_LENDING_MARKET_ID, A.MOOLAH);
        borrowFuse = new ListaLendingBorrowFuse(LISTA_LENDING_MARKET_ID, A.MOOLAH);
        flashLoanFuse = new ListaLendingFlashLoanFuse(LISTA_LENDING_FLASH_LOAN_MARKET_ID, A.MOOLAH);
        balanceFuse = new ListaLendingBalanceFuse(LISTA_LENDING_MARKET_ID, A.MOOLAH);
        flashLoanBalanceFuse = new ZeroBalanceFuse(LISTA_LENDING_FLASH_LOAN_MARKET_ID);
        erc20BalanceFuse = new ERC20BalanceFuse(ERC20_MARKET_ID);
        callbackHandler = new CallbackHandlerMoolah();
    }

    function _configureVault() private {
        address[] memory fuses = new address[](4);
        fuses[0] = address(supplyFuse);
        fuses[1] = address(collateralFuse);
        fuses[2] = address(borrowFuse);
        fuses[3] = address(flashLoanFuse);

        PlasmaVaultGovernance gov = PlasmaVaultGovernance(address(vault));
        vm.startPrank(FUSE_MANAGER);
        gov.addFuses(fuses);
        gov.addBalanceFuse(LISTA_LENDING_MARKET_ID, address(balanceFuse));
        gov.addBalanceFuse(LISTA_LENDING_FLASH_LOAN_MARKET_ID, address(flashLoanBalanceFuse));
        gov.addBalanceFuse(ERC20_MARKET_ID, address(erc20BalanceFuse));
        gov.grantMarketSubstrates(LISTA_LENDING_MARKET_ID, _market65Substrates());
        gov.grantMarketSubstrates(LISTA_LENDING_FLASH_LOAN_MARKET_ID, _market66Substrates());
        gov.grantMarketSubstrates(ERC20_MARKET_ID, _market7Substrates());

        uint256[] memory marketIds = new uint256[](2);
        marketIds[0] = LISTA_LENDING_MARKET_ID;
        marketIds[1] = LISTA_LENDING_FLASH_LOAN_MARKET_ID;
        uint256[][] memory dependencies = new uint256[][](2);
        dependencies[0] = new uint256[](1);
        dependencies[0][0] = ERC20_MARKET_ID;
        dependencies[1] = new uint256[](1);
        dependencies[1][0] = ERC20_MARKET_ID;
        gov.updateDependencyBalanceGraphs(marketIds, dependencies);

        gov.updateCallbackHandler(address(callbackHandler), A.MOOLAH, CallbackHandlerMoolah.onMoolahFlashLoan.selector);
        vm.stopPrank();
    }

    // ---
    // ACCESSORS
    // ---

    /// @notice The Lista Lending core (Moolah) as `IMorpho`.
    function _moolah() internal pure returns (IMorpho) {
        return IMorpho(A.MOOLAH);
    }

    /// @notice Market id word as `Id`.
    function _id(bytes32 market_) internal pure returns (Id) {
        return Id.wrap(market_);
    }

    /// @notice Market params read from Moolah.
    function _params(bytes32 market_) internal view returns (MarketParams memory) {
        return _moolah().idToMarketParams(Id.wrap(market_));
    }

    // ---
    // EXECUTION
    // ---

    /// @notice Executes `actions_` on the vault as ALPHA. For an expected revert put `vm.expectRevert(...)` right
    ///         before the call.
    function _execute(FuseAction[] memory actions_) internal {
        vm.prank(ALPHA);
        vault.execute(actions_);
    }

    /// @notice Executes one action as ALPHA.
    function _execute(FuseAction memory action_) internal {
        _execute(_one(action_));
    }

    /// @notice One-element action array.
    function _one(FuseAction memory a_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](1);
        r_[0] = a_;
    }

    /// @notice Two-element action array.
    function _two(FuseAction memory a_, FuseAction memory b_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](2);
        r_[0] = a_;
        r_[1] = b_;
    }

    /// @notice Three-element action array.
    function _three(
        FuseAction memory a_,
        FuseAction memory b_,
        FuseAction memory c_
    ) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](3);
        r_[0] = a_;
        r_[1] = b_;
        r_[2] = c_;
    }

    /// @notice Concatenates two action arrays.
    function _concat(FuseAction[] memory a_, FuseAction[] memory b_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](a_.length + b_.length);
        for (uint256 i; i < a_.length; ++i) {
            r_[i] = a_[i];
        }
        for (uint256 j; j < b_.length; ++j) {
            r_[a_.length + j] = b_[j];
        }
    }

    /// @notice Refreshes markets 65 and 7 in the vault cache (as MARKETS_UPDATER).
    function _refreshMarkets() internal {
        uint256[] memory ids = new uint256[](2);
        ids[0] = LISTA_LENDING_MARKET_ID;
        ids[1] = ERC20_MARKET_ID;
        vm.prank(MARKETS_UPDATER);
        vault.updateMarketsBalances(ids);
    }

    // ---
    // ACTION BUILDERS
    // ---

    /// @notice Supply `amount_` of the loan token (USD1) to `market_`.
    function _actSupply(bytes32 market_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(ListaLendingSupplyFuse.enter, (ListaLendingSupplyFuseEnterData(market_, amount_)))
            );
    }

    /// @notice Withdraw `amount_` of the loan token from `market_`; `type(uint256).max` withdraws the whole position.
    function _actWithdraw(bytes32 market_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(ListaLendingSupplyFuse.exit, (ListaLendingSupplyFuseExitData(market_, amount_)))
            );
    }

    /// @notice Supply `amount_` of collateral to `market_`.
    function _actDepositCollateral(bytes32 market_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(collateralFuse),
                abi.encodeCall(
                    ListaLendingCollateralFuse.enter,
                    (ListaLendingCollateralFuseEnterData(market_, amount_))
                )
            );
    }

    /// @notice Withdraw `amount_` of collateral from `market_`; `type(uint256).max` withdraws all of it.
    function _actWithdrawCollateral(bytes32 market_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(collateralFuse),
                abi.encodeCall(ListaLendingCollateralFuse.exit, (ListaLendingCollateralFuseExitData(market_, amount_)))
            );
    }

    /// @notice Borrow `assets_` of the loan token.
    function _actBorrow(bytes32 market_, uint256 assets_) internal view returns (FuseAction memory) {
        return _actBorrowIn(market_, assets_, 0);
    }

    /// @notice Borrow by minting exactly `shares_` borrow shares.
    function _actBorrowShares(bytes32 market_, uint256 shares_) internal view returns (FuseAction memory) {
        return _actBorrowIn(market_, 0, shares_);
    }

    /// @notice Borrow with explicit assets and shares (the core rejects both being non-zero).
    function _actBorrowIn(bytes32 market_, uint256 assets_, uint256 shares_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(borrowFuse),
                abi.encodeCall(
                    ListaLendingBorrowFuse.enter,
                    (ListaLendingBorrowFuseEnterData(market_, assets_, shares_))
                )
            );
    }

    /// @notice Repay `assets_` (at or above the current debt repays the whole debt by shares).
    function _actRepay(bytes32 market_, uint256 assets_) internal view returns (FuseAction memory) {
        return _actRepayIn(market_, assets_, 0);
    }

    /// @notice Repay exactly `shares_` borrow shares (trimmed to the position).
    function _actRepayShares(bytes32 market_, uint256 shares_) internal view returns (FuseAction memory) {
        return _actRepayIn(market_, 0, shares_);
    }

    /// @notice Repay with explicit assets and shares (shares take precedence).
    function _actRepayIn(bytes32 market_, uint256 assets_, uint256 shares_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(borrowFuse),
                abi.encodeCall(ListaLendingBorrowFuse.exit, (ListaLendingBorrowFuseExitData(market_, assets_, shares_)))
            );
    }

    /// @notice Flash loan of `amount_` of `token_` from Moolah; `callback_` runs inside the Moolah callback.
    function _actFlashLoan(
        address token_,
        uint256 amount_,
        FuseAction[] memory callback_
    ) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(flashLoanFuse),
                abi.encodeCall(
                    ListaLendingFlashLoanFuse.enter,
                    (ListaLendingFlashLoanFuseEnterData(token_, amount_, abi.encode(callback_)))
                )
            );
    }

    // ---
    // GOVERNANCE
    // ---

    /// @notice Replaces the substrate list of `marketId_` (a full replace, not an append).
    function _grantSubstrates(uint256 marketId_, bytes32[] memory words_) internal {
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).grantMarketSubstrates(marketId_, words_);
    }

    /// @notice Replaces the substrate list of market 65.
    function _grantMarket65(bytes32[] memory words_) internal {
        _grantSubstrates(LISTA_LENDING_MARKET_ID, words_);
    }

    /// @notice Replaces the substrate list of market 66.
    function _grantMarket66(bytes32[] memory words_) internal {
        _grantSubstrates(LISTA_LENDING_FLASH_LOAN_MARKET_ID, words_);
    }

    /// @notice Replaces the substrate list of market 7.
    function _grantMarket7(bytes32[] memory words_) internal {
        _grantSubstrates(ERC20_MARKET_ID, words_);
    }

    /// @notice Configures the instant withdraw list (order matters): one entry per market, the supply fuse with
    ///         `[0 (amount placeholder), market id]`.
    function _configureInstantWithdraw(bytes32[] memory markets_) internal {
        InstantWithdrawalFusesParamsStruct[] memory cfg = new InstantWithdrawalFusesParamsStruct[](markets_.length);
        for (uint256 i; i < markets_.length; ++i) {
            bytes32[] memory params = new bytes32[](2);
            params[0] = bytes32(0);
            params[1] = markets_[i];
            cfg[i] = InstantWithdrawalFusesParamsStruct({fuse: address(supplyFuse), params: params});
        }
        vm.prank(CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        PlasmaVaultGovernance(address(vault)).configureInstantWithdrawalFuses(cfg);
    }

    // ---
    // FUNDING
    // ---

    /// @notice Gives `to_` `amount_` more of `token_` (`deal` on top of the current balance).
    function _fund(address token_, address to_, uint256 amount_) internal {
        deal(token_, to_, IERC20(token_).balanceOf(to_) + amount_);
    }

    /// @notice USER deposits `amount_` USD1 into the vault (mints shares, raises `totalAssets`).
    function _deposit(uint256 amount_) internal {
        _fund(A.USD1, USER, amount_);
        vm.startPrank(USER);
        IERC20(A.USD1).approve(address(vault), amount_);
        vault.deposit(amount_, USER);
        vm.stopPrank();
    }

    /// @notice USER withdraws `assets_` USD1 from the vault (the instant withdraw path when idle is short).
    function _userWithdraw(uint256 assets_) internal returns (uint256 shares_) {
        vm.prank(USER);
        shares_ = vault.withdraw(assets_, USER, USER);
    }

    /// @notice USER redeems `shares_` of the vault.
    function _userRedeem(uint256 shares_) internal returns (uint256 assets_) {
        vm.prank(USER);
        assets_ = vault.redeem(shares_, USER, USER);
    }

    // ---
    // LISTA ROLES
    // ---

    /// @notice Pauses Moolah (PAUSER role, the pauser Safe).
    function _pauseMoolah() internal {
        vm.prank(A.PAUSER_SAFE);
        IMoolahTest(A.MOOLAH).pause();
    }

    /// @notice Unpauses Moolah (only the MANAGER role, the manager Safe, can).
    function _unpauseMoolah() internal {
        vm.prank(A.MANAGER_SAFE);
        IMoolahTest(A.MOOLAH).unpause();
    }

    /// @notice Adds or removes `account_` from the market whitelist (MANAGER).
    function _setWhiteList(bytes32 market_, address account_, bool on_) internal {
        vm.prank(A.MANAGER_SAFE);
        IMoolahTest(A.MOOLAH).setWhiteList(Id.wrap(market_), account_, on_);
    }

    /// @notice Adds or removes `account_` from the vault blacklist (MANAGER).
    function _setVaultBlacklist(address account_, bool on_) internal {
        vm.prank(A.MANAGER_SAFE);
        IMoolahTest(A.MOOLAH).setVaultBlacklist(account_, on_);
    }

    /// @notice Adds or removes `token_` from the flash loan token blacklist (MANAGER).
    function _setFlashLoanTokenBlacklist(address token_, bool on_) internal {
        vm.prank(A.MANAGER_SAFE);
        IMoolahTest(A.MOOLAH).setFlashLoanTokenBlacklist(token_, on_);
    }

    /// @notice Adds or removes a collateral provider of `market_` (MANAGER; Moolah validates the provider).
    function _setProvider(bytes32 market_, address provider_, bool on_) internal {
        vm.prank(A.MANAGER_SAFE);
        IMoolahTest(A.MOOLAH).setProvider(Id.wrap(market_), provider_, on_);
    }

    /// @notice Adds or removes the broker of `market_` (MANAGER; Moolah validates the broker).
    function _setMarketBroker(bytes32 market_, address broker_, bool on_) internal {
        vm.prank(A.MANAGER_SAFE);
        IMoolahTest(A.MOOLAH).setMarketBroker(Id.wrap(market_), broker_, on_);
    }

    // ---
    // PRICES
    // ---

    /// @notice Real price feed of a token (8 decimals, USD), the source `setUp` puts in the vault middleware.
    function _feedOf(address token_) internal pure returns (address) {
        if (token_ == A.USD1) return A.USD1_FEED;
        if (token_ == A.BTCB) return A.BTC_FEED;
        if (token_ == A.WBNB) return A.BNB_FEED;
        if (token_ == A.SLISBNB) return A.SLISBNB_FEED;
        if (token_ == A.XAUT) return A.XAU_FEED;
        revert("Lista fork: no price feed for token");
    }

    /// @notice Replaces the middleware source of `token_` with a fixed price (USD, 8 decimals). The Lista oracle is
    ///         not touched, use `_setPriceBoth` to move both views.
    function _setPrice8(address token_, uint256 price8_) internal {
        _setSource(token_, address(new FixedValuePriceFeed(int256(price8_ * 1e10))));
    }

    /// @notice Mocks `peek(token_)` of the Lista oracle (USD, 8 decimals). The mock stays until
    ///         `vm.clearMockedCalls()`.
    function _mockListaPrice(address token_, uint256 price8_) internal {
        vm.mockCall(A.LISTA_RESILIENT_ORACLE, abi.encodeCall(IListaOracleTest.peek, (token_)), abi.encode(price8_));
    }

    /// @notice Moves both views of a price: the vault middleware and the Lista oracle (8 decimals).
    function _setPriceBoth(address token_, uint256 price8_) internal {
        _setPrice8(token_, price8_);
        _mockListaPrice(token_, price8_);
    }

    /// @notice Removes the price source of `token_` (the middleware then reverts `UnsupportedAsset`).
    /// @dev The middleware has no remove function and `setAssetsPricesSources` rejects `address(0)`, so the entry of
    ///      the sources mapping is cleared in the middleware proxy's storage. The middleware is deployed without a
    ///      Chainlink registry, so a token without a source ends in `UnsupportedAsset`.
    function _removePriceSource(address token_) internal {
        vm.store(address(oracle), keccak256(abi.encode(token_, PRICE_SOURCES_SLOT)), bytes32(0));
    }

    /// @notice Price of `token_` in the vault middleware (USD, 18 decimals); reverts without a source.
    function _priceOf(address token_) internal view returns (uint256 price_) {
        (price_, ) = oracle.getAssetPrice(token_);
    }

    /// @notice Price of `token_` in the Lista oracle (USD, 8 decimals).
    function _listaPrice(address token_) internal view returns (uint256) {
        return IListaOracleTest(A.LISTA_RESILIENT_ORACLE).peek(token_);
    }

    function _setSource(address token_, address source_) private {
        address[] memory assets = new address[](1);
        address[] memory sources = new address[](1);
        assets[0] = token_;
        sources[0] = source_;
        vm.prank(OWNER);
        oracle.setAssetsPricesSources(assets, sources);
    }

    // ---
    // POSITION READS
    // ---

    /// @notice Raw Moolah position of the vault in `market_`.
    function _position(bytes32 market_) internal view returns (Position memory) {
        return _moolah().position(Id.wrap(market_), address(vault));
    }

    /// @notice Supply assets (down), borrow assets (up), both with interest accrued to now, and the collateral of the
    ///         vault in `market_`.
    function _assetsOf(bytes32 market_) internal view returns (ListaLendingNavCalculator.Assets memory) {
        return ListaLendingNavCalculator.assetsOf(_moolah(), Id.wrap(market_), address(vault));
    }

    /// @notice Allowance of the vault to Moolah for `token_`.
    function _allowance(address token_) internal view returns (uint256) {
        return IERC20(token_).allowance(address(vault), A.MOOLAH);
    }

    /// @notice Asserts that the vault left no allowance to Moolah for `token_`.
    function _assertAllowanceZero(address token_) internal view {
        assertEq(_allowance(token_), 0, "allowance(vault, Moolah) must be zero");
    }

    // ---
    // TIME
    // ---

    /// @notice Warps `dt_` seconds and rolls the matching number of blocks. A contract that calls this has ONE test.
    function _warp(uint256 dt_) internal {
        vm.warp(block.timestamp + dt_);
        uint256 blocks = (dt_ * 1000) / BLOCK_TIME_MS;
        vm.roll(block.number + (blocks == 0 ? 1 : blocks));
    }

    // ---
    // NAV
    // ---

    /// @notice Compares NAV as left by the last `execute` (no extra refresh) with the independent calculation.
    function _assertNav(string memory step_) internal view {
        assertApproxEqRel(_navVault(), _navCalculated(), NAV_TOLERANCE_REL, string.concat("NAV mismatch: ", step_));
    }

    /// @notice Refreshes markets 65 and 7, then compares like `_assertNav`.
    function _refreshAndAssertNav(string memory step_) internal {
        _refreshMarkets();
        _assertNav(step_);
    }

    /// @notice `totalAssets()` of the vault in USD1 units.
    function _navVault() internal view returns (uint256) {
        return vault.totalAssets();
    }

    /// @notice Independent NAV in USD1 units: idle USD1 plus the USD value of the market 65 positions (each floored
    ///         at zero here) and of the market 7 token balances, converted with the vault middleware price of USD1.
    function _navCalculated() internal view returns (uint256) {
        uint256 usd = _market7Usd() + _market65UsdFloored();
        return IERC20(A.USD1).balanceOf(address(vault)) + (usd * 1e18) / _priceOf(A.USD1);
    }

    /// @notice Signed USD value (WAD) of the vault position in one Lista market. The collateral counts only when its
    ///         collateral word is granted in market 65.
    function _marketValueUsd(bytes32 market_) internal view returns (int256) {
        return
            ListaLendingNavCalculator.marketValueUsd(
                _moolah(),
                Id.wrap(market_),
                address(vault),
                IPriceOracleMiddleware(address(oracle)),
                _collateralCounted(market_)
            );
    }

    /// @notice Market words granted in market 65 (collateral and provider words are skipped).
    function _grantedMarketIds() internal view returns (bytes32[] memory ids_) {
        bytes32[] memory words = IPlasmaVaultGovernance(address(vault)).getMarketSubstrates(LISTA_LENDING_MARKET_ID);
        uint256 count;
        for (uint256 i; i < words.length; ++i) {
            if (ListaLendingSubstrateLib.isMarketWord(words[i])) {
                ++count;
            }
        }
        ids_ = new bytes32[](count);
        uint256 j;
        for (uint256 i; i < words.length; ++i) {
            if (ListaLendingSubstrateLib.isMarketWord(words[i])) {
                ids_[j++] = words[i];
            }
        }
    }

    function _collateralCounted(bytes32 market_) private view returns (bool) {
        return
            IPlasmaVaultGovernance(address(vault)).isMarketSubstrateGranted(
                LISTA_LENDING_MARKET_ID,
                ListaLendingSubstrateLib.encodeCollateral(_params(market_).collateralToken)
            );
    }

    function _market65UsdFloored() private view returns (uint256 usd_) {
        bytes32[] memory ids = _grantedMarketIds();
        for (uint256 i; i < ids.length; ++i) {
            int256 value = _marketValueUsd(ids[i]);
            if (value > 0) {
                usd_ += uint256(value);
            }
        }
    }

    /// @dev USD value (WAD) of the balances of the tokens granted in market 7, except the vault asset. A token is
    ///      priced only for a non-zero balance, like the market 7 balance fuse.
    function _market7Usd() private view returns (uint256 usd_) {
        bytes32[] memory words = IPlasmaVaultGovernance(address(vault)).getMarketSubstrates(ERC20_MARKET_ID);
        for (uint256 i; i < words.length; ++i) {
            address token = PlasmaVaultConfigLib.bytes32ToAddress(words[i]);
            if (token == A.USD1) {
                continue;
            }
            uint256 balance = IERC20(token).balanceOf(address(vault));
            if (balance == 0) {
                continue;
            }
            (uint256 price, uint256 priceDecimals) = oracle.getAssetPrice(token);
            usd_ += (balance * price * 1e18) / 10 ** (IERC20Metadata(token).decimals() + priceDecimals);
        }
    }

    // ---
    // INTERNALS
    // ---

    function _addr(address a_) private pure returns (address[] memory r_) {
        r_ = new address[](1);
        r_[0] = a_;
    }
}

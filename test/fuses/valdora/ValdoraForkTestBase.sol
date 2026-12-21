// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {FeeAccount} from "../../../contracts/managers/fee/FeeAccount.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {FixedValuePriceFeed} from "../../../contracts/price_oracle/price_feed/FixedValuePriceFeed.sol";
import {ERC20BalanceFuse} from "../../../contracts/fuses/erc20/Erc20BalanceFuse.sol";
import {
    IporFusionAccessManagerInitializerLibV1,
    InitializationData,
    DataForInitialization,
    PlasmaVaultAddress
} from "../../../contracts/vaults/initializers/IporFusionAccessManagerInitializerLibV1.sol";
import {
    ValdoraSupplyFuse,
    ValdoraSupplyFuseEnterData,
    ValdoraSupplyFuseExitData,
    ValdoraSupplyFuseCancelData
} from "../../../contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {ValdoraClaimFuse, ValdoraClaimFuseEnterData} from "../../../contracts/fuses/valdora/ValdoraClaimFuse.sol";
import {ValdoraBalanceFuse} from "../../../contracts/fuses/valdora/ValdoraBalanceFuse.sol";
import {IValdoraVault, ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";
import {ValdoraNavCalculator} from "./ValdoraNavCalculator.sol";
import {IValdoraVaultTest} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraForkTestBase
/// @notice Base of every Valdora fork suite. It forks the chain returned by `_rpcEnvName()` at `_forkBlock()`, deploys
///         a PlasmaVault (real `PlasmaVault`, own `PriceOracleMiddleware` with the Chainlink feed of the asset) wired to
///         the REAL Valdora vault (market 70, `ValdoraBalanceFuse`, the Valdora vault as substrate), deposits
///         `_initialDeposit()` and gives the suites action builders, Valdora role helpers, a fresh proxy deployer and
///         an independent NAV check.
///
/// @dev ============================== HOW TO USE ==============================
///      ```
///      contract ValdoraXyzForkTest is ValdoraForkTestBase {
///          function _forkBlock() internal pure override returns (uint256) { return A.BLOCK_BASE + 1; }
///
///          function testShouldDeposit() external {
///              _execute(_actDeposit(1_000e18));
///              _assertNav("after deposit");
///          }
///      }
///      ```
///      Rules
///       - `setUp` is inherited. The RPC URL is read with `vm.envString(_rpcEnvName())`: a missing variable FAILS the
///         suite (no `vm.skip`). The fork block is a constant of the suite, never an environment variable, so a suite
///         cannot land on the backend of another family.
///       - A suite that needs extra setup overrides `setUp` and calls `super.setUp()` first.
///       - A contract that calls `vm.warp` / `vm.roll` has exactly ONE test: forge shares the fork backend between
///         suites with the same URL and block, and a warp leaks into them. No suite of this family needs a warp: at
///         both pinned blocks the first AUM update is not blocked by the cooldown, and no test makes two AUM updates.
///       - Tests must not depend on the block number: read request ids from `requestCounter()` and amounts from the
///         chain, never from literals.
///       - The vault: market 70 (`VALDORA`, `ValdoraBalanceFuse`, substrate = the Valdora vault), the two action fuses
///         (`ValdoraSupplyFuse`, `ValdoraClaimFuse`). When `_underlying()` differs from `_asset()` the vault also has
///         market 7 (`ERC20_VAULT_BALANCE`, `ERC20BalanceFuse`, substrate = the Valdora asset) and the dependency
///         edge 70 -> 7 (hook `_wireMarket7()`).
///       - The vault is public. `USER` deposits `_initialDeposit()` in `setUp`; `ALPHA` runs `execute`; the other
///         roles are the constants below (all granted in `setUp`).
///       - The ValdoraExecutor does not exist until the first deposit or `deployExecutor`; `_executor()` is zero then.
///
///      ============================== BLOCK OFFSET TABLE (binding) ============
///      BNB Chain: block = `ValdoraBscAddresses.BLOCK_BASE` (139 868 000) + offset. The offsets are pairwise different,
///      so no two contracts share a fork backend, and the base differs from the Lista Lending base (137 153 672,
///      offsets 0-39) and the Venus base (137 008 884, offsets 40-59).
///        0   ValdoraForkSmokeTest                (preconditions, price of the asset, deployExecutor, helpers)
///        1   ValdoraLifecycleForkTest
///        2   ValdoraCancelRejectForkTest
///        3   ValdoraOverrideNavForkTest
///        4   ValdoraPendingLimitForkTest         (one gas measurement test with inline `isolate = true`)
///        5   ValdoraRejectionsForkTest
///        6   ValdoraFreshVaultForkTest
///        7   ValdoraDependencyGraphForkTest
///        8-19 free (a suite that needs `vm.warp` takes a free offset and has ONE test)
///      Ethereum: block `ValdoraEthereumAddresses.BLOCK` (26 649 800), used only by ValdoraEthereumForkTest.
///
///      ============================== OVERRIDABLE HOOKS ========================
///      Defaults describe the BNB suites; the Ethereum suite overrides every chain hook with
///      `ValdoraEthereumAddresses` values.
///       - `_forkBlock()` (required): block of the suite, `A.BLOCK_BASE + offset`.
///       - `_rpcEnvName()`: environment variable with the RPC URL, default `BSC_PROVIDER_URL`.
///       - `_chainId()`, `_valdoraImplementation()`, `_valdoraAdmin()`, `_redeemManager()`, `_aumUpdater()`,
///         `_fundsManager()`: chain facts checked in `_checkPreconditions` and used by the role helpers.
///       - `_valdoraVault()`: the real Valdora vault, default the BNB vault.
///       - `_asset()`, `_assetFeed()`: asset of the Valdora vault and its Chainlink USD feed (USDT on BNB).
///       - `_underlying()` (default `_asset()`), `_underlyingFeed()` (default `_assetFeed()` when the underlying is
///         the Valdora asset, otherwise it must be overridden): underlying of the Plasma Vault and its feed.
///       - `_initialDeposit()`: underlying deposited by `USER` in `setUp`, default 100 000 tokens.
///       - `_wireMarket7()`: market 7 and the edge 70 -> 7, default `_underlying() != _asset()`.
///       - `_valdoraSubstrates()`: substrates of market 70, default the Valdora vault only.
///
///      ============================== API ======================================
///      State: `vault`, `accessManager`, `withdrawManager`, `oracle`, `supplyFuse`, `claimFuse`, `balanceFuse`,
///      `erc20BalanceFuse`, `valdora` (the current Valdora vault of the role helpers); role constants `DAO OWNER ADMIN
///      ATOMIST ALPHA USER GUARDIAN FUSE_MANAGER CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER MARKETS_UPDATER`.
///      Execution
///       - `_execute(FuseAction[])`: `vault.execute` as ALPHA; `_execute(FuseAction)` single action.
///       - `_one(a)`, `_two(a, b)`, `_three(a, b, c)`, `_concat(a, b)`: build an action array.
///       - `_refreshMarkets()`: `updateMarketsBalances([70])` (and 7 when wired) as MARKETS_UPDATER.
///      Action builders (each returns one `FuseAction`; the form without a vault address targets `valdora`)
///       - `_actDeposit(amount)`, `_actDeposit(valdoraVault, amount, minSharesOut)`.
///       - `_actRequestRedeem(shares)`, `_actRequestRedeem(valdoraVault, shares, minAssetAmount)`.
///       - `_actCancel(requestId)`, `_actCancel(valdoraVault, requestId)`.
///       - `_actClaim()`, `_actClaim(valdoraVault)`.
///       - `_actDeployExecutor()`.
///      Valdora roles (pranks on the real accounts; the form with a vault address targets that vault)
///       - `_approve(id)`: funds the redeem manager with `deal` for exactly the recorded payout, sets the allowance and
///         approves; `_approveWithOverride(id, nav)`: the same with the payout `shares * nav / 1e18` (nav has 18 decimals,
///         1e18 = 1.0).
///       - `_reject(id)`, `_updateAum(newAum)`, `_pauseValdora()`, `_unpauseValdora()`.
///      Fresh Valdora vault: `_deployFreshValdoraVault(asset, vaultType)` deploys an ERC-1967 proxy over the
///      implementation read from the chain, initialized with the real roles (`_valdoraAdmin()` and the others), no
///      supply and no AUM. `_grantValdoraSubstrates(vaults)` replaces the substrates of market 70,
///      `_addValdoraSubstrate(vault)` appends one.
///      Reads: `_executor()` (the executor of `vault`, zero before it is created), `_request(id)`, `_requestCounter()`,
///      `_executorShares()`, `_executorAssetBalance()`.
///      Funding: `_fund(token, to, amount)` (adds with `deal`), `_deposit(amount)` (USER deposits the underlying),
///      `_userWithdraw(assets)`, `_userRedeem(shares)`.
///      Prices: `_priceOf(token)` (middleware, price and decimals), `_setPriceSource(token, source)`,
///      `_removePriceSource(token)` (the middleware then reverts `UnsupportedAsset`).
///      NAV
///       - `_assertNav(step)`: `vault.totalAssets()` as left by `execute` (no extra refresh) against
///         `_navCalculated()`. Use it after an action of the vault.
///       - `_refreshAndAssertNav(step)`: `_refreshMarkets()` first. Use it after an event on the Valdora side (approval,
///         reject, AUM update), which no `execute` of the vault has refreshed.
///       - `_navVault()`, `_navCalculated()`, `_valdoraValueUsd()`. The calculator is `ValdoraNavCalculator`: it reads
///         the raw Valdora state and the Chainlink feeds and calls no fuse. Tolerance `_navToleranceAbs()` base units
///         of the underlying (see its NatSpec).
abstract contract ValdoraForkTestBase is Test {
    using SafeERC20 for IERC20;

    // ---
    // CONSTANTS
    // ---

    uint256 internal constant VALDORA_MARKET_ID = IporFusionMarkets.VALDORA;
    uint256 internal constant ERC20_MARKET_ID = IporFusionMarkets.ERC20_VAULT_BALANCE;

    /// @dev EIP-1967 implementation slot of a proxy.
    bytes32 internal constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @dev Storage slot of the executor address in the Plasma Vault (ERC-7201 namespace `io.ipor.valdora.Executor`),
    ///      mirrored from `ValdoraExecutorStorageLib` where it is private. The smoke test proves the mirror.
    bytes32 internal constant EXECUTOR_SLOT = 0x321fc3f8036b7d47ea1a54e296646e2a2e9f00b587552c031a3bc8732fb09b00;

    /// @dev Base slot of `PriceOracleMiddlewareStorageLib.ASSETS_PRICES_SOURCES` (private there, mirrored here).
    bytes32 private constant PRICE_SOURCES_SLOT = 0xefe839ce0caa5648581e30daa19dcc84419e945902cc17f7f481f056193edd00;

    bytes32 internal constant AUM_UPDATER_ROLE = keccak256("aum_updater");
    bytes32 internal constant REDEEM_MANAGER_ROLE = keccak256("redeem_manager");

    // roles of the Plasma Vault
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

    ValdoraSupplyFuse internal supplyFuse;
    ValdoraClaimFuse internal claimFuse;
    ValdoraBalanceFuse internal balanceFuse;
    ERC20BalanceFuse internal erc20BalanceFuse;

    /// @notice The Valdora vault the role helpers and the action builders without an address work on.
    address internal valdora;

    // ---
    // HOOKS
    // ---

    /// @notice Fork block of the suite: `A.BLOCK_BASE + offset` on BNB Chain (offset table in the contract NatSpec).
    function _forkBlock() internal view virtual returns (uint256);

    /// @notice Environment variable with the archive RPC URL.
    function _rpcEnvName() internal view virtual returns (string memory) {
        return "BSC_PROVIDER_URL";
    }

    /// @notice Chain id the RPC must point to.
    function _chainId() internal view virtual returns (uint256) {
        return A.CHAIN_ID;
    }

    /// @notice Implementation that must stand behind the Valdora proxy at the fork block.
    function _valdoraImplementation() internal view virtual returns (address) {
        return A.VALDORA_IMPLEMENTATION;
    }

    /// @notice Admin of the Valdora vault (pause, upgrades, limits).
    function _valdoraAdmin() internal view virtual returns (address) {
        return A.VALDORA_ADMIN;
    }

    /// @notice Holder of the redeem manager role.
    function _redeemManager() internal view virtual returns (address) {
        return A.VALDORA_REDEEM_MANAGER;
    }

    /// @notice Holder of the aum updater role.
    function _aumUpdater() internal view virtual returns (address) {
        return A.VALDORA_AUM_UPDATER;
    }

    /// @notice Funds manager used when a fresh Valdora vault is initialized.
    function _fundsManager() internal view virtual returns (address) {
        return A.VALDORA_FUNDS_MANAGER;
    }

    /// @notice The real Valdora vault the suite works on.
    function _valdoraVault() internal view virtual returns (address) {
        return A.VALDORA_VAULT;
    }

    /// @notice Asset of the Valdora vault.
    function _asset() internal view virtual returns (address) {
        return A.USDT;
    }

    /// @notice Chainlink USD feed of `_asset()`.
    function _assetFeed() internal view virtual returns (address) {
        return A.USDT_FEED;
    }

    /// @notice Underlying asset of the Plasma Vault, default the Valdora asset.
    function _underlying() internal view virtual returns (address) {
        return _asset();
    }

    /// @notice Chainlink USD feed of `_underlying()`; a suite whose underlying differs from the Valdora asset overrides it.
    function _underlyingFeed() internal view virtual returns (address) {
        require(_underlying() == _asset(), "Valdora fork: override _underlyingFeed for a separate underlying");
        return _assetFeed();
    }

    /// @notice Absolute tolerance of the NAV comparison in base units of the underlying. The vault and the calculator
    ///         each convert the position between the asset, USD (WAD) and the underlying, rounding down at every
    ///         step. On the BNB scenarios of the smoke suite (18 decimals, price 8 decimals) the two agree exactly
    ///         (measured difference 0); two units cover one extra rounding step per conversion for 6 decimal tokens.
    ///         A suite may tighten it, never loosen it.
    function _navToleranceAbs() internal view virtual returns (uint256) {
        return 2;
    }

    /// @notice Underlying deposited by `USER` in `setUp` (default 100 000 whole tokens).
    function _initialDeposit() internal view virtual returns (uint256) {
        return 100_000 * 10 ** _decimalsOf(_underlying());
    }

    /// @notice Whether the vault gets market 7 (ERC20 balance of the Valdora asset) and the edge 70 -> 7.
    function _wireMarket7() internal view virtual returns (bool) {
        return _underlying() != _asset();
    }

    /// @notice Substrates of market 70: the Valdora vaults the Plasma Vault may use (default the real vault).
    function _valdoraSubstrates() internal view virtual returns (address[] memory vaults_) {
        vaults_ = new address[](1);
        vaults_[0] = _valdoraVault();
    }

    /// @notice Chainlink feed of a token the vault holds: the Valdora asset or the underlying.
    function _feedOf(address token_) internal view virtual returns (address) {
        if (token_ == _asset()) {
            return _assetFeed();
        }
        if (token_ == _underlying()) {
            return _underlyingFeed();
        }
        revert("Valdora fork: no price feed for token");
    }

    // ---
    // SETUP
    // ---

    /// @notice Forks the chain, checks the preconditions, deploys the vault and deposits `_initialDeposit()`.
    function setUp() public virtual {
        vm.createSelectFork(vm.envString(_rpcEnvName()), _forkBlock());
        _checkPreconditions();

        valdora = _valdoraVault();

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

    /// @notice Facts about the real Valdora vault that every suite relies on. A failure names the broken fact.
    function _checkPreconditions() internal view {
        require(block.chainid == _chainId(), "Valdora fork: RPC points to the wrong chain");
        require(block.number == _forkBlock(), "Valdora fork: fork block differs from the pinned one");

        IValdoraVaultTest v = IValdoraVaultTest(_valdoraVault());
        require(v.vaultType() == 1, "Valdora fork: vault is not in the request queue mode (vaultType 1)");
        require(!v.paused(), "Valdora fork: vault is paused at the fork block");
        require(v.asset() == _asset(), "Valdora fork: asset of the vault differs from the expected one");
        require(
            address(uint160(uint256(vm.load(_valdoraVault(), IMPLEMENTATION_SLOT)))) == _valdoraImplementation(),
            "Valdora fork: implementation differs from the pinned one"
        );
        require(
            v.hasRole(REDEEM_MANAGER_ROLE, _redeemManager()),
            "Valdora fork: redeem manager account does not hold the role"
        );
        require(v.hasRole(AUM_UPDATER_ROLE, _aumUpdater()), "Valdora fork: aum updater account does not hold the role");
        require(v.admin() == _valdoraAdmin(), "Valdora fork: admin differs from the expected one");
        require(IERC20(_valdoraVault()).totalSupply() > 0, "Valdora fork: vault has no shares (AUM update impossible)");
        uint64 last = v.lastAumUpdateAt();
        require(
            last == 0 || block.timestamp >= uint256(last) + v.aumUpdateCooldownSecs(),
            "Valdora fork: first AUM update blocked by the cooldown (a test would need vm.warp)"
        );
    }

    function _deployOracle() private {
        oracle = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(OWNER, address(0));
        vm.startPrank(OWNER);
        PriceOracleMiddlewareHelper.addSource(oracle, _asset(), _feedOf(_asset()));
        if (_underlying() != _asset()) {
            PriceOracleMiddlewareHelper.addSource(oracle, _underlying(), _feedOf(_underlying()));
        }
        vm.stopPrank();
    }

    function _deployVault() private {
        (vault, withdrawManager) = PlasmaVaultHelper.deployMinimalPlasmaVault(
            DeployMinimalPlasmaVaultParams({
                underlyingToken: _underlying(),
                underlyingTokenName: "Valdora underlying",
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
        supplyFuse = new ValdoraSupplyFuse(VALDORA_MARKET_ID);
        claimFuse = new ValdoraClaimFuse(VALDORA_MARKET_ID);
        balanceFuse = new ValdoraBalanceFuse(VALDORA_MARKET_ID);
        erc20BalanceFuse = new ERC20BalanceFuse(ERC20_MARKET_ID);
    }

    function _configureVault() private {
        address[] memory fuses = new address[](2);
        fuses[0] = address(supplyFuse);
        fuses[1] = address(claimFuse);

        PlasmaVaultGovernance gov = PlasmaVaultGovernance(address(vault));
        vm.startPrank(FUSE_MANAGER);
        gov.addFuses(fuses);
        gov.addBalanceFuse(VALDORA_MARKET_ID, address(balanceFuse));
        gov.grantMarketSubstrates(VALDORA_MARKET_ID, _toWords(_valdoraSubstrates()));

        if (_wireMarket7()) {
            gov.addBalanceFuse(ERC20_MARKET_ID, address(erc20BalanceFuse));
            bytes32[] memory words = new bytes32[](1);
            words[0] = PlasmaVaultConfigLib.addressToBytes32(_asset());
            gov.grantMarketSubstrates(ERC20_MARKET_ID, words);

            uint256[] memory marketIds = new uint256[](1);
            marketIds[0] = VALDORA_MARKET_ID;
            uint256[][] memory dependencies = new uint256[][](1);
            dependencies[0] = new uint256[](1);
            dependencies[0][0] = ERC20_MARKET_ID;
            gov.updateDependencyBalanceGraphs(marketIds, dependencies);
        }
        vm.stopPrank();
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

    /// @notice Refreshes market 70 (and market 7 when wired) in the vault cache, as MARKETS_UPDATER.
    function _refreshMarkets() internal {
        uint256[] memory ids;
        if (_wireMarket7()) {
            ids = new uint256[](2);
            ids[0] = VALDORA_MARKET_ID;
            ids[1] = ERC20_MARKET_ID;
        } else {
            ids = new uint256[](1);
            ids[0] = VALDORA_MARKET_ID;
        }
        vm.prank(MARKETS_UPDATER);
        vault.updateMarketsBalances(ids);
    }

    // ---
    // ACTION BUILDERS
    // ---

    /// @notice Deposit `amount_` of the Valdora asset into `valdora` through the executor, no share limit.
    function _actDeposit(uint256 amount_) internal view returns (FuseAction memory) {
        return _actDeposit(valdora, amount_, 0);
    }

    /// @notice Deposit `amount_` of the Valdora asset into `valdoraVault_`; `minSharesOut_` is the lower limit of the
    ///         share balance increase of the executor.
    function _actDeposit(
        address valdoraVault_,
        uint256 amount_,
        uint256 minSharesOut_
    ) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(
                    ValdoraSupplyFuse.enter,
                    (ValdoraSupplyFuseEnterData(valdoraVault_, amount_, minSharesOut_))
                )
            );
    }

    /// @notice Request a redemption of `shares_` of `valdora`, no limit on the recorded amount.
    function _actRequestRedeem(uint256 shares_) internal view returns (FuseAction memory) {
        return _actRequestRedeem(valdora, shares_, 0);
    }

    /// @notice Request a redemption of `shares_` of `valdoraVault_`; `minAssetAmount_` is the lower limit of the amount
    ///         Valdora records for the request.
    function _actRequestRedeem(
        address valdoraVault_,
        uint256 shares_,
        uint256 minAssetAmount_
    ) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(
                    ValdoraSupplyFuse.exit,
                    (ValdoraSupplyFuseExitData(valdoraVault_, shares_, minAssetAmount_))
                )
            );
    }

    /// @notice Cancel request `requestId_` of `valdora`.
    function _actCancel(uint64 requestId_) internal view returns (FuseAction memory) {
        return _actCancel(valdora, requestId_);
    }

    /// @notice Cancel request `requestId_` of `valdoraVault_`.
    function _actCancel(address valdoraVault_, uint64 requestId_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(ValdoraSupplyFuse.cancel, (ValdoraSupplyFuseCancelData(valdoraVault_, requestId_)))
            );
    }

    /// @notice Move the whole asset balance of the executor to the Plasma Vault (asset of `valdora`).
    function _actClaim() internal view returns (FuseAction memory) {
        return _actClaim(valdora);
    }

    /// @notice Move the whole asset balance of the executor to the Plasma Vault (asset of `valdoraVault_`).
    function _actClaim(address valdoraVault_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(claimFuse),
                abi.encodeCall(ValdoraClaimFuse.enter, (ValdoraClaimFuseEnterData(valdoraVault_)))
            );
    }

    /// @notice Create the executor of the vault (or return the existing one).
    function _actDeployExecutor() internal view returns (FuseAction memory) {
        return FuseAction(address(claimFuse), abi.encodeCall(ValdoraClaimFuse.deployExecutor, ()));
    }

    // ---
    // VALDORA ROLES
    // ---

    /// @notice Approves request `id_` of `valdora` at the recorded payout, as the redeem manager.
    function _approve(uint64 id_) internal {
        _approve(valdora, id_);
    }

    /// @notice Approves request `id_` of `valdoraVault_` at the recorded payout. The manager is funded with `deal`
    ///         for exactly the payout and approves exactly the payout.
    function _approve(address valdoraVault_, uint64 id_) internal {
        _approveWithPayout(valdoraVault_, id_, 0, false, _request(valdoraVault_, id_).assetAmount);
    }

    /// @notice Approves request `id_` of `valdora` at the settlement NAV `nav_` (18 decimals, 1e18 = 1.0).
    function _approveWithOverride(uint64 id_, uint256 nav_) internal {
        _approveWithOverride(valdora, id_, nav_);
    }

    /// @notice Approves request `id_` of `valdoraVault_` at the settlement NAV `nav_`. Valdora bounds the deviation
    ///         from the request time NAV (2% by default); a larger value reverts with `OverrideNavDeviationTooLarge`.
    function _approveWithOverride(address valdoraVault_, uint64 id_, uint256 nav_) internal {
        uint256 payout = Math.mulDiv(_request(valdoraVault_, id_).shares, nav_, 1e18);
        _approveWithPayout(valdoraVault_, id_, nav_, true, payout);
    }

    /// @notice Rejects request `id_` of `valdora` as the redeem manager; the shares are minted back to the requester.
    function _reject(uint64 id_) internal {
        _reject(valdora, id_);
    }

    /// @notice Rejects request `id_` of `valdoraVault_`.
    function _reject(address valdoraVault_, uint64 id_) internal {
        vm.prank(_redeemManager());
        IValdoraVaultTest(valdoraVault_).rejectRequest(id_);
    }

    /// @notice Sets the AUM of `valdora` as the aum updater (at most 2% per call and one call per cooldown).
    function _updateAum(uint256 newAum_) internal {
        _updateAum(valdora, newAum_);
    }

    /// @notice Sets the AUM of `valdoraVault_`.
    function _updateAum(address valdoraVault_, uint256 newAum_) internal {
        vm.prank(_aumUpdater());
        IValdoraVaultTest(valdoraVault_).updateAum(newAum_);
    }

    /// @notice Pauses `valdora` as its admin.
    function _pauseValdora() internal {
        _pauseValdora(valdora);
    }

    /// @notice Pauses `valdoraVault_` as its admin.
    function _pauseValdora(address valdoraVault_) internal {
        vm.prank(_valdoraAdmin());
        IValdoraVaultTest(valdoraVault_).pause();
    }

    /// @notice Unpauses `valdora` as its admin.
    function _unpauseValdora() internal {
        _unpauseValdora(valdora);
    }

    /// @notice Unpauses `valdoraVault_` as its admin.
    function _unpauseValdora(address valdoraVault_) internal {
        vm.prank(_valdoraAdmin());
        IValdoraVaultTest(valdoraVault_).unpause();
    }

    function _approveWithPayout(
        address valdoraVault_,
        uint64 id_,
        uint256 overrideNav_,
        bool hasOverride_,
        uint256 payout_
    ) private {
        address manager = _redeemManager();
        address token = IValdoraVaultTest(valdoraVault_).asset();
        deal(token, manager, IERC20(token).balanceOf(manager) + payout_);
        vm.startPrank(manager);
        IERC20(token).forceApprove(valdoraVault_, payout_);
        IValdoraVaultTest(valdoraVault_).approveRequest(id_, overrideNav_, hasOverride_);
        vm.stopPrank();
    }

    // ---
    // FRESH VALDORA VAULT
    // ---

    /// @notice Deploys a fresh Valdora vault: an ERC-1967 proxy over the implementation that stands behind the real
    ///         vault, initialized with the real role accounts, the maximal supply cap and no supply. Use it for the
    ///         cases the live vault cannot show (first deposit, request id 0, instant payout type, a second vault with
    ///         the same asset). It is not a substrate of market 70 until `_grantValdoraSubstrates` or
    ///         `_addValdoraSubstrate`.
    /// @param asset_ Asset of the new vault.
    /// @param vaultType_ 0 = instant payout (internally managed), 1 = request queue (externally managed).
    /// @return fresh_ Address of the proxy.
    function _deployFreshValdoraVault(address asset_, uint8 vaultType_) internal returns (address fresh_) {
        fresh_ = address(
            new ERC1967Proxy(
                _valdoraImplementation(),
                abi.encodeCall(
                    IValdoraVaultTest.initialize,
                    (
                        _valdoraAdmin(),
                        _aumUpdater(),
                        _redeemManager(),
                        _fundsManager(),
                        "Fresh Valdora",
                        "FRESH",
                        asset_,
                        type(uint256).max,
                        vaultType_
                    )
                )
            )
        );
    }

    /// @notice Replaces the substrates of market 70 (as FUSE_MANAGER).
    function _grantValdoraSubstrates(address[] memory vaults_) internal {
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).grantMarketSubstrates(VALDORA_MARKET_ID, _toWords(vaults_));
    }

    /// @notice Appends one Valdora vault to the substrates of market 70 (as FUSE_MANAGER).
    function _addValdoraSubstrate(address valdoraVault_) internal {
        address[] memory current = _valdoraVaults();
        address[] memory next = new address[](current.length + 1);
        for (uint256 i; i < current.length; ++i) {
            next[i] = current[i];
        }
        next[current.length] = valdoraVault_;
        _grantValdoraSubstrates(next);
    }

    // ---
    // READS
    // ---

    /// @notice Executor of the Plasma Vault, zero until the first deposit or `deployExecutor`.
    function _executor() internal view returns (address) {
        return address(uint160(uint256(vm.load(address(vault), EXECUTOR_SLOT))));
    }

    /// @notice Request record of `valdora`.
    function _request(uint64 id_) internal view returns (ValdoraRedemptionRequest memory) {
        return _request(valdora, id_);
    }

    /// @notice Request record of `valdoraVault_`; an unknown id returns an all-zero record.
    function _request(address valdoraVault_, uint64 id_) internal view returns (ValdoraRedemptionRequest memory) {
        return _valdoraRequest(valdoraVault_, id_);
    }

    /// @notice Id the next request of `valdora` gets (`requestCounter()`).
    function _requestCounter() internal view returns (uint64) {
        return IValdoraVaultTest(valdora).requestCounter();
    }

    /// @notice Shares of `valdora` held by the executor.
    function _executorShares() internal view returns (uint256) {
        return IERC20(valdora).balanceOf(_executor());
    }

    /// @notice Balance of the Valdora asset held by the executor.
    function _executorAssetBalance() internal view returns (uint256) {
        return IERC20(_asset()).balanceOf(_executor());
    }

    // ---
    // FUNDING
    // ---

    /// @notice Adds `amount_` of `token_` to `to_` with `deal`.
    function _fund(address token_, address to_, uint256 amount_) internal {
        deal(token_, to_, IERC20(token_).balanceOf(to_) + amount_);
    }

    /// @notice `USER` deposits `amount_` of the underlying into the Plasma Vault.
    function _deposit(uint256 amount_) internal {
        address token = _underlying();
        _fund(token, USER, amount_);
        vm.startPrank(USER);
        IERC20(token).forceApprove(address(vault), amount_);
        vault.deposit(amount_, USER);
        vm.stopPrank();
    }

    /// @notice `USER` withdraws `assets_` of the underlying from the Plasma Vault.
    function _userWithdraw(uint256 assets_) internal {
        vm.prank(USER);
        vault.withdraw(assets_, USER, USER);
    }

    /// @notice `USER` redeems `shares_` of the Plasma Vault.
    function _userRedeem(uint256 shares_) internal {
        vm.prank(USER);
        vault.redeem(shares_, USER, USER);
    }

    // ---
    // PRICES
    // ---

    /// @notice Price and decimals of a token in the vault middleware.
    function _priceOf(address token_) internal view returns (uint256 price_, uint256 decimals_) {
        (price_, decimals_) = oracle.getAssetPrice(token_);
    }

    /// @notice Replaces the price source of a token in the vault middleware (as OWNER).
    function _setPriceSource(address token_, address source_) internal {
        address[] memory assets = new address[](1);
        address[] memory sources = new address[](1);
        assets[0] = token_;
        sources[0] = source_;
        vm.prank(OWNER);
        oracle.setAssetsPricesSources(assets, sources);
    }

    /// @notice Sets a fixed price (8 decimals) as the price source of a token in the vault middleware.
    function _setPrice8(address token_, uint256 price8_) internal {
        _setPriceSource(token_, address(new FixedValuePriceFeed(int256(price8_ * 1e10))));
    }

    /// @notice Removes the price source of a token; the middleware then reverts `UnsupportedAsset` for it.
    function _removePriceSource(address token_) internal {
        vm.store(address(oracle), keccak256(abi.encode(token_, PRICE_SOURCES_SLOT)), bytes32(0));
    }

    // ---
    // NAV
    // ---

    /// @notice Compares NAV as left by the last `execute` (no extra refresh) with the independent calculation.
    function _assertNav(string memory step_) internal view {
        assertApproxEqAbs(_navVault(), _navCalculated(), _navToleranceAbs(), string.concat("NAV mismatch: ", step_));
    }

    /// @notice Refreshes the markets, then compares like `_assertNav`. For an event on the Valdora side (approval,
    ///         reject, AUM update) that no `execute` of the vault has refreshed.
    function _refreshAndAssertNav(string memory step_) internal {
        _refreshMarkets();
        _assertNav(step_);
    }

    /// @notice `totalAssets()` of the Plasma Vault in underlying units.
    function _navVault() internal view returns (uint256) {
        return vault.totalAssets();
    }

    /// @notice Independent NAV in underlying units: idle underlying plus the USD value of the position in Valdora
    ///         (shares, pending requests, asset on the executor) and of the Valdora asset held by the vault when it is
    ///         not the underlying, converted with the Chainlink feed of the underlying.
    function _navCalculated() internal view returns (uint256) {
        address underlying = _underlying();
        uint256 usd = _valdoraValueUsd() + _market7ValueUsd();
        return
            IERC20(underlying).balanceOf(address(vault)) +
            ValdoraNavCalculator.usdToAmount(usd, _decimalsOf(underlying), _feedOf(underlying));
    }

    /// @notice USD value (WAD) of the position of the executor in the Valdora vaults granted in market 70, per asset:
    ///         share value, pending requests and the asset balance of the executor (once per asset).
    function _valdoraValueUsd() internal view returns (uint256 usd_) {
        address executor = _executor();
        if (executor == address(0)) {
            return 0;
        }
        address[] memory vaults = _valdoraVaults();
        address[] memory assets = ValdoraNavCalculator.distinctAssets(vaults);
        for (uint256 i; i < assets.length; ++i) {
            uint256 amount = ValdoraNavCalculator.positionInAsset(vaults, executor, assets[i]);
            usd_ += ValdoraNavCalculator.amountToUsd(amount, _decimalsOf(assets[i]), _feedOf(assets[i]));
        }
    }

    /// @notice Valdora vaults granted as substrates of market 70.
    function _valdoraVaults() internal view returns (address[] memory vaults_) {
        bytes32[] memory words = IPlasmaVaultGovernance(address(vault)).getMarketSubstrates(VALDORA_MARKET_ID);
        vaults_ = new address[](words.length);
        for (uint256 i; i < words.length; ++i) {
            vaults_[i] = PlasmaVaultConfigLib.bytes32ToAddress(words[i]);
        }
    }

    /// @dev USD value (WAD) of the balances of the tokens granted in market 7, except the underlying; a token is
    ///      priced only for a non-zero balance, like the market 7 balance fuse.
    function _market7ValueUsd() private view returns (uint256 usd_) {
        if (!_wireMarket7()) {
            return 0;
        }
        bytes32[] memory words = IPlasmaVaultGovernance(address(vault)).getMarketSubstrates(ERC20_MARKET_ID);
        for (uint256 i; i < words.length; ++i) {
            address token = PlasmaVaultConfigLib.bytes32ToAddress(words[i]);
            if (token == _underlying()) {
                continue;
            }
            usd_ += ValdoraNavCalculator.amountToUsd(
                IERC20(token).balanceOf(address(vault)),
                _decimalsOf(token),
                _feedOf(token)
            );
        }
    }

    // ---
    // INTERNALS
    // ---

    function _valdoraRequest(address valdoraVault_, uint64 id_) private view returns (ValdoraRedemptionRequest memory) {
        return IValdoraVault(valdoraVault_).request(id_);
    }

    function _decimalsOf(address token_) internal view returns (uint256) {
        return ValdoraNavCalculator.decimalsOf(token_);
    }

    function _toWords(address[] memory vaults_) private pure returns (bytes32[] memory words_) {
        words_ = new bytes32[](vaults_.length);
        for (uint256 i; i < vaults_.length; ++i) {
            words_[i] = PlasmaVaultConfigLib.addressToBytes32(vaults_[i]);
        }
    }

    function _addr(address a_) private pure returns (address[] memory r_) {
        r_ = new address[](1);
        r_[0] = a_;
    }
}

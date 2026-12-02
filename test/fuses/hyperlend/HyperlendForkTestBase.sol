// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {IPriceFeed} from "../../../contracts/price_oracle/price_feed/IPriceFeed.sol";
import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {FeeAccount} from "../../../contracts/managers/fee/FeeAccount.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {ERC20BalanceFuse} from "../../../contracts/fuses/erc20/Erc20BalanceFuse.sol";
import {
    TransientStorageSetInputsFuse,
    TransientStorageSetInputsFuseEnterData
} from "../../../contracts/fuses/transient_storage/TransientStorageSetInputsFuse.sol";
import {
    IporFusionAccessManagerInitializerLibV1,
    InitializationData,
    DataForInitialization,
    PlasmaVaultAddress
} from "../../../contracts/vaults/initializers/IporFusionAccessManagerInitializerLibV1.sol";
import {
    HyperlendSupplyFuse,
    HyperlendSupplyFuseEnterData,
    HyperlendSupplyFuseExitData
} from "../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {
    HyperlendBorrowFuse,
    HyperlendBorrowFuseEnterData,
    HyperlendBorrowFuseExitData
} from "../../../contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
import {HyperlendCollateralFuse} from "../../../contracts/fuses/hyperlend/HyperlendCollateralFuse.sol";
import {
    HyperlendRepayWithATokensFuse,
    HyperlendRepayWithATokensFuseEnterData
} from "../../../contracts/fuses/hyperlend/HyperlendRepayWithATokensFuse.sol";
import {HyperlendBalanceFuse} from "../../../contracts/fuses/hyperlend/HyperlendBalanceFuse.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {IHyperlendPool} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPool.sol";
import {IHyperlendPoolDataProvider} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPoolDataProvider.sol";
import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @dev Hyperlend oracle reads the legacy Chainlink-style `latestAnswer`; the vault middleware reads `latestRoundData`
interface IHyperlendLegacyFeed {
    function latestAnswer() external view returns (int256);
}

/// @title HyperlendForkTestBase
/// @notice Shared base of the IL-9776 Hyperlend fork suites. Forks HyperEVM at `BASE_FORK_BLOCK + _forkBlock()`,
///         deploys a USDC PlasmaVault with its OWN PriceOracleMiddleware (RedStone sources for WHYPE and USDC),
///         the five Hyperlend fuses, the ERC20 balance fuse (market 7) and the transient inputs fuse, and wires roles,
///         substrates and the dependency graph 63 -> 7.
/// @dev Contains no tests. Each concrete suite MUST override `_forkBlock()` with its own offset (see the plan block
///      table) so suites do not share a fork backend. Prices: the vault view is moved with `_mockVaultPrice`
///      (middleware reads `latestRoundData`), the Hyperlend view with `_mockHyperlendPrice` (its oracle reads
///      `latestAnswer`); `_mockBothPrices` moves both. No `vm.warp` is used here; a suite that needs it must be a
///      separate contract with a single test and its own block.
abstract contract HyperlendForkTestBase is Test {
    // ------------------------------------------------------------------ constants

    uint256 internal constant HYPERLEND_MARKET_ID = IporFusionMarkets.HYPERLEND;
    uint256 internal constant ERC20_MARKET_ID = IporFusionMarkets.ERC20_VAULT_BALANCE;
    uint256 internal constant VARIABLE_RATE = 2;
    /// @dev aToken / debt token rounding tolerance in asset units (ray rounding is 1 wei, keep a small margin)
    uint256 internal constant ROUNDING_TOLERANCE = 5;
    uint256 internal constant WAD = 1e18;
    uint8 internal constant WHYPE_DECIMALS = 18;
    uint8 internal constant USDC_DECIMALS = 6;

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

    // ------------------------------------------------------------------ deployed state

    PlasmaVault internal vault;
    address internal accessManager;
    address internal withdrawManager;
    PriceOracleMiddleware internal oracle;

    HyperlendSupplyFuse internal supplyFuse;
    HyperlendBorrowFuse internal borrowFuse;
    HyperlendCollateralFuse internal collateralFuse;
    HyperlendRepayWithATokensFuse internal repayFuse;
    HyperlendBalanceFuse internal balanceFuse;
    ERC20BalanceFuse internal erc20BalanceFuse;
    TransientStorageSetInputsFuse internal inputsFuse;

    // ------------------------------------------------------------------ overridable configuration

    /// @notice Offset added to `BASE_FORK_BLOCK`; every suite returns its own value (T03 +0, smoke +1, T11 +2 ...)
    function _forkBlock() internal view virtual returns (uint256);

    /// @notice Global LTV cap passed to the supply, borrow and collateral fuses
    function _globalMaxLtv() internal view virtual returns (uint256) {
        return 0.98e18;
    }

    /// @notice Substrates granted to market 63; default WHYPE and USDC Asset words
    function _marketSubstrates() internal view virtual returns (bytes32[] memory substrates_) {
        substrates_ = new bytes32[](2);
        substrates_[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        substrates_[1] = HyperlendSubstrateLib.encodeAsset(C.USDC);
    }

    // ------------------------------------------------------------------ setUp

    function setUp() public virtual {
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), C.BASE_FORK_BLOCK + _forkBlock());
        _deployOracle();
        _deployVault();
        _setupRoles();
        _deployFuses();
        _configureVault();
    }

    function _deployOracle() internal {
        oracle = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(OWNER, address(0));
        vm.startPrank(OWNER);
        PriceOracleMiddlewareHelper.addSource(oracle, C.WHYPE, C.REDSTONE_HYPE_FEED);
        PriceOracleMiddlewareHelper.addSource(oracle, C.USDC, C.REDSTONE_USDC_FEED);
        vm.stopPrank();
    }

    function _deployVault() internal {
        (vault, withdrawManager) = PlasmaVaultHelper.deployMinimalPlasmaVault(
            DeployMinimalPlasmaVaultParams({
                underlyingToken: C.USDC,
                underlyingTokenName: "USDC",
                priceOracleMiddleware: address(oracle),
                atomist: ATOMIST
            })
        );
        accessManager = vault.authority();
    }

    function _setupRoles() internal {
        DataForInitialization memory data;
        data.isPublic = true;
        data.iporDaos = _one(DAO);
        data.admins = _one(ADMIN);
        data.owners = _one(OWNER);
        data.atomists = _one(ATOMIST);
        data.alphas = _one(ALPHA);
        data.whitelist = new address[](0);
        data.guardians = _one(GUARDIAN);
        data.fuseManagers = _one(FUSE_MANAGER);
        data.claimRewards = new address[](0);
        data.transferRewardsManagers = new address[](0);
        data.configInstantWithdrawalFusesManagers = _one(CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        data.updateMarketsBalancesAccounts = _one(MARKETS_UPDATER);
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

    function _deployFuses() internal {
        address provider = C.POOL_ADDRESSES_PROVIDER;
        uint256 maxLtv = _globalMaxLtv();
        supplyFuse = new HyperlendSupplyFuse(HYPERLEND_MARKET_ID, provider, maxLtv);
        borrowFuse = new HyperlendBorrowFuse(HYPERLEND_MARKET_ID, provider, maxLtv);
        collateralFuse = new HyperlendCollateralFuse(HYPERLEND_MARKET_ID, provider, maxLtv);
        repayFuse = new HyperlendRepayWithATokensFuse(HYPERLEND_MARKET_ID, provider);
        balanceFuse = new HyperlendBalanceFuse(HYPERLEND_MARKET_ID, provider);
        erc20BalanceFuse = new ERC20BalanceFuse(ERC20_MARKET_ID);
        inputsFuse = new TransientStorageSetInputsFuse();
    }

    function _configureVault() internal {
        address[] memory fuses = new address[](6);
        fuses[0] = address(supplyFuse);
        fuses[1] = address(borrowFuse);
        fuses[2] = address(collateralFuse);
        fuses[3] = address(repayFuse);
        fuses[4] = address(inputsFuse);
        fuses[5] = address(erc20BalanceFuse);

        PlasmaVaultGovernance gov = PlasmaVaultGovernance(address(vault));
        vm.startPrank(FUSE_MANAGER);
        gov.addFuses(fuses);
        gov.addBalanceFuse(HYPERLEND_MARKET_ID, address(balanceFuse));
        gov.addBalanceFuse(ERC20_MARKET_ID, address(erc20BalanceFuse));
        gov.grantMarketSubstrates(HYPERLEND_MARKET_ID, _marketSubstrates());

        bytes32[] memory erc20Substrates = new bytes32[](1);
        erc20Substrates[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        gov.grantMarketSubstrates(ERC20_MARKET_ID, erc20Substrates);

        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = HYPERLEND_MARKET_ID;
        uint256[][] memory deps = new uint256[][](1);
        deps[0] = new uint256[](1);
        deps[0][0] = ERC20_MARKET_ID;
        gov.updateDependencyBalanceGraphs(marketIds, deps);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ execution helpers

    /// @notice Executes actions through `PlasmaVault.execute` as the alpha
    function _execute(FuseAction[] memory actions_) internal {
        vm.prank(ALPHA);
        vault.execute(actions_);
    }

    /// @notice Executes a single action as the alpha
    function _execute(FuseAction memory action_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        _execute(actions);
    }

    /// @notice Expects `execute` to revert with the given custom-error selector (asserted by selector only)
    function _executeExpectRevert(FuseAction[] memory actions_, bytes4 selector_) internal {
        vm.prank(ALPHA);
        vm.expectRevert(selector_);
        vault.execute(actions_);
    }

    /// @notice Single-action variant of `_executeExpectRevert`
    function _executeExpectRevert(FuseAction memory action_, bytes4 selector_) internal {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        _executeExpectRevert(actions, selector_);
    }

    /// @notice Executes actions as the alpha and returns the logs emitted during the call
    function _executeRecordLogs(FuseAction[] memory actions_) internal returns (Vm.Log[] memory logs_) {
        vm.recordLogs();
        _execute(actions_);
        logs_ = vm.getRecordedLogs();
    }

    /// @notice True when `logs_` contains a log from `emitter_` with topic0 `topic0_`
    function _hasLog(Vm.Log[] memory logs_, address emitter_, bytes32 topic0_) internal pure returns (bool) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == emitter_ && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic0_) {
                return true;
            }
        }
        return false;
    }

    // ------------------------------------------------------------------ action builders (direct)

    function _supplyAction(address asset_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(HyperlendSupplyFuse.enter, (HyperlendSupplyFuseEnterData(asset_, amount_)))
            );
    }

    function _withdrawAction(address asset_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(HyperlendSupplyFuse.exit, (HyperlendSupplyFuseExitData(asset_, amount_)))
            );
    }

    function _borrowAction(address asset_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(borrowFuse),
                abi.encodeCall(HyperlendBorrowFuse.enter, (HyperlendBorrowFuseEnterData(asset_, amount_)))
            );
    }

    /// @notice Repay with underlying (borrow fuse `exit`)
    function _repayAction(address asset_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(borrowFuse),
                abi.encodeCall(HyperlendBorrowFuse.exit, (HyperlendBorrowFuseExitData(asset_, amount_)))
            );
    }

    function _enableCollateralAction(address asset_) internal view returns (FuseAction memory) {
        return FuseAction(address(collateralFuse), abi.encodeCall(HyperlendCollateralFuse.enter, (asset_)));
    }

    function _disableCollateralAction(address asset_) internal view returns (FuseAction memory) {
        return FuseAction(address(collateralFuse), abi.encodeCall(HyperlendCollateralFuse.exit, (asset_)));
    }

    function _repayWithATokensAction(
        address asset_,
        uint256 amount_,
        uint256 minAmount_
    ) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(repayFuse),
                abi.encodeCall(
                    HyperlendRepayWithATokensFuse.enter,
                    (HyperlendRepayWithATokensFuseEnterData(asset_, amount_, minAmount_))
                )
            );
    }

    // ------------------------------------------------------------------ action builders (transient)

    /// @notice Action writing `inputs_` into transient storage of `fuse_` (must precede the transient action)
    function _setInputsAction(address fuse_, bytes32[] memory inputs_) internal view returns (FuseAction memory) {
        address[] memory fuses = new address[](1);
        fuses[0] = fuse_;
        bytes32[][] memory inputsByFuse = new bytes32[][](1);
        inputsByFuse[0] = inputs_;
        return
            FuseAction(
                address(inputsFuse),
                abi.encodeCall(
                    TransientStorageSetInputsFuse.enter,
                    (TransientStorageSetInputsFuseEnterData(fuses, inputsByFuse))
                )
            );
    }

    /// @notice Supply through `enterTransient`: returns [setInputs, enterTransient]
    function _supplyTransientActions(address asset_, uint256 amount_) internal view returns (FuseAction[] memory a_) {
        return _transientPair(address(supplyFuse), _assetAmountInputs(asset_, amount_), "enterTransient()");
    }

    /// @notice Withdraw through `exitTransient`: returns [setInputs, exitTransient]
    function _withdrawTransientActions(address asset_, uint256 amount_) internal view returns (FuseAction[] memory a_) {
        return _transientPair(address(supplyFuse), _assetAmountInputs(asset_, amount_), "exitTransient()");
    }

    /// @notice Borrow through `enterTransient`: returns [setInputs, enterTransient]
    function _borrowTransientActions(address asset_, uint256 amount_) internal view returns (FuseAction[] memory a_) {
        return _transientPair(address(borrowFuse), _assetAmountInputs(asset_, amount_), "enterTransient()");
    }

    /// @notice Repay through `exitTransient` of the borrow fuse: returns [setInputs, exitTransient]
    function _repayTransientActions(address asset_, uint256 amount_) internal view returns (FuseAction[] memory a_) {
        return _transientPair(address(borrowFuse), _assetAmountInputs(asset_, amount_), "exitTransient()");
    }

    /// @notice Enable collateral through `enterTransient`: returns [setInputs, enterTransient]
    function _enableCollateralTransientActions(address asset_) internal view returns (FuseAction[] memory a_) {
        bytes32[] memory inputs = new bytes32[](1);
        inputs[0] = bytes32(uint256(uint160(asset_)));
        return _transientPair(address(collateralFuse), inputs, "enterTransient()");
    }

    /// @notice Disable collateral through `exitTransient`: returns [setInputs, exitTransient]
    function _disableCollateralTransientActions(address asset_) internal view returns (FuseAction[] memory a_) {
        bytes32[] memory inputs = new bytes32[](1);
        inputs[0] = bytes32(uint256(uint160(asset_)));
        return _transientPair(address(collateralFuse), inputs, "exitTransient()");
    }

    function _assetAmountInputs(address asset_, uint256 amount_) internal pure returns (bytes32[] memory inputs_) {
        inputs_ = new bytes32[](2);
        inputs_[0] = bytes32(uint256(uint160(asset_)));
        inputs_[1] = bytes32(amount_);
    }

    function _transientPair(
        address fuse_,
        bytes32[] memory inputs_,
        string memory signature_
    ) internal view returns (FuseAction[] memory a_) {
        a_ = new FuseAction[](2);
        a_[0] = _setInputsAction(fuse_, inputs_);
        a_[1] = FuseAction(fuse_, abi.encodeWithSignature(signature_));
    }

    /// @notice Concatenates two action arrays
    function _concat(FuseAction[] memory a_, FuseAction[] memory b_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](a_.length + b_.length);
        for (uint256 i; i < a_.length; ++i) {
            r_[i] = a_[i];
        }
        for (uint256 j; j < b_.length; ++j) {
            r_[a_.length + j] = b_[j];
        }
    }

    // ------------------------------------------------------------------ governance helpers

    /// @notice Replaces the substrates of market 63 (grant is a full replace of the granted list)
    function _grantSubstrates(bytes32[] memory substrates_) internal {
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).grantMarketSubstrates(HYPERLEND_MARKET_ID, substrates_);
    }

    /// @notice Grants WHYPE and USDC Asset substrates plus one canonical MaxLtv word
    function _grantSubstratesWithMaxLtv(uint256 maxLtv_) internal {
        bytes32[] memory s = new bytes32[](3);
        s[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        s[1] = HyperlendSubstrateLib.encodeAsset(C.USDC);
        s[2] = HyperlendSubstrateLib.encodeMaxLtv(maxLtv_);
        _grantSubstrates(s);
    }

    /// @notice Grants WHYPE and USDC Asset substrates plus an arbitrary raw word (malformed MaxLtv words etc.)
    function _grantSubstratesWithRawWord(bytes32 rawWord_) internal {
        bytes32[] memory s = new bytes32[](3);
        s[0] = HyperlendSubstrateLib.encodeAsset(C.WHYPE);
        s[1] = HyperlendSubstrateLib.encodeAsset(C.USDC);
        s[2] = rawWord_;
        _grantSubstrates(s);
    }

    /// @notice Configures the instant withdraw list (order matters); each entry is `[amount placeholder, asset]`
    function _configureInstantWithdraw(address[] memory assets_) internal {
        InstantWithdrawalFusesParamsStruct[] memory cfg = new InstantWithdrawalFusesParamsStruct[](assets_.length);
        for (uint256 i; i < assets_.length; ++i) {
            bytes32[] memory params = new bytes32[](2);
            params[0] = bytes32(0);
            params[1] = bytes32(uint256(uint160(assets_[i])));
            cfg[i] = InstantWithdrawalFusesParamsStruct({fuse: address(supplyFuse), params: params});
        }
        vm.prank(CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        PlasmaVaultGovernance(address(vault)).configureInstantWithdrawalFuses(cfg);
    }

    /// @notice Refreshes the Hyperlend market balance (and the ERC20 market it depends on) in the vault cache
    function _refreshMarkets() internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = HYPERLEND_MARKET_ID;
        vm.prank(MARKETS_UPDATER);
        vault.updateMarketsBalances(ids);
    }

    /// @notice Refreshes and returns `totalAssetsInMarket(63)`, in USDC units
    function _marketValue() internal returns (uint256) {
        _refreshMarkets();
        return vault.totalAssetsInMarket(HYPERLEND_MARKET_ID);
    }

    // ------------------------------------------------------------------ funding

    /// @notice Gives the vault wallet `amount_` of `asset_` via `deal` (no deposit, no share minted)
    function _dealToVault(address asset_, uint256 amount_) internal {
        deal(asset_, address(vault), amount_);
    }

    /// @notice Deposits `amount_` USDC from USER into the vault (mints shares, raises totalAssets)
    function _depositUsdc(uint256 amount_) internal {
        deal(C.USDC, USER, amount_);
        vm.startPrank(USER);
        IERC20(C.USDC).approve(address(vault), amount_);
        vault.deposit(amount_, USER);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ position configurations

    /// @notice Position A: the vault holds `whypeAmount_` WHYPE (dealt) and supplies all of it; collateral turns on
    ///         by itself on the first supply. Debt (USDC) is NOT opened here.
    function _openWhypeCollateral(uint256 whypeAmount_) internal {
        _dealToVault(C.WHYPE, whypeAmount_);
        _execute(_supplyAction(C.WHYPE, whypeAmount_));
    }

    /// @notice Position A complete: WHYPE collateral and a USDC borrow
    function _openWhypeCollateralUsdcDebt(uint256 whypeAmount_, uint256 usdcBorrow_) internal {
        _openWhypeCollateral(whypeAmount_);
        _execute(_borrowAction(C.USDC, usdcBorrow_));
    }

    /// @notice Position B: the vault holds `usdcAmount_` USDC (dealt) and supplies all of it
    function _openUsdcCollateral(uint256 usdcAmount_) internal {
        _dealToVault(C.USDC, usdcAmount_);
        _execute(_supplyAction(C.USDC, usdcAmount_));
    }

    /// @notice Position B complete: USDC collateral and a WHYPE borrow
    function _openUsdcCollateralWhypeDebt(uint256 usdcAmount_, uint256 whypeBorrow_) internal {
        _openUsdcCollateral(usdcAmount_);
        _execute(_borrowAction(C.WHYPE, whypeBorrow_));
    }

    // ------------------------------------------------------------------ Hyperlend position reads

    function _aToken(address asset_) internal view returns (address aToken_) {
        (aToken_, , ) = IHyperlendPoolDataProvider(C.POOL_DATA_PROVIDER).getReserveTokensAddresses(asset_);
    }

    function _debtToken(address asset_) internal view returns (address debtToken_) {
        (, , debtToken_) = IHyperlendPoolDataProvider(C.POOL_DATA_PROVIDER).getReserveTokensAddresses(asset_);
    }

    /// @notice aToken balance of the vault (supplied amount incl. interest, nominal minus up to 1 wei)
    function _supplied(address asset_) internal view returns (uint256) {
        return IERC20(_aToken(asset_)).balanceOf(address(vault));
    }

    /// @notice Variable debt of the vault (nominal plus up to 1 wei)
    function _debt(address asset_) internal view returns (uint256) {
        return IERC20(_debtToken(asset_)).balanceOf(address(vault));
    }

    /// @notice Collateral flag of the vault on Hyperlend for `asset_`
    function _collateralFlag(address asset_) internal view returns (bool flag_) {
        (, , , , , , , , flag_) = IHyperlendPoolDataProvider(C.POOL_DATA_PROVIDER).getUserReserveData(
            asset_,
            address(vault)
        );
    }

    /// @notice Hyperlend health factor of the vault (WAD)
    function _healthFactor() internal view returns (uint256 hf_) {
        (, , , , , hf_) = IHyperlendPool(C.POOL).getUserAccountData(address(vault));
    }

    // ------------------------------------------------------------------ prices and independent USD arithmetic

    function _feedOf(address asset_) internal pure returns (address) {
        return asset_ == C.WHYPE ? C.REDSTONE_HYPE_FEED : C.REDSTONE_USDC_FEED;
    }

    function _decimalsOf(address asset_) internal view returns (uint256) {
        return ERC20(asset_).decimals();
    }

    /// @notice Current USD price of `asset_` with 8 decimals as the vault view sees it (honours `_mockVaultPrice`)
    function _price8(address asset_) internal view returns (uint256) {
        (, int256 p, , , ) = IPriceFeed(_feedOf(asset_)).latestRoundData();
        return uint256(p);
    }

    /// @notice Moves the VAULT view of a price (PriceOracleMiddleware reads `latestRoundData`); 8-decimal USD price
    function _mockVaultPrice(address asset_, uint256 price8_) internal {
        vm.mockCall(
            _feedOf(asset_),
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint80(1), int256(price8_), block.timestamp, block.timestamp, uint80(1))
        );
    }

    /// @notice Moves the HYPERLEND view of a price (its oracle reads `latestAnswer`); 8-decimal USD price
    function _mockHyperlendPrice(address asset_, uint256 price8_) internal {
        vm.mockCall(
            _feedOf(asset_),
            abi.encodeWithSelector(IHyperlendLegacyFeed.latestAnswer.selector),
            abi.encode(int256(price8_))
        );
    }

    /// @notice Moves both views to the same price
    function _mockBothPrices(address asset_, uint256 price8_) internal {
        _mockVaultPrice(asset_, price8_);
        _mockHyperlendPrice(asset_, price8_);
    }

    /// @notice USD value (WAD) of `amount_` of `asset_`: amount * price8 * 1e18 / (10^decimals * 1e8), rounded down
    function _usdValue(address asset_, uint256 amount_) internal view returns (uint256) {
        return (amount_ * _price8(asset_) * WAD) / (10 ** _decimalsOf(asset_) * 1e8);
    }

    /// @notice Amount of `asset_` worth `usd_` (WAD USD), rounded down
    function _amountForUsd(address asset_, uint256 usd_) internal view returns (uint256) {
        return (usd_ * 10 ** _decimalsOf(asset_) * 1e8) / (_price8(asset_) * WAD);
    }

    /// @notice Converts WAD USD into vault underlying (USDC) units
    function _usdToUnderlying(uint256 usd_) internal view returns (uint256) {
        return _amountForUsd(C.USDC, usd_);
    }

    /// @notice Net position value in USDC units from raw balances: max(0, supplied USD - debt USD), floored at zero
    function _expectedNetUnderlying() internal view returns (uint256) {
        uint256 supplyUsd = _usdValue(C.WHYPE, _supplied(C.WHYPE)) + _usdValue(C.USDC, _supplied(C.USDC));
        uint256 debtUsd = _usdValue(C.WHYPE, _debt(C.WHYPE)) + _usdValue(C.USDC, _debt(C.USDC));
        return supplyUsd > debtUsd ? _usdToUnderlying(supplyUsd - debtUsd) : 0;
    }

    // ------------------------------------------------------------------ misc

    function _one(address a_) internal pure returns (address[] memory r_) {
        r_ = new address[](1);
        r_[0] = a_;
    }
}

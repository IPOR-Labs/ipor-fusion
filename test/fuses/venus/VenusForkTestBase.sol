// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {
    MoonwellSupplyFuse,
    MoonwellSupplyFuseEnterData,
    MoonwellSupplyFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {
    MoonwellBorrowFuse,
    MoonwellBorrowFuseEnterData,
    MoonwellBorrowFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {
    MoonwellEnableMarketFuse,
    MoonwellEnableMarketFuseEnterData,
    MoonwellEnableMarketFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {MoonwellBalanceFuse} from "../../../contracts/fuses/moonwell/MoonwellBalanceFuse.sol";
import {ERC20BalanceFuse} from "../../../contracts/fuses/erc20/Erc20BalanceFuse.sol";
import {
    TransientStorageSetInputsFuse,
    TransientStorageSetInputsFuseEnterData
} from "../../../contracts/fuses/transient_storage/TransientStorageSetInputsFuse.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken, IVenusComptroller, IVenusOracle} from "./VenusTestInterfaces.sol";
import {VenusFixedPriceFeed, VenusTransientOutputsProbeFuse} from "./VenusTestMocks.sol";

/// @title VenusForkTestBase
/// @notice Shared base of the IL-9833 Venus core pool fork suites (BNB Chain). Deploys a real PlasmaVault with USDT as
///         the base asset, its OWN PriceOracleMiddleware (four Chainlink feeds), the four Moonwell fuses on
///         market `IporFusionMarkets.VENUS_CORE` (64), the ERC20 balance fuse on market 7 (USDC, BTCB, WBNB), the
///         dependency edge 64 -> 7, the transient inputs fuse and a probe fuse, and deposits 100 000 USDT as the user.
/// @dev Contains no tests.
///      Fork block rule: `vm.envOr("BSC_FORK_BLOCK_BASE", C.BASE_FORK_BLOCK) + _forkBlockOffset()`. CI never
///      sets `BSC_FORK_BLOCK_BASE`, so it runs on the pinned block; the variable is a local override for a node
///      without archive state. Every concrete suite returns its own offset (range +40..+61 belongs to Venus; the
///      Lista suites use 0..39). A test that calls `vm.warp` or `vm.roll` must be the only test of its contract:
///      suites with the same RPC and block share a fork backend and time travel leaks between them when they run in
///      parallel.
///      Expected values are computed by the test from Venus views (`getAccountSnapshot` after `accrueInterest`) and
///      from the middleware prices of the vault; the helpers never call the balance fuse or `balanceOfUnderlying`
///      on the fuse path.
abstract contract VenusForkTestBase is Test {
    using PlasmaVaultHelper for PlasmaVault;
    using IporFusionAccessManagerHelper for IporFusionAccessManager;

    // ------------------------------------------------------------------ constants

    uint256 internal constant MARKET = IporFusionMarkets.VENUS_CORE;
    uint256 internal constant ERC20_MARKET = IporFusionMarkets.ERC20_VAULT_BALANCE;

    IVenusComptroller internal constant COMPTROLLER = IVenusComptroller(C.COMPTROLLER);

    /// @dev USDT deposited by the user in `setUp`
    uint256 internal constant USER_DEPOSIT = 100_000e18;
    /// @dev Tolerance of the market 64 value check: one vToken unit is about 2.7e8 wei of the stablecoins and about
    ///      1e10 wei of WBNB, but one vWBNB unit is worth far more than 2e10 wei of USDT. The tolerance holds because
    ///      the judge and the fuse floor the same per-vToken product, not because 2e10 wei covers one vWBNB unit
    uint256 internal constant VALUE_TOLERANCE = 2e10;
    /// @dev Tolerance of checks that involve the vault price conversion (USD with 8 decimals price units)
    uint256 internal constant TOTALS_TOLERANCE = 1e12;

    /// @dev Collateral and borrow of `_openBtcbUsdtPosition`
    uint256 internal constant OPEN_COLLATERAL_BTCB = 1e18;
    uint256 internal constant OPEN_BORROW_USDT = 10_000e18;

    /// @dev Venus action ids used by `_pauseAction`
    uint8 internal constant ACTION_MINT = 0;
    uint8 internal constant ACTION_REDEEM = 1;
    uint8 internal constant ACTION_BORROW = 2;
    uint8 internal constant ACTION_REPAY = 3;
    uint8 internal constant ACTION_ENTER_MARKET = 7;

    /// @dev Preconditions: headroom and liquidity the suites rely on, in underlying units of each vToken
    uint256 internal constant ROOM_STABLE = 200_000e18;
    uint256 internal constant ROOM_BTCB = 20e18;
    uint256 internal constant ROOM_WBNB = 200e18;

    // ------------------------------------------------------------------ deployed state

    PlasmaVault internal vault;
    PriceOracleMiddleware internal middleware;
    IporFusionAccessManager internal accessManager;

    MoonwellSupplyFuse internal supplyFuse;
    MoonwellBorrowFuse internal borrowFuse;
    MoonwellEnableMarketFuse internal enableFuse;
    MoonwellBalanceFuse internal balanceFuse;
    ERC20BalanceFuse internal erc20BalanceFuse;
    TransientStorageSetInputsFuse internal inputsFuse;
    VenusTransientOutputsProbeFuse internal probeFuse;

    // ------------------------------------------------------------------ overridable configuration

    /// @notice Offset added to the fork base; every suite returns its own value from the plan block table
    function _forkBlockOffset() internal pure virtual returns (uint256);

    /// @notice Minimum health factor of the fuses (IL-9860). With the 0.80 liquidation threshold of USDT, BTCB and
    ///         WBNB it allows a debt up to 0.80 / 1.15 = 0.6957 of the collateral. A suite that pins the venue's own
    ///         edge (the venue limit, not the minimum) overrides it with 1e18.
    function _minHealthFactor() internal pure virtual returns (uint256) {
        return 1.15e18;
    }

    /// @notice Substrates granted to market 64; default vUSDT, vUSDC, vBTC and vWBNB
    function _marketSubstrates() internal view virtual returns (bytes32[] memory substrates_) {
        substrates_ = new bytes32[](4);
        substrates_[0] = _b(C.V_USDT);
        substrates_[1] = _b(C.V_USDC);
        substrates_[2] = _b(C.V_BTC);
        substrates_[3] = _b(C.V_WBNB);
    }

    // ------------------------------------------------------------------ setUp

    function setUp() public virtual {
        vm.createSelectFork(
            vm.envString("BSC_PROVIDER_URL"),
            vm.envOr("BSC_FORK_BLOCK_BASE", C.BASE_FORK_BLOCK) + _forkBlockOffset()
        );
        _checkVenusPreconditions();
        _deployMiddleware();
        _deployVault();
        _deployFuses();
        _configureVault();
        _initialDeposit();
    }

    /// @notice Underlying asset of the vault; USDT in every suite except the one whose vault asset is a vToken
    function _vaultUnderlying() internal pure virtual returns (address) {
        return C.USDT;
    }

    /// @notice First deposit of the suite, in the vault underlying
    function _initialDeposit() internal virtual {
        _depositUsdt(USER_DEPOSIT);
    }

    /// @dev A Venus state that differs from the research block shows up here as a failed precondition and
    ///      not as an accidental failure of a test
    function _checkVenusPreconditions() internal {
        assertEq(COMPTROLLER.treasuryPercent(), 0, "precondition: treasury fee is zero");
        _checkVToken(C.V_USDT, ROOM_STABLE);
        _checkVToken(C.V_USDC, ROOM_STABLE);
        _checkVToken(C.V_BTC, ROOM_BTCB);
        _checkVToken(C.V_WBNB, ROOM_WBNB);
    }

    function _checkVToken(address vToken_, uint256 room_) private {
        uint8[5] memory actions = [ACTION_MINT, ACTION_REDEEM, ACTION_BORROW, ACTION_REPAY, ACTION_ENTER_MARKET];
        for (uint256 i; i < actions.length; ++i) {
            assertFalse(COMPTROLLER.actionPaused(vToken_, actions[i]), "precondition: action not paused");
        }
        IVenusVToken v = IVenusVToken(vToken_);
        uint256 supplied = (v.totalSupply() * v.exchangeRateStored()) / 1e18;
        uint256 supplyCap = COMPTROLLER.supplyCaps(vToken_);
        assertGe(supplyCap > supplied ? supplyCap - supplied : 0, room_, "precondition: supply cap headroom");
        uint256 borrowed = v.totalBorrows();
        uint256 borrowCap = COMPTROLLER.borrowCaps(vToken_);
        assertGe(borrowCap > borrowed ? borrowCap - borrowed : 0, room_, "precondition: borrow cap headroom");
        assertGe(v.getCash(), room_, "precondition: cash");
    }

    function _deployMiddleware() private {
        vm.startPrank(TestAddresses.ATOMIST);
        middleware = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(TestAddresses.ATOMIST, address(0));
        PriceOracleMiddlewareHelper.addSource(middleware, C.USDT, C.CL_USDT);
        PriceOracleMiddlewareHelper.addSource(middleware, C.USDC, C.CL_USDC);
        PriceOracleMiddlewareHelper.addSource(middleware, C.WBNB, C.CL_BNB);
        PriceOracleMiddlewareHelper.addSource(middleware, C.BTCB, C.CL_BTC);
        vm.stopPrank();
    }

    function _deployVault() private {
        vm.startPrank(TestAddresses.ATOMIST);
        address withdrawManager;
        (vault, withdrawManager) = PlasmaVaultHelper.deployMinimalPlasmaVault(
            DeployMinimalPlasmaVaultParams({
                underlyingToken: _vaultUnderlying(),
                underlyingTokenName: "USDT",
                priceOracleMiddleware: address(middleware),
                atomist: TestAddresses.ATOMIST
            })
        );
        accessManager = vault.accessManagerOf();
        accessManager.setupInitRoles(
            vault,
            withdrawManager,
            address(new RewardsClaimManager(address(accessManager), address(vault)))
        );
        vm.stopPrank();
    }

    function _deployFuses() private {
        supplyFuse = new MoonwellSupplyFuse(MARKET, C.COMPTROLLER, _minHealthFactor());
        borrowFuse = new MoonwellBorrowFuse(MARKET, C.COMPTROLLER, _minHealthFactor());
        enableFuse = new MoonwellEnableMarketFuse(MARKET, C.COMPTROLLER, _minHealthFactor());
        balanceFuse = new MoonwellBalanceFuse(MARKET);
        erc20BalanceFuse = new ERC20BalanceFuse(ERC20_MARKET);
        inputsFuse = new TransientStorageSetInputsFuse();
        probeFuse = new VenusTransientOutputsProbeFuse(MARKET);
    }

    function _configureVault() private {
        address[] memory fuses = new address[](6);
        fuses[0] = address(supplyFuse);
        fuses[1] = address(borrowFuse);
        fuses[2] = address(enableFuse);
        fuses[3] = address(inputsFuse);
        fuses[4] = address(probeFuse);
        fuses[5] = address(erc20BalanceFuse);

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        vault.addFusesToVault(fuses);
        vault.addBalanceFusesToVault(MARKET, address(balanceFuse));
        vault.addBalanceFusesToVault(ERC20_MARKET, address(erc20BalanceFuse));
        vault.addSubstratesToMarket(MARKET, _marketSubstrates());
        bytes32[] memory tokens = new bytes32[](3);
        tokens[0] = _b(C.USDC);
        tokens[1] = _b(C.BTCB);
        tokens[2] = _b(C.WBNB);
        vault.addSubstratesToMarket(ERC20_MARKET, tokens);
        uint256[] memory deps = new uint256[](1);
        deps[0] = ERC20_MARKET;
        vault.addDependencyBalanceGraphs(MARKET, deps);
        vm.stopPrank();
    }

    function _depositUsdt(uint256 amount_) internal {
        deal(C.USDT, TestAddresses.USER, amount_);
        vm.startPrank(TestAddresses.USER);
        IERC20(C.USDT).approve(address(vault), amount_);
        vault.deposit(amount_, TestAddresses.USER);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ execution helpers

    /// @notice Executes actions through `PlasmaVault.execute` as the alpha
    function _exec(FuseAction[] memory actions_) internal {
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions_);
    }

    /// @notice Executes a single action as the alpha
    function _exec(FuseAction memory action_) internal {
        FuseAction[] memory a = new FuseAction[](1);
        a[0] = action_;
        _exec(a);
    }

    /// @notice Executes one fuse call as the alpha
    function _exec(address fuse_, bytes memory data_) internal {
        FuseAction[] memory a = new FuseAction[](1);
        a[0] = FuseAction({fuse: fuse_, data: data_});
        _exec(a);
    }

    /// @notice Expects the alpha's `execute` of one fuse call to revert with exactly `revertData_`
    ///         (an encoded custom error, or `abi.encodeWithSignature("Error(string)", text)`)
    function _expectExecRevert(bytes memory revertData_, address fuse_, bytes memory data_) internal {
        FuseAction[] memory a = new FuseAction[](1);
        a[0] = FuseAction({fuse: fuse_, data: data_});
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(revertData_);
        vault.execute(a);
    }

    /// @notice Expects the alpha's `execute` of `actions_` to revert with exactly `revertData_` (the full revert data:
    ///         selector and arguments of a custom error, or an encoded `Error(string)`)
    function _execExpectRevertData(FuseAction[] memory actions_, bytes memory revertData_) internal {
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(revertData_);
        vault.execute(actions_);
    }

    /// @notice Text variant of `_expectExecRevert` (a separate name: a string literal is ambiguous with `bytes`) (revert string of Venus or of a library)
    function _expectExecRevertText(string memory revertText_, address fuse_, bytes memory data_) internal {
        _expectExecRevert(abi.encodeWithSignature("Error(string)", revertText_), fuse_, data_);
    }

    /// @notice Refreshes market 64 as the atomist
    function _refresh() internal {
        _refreshMarket(MARKET);
    }

    function _refreshMarket(uint256 marketId_) internal {
        uint256[] memory ids = new uint256[](1);
        ids[0] = marketId_;
        vm.prank(TestAddresses.ATOMIST);
        vault.updateMarketsBalances(ids);
    }

    // ------------------------------------------------------------------ direct actions

    function _supply(address asset_, uint256 amount_) internal {
        _exec(_supplyAction(asset_, amount_));
    }

    function _withdraw(address asset_, uint256 amount_) internal {
        _exec(_withdrawAction(asset_, amount_));
    }

    function _borrow(address asset_, uint256 amount_) internal {
        _exec(_borrowAction(asset_, amount_));
    }

    function _repay(address asset_, uint256 amount_) internal {
        _exec(_repayAction(asset_, amount_));
    }

    function _enable(address vToken_) internal {
        _exec(address(enableFuse), _enableData(vToken_));
    }

    function _disable(address vToken_) internal {
        _exec(address(enableFuse), _disableData(vToken_));
    }

    function _supplyAction(address asset_, uint256 amount_) internal view returns (FuseAction memory) {
        return _supplyActionWithMin(asset_, amount_, 0);
    }

    /// @notice supplyFuse.enter with a caller-supplied minimum mToken amount out
    function _supplyActionWithMin(
        address asset_,
        uint256 amount_,
        uint256 minMTokenAmountOut_
    ) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(
                    MoonwellSupplyFuse.enter,
                    (MoonwellSupplyFuseEnterData(asset_, amount_, minMTokenAmountOut_))
                )
            );
    }

    function _withdrawAction(address asset_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(supplyFuse),
                abi.encodeCall(MoonwellSupplyFuse.exit, (MoonwellSupplyFuseExitData(asset_, amount_)))
            );
    }

    function _borrowAction(address asset_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(borrowFuse),
                abi.encodeCall(MoonwellBorrowFuse.enter, (MoonwellBorrowFuseEnterData(asset_, amount_)))
            );
    }

    function _repayAction(address asset_, uint256 amount_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(borrowFuse),
                abi.encodeCall(MoonwellBorrowFuse.exit, (MoonwellBorrowFuseExitData(asset_, amount_)))
            );
    }

    function _enableData(address vToken_) internal pure returns (bytes memory) {
        return _enableData(_one(vToken_));
    }

    function _disableData(address vToken_) internal pure returns (bytes memory) {
        return _disableData(_one(vToken_));
    }

    /// @notice enableFuse.enter for a batch of vTokens
    function _enableData(address[] memory vTokens_) internal pure returns (bytes memory) {
        return abi.encodeCall(MoonwellEnableMarketFuse.enter, (MoonwellEnableMarketFuseEnterData(vTokens_)));
    }

    /// @notice enableFuse.exit for a batch of vTokens
    function _disableData(address[] memory vTokens_) internal pure returns (bytes memory) {
        return abi.encodeCall(MoonwellEnableMarketFuse.exit, (MoonwellEnableMarketFuseExitData(vTokens_)));
    }

    // ------------------------------------------------------------------ transient actions

    /// @notice Action writing `inputs_` into the transient storage of `fuse_` (must precede the transient call)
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

    /// @notice [setInputs, supplyFuse.enterTransient]
    function _supplyTransientActions(address asset_, uint256 amount_) internal view returns (FuseAction[] memory) {
        return _supplyTransientActionsWithMin(asset_, amount_, 0);
    }

    /// @notice [setInputs, supplyFuse.enterTransient] with inputs [asset, amount, minMTokenAmountOut]
    function _supplyTransientActionsWithMin(
        address asset_,
        uint256 amount_,
        uint256 minMTokenAmountOut_
    ) internal view returns (FuseAction[] memory) {
        bytes32[] memory inputs = new bytes32[](3);
        inputs[0] = _b(asset_);
        inputs[1] = bytes32(amount_);
        inputs[2] = bytes32(minMTokenAmountOut_);
        return _transientPair(address(supplyFuse), inputs, "enterTransient()");
    }

    /// @notice [setInputs, supplyFuse.exitTransient]
    function _withdrawTransientActions(address asset_, uint256 amount_) internal view returns (FuseAction[] memory) {
        return _transientPair(address(supplyFuse), _assetAmountInputs(asset_, amount_), "exitTransient()");
    }

    /// @notice [setInputs, borrowFuse.enterTransient]
    function _borrowTransientActions(address asset_, uint256 amount_) internal view returns (FuseAction[] memory) {
        return _transientPair(address(borrowFuse), _assetAmountInputs(asset_, amount_), "enterTransient()");
    }

    /// @notice [setInputs, borrowFuse.exitTransient]
    function _repayTransientActions(address asset_, uint256 amount_) internal view returns (FuseAction[] memory) {
        return _transientPair(address(borrowFuse), _assetAmountInputs(asset_, amount_), "exitTransient()");
    }

    /// @notice Runs `actions_` followed by the probe in ONE `execute` and returns the transient outputs of `fuse_`.
    ///         `foundry.toml` has `isolate = false`, so separate calls of a test would share transient storage.
    function _executeWithOutputs(FuseAction[] memory actions_, address fuse_) internal returns (bytes32[] memory) {
        FuseAction[] memory probe = new FuseAction[](1);
        probe[0] = FuseAction(address(probeFuse), abi.encodeCall(VenusTransientOutputsProbeFuse.probe, (fuse_)));
        vm.recordLogs();
        _exec(_concat(actions_, probe));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("TransientOutputs(bytes32[])");
        uint256 hits;
        bytes32[] memory outputs;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics.length > 0 && logs[i].topics[0] == topic) {
                outputs = abi.decode(logs[i].data, (bytes32[]));
                ++hits;
            }
        }
        assertEq(hits, 1, "exactly one TransientOutputs event");
        return outputs;
    }

    function _concat(FuseAction[] memory a_, FuseAction[] memory b_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](a_.length + b_.length);
        for (uint256 i; i < a_.length; ++i) {
            r_[i] = a_[i];
        }
        for (uint256 j; j < b_.length; ++j) {
            r_[a_.length + j] = b_[j];
        }
    }

    function _assetAmountInputs(address asset_, uint256 amount_) internal pure returns (bytes32[] memory inputs_) {
        inputs_ = new bytes32[](2);
        inputs_[0] = _b(asset_);
        inputs_[1] = bytes32(amount_);
    }

    function _transientPair(
        address fuse_,
        bytes32[] memory inputs_,
        string memory signature_
    ) private view returns (FuseAction[] memory a_) {
        a_ = new FuseAction[](2);
        a_[0] = _setInputsAction(fuse_, inputs_);
        a_[1] = FuseAction(fuse_, abi.encodeWithSignature(signature_));
    }

    // ------------------------------------------------------------------ governance and instant withdraw

    /// @notice Replaces the substrates of market 64 (a grant replaces the whole granted list)
    function _grantSubstrates(address[] memory vTokens_) internal {
        bytes32[] memory subs = new bytes32[](vTokens_.length);
        for (uint256 i; i < vTokens_.length; ++i) {
            subs[i] = _b(vTokens_[i]);
        }
        vm.prank(TestAddresses.FUSE_MANAGER);
        IPlasmaVaultGovernance(address(vault)).grantMarketSubstrates(MARKET, subs);
    }

    /// @notice Instant withdraw entry of `fuse_` for `asset_` (params[0] is the amount slot, filled by the vault)
    function _instantEntry(
        address fuse_,
        address asset_
    ) internal pure returns (InstantWithdrawalFusesParamsStruct memory entry_) {
        bytes32[] memory params = new bytes32[](2);
        params[1] = _b(asset_);
        entry_ = InstantWithdrawalFusesParamsStruct(fuse_, params);
    }

    /// @notice Sets the instant withdrawal fuse list of the vault (replaces the previous list)
    function _configInstantWithdraw(InstantWithdrawalFusesParamsStruct[] memory entries_) internal {
        vm.prank(TestAddresses.CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        IPlasmaVaultGovernance(address(vault)).configureInstantWithdrawalFuses(entries_);
    }

    // ------------------------------------------------------------------ Venus states

    /// @notice Makes Venus governance-gated setters callable by anyone: the AccessControlManager answer is mocked
    function _asVenusGovernance() internal {
        vm.mockCall(
            IVenusVToken(C.V_USDT).accessControlManager(),
            abi.encodeWithSignature("isAllowedToCall(address,string)"),
            abi.encode(true)
        );
    }

    function _pauseAction(address vToken_, uint8 action_) internal {
        _asVenusGovernance();
        uint8[] memory a = new uint8[](1);
        a[0] = action_;
        COMPTROLLER._setActionsPaused(_one(vToken_), a, true);
    }

    function _setSupplyCap(address vToken_, uint256 cap_) internal {
        _asVenusGovernance();
        uint256[] memory caps = new uint256[](1);
        caps[0] = cap_;
        COMPTROLLER._setMarketSupplyCaps(_one(vToken_), caps);
    }

    function _setBorrowCap(address vToken_, uint256 cap_) internal {
        _asVenusGovernance();
        uint256[] memory caps = new uint256[](1);
        caps[0] = cap_;
        COMPTROLLER._setMarketBorrowCaps(_one(vToken_), caps);
    }

    /// @notice Sets the treasury percent of Venus (1e18 = 100%) as the comptroller admin
    function _setTreasuryPercent(uint256 percent_) internal {
        vm.prank(COMPTROLLER.admin());
        COMPTROLLER._setTreasuryData(address(this), makeAddr("venusTreasury"), percent_);
    }

    /// @notice Leaves `leave_` underlying in the cash of `vToken_` by borrowing the rest with a real borrower
    ///         (the cash is read after `accrueInterest`) whose collateral is BTCB (USDT when draining vBTC), sized from the current cash and the vault prices.
    ///         Works while the cash fits under the borrow cap and the collateral under its supply cap (measured:
    ///         vUSDT, vUSDC; draining vBTC hits the borrow cap); a cap breach fails the helper loudly
    function _drainCash(address vToken_, uint256 leave_) internal {
        address underlying = IVenusVToken(vToken_).underlying();
        // the first accrual in a block can move reserves out of the vToken and so change its cash; accrue before
        // reading it so that `leave_` is exact
        IVenusVToken(vToken_).accrueInterest();
        uint256 cash = IVenusVToken(vToken_).getCash();
        assertGt(cash, leave_, "cash above the amount to leave");
        bool btc = vToken_ == C.V_BTC;
        address collateral = btc ? C.USDT : C.BTCB;
        address collateralVToken = btc ? C.V_USDT : C.V_BTC;
        // collateral worth 1.4x the borrow covers a collateral factor above 0.72 (the core pool uses about 0.8 for BTCB
        // and USDT); a larger multiple would exceed the supply cap of the collateral market
        uint256 collateralAmount = (14 * (cash - leave_) * _price(underlying)) / (10 * _price(collateral)) + 1e18;
        address whale = makeAddr("venusDrainBorrower");
        deal(collateral, whale, collateralAmount);
        vm.startPrank(whale);
        IERC20(collateral).approve(collateralVToken, type(uint256).max);
        assertEq(IVenusVToken(collateralVToken).mint(collateralAmount), 0, "whale mint");
        COMPTROLLER.enterMarkets(_one(collateralVToken));
        assertEq(IVenusVToken(vToken_).borrow(cash - leave_), 0, "whale borrow");
        vm.stopPrank();
        assertEq(IVenusVToken(vToken_).getCash(), leave_, "cash left");
    }

    /// @notice Replaces the price source of `asset_` in the VAULT middleware with a constant feed (8 decimals);
    ///         Venus keeps its own prices
    function _setVaultPrice(address asset_, uint256 price_) internal {
        address[] memory assets = _one(asset_);
        address[] memory sources = _one(address(new VenusFixedPriceFeed(int256(price_))));
        vm.prank(TestAddresses.ATOMIST);
        middleware.setAssetsPricesSources(assets, sources);
    }

    /// @notice Supplies 1 BTCB, enables vBTC as collateral and borrows 10 000 USDT through the fuses
    function _openBtcbUsdtPosition() internal {
        deal(C.BTCB, address(vault), OPEN_COLLATERAL_BTCB);
        _supply(C.BTCB, OPEN_COLLATERAL_BTCB);
        _enable(C.V_BTC);
        _borrow(C.USDT, OPEN_BORROW_USDT);
    }

    // ------------------------------------------------------------------ independent judge

    /// @notice Venus account of the vault in USDT (18 decimals): per vToken `getAccountSnapshot` after
    ///         `accrueInterest`, tokens and debt priced with the vault middleware; floored at zero for the account
    function _venusValueInUsdt() internal returns (uint256) {
        address[4] memory vTokens = [C.V_USDT, C.V_USDC, C.V_BTC, C.V_WBNB];
        int256 usd;
        for (uint256 i; i < vTokens.length; ++i) {
            IVenusVToken v = IVenusVToken(vTokens[i]);
            v.accrueInterest();
            (, uint256 tokens, uint256 debt, uint256 rate) = v.getAccountSnapshot(address(vault));
            uint256 px = _price(v.underlying());
            usd += int256(((tokens * rate) / 1e18) * px);
            usd -= int256(debt * px);
        }
        return usd <= 0 ? 0 : uint256(usd) / _price(C.USDT);
    }

    /// @notice Asserts that the market 64 value of the vault equals the independent Venus value
    function _assertNavMatchesVenus(string memory step_) internal {
        uint256 venus = _venusValueInUsdt();
        uint256 fusion = _marketBalance();
        emit log_named_decimal_uint(string.concat(step_, " venus "), venus, 18);
        emit log_named_decimal_uint(string.concat(step_, " fusion"), fusion, 18);
        assertApproxEqAbs(fusion, venus, VALUE_TOLERANCE, step_);
    }

    /// @notice USDC, BTCB and WBNB held by the vault times the vault prices, in USDT (market 7 substrates)
    function _erc20MarketValueInUsdt() internal view returns (uint256 value_) {
        address[3] memory tokens = [C.USDC, C.BTCB, C.WBNB];
        for (uint256 i; i < tokens.length; ++i) {
            value_ += (IERC20(tokens[i]).balanceOf(address(vault)) * _price(tokens[i])) / _price(C.USDT);
        }
    }

    /// @notice Asserts market 7 and `totalAssets()` against independent values, without refreshing any market:
    ///         the value of tokens withdrawn from Venus must reach market 7 through the edge 64 -> 7
    function _assertVaultTotalsMatch(string memory step_) internal {
        uint256 erc20Value = _erc20MarketValueInUsdt();
        assertApproxEqAbs(
            vault.totalAssetsInMarket(ERC20_MARKET),
            erc20Value,
            TOTALS_TOLERANCE,
            string.concat(step_, ": market 7")
        );
        uint256 expected = IERC20(C.USDT).balanceOf(address(vault)) + _venusValueInUsdt() + erc20Value;
        assertApproxEqAbs(vault.totalAssets(), expected, TOTALS_TOLERANCE, string.concat(step_, ": totalAssets"));
    }

    /// @notice Debt and weighted collateral of the vault account in USD (WAD), computed from Venus reads over every
    ///         market the vault entered, without the fuse library. Per entered vToken: debt is the stored borrow
    ///         balance times the Venus oracle price (rounded up); collateral is the vToken balance times the stored
    ///         exchange rate times the collateral factor times the price. Markets with stored debt accrue interest
    ///         first, as the venue's own liquidity computation needs it; the collateral of a market without debt is
    ///         read from the stored exchange rate. Unlike the library, the collateral is computed also without debt.
    function _position() internal returns (uint256 debtUsd_, uint256 weightedCollateralUsd_) {
        address[] memory entered = COMPTROLLER.getAssetsIn(address(vault));
        IVenusOracle oracle = IVenusOracle(COMPTROLLER.oracle());
        for (uint256 i; i < entered.length; ++i) {
            IVenusVToken v = IVenusVToken(entered[i]);
            if (v.borrowBalanceStored(address(vault)) != 0) {
                v.accrueInterest();
            }
            uint256 price = oracle.getUnderlyingPrice(entered[i]);
            debtUsd_ += Math.mulDiv(v.borrowBalanceStored(address(vault)), price, 1e18, Math.Rounding.Ceil);
            (, uint256 collateralFactor, , , , , ) = COMPTROLLER.markets(entered[i]);
            uint256 supplied = (v.balanceOf(address(vault)) * v.exchangeRateStored()) / 1e18;
            weightedCollateralUsd_ += (((supplied * collateralFactor) / 1e18) * price) / 1e18;
        }
    }

    /// @notice Health factor of the vault account, weighted collateral over debt (WAD), from `_position`;
    ///         `type(uint256).max` when the account has no debt
    function _healthFactor() internal returns (uint256) {
        (uint256 debtUsd, uint256 weightedCollateralUsd) = _position();
        return debtUsd == 0 ? type(uint256).max : (weightedCollateralUsd * 1e18) / debtUsd;
    }

    /// @notice Replaces the balance fuse of market 64 on the test vault as the fuse manager
    function _setBalanceFuse(address balanceFuse_) internal {
        vm.prank(TestAddresses.FUSE_MANAGER);
        vault.addBalanceFusesToVault(MARKET, balanceFuse_);
    }

    /// @notice Underlying supplied by the vault (test side view, accrues interest)
    function _supplied(address vToken_) internal returns (uint256) {
        return IVenusVToken(vToken_).balanceOfUnderlying(address(vault));
    }

    /// @notice Debt of the vault in the underlying of `vToken_` (accrues interest)
    function _debt(address vToken_) internal returns (uint256) {
        return IVenusVToken(vToken_).borrowBalanceCurrent(address(vault));
    }

    /// @notice Cached value of market 64
    function _marketBalance() internal view returns (uint256) {
        return vault.totalAssetsInMarket(MARKET);
    }

    /// @notice Vault middleware price of `asset_` (USD, normalized to 18 decimals by the middleware)
    function _price(address asset_) internal view returns (uint256 p_) {
        (p_, ) = middleware.getAssetPrice(asset_);
    }

    /// @notice Venus accrues per block number. Moves blocks WITHOUT moving time, so the Venus oracle does not see
    ///         stale prices. Only for contracts with a single test.
    function _roll(uint256 blocks_) internal {
        vm.roll(vm.getBlockNumber() + blocks_);
    }

    // ------------------------------------------------------------------ small utilities

    function _b(address a_) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a_)));
    }

    function _one(address a_) internal pure returns (address[] memory r_) {
        r_ = new address[](1);
        r_[0] = a_;
    }
}

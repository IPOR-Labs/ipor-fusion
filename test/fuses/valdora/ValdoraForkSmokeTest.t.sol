// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {ValdoraClaimFuse} from "../../../contracts/fuses/valdora/ValdoraClaimFuse.sol";
import {ValdoraExecutor} from "../../../contracts/fuses/valdora/ValdoraExecutor.sol";
import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";
import {ValdoraNavCalculator} from "./ValdoraNavCalculator.sol";
import {IValdoraVaultTest, IValdoraVaultErrors, IChainlinkFeedTest} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraForkSmokeTest
/// @notice Smoke test of the Valdora fork test base on the real Valdora vault on BNB Chain: the preconditions, the
///         price of the asset through the vault middleware, the deployment of the executor through `deployExecutor`,
///         and one short scenario for every helper the other fork suites use (action builders, redeem manager and aum
///         updater roles, pause, fresh proxy, NAV checks). Fork block offset 0, no `vm.warp`.
contract ValdoraForkSmokeTest is ValdoraForkTestBase {
    function _forkBlock() internal pure override returns (uint256) {
        return A.BLOCK_BASE + 0;
    }

    /// @dev The market id of Valdora is part of the storage layout of every vault that uses it and must never change.
    function testShouldPinValdoraMarketId() external pure {
        assertEq(IporFusionMarkets.VALDORA, 70, "market id of Valdora");
        assertEq(VALDORA_MARKET_ID, 70, "market id used by the fork suites");
    }

    /// @dev The facts every suite relies on hold at the pinned block and the vault is wired as documented.
    function testShouldMeetForkPreconditionsAndWireTheVault() external view {
        _checkPreconditions();

        assertEq(block.number, A.BLOCK_BASE, "fork block");
        assertEq(valdora, A.VALDORA_VAULT, "current Valdora vault");
        assertEq(IValdoraVaultTest(valdora).vaultType(), 1, "vault type");
        assertEq(IValdoraVaultTest(valdora).asset(), A.USDT, "asset");
        assertEq(IValdoraVaultTest(valdora).requestCounter(), 1, "one foreign request exists");
        assertEq(IValdoraVaultTest(valdora).userRequestCount(_executor()), 0, "no request of ours");

        // the vault: market 70 with its balance fuse and the Valdora substrate, both action fuses registered
        assertTrue(
            IPlasmaVaultGovernance(address(vault)).isBalanceFuseSupported(VALDORA_MARKET_ID, address(balanceFuse)),
            "balance fuse of market 70"
        );
        address[] memory vaults = _valdoraVaults();
        assertEq(vaults.length, 1, "one substrate");
        assertEq(vaults[0], A.VALDORA_VAULT, "substrate");
        assertEq(_underlying(), A.USDT, "underlying");
        assertFalse(_wireMarket7(), "market 7 is not wired when the underlying is the Valdora asset");

        // initial deposit, nothing in Valdora yet
        assertEq(_executor(), address(0), "executor does not exist before the first use");
        assertEq(vault.totalAssets(), _initialDeposit(), "NAV = initial deposit");
        assertEq(_navCalculated(), _initialDeposit(), "calculated NAV = initial deposit");
    }

    /// @dev Price of the asset: the vault middleware returns the Chainlink answer, and a position in Valdora is
    ///      valued through it (the market 70 balance would revert without a price source).
    function testShouldPriceUsdtThroughVaultMiddleware() external {
        (, int256 answer, , , ) = IChainlinkFeedTest(A.USDT_FEED).latestRoundData();
        (uint256 price, uint256 priceDecimals) = _priceOf(A.USDT);
        assertGt(answer, 0, "feed answer");
        assertEq(price, uint256(answer) * 1e10, "middleware price equals the feed answer scaled to 18 decimals");
        assertEq(priceDecimals, 18, "middleware price decimals");
        assertEq(oracle.getSourceOfAssetPrice(A.USDT), A.USDT_FEED, "price source is the Chainlink feed");

        uint256 amount = 10_000e18;
        uint256 navBefore = vault.totalAssets();
        _execute(_actDeposit(amount));

        // the balance fuse priced the position through the middleware: market 70 holds the deposit
        assertApproxEqAbs(vault.totalAssetsInMarket(VALDORA_MARKET_ID), amount, _navToleranceAbs(), "market 70 value");
        assertApproxEqAbs(vault.totalAssets(), navBefore, _navToleranceAbs(), "NAV after deposit");
        assertGt(_valdoraValueUsd(), 0, "calculator sees the position");
        _assertNav("after deposit");

        // without a price source the refresh reverts, the value is never silently zero. The refresh asks for the price
        // of the underlying first (before any balance fuse runs), so this step proves the underlying price lookup; the
        // balance fuse path is proven by `ValdoraDependencyGraphForkTest.testShouldRevertRefreshWhenAssetPriceMissing`
        _removePriceSource(A.USDT);
        vm.expectRevert(IPriceOracleMiddleware.UnsupportedAsset.selector);
        _refreshMarkets();
    }

    /// @dev `deployExecutor` creates the executor of the vault once, reports it in the event and stores it at the
    ///      documented slot.
    function testShouldDeployExecutorThroughClaimFuse() external {
        assertEq(_executor(), address(0), "no executor yet");

        vm.recordLogs();
        _execute(_actDeployExecutor());
        Vm.Log[] memory logs = vm.getRecordedLogs();

        address reportedVersion;
        address reported;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(vault) &&
                logs[i].topics[0] == ValdoraClaimFuse.ValdoraClaimFuseExecutorCreated.selector
            ) {
                (reportedVersion, reported) = abi.decode(logs[i].data, (address, address));
            }
        }
        assertEq(reportedVersion, address(claimFuse), "event version");
        assertTrue(reported != address(0), "event executor");
        assertEq(_executor(), reported, "slot mirror equals the executor of the event");
        assertGt(reported.code.length, 0, "executor has code");
        assertEq(ValdoraExecutor(reported).PLASMA_VAULT(), address(vault), "executor serves the vault");
        _assertNav("after deployExecutor");

        // the second call returns the same executor
        _execute(_actDeployExecutor());
        assertEq(_executor(), reported, "same executor");
    }

    /// @dev Deposit, request, approve (Valdora side), claim with the base helpers; NAV is checked against the
    ///      independent calculator after every step.
    function testShouldRunDepositRequestApproveClaimThroughHelpers() external {
        uint256 amount = 10_000e18;
        uint256 idle = IERC20(A.USDT).balanceOf(address(vault));

        _execute(_actDeposit(amount));
        address executor = _executor();
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), idle - amount, "USDT left the vault");
        assertEq(_executorShares(), amount, "shares are minted 1:1 at the live rate");
        assertEq(IERC20(valdora).totalSupply(), 1e17 + amount, "supply grew");
        _assertNav("after deposit");

        // request half of the shares
        uint64 id = _requestCounter();
        assertEq(id, 1, "first request of ours gets the next id");
        _execute(_actRequestRedeem(amount / 2));
        ValdoraRedemptionRequest memory record = _request(id);
        assertEq(record.user, executor, "requester is the executor");
        assertEq(record.status, 0, "pending");
        assertEq(record.shares, amount / 2, "shares");
        assertEq(
            ValdoraNavCalculator.pendingAmount(valdora, executor),
            record.assetAmount,
            "calculator sees the request"
        );
        assertEq(ValdoraNavCalculator.pendingCount(valdora, executor), 1, "one pending request");
        _assertNav("after request");

        // approval on the Valdora side moves the USDT to the executor without any action of the vault
        _approve(id);
        assertEq(_request(id).status, 1, "fulfilled");
        assertEq(_executorAssetBalance(), record.assetAmount, "payout is on the executor");
        _assertNav("after approval, no refresh");
        _refreshAndAssertNav("after approval, refreshed");

        // claim moves the payout to the vault
        uint256 vaultBefore = IERC20(A.USDT).balanceOf(address(vault));
        _execute(_actClaim());
        assertEq(_executorAssetBalance(), 0, "executor is empty after the claim");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultBefore + record.assetAmount, "payout is in the vault");
        _assertNav("after claim");
    }

    /// @dev Approval at an overridden NAV pays `shares * nav / 1e18`, and the approval is seen by the NAV after a refresh.
    function testShouldApproveAtOverriddenNavThroughHelper() external {
        uint256 amount = 10_000e18;
        _execute(_actDeposit(amount));
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(amount));

        ValdoraRedemptionRequest memory record = _request(id);
        uint256 nav = (record.originalNav * 99) / 100;
        _approveWithOverride(id, nav);

        ValdoraRedemptionRequest memory settled = _request(id);
        assertTrue(settled.hasOverride, "override applied");
        assertEq(settled.overrideNav, nav, "override nav");
        assertEq(_executorAssetBalance(), (record.shares * nav) / 1e18, "payout at the overridden NAV");
        assertLt(_executorAssetBalance(), record.assetAmount, "payout below the recorded amount");

        // the cached value still holds the old amount until a refresh
        assertGt(vault.totalAssets(), _navCalculated(), "cache is stale before the refresh");
        _refreshAndAssertNav("after override approval");
    }

    /// @dev Cancel through the fuse, reject and AUM update through the roles, pause and unpause.
    function testShouldRunCancelRejectAumAndPauseThroughHelpers() external {
        uint256 amount = 10_000e18;
        _execute(_actDeposit(amount));
        address executor = _executor();

        uint64 first = _requestCounter();
        _execute(_actRequestRedeem(amount / 4));
        uint64 second = _requestCounter();
        _execute(_actRequestRedeem(amount / 4));
        assertEq(second, first + 1, "request ids are sequential");
        assertEq(_executorShares(), amount / 2, "half of the shares are burnt by the requests");

        // cancel through the fuse: the shares come back, the request is closed
        _execute(_actCancel(first));
        assertEq(_request(first).status, 3, "cancelled");
        assertEq(_executorShares(), amount / 2 + amount / 4, "cancelled shares are back");
        _assertNav("after cancel");

        // reject by the redeem manager: the shares come back
        _reject(second);
        assertEq(_request(second).status, 2, "rejected");
        assertEq(_executorShares(), amount, "all shares are back");
        _refreshAndAssertNav("after reject");
        assertEq(ValdoraNavCalculator.pendingCount(valdora, executor), 0, "nothing pending");

        // AUM update by the aum updater: the shares are worth 1% more
        uint256 aum = IValdoraVaultTest(valdora).latestAum();
        uint256 navBefore = vault.totalAssets();
        _updateAum((aum * 101) / 100);
        _refreshAndAssertNav("after AUM update");
        assertGt(vault.totalAssets(), navBefore, "NAV grew with the AUM");

        // pause by the admin blocks deposits and requests, unpause restores them
        _pauseValdora();
        assertTrue(IValdoraVaultTest(valdora).paused(), "paused");
        vm.expectRevert(IValdoraVaultErrors.ContractPaused.selector);
        _execute(_actDeposit(1e18));
        _unpauseValdora();
        assertFalse(IValdoraVaultTest(valdora).paused(), "unpaused");
        _execute(_actDeposit(1e18));
        _assertNav("after unpause and deposit");
    }

    /// @dev Fresh proxy over the on-chain implementation: first deposit mints the minimum liquidity to the dead
    ///      address, the first request gets id 0, and the type 0 vault is deployable too.
    function testShouldDeployFreshValdoraVaultAndRunFirstDeposit() external {
        address fresh = _deployFreshValdoraVault(A.USDT, 1);
        assertEq(IValdoraVaultTest(fresh).vaultType(), 1, "type");
        assertEq(IValdoraVaultTest(fresh).asset(), A.USDT, "asset");
        assertEq(IERC20(fresh).totalSupply(), 0, "no supply");
        assertEq(IValdoraVaultTest(fresh).requestCounter(), 0, "no requests");
        assertTrue(IValdoraVaultTest(fresh).hasRole(REDEEM_MANAGER_ROLE, _redeemManager()), "redeem manager");
        assertTrue(IValdoraVaultTest(fresh).hasRole(AUM_UPDATER_ROLE, _aumUpdater()), "aum updater");
        assertEq(IValdoraVaultTest(fresh).admin(), _valdoraAdmin(), "admin");

        _addValdoraSubstrate(fresh);
        assertEq(_valdoraVaults().length, 2, "substrate added");

        uint256 amount = 10_000e18;
        _execute(_actDeposit(fresh, amount, amount - 1000));
        assertEq(IERC20(fresh).balanceOf(_executor()), amount - 1000, "first deposit mints the minimum liquidity away");
        assertEq(IERC20(fresh).balanceOf(0x000000000000000000000000000000000000dEaD), 1000, "dead shares");
        _assertNav("after first deposit into the fresh vault");

        // the first request of a fresh vault has id 0
        _execute(_actRequestRedeem(fresh, amount - 1000, 0));
        assertEq(IValdoraVaultTest(fresh).requestCounter(), 1, "counter");
        assertEq(_request(fresh, 0).user, _executor(), "request 0 belongs to the executor");
        _assertNav("after request 0");

        // the type 0 vault can be deployed (the fuses refuse it, covered by the rejection suite)
        address instant = _deployFreshValdoraVault(A.USDT, 0);
        assertEq(IValdoraVaultTest(instant).vaultType(), 0, "instant payout type");
    }

    /// @dev The mirrored executor slot is the one the library uses: the value read from it is a contract whose
    ///      `PLASMA_VAULT` is the vault, and an empty slot reads as zero.
    function testShouldReadExecutorFromMirroredSlot() external {
        assertEq(_executor(), address(0), "empty slot");
        _execute(_actDeposit(1e18));
        assertEq(ValdoraExecutor(_executor()).PLASMA_VAULT(), address(vault), "slot holds the executor");
    }
}

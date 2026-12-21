// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";

/// @title ValdoraDependencyGraphForkTest
/// @notice A Plasma Vault whose underlying (USD1) differs from the asset of the Valdora vault (USDT). USDT is granted in
///         market 7 and market 70 depends on market 7, so an action of the Valdora fuses refreshes the USDT balance of
///         the vault in the same transaction: the value is right right after a deposit and right after a claim, with no
///         separate refresh. A missing price of the Valdora asset reverts the refresh when the position is not zero.
///         Fork block offset 7, no `vm.warp`.
contract ValdoraDependencyGraphForkTest is ValdoraForkTestBase {
    uint256 private constant IDLE_USDT = 20_000e18;
    uint256 private constant DEPOSIT = 10_000e18;

    function _forkBlock() internal pure override returns (uint256) {
        return A.BLOCK_BASE + 7;
    }

    function _underlying() internal pure override returns (address) {
        return A.USD1;
    }

    function _underlyingFeed() internal pure override returns (address) {
        return A.USD1_FEED;
    }

    /// @dev The vault holds USDT only through market 7. A deposit into Valdora moves it into market 70; the dependency
    ///      edge refreshes market 7 in the same transaction, so market 7 drops by the deposit and the NAV matches the
    ///      independent calculation without a refresh.
    function testShouldValueDepositInSameTransactionThroughDependencyGraph() external {
        _fund(A.USDT, address(vault), IDLE_USDT);
        _refreshMarkets();
        assertGt(vault.totalAssetsInMarket(ERC20_MARKET_ID), 0, "market 7 holds the idle USDT");
        _assertNav("idle USDT in market 7");
        uint256 market7Before = vault.totalAssetsInMarket(ERC20_MARKET_ID);

        _execute(_actDeposit(DEPOSIT));

        assertEq(IERC20(A.USDT).balanceOf(address(vault)), IDLE_USDT - DEPOSIT, "USDT left the vault");
        assertLt(vault.totalAssetsInMarket(ERC20_MARKET_ID), market7Before, "market 7 was refreshed by the action");
        assertApproxEqAbs(
            vault.totalAssetsInMarket(ERC20_MARKET_ID),
            market7Before / 2,
            market7Before / 100,
            "market 7 holds the remaining half"
        );
        assertGt(vault.totalAssetsInMarket(VALDORA_MARKET_ID), 0, "market 70 holds the deposit");
        _assertNav("right after the deposit, no extra refresh");
    }

    /// @dev Request, approval by Valdora and claim. The claim returns the USDT to the vault; the edge refreshes market 7
    ///      in the same transaction, so the NAV is right right after the claim and equals the value before the request.
    function testShouldValueClaimInSameTransactionThroughDependencyGraph() external {
        _fund(A.USDT, address(vault), IDLE_USDT);
        _refreshMarkets();
        _execute(_actDeposit(DEPOSIT));
        uint256 navAfterDeposit = vault.totalAssets();

        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(DEPOSIT));
        ValdoraRedemptionRequest memory record = _request(id);
        _assertNav("right after the request");

        _approve(id);
        _refreshAndAssertNav("after the approval, refreshed");
        uint256 usdtBefore = IERC20(A.USDT).balanceOf(address(vault));

        _execute(_actClaim());

        assertEq(IERC20(A.USDT).balanceOf(address(vault)), usdtBefore + record.assetAmount, "payout is in the vault");
        assertEq(_executorAssetBalance(), 0, "executor is empty");
        assertEq(vault.totalAssetsInMarket(VALDORA_MARKET_ID), 0, "market 70 is empty after the claim");
        _assertNav("right after the claim, no extra refresh");
        assertApproxEqAbs(vault.totalAssets(), navAfterDeposit, _navToleranceAbs(), "the round trip keeps the value");
    }

    /// @dev A non-zero position and a missing price source of the Valdora asset: the refresh of market 70 reverts with
    ///      the price oracle error and does not return zero. The vault holds no USDT, so market 7 does not ask for the
    ///      price and the revert comes from the balance fuse of market 70.
    function testShouldRevertRefreshWhenAssetPriceMissing() external {
        _fund(A.USDT, address(vault), DEPOSIT);
        _refreshMarkets();
        _execute(_actDeposit(DEPOSIT));
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), 0, "no USDT is left on the vault");
        _refreshAndAssertNav("position in place");
        uint256 navBefore = vault.totalAssets();

        _removePriceSource(A.USDT);

        uint256[] memory ids = new uint256[](1);
        ids[0] = VALDORA_MARKET_ID;
        vm.expectRevert(IPriceOracleMiddleware.UnsupportedAsset.selector);
        vm.prank(MARKETS_UPDATER);
        vault.updateMarketsBalances(ids);

        assertEq(vault.totalAssets(), navBefore, "the failed refresh did not change the cached value");
        assertGt(vault.totalAssetsInMarket(VALDORA_MARKET_ID), 0, "market 70 was not reset to zero");
    }

    /// @dev A zero position does not ask for the price: with the price source removed, the refresh of market 70 and of
    ///      market 7 succeeds while the executor does not exist and while it holds nothing.
    function testShouldNotAskForPriceWhenPositionIsZero() external {
        _removePriceSource(A.USDT);

        _refreshMarkets();
        assertEq(vault.totalAssetsInMarket(VALDORA_MARKET_ID), 0, "no executor: zero");

        _execute(_actDeployExecutor());
        _refreshMarkets();
        assertEq(vault.totalAssetsInMarket(VALDORA_MARKET_ID), 0, "empty executor: zero");
        assertEq(vault.totalAssetsInMarket(ERC20_MARKET_ID), 0, "market 7 has no USDT: zero");
    }
}

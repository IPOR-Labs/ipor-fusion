// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ValdoraSupplyFuse} from "../../../contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraEthereumAddresses as E} from "./ValdoraEthereumAddresses.sol";
import {ValdoraNavCalculator} from "./ValdoraNavCalculator.sol";
import {IValdoraVaultTest} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraEthereumForkTest
/// @notice Fork test on Ethereum mainnet at the pinned block against the real Valdora vault "Meridian Gold & FX"
///         (the only Valdora vault in the Ethereum address set). Both the share token and the asset (USDC) have
///         6 decimals, and the share rate is about 1.0125, so every amount differs from its share count and the
///         rounding of the recorded request amount is visible. No `vm.warp`, no `vm.roll`.
/// @dev Tolerance of the NAV comparison stays at the default of 2 base units of USDC: the vault and the independent
///      calculator each round down once when the position is converted to USD and once when it is converted back, and
///      with 6 decimals one unit is the precision of the token, so a smaller tolerance would fail on legitimate
///      rounding. Everything that Valdora computes itself (request amount, payout, shares) is asserted exactly.
contract ValdoraEthereumForkTest is ValdoraForkTestBase {
    function _forkBlock() internal pure override returns (uint256) {
        return E.BLOCK;
    }

    function _rpcEnvName() internal pure override returns (string memory) {
        return "ETHEREUM_PROVIDER_URL";
    }

    function _chainId() internal pure override returns (uint256) {
        return E.CHAIN_ID;
    }

    function _valdoraImplementation() internal pure override returns (address) {
        return E.VALDORA_IMPLEMENTATION;
    }

    function _valdoraAdmin() internal pure override returns (address) {
        return E.VALDORA_ADMIN;
    }

    function _redeemManager() internal pure override returns (address) {
        return E.VALDORA_REDEEM_MANAGER;
    }

    function _aumUpdater() internal pure override returns (address) {
        return E.VALDORA_AUM_UPDATER;
    }

    function _fundsManager() internal pure override returns (address) {
        return E.VALDORA_FUNDS_MANAGER;
    }

    function _valdoraVault() internal pure override returns (address) {
        return E.VALDORA_VAULT;
    }

    function _asset() internal pure override returns (address) {
        return E.USDC;
    }

    function _assetFeed() internal pure override returns (address) {
        return E.USDC_FEED;
    }

    /// @dev Share price (asset per whole share, 6 decimals both sides) as `latestAum / totalSupply`, scaled by 1e6.
    function _rate6() private view returns (uint256) {
        return Math.mulDiv(IValdoraVaultTest(valdora).latestAum(), 1e6, IERC20(valdora).totalSupply());
    }

    /// @dev The facts of the scenario hold at the pinned block: 6 and 6 decimals, rate above 1, wired market.
    function testShouldHaveSixAndSixDecimalsAtRateAboveOne() external view {
        assertEq(block.chainid, 1, "chain");
        assertEq(block.number, E.BLOCK, "block");
        assertEq(IERC20Metadata(valdora).decimals(), 6, "share decimals");
        assertEq(IERC20Metadata(E.USDC).decimals(), 6, "asset decimals");
        assertEq(IValdoraVaultTest(valdora).asset(), E.USDC, "asset");
        assertEq(_valdoraVaults().length, 1, "one substrate");

        uint256 rate = _rate6();
        assertGt(rate, 1_010_000, "rate above 1.010");
        assertLt(rate, 1_015_000, "rate below 1.015");
        assertEq(_navVault(), _initialDeposit(), "NAV equals the initial deposit");
        assertEq(_navCalculated(), _initialDeposit(), "calculated NAV equals the initial deposit");
    }

    /// @dev Full path: deposit, partial request, approval on the Valdora side, claim, with NAV checked after every step.
    function testShouldRunFullPathWithSixAndSixDecimals() external {
        uint256 amount = 10_000e6;
        uint256 idle = IERC20(E.USDC).balanceOf(address(vault));
        uint256 supplyBefore = IERC20(valdora).totalSupply();
        uint256 aumBefore = IValdoraVaultTest(valdora).latestAum();

        _execute(_actDeposit(amount));
        address executor = _executor();
        assertEq(IERC20(E.USDC).balanceOf(address(vault)), idle - amount, "USDC left the vault");
        uint256 shares = _executorShares();
        assertGt(shares, 0, "shares minted");
        assertLt(shares, amount, "at a rate above 1 fewer shares than assets");
        assertEq(IERC20(valdora).totalSupply(), supplyBefore + shares, "supply grew by the minted shares");
        assertEq(IValdoraVaultTest(valdora).latestAum(), aumBefore + amount, "AUM grew by the deposit");
        _assertNav("after deposit");

        // request about half of the shares
        uint64 id = _requestCounter();
        uint256 requested = shares / 2;
        _execute(_actRequestRedeem(requested));
        ValdoraRedemptionRequest memory record = _request(id);
        assertEq(record.user, executor, "requester is the executor");
        assertEq(record.status, 0, "pending");
        assertEq(record.shares, requested, "shares");
        assertEq(_executorShares(), shares - requested, "shares left the executor");
        assertEq(ValdoraNavCalculator.pendingAmount(valdora, executor), record.assetAmount, "calculator sees it");
        _assertNav("after request");

        // approval pays the recorded amount to the executor, no action of the vault
        _approve(id);
        assertEq(_request(id).status, 1, "fulfilled");
        assertEq(_executorAssetBalance(), record.assetAmount, "payout is on the executor");
        _assertNav("after approval, no refresh");
        _refreshAndAssertNav("after approval, refreshed");

        // claim moves the payout to the vault
        uint256 vaultBefore = IERC20(E.USDC).balanceOf(address(vault));
        _execute(_actClaim());
        assertEq(_executorAssetBalance(), 0, "executor is empty after the claim");
        assertEq(IERC20(E.USDC).balanceOf(address(vault)), vaultBefore + record.assetAmount, "payout is in the vault");
        _assertNav("after claim");
    }

    /// @dev The amount recorded for a request is `shares * latestAum / totalSupply` rounded down, and the odd share
    ///      count makes the exact value fractional, so the rounding loss is exactly the discarded remainder.
    function testShouldRoundRequestAmountDownAtRateAboveOne() external {
        _execute(_actDeposit(10_000e6));
        uint256 shares = 3_333_331;
        assertGt(_executorShares(), shares, "enough shares");

        uint256 aum = IValdoraVaultTest(valdora).latestAum();
        uint256 supply = IERC20(valdora).totalSupply();
        uint256 expected = Math.mulDiv(shares, aum, supply);
        uint256 remainder = mulmod(shares, aum, supply);
        assertGt(remainder, 0, "the exact value is fractional");
        assertGt(expected, shares, "amount above shares at rate above 1");

        uint64 id = _requestCounter();
        // the limit equal to the rounded down amount passes, one more reverts in our fuse
        vm.expectRevert(
            abi.encodeWithSelector(
                ValdoraSupplyFuse.ValdoraSupplyFuseInsufficientAssetAmount.selector,
                expected,
                expected + 1
            )
        );
        _execute(_actRequestRedeem(valdora, shares, expected + 1));
        _execute(_actRequestRedeem(valdora, shares, expected));

        ValdoraRedemptionRequest memory record = _request(id);
        assertEq(record.assetAmount, expected, "recorded amount is rounded down");
        assertEq(record.shares, shares, "shares");
        // exact value = expected + remainder / supply, so a payout of `expected` loses less than one unit of USDC
        assertLt(remainder, supply, "loss is below one unit");
        _assertNav("after request");

        _approve(id);
        assertEq(_executorAssetBalance(), expected, "payout equals the rounded down amount");
        _refreshAndAssertNav("after approval");
    }

    /// @dev One AUM change by the aum updater: the value of the shares follows, the request amount recorded before it
    ///      stays fixed, and NAV matches the independent calculation.
    function testShouldFollowOneAumChange() external {
        _execute(_actDeposit(10_000e6));
        uint256 shares = _executorShares();
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(shares / 2));
        uint256 recorded = _request(id).assetAmount;
        uint256 remaining = _executorShares();
        _assertNav("before AUM change");

        uint256 aum = IValdoraVaultTest(valdora).latestAum();
        uint256 supply = IERC20(valdora).totalSupply();
        uint256 navBefore = _navVault();
        uint256 newAum = (aum * 101) / 100;
        _updateAum(newAum);
        assertEq(IValdoraVaultTest(valdora).latestAum(), newAum, "AUM updated");

        _refreshAndAssertNav("after AUM change");
        assertEq(_request(id).assetAmount, recorded, "recorded request amount is fixed");
        uint256 expectedGain = Math.mulDiv(remaining, newAum, supply) - Math.mulDiv(remaining, aum, supply);
        assertGt(expectedGain, 0, "gain");
        assertApproxEqAbs(_navVault(), navBefore + expectedGain, _navToleranceAbs(), "NAV grew by the share gain");
    }
}

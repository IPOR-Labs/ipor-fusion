// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IHyperlendPool} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPool.sol";
import {IHyperlendPoolAddressesProvider} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPoolAddressesProvider.sol";
import {IHyperlendPoolDataProvider} from "../../../contracts/fuses/hyperlend/ext/IHyperlendPoolDataProvider.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {HyperlendSupplyFuseHarness} from "./mocks/HyperlendSupplyFuseHarness.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @title HyperlendSupplyFuseInstantReturnForkTest
/// @notice IL-9776 T26. The amount returned by the instant-withdraw path of `HyperlendSupplyFuse._exit` must be the
///         amount the pool really paid out: 0 when the pool call failed and was caught.
/// @dev The Plasma Vault discards the return value of `instantWithdraw`, so the fuse runs inside a harness that
///      exposes `_exit(data, true)`. The harness holds a real aToken position on the HyperEVM fork (no debt, so the
///      LTV cap check returns early).
contract HyperlendSupplyFuseInstantReturnForkTest is Test {
    uint256 internal constant SUPPLIED = 1_000e6;
    uint256 internal constant REQUESTED = 400e6;
    /// @dev ray rounding of the aToken balance
    uint256 internal constant TOLERANCE = 2;

    /// @dev Same signature as `HyperlendSupplyFuse.HyperlendSupplyFuseExitFailed`, used with `vm.expectEmit`
    event HyperlendSupplyFuseExitFailed(address version, address asset, uint256 amount);
    event HyperlendSupplyFuseExit(address version, address asset, uint256 amount);

    HyperlendSupplyFuseHarness internal harness;
    IHyperlendPool internal pool;
    address internal aUsdc;

    function setUp() public {
        // offset 20: own fork backend, not shared with the other Hyperlend suites
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), C.BASE_FORK_BLOCK + 20);

        pool = IHyperlendPool(IHyperlendPoolAddressesProvider(C.POOL_ADDRESSES_PROVIDER).getPool());
        (aUsdc, , ) = IHyperlendPoolDataProvider(C.POOL_DATA_PROVIDER).getReserveTokensAddresses(C.USDC);

        harness = new HyperlendSupplyFuseHarness(IporFusionMarkets.HYPERLEND, C.POOL_ADDRESSES_PROVIDER, 0.98e18);

        bytes32[] memory substrates = new bytes32[](1);
        substrates[0] = HyperlendSubstrateLib.encodeAsset(C.USDC);
        harness.grantMarketSubstrates(substrates);

        deal(C.USDC, address(this), SUPPLIED);
        IERC20(C.USDC).approve(address(pool), SUPPLIED);
        pool.supply(C.USDC, SUPPLIED, address(harness), 0);
    }

    function test_InstantExit_WhenPoolWithdrawReverts_ReturnsZeroAndEmitsFailed() public {
        uint256 aTokenBefore = IERC20(aUsdc).balanceOf(address(harness));
        assertApproxEqAbs(aTokenBefore, SUPPLIED, TOLERANCE, "scenario: position exists");

        vm.mockCallRevert(
            address(pool),
            abi.encodeWithSelector(IHyperlendPool.withdraw.selector, C.USDC, REQUESTED, address(harness)),
            "pool withdraw failed"
        );

        vm.expectEmit(true, true, true, true, address(harness));
        emit HyperlendSupplyFuseExitFailed(address(harness), C.USDC, REQUESTED);
        (address asset, uint256 amount) = harness.exitInstant(C.USDC, REQUESTED);

        assertEq(asset, C.USDC, "asset");
        assertEq(amount, 0, "nothing was withdrawn, so the returned amount is 0");
        assertEq(IERC20(aUsdc).balanceOf(address(harness)), aTokenBefore, "aToken balance unchanged");
        assertEq(IERC20(C.USDC).balanceOf(address(harness)), 0, "no underlying received");
    }

    function test_InstantExit_WhenPoolWithdrawSucceeds_ReturnsPoolWithdrawnAmount() public {
        uint256 aTokenBefore = IERC20(aUsdc).balanceOf(address(harness));

        vm.expectEmit(true, true, true, true, address(harness));
        emit HyperlendSupplyFuseExit(address(harness), C.USDC, REQUESTED);
        (address asset, uint256 amount) = harness.exitInstant(C.USDC, REQUESTED);

        assertEq(asset, C.USDC, "asset");
        assertEq(amount, REQUESTED, "returned amount is the pool-reported withdrawn amount");
        assertEq(IERC20(C.USDC).balanceOf(address(harness)), amount, "underlying received equals the returned amount");
        assertApproxEqAbs(aTokenBefore - IERC20(aUsdc).balanceOf(address(harness)), amount, TOLERANCE, "aToken burnt");
    }
}

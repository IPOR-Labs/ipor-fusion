// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPriceFeed} from "../../../../contracts/price_oracle/price_feed/IPriceFeed.sol";
import {HyperCoreReferencePriceGateLib} from "../../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreReferencePriceGateLib.sol";
import {FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {HyperlendForkConstants as C} from "../../hyperlend/HyperlendForkConstants.sol";
import {HyperCoreHyperlendHedgeForkBase} from "./HyperCoreHyperlendHedgeForkBase.sol";

/// @title HyperCoreGatedHookAlphaForkTest
/// @notice IL-9777: in every stop state of the reference price, for both hook variants, a deposit reverts with the
///         exact error of the reference gate while Alpha keeps acting on Hyperlend through `execute` (the gate is not
///         wired on `execute`) and `updateMarketsBalances` passes, with the real Hyperlend pool and fuses.
/// @dev The reference answer is steered with `vm.mockCall` / `vm.mockCallRevert` on the real aggregator address. The
///      "out of band" states move only the reference, never the mark or the Core oracle, so the existing mark vs
///      Core oracle band does not revert first. An invalid mark is not part of this matrix: with a zero mark `execute`
///      on Hyperlend must stop (the long is priced with the mark feed), which the hedge fork test covers.
///      Each test starts from a fresh `setUp`, so mocks of one test never reach another.
contract HyperCoreGatedHookAlphaForkTest is HyperCoreHyperlendHedgeForkBase {
    /// @dev Own fork block offset (plan DA-15): Alpha suite = 32
    function _forkBlock() internal pure override returns (uint256) {
        return 32;
    }

    // ------------------------------------------------------------------ FullRefresh variant (wired by setUp)

    function testFullRefreshReferenceOutOfBandUp() public {
        _outOfBand(true);
    }

    function testFullRefreshReferenceOutOfBandDown() public {
        _outOfBand(false);
    }

    function testFullRefreshReferenceStale() public {
        _stale();
    }

    function testFullRefreshReferenceFromFuture() public {
        _fromFuture();
    }

    function testFullRefreshReferenceAnswerZero() public {
        _invalidAnswer(0);
    }

    function testFullRefreshReferenceAnswerNegative() public {
        _invalidAnswer(-1);
    }

    function testFullRefreshReferenceCallReverts() public {
        _callReverts();
    }

    function testFullRefreshReferenceCallReturnsTooShort() public {
        _callTooShort();
    }

    // ------------------------------------------------------------------ plain gated variant (rewired)

    function testPlainGatedReferenceOutOfBandUp() public {
        _usePlainGatedHook();
        _outOfBand(true);
    }

    function testPlainGatedReferenceOutOfBandDown() public {
        _usePlainGatedHook();
        _outOfBand(false);
    }

    function testPlainGatedReferenceStale() public {
        _usePlainGatedHook();
        _stale();
    }

    function testPlainGatedReferenceFromFuture() public {
        _usePlainGatedHook();
        _fromFuture();
    }

    function testPlainGatedReferenceAnswerZero() public {
        _usePlainGatedHook();
        _invalidAnswer(0);
    }

    function testPlainGatedReferenceAnswerNegative() public {
        _usePlainGatedHook();
        _invalidAnswer(-1);
    }

    function testPlainGatedReferenceCallReverts() public {
        _usePlainGatedHook();
        _callReverts();
    }

    function testPlainGatedReferenceCallReturnsTooShort() public {
        _usePlainGatedHook();
        _callTooShort();
    }

    // ------------------------------------------------------------------ states

    /// @dev Reference 5% above or below the mark (200 bp band); mark and Core oracle stay at the base price
    function _outOfBand(bool up_) internal {
        uint256 refRaw = up_ ? (BASE_PRICE_RAW * 105) / 100 : (BASE_PRICE_RAW * 95) / 100;
        _mockReference(refRaw);
        _assertStopped(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                BASE_PRICE_RAW * 1e14,
                refRaw * 1e14,
                HOOK_MAX_DEVIATION_BPS
            )
        );
    }

    /// @dev Answer older than the age limit by one second
    function _stale() internal {
        uint256 updatedAt = block.timestamp - HOOK_MAX_AGE - 1;
        _mockReferenceRaw(int256(BASE_PRICE_RAW * 1e4), updatedAt);
        _assertStopped(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceStale.selector,
                updatedAt,
                block.timestamp,
                HOOK_MAX_AGE
            )
        );
    }

    /// @dev Update time one second after the block timestamp
    function _fromFuture() internal {
        uint256 updatedAt = block.timestamp + 1;
        _mockReferenceRaw(int256(BASE_PRICE_RAW * 1e4), updatedAt);
        _assertStopped(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceFromFuture.selector,
                updatedAt,
                block.timestamp
            )
        );
    }

    /// @dev Zero or negative answer with a fresh timestamp
    function _invalidAnswer(int256 answer_) internal {
        _mockReferenceRaw(answer_, block.timestamp);
        _assertStopped(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, answer_)
        );
    }

    /// @dev The aggregator call reverts
    function _callReverts() internal {
        vm.mockCallRevert(CHAINLINK_HYPE_USD, abi.encodeWithSelector(IPriceFeed.latestRoundData.selector), "stopped");
        _assertStopped(_feedCallFailed());
    }

    /// @dev The aggregator call succeeds but returns fewer than five words
    function _callTooShort() internal {
        vm.mockCall(
            CHAINLINK_HYPE_USD,
            abi.encodeWithSelector(IPriceFeed.latestRoundData.selector),
            abi.encode(uint256(1))
        );
        _assertStopped(_feedCallFailed());
    }

    function _feedCallFailed() internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                CHAINLINK_HYPE_USD
            );
    }

    // ------------------------------------------------------------------ assertions

    /// @dev Deposit reverts with `revertData_`; Alpha still withdraws, supplies and repays on Hyperlend (with a
    ///      real USDC loan outstanding) through `execute` and `updateMarketsBalances` passes
    function _assertStopped(bytes memory revertData_) internal {
        // the position carries a real USDC loan in every stop state, so Alpha's actions below go through the LTV cap
        // check with the WHYPE mark price instead of the no-debt early return
        uint256 debtBefore = _debt(C.USDC);
        assertGt(debtBefore, 0, "USDC debt outstanding in the stop state");
        assertApproxEqAbs(debtBefore, DEBT_USDC, ROUNDING_TOLERANCE, "the fixture loan");
        assertTrue(_collateralFlag(C.WHYPE), "WHYPE collateral flag on");

        deal(C.USDC, USER, 1_000e6);
        vm.startPrank(USER);
        IERC20(C.USDC).approve(address(vault), 1_000e6);
        vm.expectRevert(revertData_);
        vault.deposit(1_000e6, USER);
        vm.stopPrank();

        uint256 part = 10e18;
        uint256 suppliedBefore = _supplied(C.WHYPE);

        // Alpha takes 10 HYPE of collateral out of Hyperlend ...
        _execute(_withdrawAction(C.WHYPE, part));
        assertApproxEqAbs(_supplied(C.WHYPE) + part, suppliedBefore, ROUNDING_TOLERANCE, "withdraw reached Hyperlend");
        assertEq(_balanceOf(C.WHYPE, address(vault)), part, "WHYPE left the pool");

        // ... the markets updater refreshes the markets (the graph refreshes market 55 too) ...
        _refreshHyperlend();
        assertApproxEqAbs(vault.totalAssets(), baseNav, 1e6, "refresh passed, value essentially unchanged");

        // ... and Alpha supplies it back
        _execute(_supplyAction(C.WHYPE, part));
        assertApproxEqAbs(_supplied(C.WHYPE), suppliedBefore, ROUNDING_TOLERANCE, "supply reached Hyperlend");
        assertEq(_balanceOf(C.WHYPE, address(vault)), 0, "WHYPE back in the pool");

        // Alpha repays 1,000 USDC of the loan with the gate closed (repay is never blocked)
        uint256 repayAmount = 1_000e6;
        _execute(_repayAction(C.USDC, repayAmount));
        assertApproxEqAbs(_debt(C.USDC) + repayAmount, debtBefore, ROUNDING_TOLERANCE, "repay reached Hyperlend");
        assertGt(_debt(C.USDC), 0, "debt still outstanding after the repay");
        assertApproxEqAbs(vault.totalAssets(), baseNav, 1e6, "repay swaps cash for debt, value unchanged");

        // the deposit gate is still closed after Alpha acted
        vm.startPrank(USER);
        vm.expectRevert(revertData_);
        vault.deposit(1_000e6, USER);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ variants

    /// @dev Switches the six share-priced selectors to the plain gated hook (refreshes market 55 only)
    function _usePlainGatedHook() internal {
        address plain = hookFactory.createGatedPreHook(
            PERP_INDEX,
            SZ_DECIMALS,
            CHAINLINK_HYPE_USD,
            HOOK_MAX_DEVIATION_BPS,
            HOOK_MAX_AGE
        );
        assertEq(hookFactory.getPreHookVariant(plain), 1, "plain gated variant");
        assertTrue(plain != gatedHook, "a different hook instance");
        _wireCapitalFlowHook(plain);
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPriceFeed} from "../../../../contracts/price_oracle/price_feed/IPriceFeed.sol";
import {HyperCoreReferencePriceGateLib} from "../../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreReferencePriceGateLib.sol";
import {HyperCoreCapitalFlowGatedPreHook} from "../../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowGatedPreHook.sol";
import {HyperCoreCapitalFlowFullRefreshGatedPreHook} from "../../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowFullRefreshGatedPreHook.sol";
import {HyperlendForkConstants as C} from "../../hyperlend/HyperlendForkConstants.sol";
import {HyperCoreHyperlendHedgeForkBase} from "./HyperCoreHyperlendHedgeForkBase.sol";

/// @title HyperCoreGatedHookChainlinkForkTest
/// @notice IL-9777: the real Chainlink HYPE/USD aggregator on HyperEVM is read by the gated hook from the vault
///         context and by the hook constructor, with no mock on the aggregator, and the first creation of each hook
///         variant through the factory proxy fits the small HyperEVM block (3M gas).
/// @dev Only the HyperCore precompiles are mocked (they do not answer on the archive RPC). The creation gas is an
///      upper bound, not a pinned constant (forge versions differ between local gates and CI); the measured values
///      are logged. The test names of the two gas tests are fixed: the final evidence task reruns them on artifacts
///      built with other optimizer profiles.
contract HyperCoreGatedHookChainlinkForkTest is HyperCoreHyperlendHedgeForkBase {
    /// @dev Creation of a hook must fit a small block (3,000,000 gas) with a 10% margin
    uint256 internal constant CREATION_GAS_BOUND = 2_700_000;

    /// @dev Own fork block offset (plan DA-15): Chainlink suite = 31
    function _forkBlock() internal pure override returns (uint256) {
        return 31;
    }

    // ------------------------------------------------------------------ the real aggregator

    /// @notice The aggregator is readable from a contract and has the shape the hook relies on
    function testRealAggregatorIsReadableFromAContract() public view {
        assertGt(CHAINLINK_HYPE_USD.code.length, 0, "aggregator has code");
        assertEq(IPriceFeed(CHAINLINK_HYPE_USD).decimals(), 8, "aggregator decimals");

        (, int256 answer, , uint256 updatedAt, ) = IPriceFeed(CHAINLINK_HYPE_USD).latestRoundData();
        assertGt(answer, 0, "positive answer");
        assertLe(updatedAt, block.timestamp, "not from the future");
        assertLe(block.timestamp - updatedAt, HOOK_MAX_AGE, "answer within the hook age limit");
    }

    /// @notice The hook created from the factory stored the decimals read from the real aggregator and its settings
    function testFactoryHookReadsTheRealAggregatorAtCreation() public view {
        HyperCoreCapitalFlowFullRefreshGatedPreHook hook = HyperCoreCapitalFlowFullRefreshGatedPreHook(gatedHook);
        assertEq(hook.REFERENCE_FEED(), CHAINLINK_HYPE_USD);
        assertEq(hook.REFERENCE_FEED_DECIMALS(), 8);
        assertEq(hook.MAX_DEVIATION_BPS(), HOOK_MAX_DEVIATION_BPS);
        assertEq(hook.MAX_AGE(), HOOK_MAX_AGE);
    }

    // ------------------------------------------------------------------ the gate against the real answer

    /// @notice Mark and Core oracle set to the real Chainlink answer: deposit and redeem pass through the hook, which
    ///         reads the real aggregator from the vault context (no mock on the aggregator)
    function testDepositAndRedeemPassAtTheRealChainlinkAnswer() public {
        (, int256 answer, , , ) = IPriceFeed(CHAINLINK_HYPE_USD).latestRoundData();
        uint256 markRaw = uint256(answer) / 1e4;
        _setCorePrices(markRaw, markRaw);

        uint256 sharesBefore = vault.balanceOf(USER);
        _depositUsdc(1_000e6);
        uint256 minted = vault.balanceOf(USER) - sharesBefore;
        assertGt(minted, 0, "deposit minted shares");

        uint256 usdcBefore = IERC20(C.USDC).balanceOf(USER);
        vm.prank(USER);
        uint256 assets = vault.redeem(minted / 2, USER, USER);
        assertGt(assets, 0, "redeem paid out");
        assertEq(IERC20(C.USDC).balanceOf(USER) - usdcBefore, assets, "redeem paid the user");
    }

    /// @notice Mark 3% above the real answer (Core oracle with it): the deposit reverts with the deviation error built
    ///         from the real answer
    function testDepositRevertsWhenTheMarkIsThreePercentAboveTheRealAnswer() public {
        (, int256 answer, , , ) = IPriceFeed(CHAINLINK_HYPE_USD).latestRoundData();
        uint256 markRaw = ((uint256(answer) / 1e4) * 103) / 100;
        _setCorePrices(markRaw, markRaw);

        _expectDepositRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                markRaw * 1e14,
                uint256(answer) * 1e10,
                HOOK_MAX_DEVIATION_BPS
            )
        );
    }

    /// @notice Mark 3% below the real answer: the deposit reverts with the deviation error
    function testDepositRevertsWhenTheMarkIsThreePercentBelowTheRealAnswer() public {
        (, int256 answer, , , ) = IPriceFeed(CHAINLINK_HYPE_USD).latestRoundData();
        uint256 markRaw = ((uint256(answer) / 1e4) * 97) / 100;
        _setCorePrices(markRaw, markRaw);

        _expectDepositRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferencePriceDeviation.selector,
                PERP_INDEX,
                markRaw * 1e14,
                uint256(answer) * 1e10,
                HOOK_MAX_DEVIATION_BPS
            )
        );
    }

    // ------------------------------------------------------------------ creation gas

    /// @notice First creation of the plain gated hook through the factory proxy, by a fresh creator, against the real
    ///         aggregator: fits the small block
    function testCreateGatedPreHookGasFitsSmallBlock() public {
        address creator = address(0xC0FFEE01);
        vm.prank(creator);
        address hook = hookFactory.createGatedPreHook(
            PERP_INDEX,
            SZ_DECIMALS,
            CHAINLINK_HYPE_USD,
            HOOK_MAX_DEVIATION_BPS,
            HOOK_MAX_AGE
        );
        uint64 gasUsed = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("createGatedPreHook gas (first creation, real aggregator)", gasUsed);

        assertLt(gasUsed, CREATION_GAS_BOUND, "creation fits the small HyperEVM block");
        assertEq(hookFactory.getPreHookVariant(hook), 1, "plain gated variant registered");
        assertEq(HyperCoreCapitalFlowGatedPreHook(hook).REFERENCE_FEED(), CHAINLINK_HYPE_USD);
        assertEq(HyperCoreCapitalFlowGatedPreHook(hook).REFERENCE_FEED_DECIMALS(), 8);
    }

    /// @notice First creation of the full refresh gated hook through the factory proxy, by a fresh creator, against
    ///         the real aggregator: fits the small block
    function testCreateFullRefreshGatedPreHookGasFitsSmallBlock() public {
        address creator = address(0xC0FFEE02);
        vm.prank(creator);
        address hook = hookFactory.createFullRefreshGatedPreHook(
            PERP_INDEX,
            SZ_DECIMALS,
            CHAINLINK_HYPE_USD,
            HOOK_MAX_DEVIATION_BPS,
            HOOK_MAX_AGE
        );
        uint64 gasUsed = vm.lastCallGas().gasTotalUsed;
        emit log_named_uint("createFullRefreshGatedPreHook gas (first creation, real aggregator)", gasUsed);

        assertLt(gasUsed, CREATION_GAS_BOUND, "creation fits the small HyperEVM block");
        assertEq(hookFactory.getPreHookVariant(hook), 2, "full refresh variant registered");
        assertEq(HyperCoreCapitalFlowFullRefreshGatedPreHook(hook).REFERENCE_FEED(), CHAINLINK_HYPE_USD);
        assertEq(HyperCoreCapitalFlowFullRefreshGatedPreHook(hook).REFERENCE_FEED_DECIMALS(), 8);
    }

    // ------------------------------------------------------------------ helpers

    function _expectDepositRevert(bytes memory revertData_) internal {
        deal(C.USDC, USER, 1_000e6);
        vm.startPrank(USER);
        IERC20(C.USDC).approve(address(vault), 1_000e6);
        vm.expectRevert(revertData_);
        vault.deposit(1_000e6, USER);
        vm.stopPrank();
    }
}

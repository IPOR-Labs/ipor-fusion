// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {
    AssetDistributionProtectionLib,
    MarketLimit
} from "../../../contracts/libraries/AssetDistributionProtectionLib.sol";
import {
    ReserveVaultSupplyFuse,
    ReserveVaultSupplyFuseExitData
} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Characterization tests of a documented limitation: while market 61 of the reserve vault is above its market
///      limit, `C.execute` refuses every exit that does not bring the market to the limit or below (see the family
///      README). Real PlasmaVault clones, the real `C.execute` and the real market limits; the asset (`MockERC20`)
///      and the price feeds (`MutableValuePriceFeed`) are test doubles.
contract ReserveVaultMarketLimitExitTest is ReserveVaultTestBase {
    error ReserveVaultSupplyFuseInsufficientIdleLiquidity(address vault, uint256 idle, uint256 required);

    struct State {
        uint256 principal;
        uint256 usdcA;
        uint256 usdcC;
        uint256 sharesOfCInA;
        uint256 supplyA;
        uint256 supplyC;
        uint256 marketC;
        uint256 totalAssetsC;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _setReserveLimit(uint256 limit_) internal {
        MarketLimit[] memory limits = new MarketLimit[](1);
        limits[0] = MarketLimit(RESERVE_MARKET, limit_);
        vm.startPrank(ATOMIST);
        PlasmaVaultGovernance(address(vaultC)).setupMarketsLimits(limits);
        PlasmaVaultGovernance(address(vaultC)).activateMarketsLimits();
        vm.stopPrank();
    }

    function _investorWithdraws(uint256 assets_) internal {
        vm.prank(C_INVESTOR);
        vaultC.withdraw(assets_, C_INVESTOR, C_INVESTOR);
    }

    function _expectLimitExceeded(uint256 balance_, uint256 limit_) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                AssetDistributionProtectionLib.MarketLimitExceeded.selector,
                RESERVE_MARKET,
                balance_,
                limit_
            )
        );
    }

    function _state() internal view returns (State memory s) {
        s.principal = _principal(vaultA);
        s.usdcA = usdc.balanceOf(address(vaultA));
        s.usdcC = usdc.balanceOf(address(vaultC));
        s.sharesOfCInA = vaultA.balanceOf(address(vaultC));
        s.supplyA = vaultA.totalSupply();
        s.supplyC = vaultC.totalSupply();
        s.marketC = vaultC.totalAssetsInMarket(RESERVE_MARKET);
        s.totalAssetsC = vaultC.totalAssets();
    }

    function _assertSameState(State memory before_, string memory what_) internal view {
        State memory after_ = _state();
        assertEq(after_.principal, before_.principal, string.concat(what_, ": principal"));
        assertEq(after_.usdcA, before_.usdcA, string.concat(what_, ": USDC of A"));
        assertEq(after_.usdcC, before_.usdcC, string.concat(what_, ": USDC of C"));
        assertEq(after_.sharesOfCInA, before_.sharesOfCInA, string.concat(what_, ": C shares in A"));
        assertEq(after_.supplyA, before_.supplyA, string.concat(what_, ": supply of A"));
        assertEq(after_.supplyC, before_.supplyC, string.concat(what_, ": supply of C"));
        assertEq(after_.marketC, before_.marketC, string.concat(what_, ": market 61 of C"));
        assertEq(after_.totalAssetsC, before_.totalAssetsC, string.concat(what_, ": total assets of C"));
    }

    /// @dev Exit of `amount_` must revert with the limit error and leave every observed balance unchanged
    function _assertExitRefusedByLimit(uint256 amount_, uint256 balance_, uint256 limit_) internal {
        State memory before_ = _state();
        _expectLimitExceeded(balance_, limit_);
        _reserveExit(vaultA, amount_);
        _assertSameState(before_, "refused exit");
    }

    /// @dev Scenario: C holds 50e6 idle and 100e6 in market 61 against a 60% limit (90e6 of 150e6)
    function _setUpOverLimit() internal {
        _userDeposit(USERS_DEPOSIT);
        _fundC(200e6);
        _setReserveLimit(6e17);
        _reserveEnter(vaultA, PRINCIPAL);
        vm.warp(block.timestamp + DELAY + 1);
        _investorWithdraws(50e6);
    }

    /// @dev Total block: idle of A (10e6) equals the excess over the limit (100e6 - 90e6), so no exit both passes the
    ///      liquidity precondition (`idle > amount + 10`) and is large enough for the limit; the A -> C -> A loop
    ///      loses nothing
    function _setUpStuck() internal {
        _deposit(vaultA, USER, 50e6);
        _fundC(210e6);
        _setReserveLimit(6e17);
        _reserveEnter(vaultA, 100e6);
        _memberDepositToC(vaultA, 140e6);
        vm.warp(block.timestamp + DELAY + 1);
        _investorWithdraws(200e6);
    }

    function _assertOverLimitState() internal view {
        assertEq(usdc.balanceOf(address(vaultC)), 50e6, "USDC of C");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 100e6, "market 61");
        assertEq(vaultC.totalAssets(), 150e6, "total assets of C");
        assertEq(_principal(vaultA), 100e6, "principal");
        assertEq(usdc.balanceOf(address(vaultA)), 1_111_111_111, "USDC of A");
        assertTrue(PlasmaVaultGovernance(address(vaultC)).isMarketsLimitsActivated(), "limits active");
        assertEq(PlasmaVaultGovernance(address(vaultC)).getMarketLimit(RESERVE_MARKET), 6e17, "limit");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Tests on the over-limit state
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldReachOverLimitStateByIdleWithdrawalWithoutRevert() public {
        _setUpOverLimit();
        _assertOverLimitState();
        assertGt(vaultC.totalAssetsInMarket(RESERVE_MARKET), (vaultC.totalAssets() * 6e17) / 1e18, "above limit");
    }

    function testShouldRevertPartialExitLeavingMarketAboveLimit() public {
        _setUpOverLimit();
        _assertExitRefusedByLimit(5e6, 95e6, 90e6);
        _assertExitRefusedByLimit(9e6, 91e6, 90e6);
        _assertExitRefusedByLimit(10e6 - 1, 90e6 + 1, 90e6);
        _assertOverLimitState();
    }

    function testShouldPassExitEndingExactlyAtLimit() public {
        _setUpOverLimit();
        _reserveExit(vaultA, 10e6);
        assertEq(_principal(vaultA), 90e6, "principal");
        assertEq(usdc.balanceOf(address(vaultC)), 60e6, "USDC of C");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 90e6, "market 61");
        assertEq(vaultC.totalAssets(), 150e6, "total assets of C");
    }

    function testShouldPassExitEndingBelowLimit() public {
        _setUpOverLimit();
        _reserveExit(vaultA, 20e6);
        assertEq(_principal(vaultA), 80e6, "principal");
        assertEq(usdc.balanceOf(address(vaultC)), 70e6, "USDC of C");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 80e6, "market 61");
    }

    function testShouldPassPartialExitAfterAtomistRaisesLimit() public {
        _setUpOverLimit();
        _setReserveLimit(7e17);
        _reserveExit(vaultA, 5e6);
        assertEq(_principal(vaultA), 95e6, "principal");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 95e6, "market 61");
    }

    function testShouldPassPartialExitAfterAtomistDeactivatesLimits() public {
        _setUpOverLimit();
        vm.prank(ATOMIST);
        PlasmaVaultGovernance(address(vaultC)).deactivateMarketsLimits();
        _reserveExit(vaultA, 5e6);
        assertEq(_principal(vaultA), 95e6, "principal");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 95e6, "market 61");
    }

    /// @dev The limit is tested only at the end of the batch, so two small exits in one `execute` pass the final check
    ///      when their sum reaches the limit. This pins the mechanics of the check only: the family README supports
    ///      one reserve action per `execute`, without conditions, so batching is not a way around the limit.
    function testShouldPassTwoSmallExitsInOneBatch() public {
        _setUpOverLimit();
        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = FuseAction(
            address(supplyFuse),
            abi.encodeCall(ReserveVaultSupplyFuse.exit, (ReserveVaultSupplyFuseExitData(address(vaultA), 5e6)))
        );
        actions[1] = actions[0];
        vm.prank(ALPHA);
        vaultC.execute(actions);
        assertEq(_principal(vaultA), 90e6, "principal");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 90e6, "market 61");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Tests on the total block
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRevertEveryExitWhenMemberIdleIsBelowExcess() public {
        _setUpStuck();
        assertEq(usdc.balanceOf(address(vaultC)), 50e6, "USDC of C");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 100e6, "market 61");
        assertEq(vaultC.totalAssets(), 150e6, "total assets of C");
        assertEq(usdc.balanceOf(address(vaultA)), 10e6, "USDC of A");

        State memory before_ = _state();
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector,
                address(vaultA),
                10_000_000,
                10_000_010
            )
        );
        _reserveExit(vaultA, 10e6);
        _assertSameState(before_, "exit 10e6");

        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector,
                address(vaultA),
                10_000_000,
                10_000_000
            )
        );
        _reserveExit(vaultA, 9_999_990);
        _assertSameState(before_, "exit 9_999_990");

        _expectLimitExceeded(90_000_011, 90e6);
        _reserveExit(vaultA, 9_999_989);
        _assertSameState(before_, "exit 9_999_989");

        _expectLimitExceeded(99_999_999, 90e6);
        _reserveExit(vaultA, 1);
        _assertSameState(before_, "exit 1");
    }

    function testShouldUnblockExitAfterDepositRaisesReserveTotal() public {
        _setUpStuck();
        _fundC(10e6);
        _reserveExit(vaultA, 5e6);
        assertEq(_principal(vaultA), 95e6, "principal");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 95e6, "market 61");
        assertEq(usdc.balanceOf(address(vaultC)), 65e6, "USDC of C");
    }
}

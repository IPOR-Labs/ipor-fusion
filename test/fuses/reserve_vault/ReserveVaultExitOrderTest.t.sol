// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {
    Erc4626SupplyFuse,
    Erc4626SupplyFuseEnterData,
    Erc4626SupplyFuseExitData
} from "../../../contracts/fuses/erc4626/Erc4626SupplyFuse.sol";
import {Erc4626BalanceFuse} from "../../../contracts/fuses/erc4626/Erc4626BalanceFuse.sol";

import {MockERC4626} from "../../test_helpers/MockErc4626.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Exit order scenarios of the reserve vault family: whatever the order in which the holders of a member vault
///      and the reserve vault leave, every holder gets its fair amount, because the member vault settles the claim of
///      the reserve vault before every deposit and withdrawal. Real PlasmaVault clones, the real `C.execute`, real
///      deposits and redeems. Test doubles: the asset (`MockERC20`), the price feeds (`MutableValuePriceFeed`) and the
///      extra ERC4626 market of the last test (`MockERC4626`).
///      Setup of the loss cases: USDC has 6 decimals and shares 8. X (USER) and Y (USER_2) deposit 450 USDC each into A,
///      C enters 100 USDC into A, then A loses 100 USDC (10%).
///      Tolerances: the settlement numbers are asserted exactly; the amounts paid to holders are asserted within 2 wei
///      (`TOL`), except the instant-withdraw test (10 wei).
contract ReserveVaultExitOrderTest is ReserveVaultTestBase {
    error ReserveVaultSupplyFuseInsufficientIdleLiquidity(address vault, uint256 idle, uint256 required);

    uint256 internal constant TOL = 2;
    uint256 internal constant HALF_SHARES = 45_000_000_000;

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _redeemAll(address who_) internal returns (uint256) {
        uint256 shares = vaultA.balanceOf(who_);
        vm.prank(who_);
        return vaultA.redeem(shares, who_, who_);
    }

    function _valueOf(address who_) internal view returns (uint256) {
        return vaultA.convertToAssets(vaultA.balanceOf(who_));
    }

    function _depositInstantMarketSetUp() internal returns (MockERC4626 mock) {
        mock = new MockERC4626(IERC20(address(usdc)), "Mock", "MOCK");
        Erc4626SupplyFuse mockSupplyFuse = new Erc4626SupplyFuse(IporFusionMarkets.ERC4626_0002);
        Erc4626BalanceFuse mockBalanceFuse = new Erc4626BalanceFuse(IporFusionMarkets.ERC4626_0002);
        address[] memory mockSubstrate = new address[](1);
        mockSubstrate[0] = address(mock);
        _addFuse(vaultA, address(mockSupplyFuse));
        _addMarket(vaultA, IporFusionMarkets.ERC4626_0002, address(mockBalanceFuse), _toSubstrates(mockSubstrate));
        bytes32[] memory params = new bytes32[](2);
        params[0] = bytes32(0);
        params[1] = PlasmaVaultConfigLib.addressToBytes32(address(mock));
        InstantWithdrawalFusesParamsStruct[] memory list = new InstantWithdrawalFusesParamsStruct[](1);
        list[0] = InstantWithdrawalFusesParamsStruct(address(mockSupplyFuse), params);
        vm.prank(TestAddresses.CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        PlasmaVaultGovernance(address(vaultA)).configureInstantWithdrawalFuses(list);
        _execute(
            vaultA,
            address(mockSupplyFuse),
            abi.encodeCall(Erc4626SupplyFuse.enter, (Erc4626SupplyFuseEnterData(address(mock), 950_000_000, 0)))
        );
    }

    /// @dev X and Y deposit 450 each, C enters 100, the redemption delay passes, A loses 100
    function _setUpLoss() internal {
        assertEq(_deposit(vaultA, USER, 450_000_000), HALF_SHARES, "X shares");
        assertEq(_deposit(vaultA, USER_2, 450_000_000), HALF_SHARES, "Y shares");
        _fundC(100_000_000);
        _reserveEnter(vaultA, 100_000_000);
        assertEq(_principal(vaultA), 100_000_000, "principal");
        vm.warp(block.timestamp + DELAY + 1);
        _loss(vaultA, 100_000_000);
        assertEq(vaultA.totalAssets(), 900_000_000, "A total assets after loss");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Variant 1: X leaves before C
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldPayEveryHolderItsFairAmountWhenXRedeemsBeforeReserveExit() public {
        // given
        _setUpLoss();

        // control: C exits first, then X and Y redeem
        uint256 snapshot = vm.snapshotState();
        _reserveExit(vaultA, 100_000_000);
        uint256 xControl = _redeemAll(USER);
        uint256 yControl = _redeemAll(USER_2);
        assertApproxEqAbs(xControl, 400_000_000, TOL, "control X received");
        assertApproxEqAbs(yControl, 400_000_000, TOL, "control Y received");
        vm.revertToState(snapshot);

        // when: X redeems first, then C exits, then Y redeems
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));
        uint256 xGot = _redeemAll(USER);
        _reserveExit(vaultA, 100_000_000);
        uint256 yGot = _redeemAll(USER_2);

        // then: the order does not matter
        assertApproxEqAbs(xGot, 400_000_000, TOL, "X received");
        assertApproxEqAbs(yGot, 400_000_000, TOL, "Y received");
        assertEq(usdc.balanceOf(address(vaultC)) - usdcCBefore, 100_000_000, "C received its principal");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "C shares burned");
        assertApproxEqAbs(xGot, xControl, TOL, "X same as control");
        assertApproxEqAbs(yGot, yControl, TOL, "Y same as control");
        assertEq(_sharePrice(vaultC), 1_000_000, "C price unchanged");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Variant 2: X and Y leave before C
    // ---------------------------------------------------------------------------------------------------------------

    function _holdersLeaveFirst() internal returns (uint256 xGot, uint256 yGot) {
        xGot = _redeemAll(USER);
        yGot = _redeemAll(USER_2);
    }

    function testShouldKeepReserveClaimWhenAllHoldersRedeemFirst() public {
        // given
        _setUpLoss();

        // when: both holders leave
        (uint256 xGot, uint256 yGot) = _holdersLeaveFirst();

        // then: each got its fair amount, the shares of C are worth its principal
        assertApproxEqAbs(xGot, 400_000_000, TOL, "X received");
        assertApproxEqAbs(yGot, 400_000_000, TOL, "Y received");
        assertEq(usdc.balanceOf(address(vaultA)), 100_000_000, "A cash");
        assertEq(vaultA.totalSupply(), vaultA.balanceOf(address(vaultC)), "only C holds A shares");
        assertApproxEqAbs(_valueOf(address(vaultC)), 100_000_000, TOL, "C shares worth its principal");

        // and: the full exit is refused by the liquidity rule with the full revert data
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector,
                address(vaultA),
                100_000_000,
                100_000_010
            )
        );
        _reserveExit(vaultA, 100_000_000);

        // and: the largest exit that passes leaves 11 wei, which stay covered
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 99_999_989);
        assertEq(usdc.balanceOf(address(vaultC)) - usdcCBefore, 99_999_989, "C received");
        assertEq(_principal(vaultA), 11, "principal left");
        assertEq(usdc.balanceOf(address(vaultA)), 11, "A cash left");
        assertEq(_valueOf(address(vaultC)), 11, "remaining principal is covered");
        assertGt(vaultA.balanceOf(address(vaultC)), 0, "C still holds shares");
        assertEq(_sharePrice(vaultC), 1_000_000, "C price unchanged");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Variant 3: a later deposit
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldNotChargeLaterDepositorForOldLossWhenAllHoldersRedeemedFirst() public {
        // given: the state of the previous test
        _setUpLoss();
        _holdersLeaveFirst();
        _reserveExit(vaultA, 99_999_989);

        // when: a new depositor funds A, then C exits its remaining principal
        _deposit(vaultA, USER, 1_000_000_000);
        _reserveExit(vaultA, 11);

        // then: the depositor keeps its deposit
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "C shares burned");
        assertApproxEqAbs(_valueOf(USER), 1_000_000_000, TOL, "depositor value");
    }

    function testShouldNotChargeDepositorForLossWhenDepositingInLossWindowBeforeExits() public {
        // given
        _setUpLoss();

        // when: a depositor joins in the loss window, then everybody leaves
        _deposit(vaultA, TRIGGERER, 1_000_000_000);
        assertApproxEqAbs(_valueOf(TRIGGERER), 1_000_000_000, TOL, "depositor value after deposit");
        uint256 xGot = _redeemAll(USER);
        uint256 yGot = _redeemAll(USER_2);
        _reserveExit(vaultA, 100_000_000);
        vm.warp(block.timestamp + DELAY + 1);
        uint256 depositorGot = _redeemAll(TRIGGERER);

        // then
        assertApproxEqAbs(xGot, 400_000_000, TOL, "X received");
        assertApproxEqAbs(yGot, 400_000_000, TOL, "Y received");
        assertApproxEqAbs(depositorGot, 1_000_000_000, TOL, "depositor received");
        assertEq(_principal(vaultA), 0, "principal zero");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Variant 4: gain, deposit right before the exit of C
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldNotLetDepositorTakePartOfGainWhenDepositingBeforeReserveExitInProfit() public {
        // given: X 900, C 100, then A gains 10%
        assertEq(_deposit(vaultA, USER, 900_000_000), 90_000_000_000, "X shares");
        _fundC(100_000_000);
        _reserveEnter(vaultA, 100_000_000);
        vm.warp(block.timestamp + DELAY + 1);
        _gain(vaultA, 100_000_000);
        assertEq(vaultA.totalAssets(), 1_100_000_000, "A total assets after gain");

        // when: the deposit lands before the exit of C
        _deposit(vaultA, USER_2, 1_000_000_000);
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 100_000_000);

        // then: C is paid its principal, the depositor keeps 1 000, X is not diluted
        assertEq(usdc.balanceOf(address(vaultC)) - usdcCBefore, 100_000_000, "C received");
        assertApproxEqAbs(_valueOf(USER_2), 1_000_000_000, TOL, "depositor value");
        assertApproxEqAbs(_valueOf(USER), 999_999_999, TOL, "X value");

        // and: the values are realisable
        vm.warp(block.timestamp + DELAY + 1);
        assertApproxEqAbs(_redeemAll(USER_2), 1_000_000_000, TOL, "depositor redeemed");
        assertApproxEqAbs(_redeemAll(USER), 999_999_999, TOL, "X redeemed");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Variant 5: C cannot exit, the holder can
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldKeepReserveClaimWhileHolderRedeemsFromInstantWithdrawMarketAndReserveExitIsRefusedForLackOfCash()
        public
    {
        // given: A holds 950 of its 1000 USDC in an ERC4626 market on its instant-withdraw list
        assertEq(_deposit(vaultA, USER, 450_000_000), HALF_SHARES, "X shares");
        assertEq(_deposit(vaultA, USER_2, 450_000_000), HALF_SHARES, "Y shares");
        _fundC(100_000_000);
        _reserveEnter(vaultA, 100_000_000);
        vm.warp(block.timestamp + DELAY + 1);
        MockERC4626 mock = _depositInstantMarketSetUp();
        assertEq(usdc.balanceOf(address(vaultA)), 50_000_000, "A cash");

        // and: the market loses 100 USDC and A refreshes its balance
        vm.prank(address(mock));
        usdc.transfer(SINK, 100_000_000);
        uint256[] memory markets = new uint256[](1);
        markets[0] = IporFusionMarkets.ERC4626_0002;
        vm.prank(ATOMIST);
        vaultA.updateMarketsBalances(markets);
        assertEq(vaultA.totalAssets(), 900_000_000, "A total assets after loss");

        // when: X redeems everything, pulling from the market
        uint256 mockBefore = usdc.balanceOf(address(mock));
        uint256 xGot = _redeemAll(USER);

        // then: X got its fair amount from the market
        assertApproxEqAbs(xGot, 400_000_000, 10, "X received");
        assertLt(usdc.balanceOf(address(mock)), mockBefore, "the market was drawn");

        // and: the exit of C is refused for lack of cash, while its shares stay worth its principal
        uint256 idle = usdc.balanceOf(address(vaultA));
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector,
                address(vaultA),
                idle,
                100_000_010
            )
        );
        _reserveExit(vaultA, 100_000_000);
        assertApproxEqAbs(_valueOf(address(vaultC)), 100_000_000, 10, "C shares worth its principal");

        // and: after the funds are released C gets its principal and Y its share
        _execute(
            vaultA,
            _mockSupplyFuse(),
            abi.encodeCall(
                Erc4626SupplyFuse.exit,
                (Erc4626SupplyFuseExitData(address(mock), usdc.balanceOf(address(mock)), 0, 0))
            )
        );
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 100_000_000);
        assertEq(usdc.balanceOf(address(vaultC)) - usdcCBefore, 100_000_000, "C received its principal");
        assertApproxEqAbs(_redeemAll(USER_2), 400_000_000, 10, "Y received");
    }

    /// @dev Same setup as the test above, but the loss of the market is not booked before X redeems. The settlement
    ///      prices on the cached total assets (1000), so the claim of C is sized before the loss. The pull of X books
    ///      the loss afterwards and X is paid at the higher price.
    function testShouldBookUnrefreshedMarketLossAtPullOfExitingHolder() public {
        // given
        assertEq(_deposit(vaultA, USER, 450_000_000), HALF_SHARES, "X shares");
        assertEq(_deposit(vaultA, USER_2, 450_000_000), HALF_SHARES, "Y shares");
        _fundC(100_000_000);
        _reserveEnter(vaultA, 100_000_000);
        vm.warp(block.timestamp + DELAY + 1);
        MockERC4626 mock = _depositInstantMarketSetUp();
        vm.prank(address(mock));
        usdc.transfer(SINK, 100_000_000);
        assertEq(vaultA.totalAssets(), 1_000_000_000, "cached total assets still show the old value");

        // when: X redeems everything, the pull books the loss
        uint256 xGot = _redeemAll(USER);

        // then
        assertEq(xGot, 405_000_000, "X is paid above its fair 400");
        assertEq(vaultA.totalAssets(), 495_000_000, "A total assets");
        assertEq(_valueOf(USER_2), 405_000_000, "Y value before settlement");
        assertEq(_valueOf(address(vaultC)), 90_000_000, "C value before settlement");
        assertEq(_principal(vaultA), 100_000_000, "principal");

        // and: the next settlement restores C to its principal at the expense of the remaining holder
        _deposit(vaultA, TRIGGERER, 1_000_000);
        assertEq(_valueOf(USER_2), 395_000_000, "Y value after settlement");
        assertEq(_valueOf(address(vaultC)), 100_000_000, "C value after settlement");
    }

    function _mockSupplyFuse() internal view returns (address) {
        return PlasmaVaultGovernance(address(vaultA)).getInstantWithdrawalFuses()[0];
    }
}

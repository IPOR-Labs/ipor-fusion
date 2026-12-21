// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {
    MoonwellSupplyFuse,
    MoonwellSupplyFuseEnterData
} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";

/// @title VenusSupplyMinOutForkTest
/// @notice IL-9833. The minimum mToken amount of `MoonwellSupplyFuse` on the
///         Venus core pool (market 64): it is judged against the INCREASE of the vault vToken balance and not against
///         the final balance, the allowance of the vault for the vToken is 0 after a mint, and the paths that return
///         before the mint skip the minimum.
/// @dev Every minimum test starts from a non-empty position, takes one state snapshot, measures the increase `D` of
///      a second supply with minimum 0 and then runs each trial from the same snapshot. `D + 1` lies below the final
///      balance (balance before + `D`), so a check against the final balance would let the rejected trial pass.
///      The suite never calls `vm.warp` or `vm.roll`: the exchange rate cannot move between trials of one block.
contract VenusSupplyMinOutForkTest is VenusForkTestBase {
    bytes32 internal constant ENTER_TOPIC = keccak256("MoonwellSupplyEnterFuse(address,address,address,uint256)");

    uint256 internal constant FIRST_SUPPLY = 30_000e18;
    uint256 internal constant SECOND_SUPPLY = 20_000e18;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 52;
    }

    // ------------------------------------------------------------------ minimum, direct enter

    function testEnterMinimumEqualToIncreasePasses() public {
        (, uint256 increase, uint256 vBefore) = _startFromNonEmptyPosition();
        assertGt(increase, 0, "measured increase");

        _exec(_supplyActionWithMin(C.USDT, SECOND_SUPPLY, increase));

        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vBefore + increase, "vToken balance after");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), USER_DEPOSIT - FIRST_SUPPLY - SECOND_SUPPLY, "idle USDT");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance after the mint");
    }

    function testEnterMinimumOneAboveIncreaseRevertsFromSameSnapshot() public {
        (uint256 snapshot, uint256 increase, uint256 vBefore) = _startFromNonEmptyPosition();
        uint256 usdtBefore = IERC20(C.USDT).balanceOf(address(vault));

        // the rejected trial is below the final balance, so only a check against the increase can reject it
        assertLt(increase + 1, vBefore + increase, "D + 1 is below the final balance");

        _expectExecRevert(
            _insufficientError(increase, increase + 1),
            address(supplyFuse),
            abi.encodeCall(MoonwellSupplyFuse.enter, (_enterData(C.USDT, SECOND_SUPPLY, increase + 1)))
        );

        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vBefore, "vToken balance unchanged");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), usdtBefore, "USDT balance unchanged");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance unchanged");

        // same snapshot, the boundary value passes
        vm.revertToState(snapshot);
        _exec(_supplyActionWithMin(C.USDT, SECOND_SUPPLY, increase));
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vBefore + increase, "boundary passes");
    }

    // ------------------------------------------------------------------ minimum, transient

    function testEnterTransientMinimumEqualToIncreasePassesWithThreeInputs() public {
        (, uint256 increase, uint256 vBefore) = _startFromNonEmptyPosition();

        bytes32[] memory outputs = _executeWithOutputs(
            _supplyTransientActionsWithMin(C.USDT, SECOND_SUPPLY, increase),
            address(supplyFuse)
        );

        assertEq(outputs.length, 3, "outputs");
        assertEq(outputs[0], _b(C.USDT), "output: token");
        assertEq(outputs[1], _b(C.V_USDT), "output: vToken");
        assertEq(outputs[2], bytes32(SECOND_SUPPLY), "output: amount");
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vBefore + increase, "vToken balance after");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance after the mint");
    }

    function testEnterTransientMinimumOneAboveIncreaseRevertsFromSameSnapshot() public {
        (uint256 snapshot, uint256 increase, uint256 vBefore) = _startFromNonEmptyPosition();
        uint256 usdtBefore = IERC20(C.USDT).balanceOf(address(vault));
        assertLt(increase + 1, vBefore + increase, "D + 1 is below the final balance");

        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(_insufficientError(increase, increase + 1));
        vault.execute(_supplyTransientActionsWithMin(C.USDT, SECOND_SUPPLY, increase + 1));

        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vBefore, "vToken balance unchanged");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), usdtBefore, "USDT balance unchanged");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance unchanged");

        vm.revertToState(snapshot);
        _exec(_supplyTransientActionsWithMin(C.USDT, SECOND_SUPPLY, increase));
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vBefore + increase, "boundary passes");
    }

    /// @dev A chain that still sets two inputs reads index 2 of a two element array
    function testEnterTransientWithTwoInputsPanics() public {
        _supply(C.USDT, FIRST_SUPPLY);

        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _setInputsAction(address(supplyFuse), _assetAmountInputs(C.USDT, SECOND_SUPPLY));
        actions[1] = FuseAction(address(supplyFuse), abi.encodeWithSignature("enterTransient()"));

        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", uint256(0x32)));
        vault.execute(actions);
    }

    // ------------------------------------------------------------------ allowance after the mint

    /// @dev The mint is mocked to return 0 and to pull nothing, so only the reset after the mint can clear the
    ///      allowance that `forceApprove` left; a fuse without the reset leaves it equal to the amount
    function testEnterResetsAllowanceWhenMintPullsNothing() public {
        vm.mockCall(C.V_USDT, abi.encodeWithSignature("mint(uint256)", SECOND_SUPPLY), abi.encode(uint256(0)));
        vm.expectCall(C.USDT, abi.encodeCall(IERC20.approve, (C.V_USDT, SECOND_SUPPLY)));
        vm.expectCall(C.USDT, abi.encodeCall(IERC20.approve, (C.V_USDT, 0)));

        _exec(_supplyActionWithMin(C.USDT, SECOND_SUPPLY, 0));

        vm.clearMockedCalls();
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), USER_DEPOSIT, "mock pulled nothing");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance is 0 after the mint");
    }

    function testEnterTransientResetsAllowanceWhenMintPullsNothing() public {
        vm.mockCall(C.V_USDT, abi.encodeWithSignature("mint(uint256)", SECOND_SUPPLY), abi.encode(uint256(0)));
        vm.expectCall(C.USDT, abi.encodeCall(IERC20.approve, (C.V_USDT, 0)));

        _exec(_supplyTransientActionsWithMin(C.USDT, SECOND_SUPPLY, 0));

        vm.clearMockedCalls();
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), USER_DEPOSIT, "mock pulled nothing");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance is 0 after the mint");
    }

    function testEnterResetsAllowanceOnRealMint() public {
        vm.expectCall(C.USDT, abi.encodeCall(IERC20.approve, (C.V_USDT, 0)));
        _exec(_supplyActionWithMin(C.USDT, SECOND_SUPPLY, 0));
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "allowance after a real mint");
    }

    // ------------------------------------------------------------------ paths without a mint, clamp

    /// @dev USDC balance of the vault is 0: the fuse returns before the mint, so the minimum is not checked
    function testZeroBalanceSupplyWithMinimumSkipsCheckAndEvent() public {
        assertEq(IERC20(C.USDC).balanceOf(address(vault)), 0, "no USDC in the vault");

        vm.recordLogs();
        _exec(_supplyActionWithMin(C.USDC, 1_000e18, type(uint256).max));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        for (uint256 i; i < logs.length; ++i) {
            bool isEnter = logs[i].topics.length > 0 && logs[i].topics[0] == ENTER_TOPIC;
            assertFalse(isEnter, "no supply event on a path without a mint");
        }
        assertEq(IVenusVToken(C.V_USDC).balanceOf(address(vault)), 0, "no vUSDC minted");
    }

    /// @dev Zero amount is the other early return
    function testZeroAmountSupplyWithMinimumSkipsCheck() public {
        _exec(_supplyActionWithMin(C.USDT, 0, type(uint256).max));
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), 0, "no vUSDT minted");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), USER_DEPOSIT, "USDT untouched");
    }

    /// @dev The minimum is absolute: a request above the vault balance is clamped, and a minimum computed for the
    ///      requested amount is then not reached
    function testClampedSupplyKeepsMinimumAbsolute() public {
        (uint256 snapshot, , ) = _startFromNonEmptyPosition();
        uint256 idle = IERC20(C.USDT).balanceOf(address(vault));

        // measure the mint of the clamped amount
        uint256 before_ = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        _exec(_supplyActionWithMin(C.USDT, idle * 2, 0));
        uint256 clampedIncrease = IVenusVToken(C.V_USDT).balanceOf(address(vault)) - before_;
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 0, "clamped to the whole balance");

        vm.revertToState(snapshot);
        // a minimum scaled for the requested (double) amount is above what the clamped mint gives
        uint256 requestedMin = clampedIncrease * 2;
        _expectExecRevert(
            _insufficientError(clampedIncrease, requestedMin),
            address(supplyFuse),
            abi.encodeCall(MoonwellSupplyFuse.enter, (_enterData(C.USDT, idle * 2, requestedMin)))
        );
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), idle, "balance unchanged after the rejection");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Supplies once so the position is non-empty, snapshots the state and measures the vToken increase `D` of a
    ///      second supply with minimum 0; the state is back at the snapshot on return
    function _startFromNonEmptyPosition() internal returns (uint256 snapshot_, uint256 increase_, uint256 vBefore_) {
        _supply(C.USDT, FIRST_SUPPLY);
        vBefore_ = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        assertGt(vBefore_, 0, "non-empty position");

        snapshot_ = vm.snapshotState();
        _supply(C.USDT, SECOND_SUPPLY);
        increase_ = IVenusVToken(C.V_USDT).balanceOf(address(vault)) - vBefore_;
        vm.revertToState(snapshot_);
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vBefore_, "reverted to the snapshot");
    }

    function _enterData(
        address asset_,
        uint256 amount_,
        uint256 min_
    ) internal pure returns (MoonwellSupplyFuseEnterData memory) {
        return MoonwellSupplyFuseEnterData(asset_, amount_, min_);
    }

    function _insufficientError(uint256 received_, uint256 min_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                MoonwellSupplyFuse.MoonwellSupplyFuseInsufficientMTokenAmount.selector,
                C.V_USDT,
                received_,
                min_
            );
    }
}

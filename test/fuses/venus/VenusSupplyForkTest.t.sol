// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {MoonwellHelperLib} from "../../../contracts/fuses/moonwell/MoonwellHelperLib.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";

/// @notice Shared log helpers of the Venus supply suites
abstract contract VenusSupplyLogs is VenusForkTestBase {
    bytes32 internal constant ENTER_TOPIC = keccak256("MoonwellSupplyEnterFuse(address,address,address,uint256)");
    bytes32 internal constant EXIT_TOPIC = keccak256("MoonwellSupplyExitFuse(address,address,address,uint256)");

    /// @dev Counts the vault logs with `topic_` and returns the amount of the last one
    function _countAndAmount(
        Vm.Log[] memory logs_,
        bytes32 topic_
    ) internal view returns (uint256 count_, uint256 amount_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic_) {
                (, , , amount_) = abi.decode(logs_[i].data, (address, address, address, uint256));
                ++count_;
            }
        }
    }
}

/// @title VenusSupplyForkTest
/// @notice IL-9833. Supply and withdraw through the unchanged `MoonwellSupplyFuse` on the Venus core pool
///         (market 64). Every step is judged against Venus views (`_assertNavMatchesVenus`), tokens that leave Venus
///         are also checked in market 7 and `totalAssets` (edge 64 -> 7).
contract VenusSupplyForkTest is VenusSupplyLogs {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 41;
    }

    function testSupplyAndWithdrawUsdtPartialAndFull() public {
        uint256 totalBefore = vault.totalAssets();

        _supply(C.USDT, 60_000e18);
        assertApproxEqAbs(_supplied(C.V_USDT), 60_000e18, VALUE_TOLERANCE, "supplied 60k");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 40_000e18, "idle after supply");
        assertEq(IERC20(C.USDT).allowance(address(vault), C.V_USDT), 0, "vault allowance for vUSDT is spent");
        assertApproxEqAbs(vault.totalAssets(), totalBefore, TOTALS_TOLERANCE, "totalAssets after supply");
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "supply alone does not enter the market");
        _assertNavMatchesVenus("after supply");

        _withdraw(C.USDT, 10_000e18);
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 50_000e18, "partial withdraw pays exactly 10k");
        assertApproxEqAbs(_supplied(C.V_USDT), 50_000e18, VALUE_TOLERANCE, "supplied 50k");
        assertApproxEqAbs(vault.totalAssets(), totalBefore, TOTALS_TOLERANCE, "totalAssets after partial");
        _assertNavMatchesVenus("after partial withdraw");

        uint256 suppliedBefore = _supplied(C.V_USDT);
        _withdraw(C.USDT, type(uint256).max);
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 50_000e18 + suppliedBefore, "full withdraw pays position");
        assertLe(_supplied(C.V_USDT), VALUE_TOLERANCE, "at most dust left");
        assertApproxEqAbs(vault.totalAssets(), totalBefore, TOTALS_TOLERANCE, "totalAssets after full");
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "still not entered");
        _assertNavMatchesVenus("after full withdraw");
    }

    function testSupplyAndWithdrawUsdcAndBtcb() public {
        deal(C.USDC, address(vault), 50_000e18);
        _supply(C.USDC, 30_000e18);
        assertApproxEqAbs(_supplied(C.V_USDC), 30_000e18, VALUE_TOLERANCE, "usdc supplied");
        _assertNavMatchesVenus("usdc supplied");
        _assertVaultTotalsMatch("usdc supplied");

        _withdraw(C.USDC, 10_000e18);
        assertEq(IERC20(C.USDC).balanceOf(address(vault)), 30_000e18, "usdc partial pays exactly 10k");
        _assertNavMatchesVenus("usdc partial");
        _assertVaultTotalsMatch("usdc partial");

        _withdraw(C.USDC, type(uint256).max);
        assertLe(_supplied(C.V_USDC), VALUE_TOLERANCE, "usdc dust only");
        assertGt(IERC20(C.USDC).balanceOf(address(vault)), 49_999e18, "usdc back in the vault");
        _assertNavMatchesVenus("usdc full");
        _assertVaultTotalsMatch("usdc full");

        deal(C.BTCB, address(vault), 2e18);
        _supply(C.BTCB, 1e18);
        assertApproxEqAbs(_supplied(C.V_BTC), 1e18, VALUE_TOLERANCE, "btcb supplied");
        _assertNavMatchesVenus("btcb supplied");
        _assertVaultTotalsMatch("btcb supplied");

        _withdraw(C.BTCB, 0.4e18);
        assertEq(IERC20(C.BTCB).balanceOf(address(vault)), 1.4e18, "btcb partial pays exactly 0.4");
        _assertNavMatchesVenus("btcb partial");
        _assertVaultTotalsMatch("btcb partial");

        _withdraw(C.BTCB, type(uint256).max);
        assertLe(_supplied(C.V_BTC), VALUE_TOLERANCE, "btcb dust only");
        assertGt(IERC20(C.BTCB).balanceOf(address(vault)), 1.99e18, "btcb back in the vault");
        _assertNavMatchesVenus("btcb full");
        _assertVaultTotalsMatch("btcb full");
    }

    function testSupplyAndWithdrawWbnbThroughVWbnb() public {
        deal(C.WBNB, address(vault), 100e18);
        _supply(C.WBNB, 50e18);
        assertApproxEqAbs(_supplied(C.V_WBNB), 50e18, VALUE_TOLERANCE, "wbnb supplied");
        assertEq(IERC20(C.WBNB).balanceOf(address(vault)), 50e18, "wbnb idle");
        _assertNavMatchesVenus("wbnb supplied");
        _assertVaultTotalsMatch("wbnb supplied");

        _withdraw(C.WBNB, 20e18);
        assertEq(IERC20(C.WBNB).balanceOf(address(vault)), 70e18, "wbnb partial pays exactly 20");
        _assertNavMatchesVenus("wbnb partial");
        _assertVaultTotalsMatch("wbnb partial");

        _withdraw(C.WBNB, type(uint256).max);
        assertLe(_supplied(C.V_WBNB), VALUE_TOLERANCE, "wbnb dust only");
        assertGt(IERC20(C.WBNB).balanceOf(address(vault)), 99.99e18, "wbnb back in the vault");
        _assertNavMatchesVenus("wbnb full");
        _assertVaultTotalsMatch("wbnb full");
    }

    function testSupplyAboveVaultBalanceIsClamped() public {
        uint256 idle = IERC20(C.USDT).balanceOf(address(vault));
        assertEq(idle, USER_DEPOSIT, "idle is the user deposit");

        vm.recordLogs();
        _supply(C.USDT, 150_000e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint256 count, uint256 amount) = _countAndAmount(logs, ENTER_TOPIC);
        assertEq(count, 1, "one supply event");
        assertEq(amount, idle, "event carries the clamped amount");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), 0, "all idle USDT supplied");
        assertApproxEqAbs(_supplied(C.V_USDT), idle, VALUE_TOLERANCE, "position equals the balance");
        _assertNavMatchesVenus("clamped supply");
    }

    function testWithdrawAbovePositionIsClamped() public {
        _supply(C.USDT, 60_000e18);
        uint256 position = _supplied(C.V_USDT);
        uint256 idle = IERC20(C.USDT).balanceOf(address(vault));

        vm.recordLogs();
        _withdraw(C.USDT, 90_000e18);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint256 count, uint256 amount) = _countAndAmount(logs, EXIT_TOPIC);
        assertEq(count, 1, "one exit event");
        assertEq(amount, position, "event carries the clamped amount");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), idle + position, "whole position came back");
        assertLe(_supplied(C.V_USDT), VALUE_TOLERANCE, "at most dust left");
        _assertNavMatchesVenus("clamped withdraw");
    }

    function testSupplyAndWithdrawRejectTokenOutsideSubstrates() public {
        deal(C.ETH, address(vault), 1e18);
        bytes memory expected = abi.encodeWithSelector(
            MoonwellHelperLib.MoonwellSupplyFuseUnsupportedAsset.selector,
            C.ETH
        );

        _expectExecRevert(expected, address(supplyFuse), _supplyAction(C.ETH, 1e18).data);
        _expectExecRevert(expected, address(supplyFuse), _withdrawAction(C.ETH, 1e18).data);
        assertEq(IERC20(C.ETH).balanceOf(address(vault)), 1e18, "ETH untouched");
    }

    /// @dev Each direction is ONE `execute` (set inputs, transient call, probe): `foundry.toml` has `isolate = false`,
    ///      so separate calls would share transient storage and could hide a sequence that fails on chain
    function testSupplyEnterAndExitTransient() public {
        bytes32[] memory outputs = _executeWithOutputs(_supplyTransientActions(C.USDT, 20_000e18), address(supplyFuse));
        assertEq(outputs.length, 3, "enter outputs");
        assertEq(outputs[0], _b(C.USDT), "enter output: token");
        assertEq(outputs[1], _b(C.V_USDT), "enter output: vToken");
        assertEq(outputs[2], bytes32(uint256(20_000e18)), "enter output: amount");
        assertApproxEqAbs(_supplied(C.V_USDT), 20_000e18, VALUE_TOLERANCE, "supplied through transient");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), USER_DEPOSIT - 20_000e18, "idle after transient enter");
        _assertNavMatchesVenus("transient enter");

        outputs = _executeWithOutputs(_withdrawTransientActions(C.USDT, 5_000e18), address(supplyFuse));
        assertEq(outputs.length, 3, "exit outputs");
        assertEq(outputs[0], _b(C.USDT), "exit output: token");
        assertEq(outputs[1], _b(C.V_USDT), "exit output: vToken");
        assertEq(outputs[2], bytes32(uint256(5_000e18)), "exit output: amount");
        assertApproxEqAbs(_supplied(C.V_USDT), 15_000e18, VALUE_TOLERANCE, "supplied after transient exit");
        assertEq(IERC20(C.USDT).balanceOf(address(vault)), USER_DEPOSIT - 15_000e18, "idle after transient exit");
        _assertNavMatchesVenus("transient exit");
    }
}

/// @title VenusSupplyAccrualForkTest
/// @notice IL-9833. Interest accrual on the supplied position over 100 000 blocks. A single test because it moves
///         blocks (`vm.roll`), see `VenusForkTestBase`.
contract VenusSupplyAccrualForkTest is VenusSupplyLogs {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 42;
    }

    function testSuppliedBalanceAccruesOverBlocks() public {
        _supply(C.USDT, 60_000e18);
        _refresh();
        uint256 marketBefore = _marketBalance();
        uint256 totalBefore = vault.totalAssets();
        uint256 positionBefore = _supplied(C.V_USDT);
        _assertNavMatchesVenus("before roll");

        _roll(100_000);
        _refresh();

        assertGt(_supplied(C.V_USDT), positionBefore, "position grew");
        assertGt(_marketBalance(), marketBefore, "market 64 grew");
        assertGt(vault.totalAssets(), totalBefore, "totalAssets grew");
        _assertNavMatchesVenus("after roll");

        _withdraw(C.USDT, 10_000e18);
        _assertNavMatchesVenus("after partial withdraw");

        _withdraw(C.USDT, type(uint256).max);
        assertLe(_supplied(C.V_USDT), VALUE_TOLERANCE, "at most dust left");
        _assertNavMatchesVenus("after full withdraw");
        assertGt(vault.totalAssets(), totalBefore, "interest stayed in the vault");
    }
}

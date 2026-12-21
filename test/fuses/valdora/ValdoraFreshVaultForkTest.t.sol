// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ValdoraSupplyFuse} from "../../../contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {IValdoraVault, ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

import {ValdoraForkTestBase} from "./ValdoraForkTestBase.sol";
import {ValdoraBscAddresses as A} from "./ValdoraBscAddresses.sol";
import {ValdoraNavCalculator} from "./ValdoraNavCalculator.sol";
import {IValdoraVaultTest} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraFreshVaultForkTest
/// @notice Cases the live Valdora vault cannot show, run on fresh ERC-1967 proxies over the real Valdora
///         implementation on BNB Chain: the first deposit into an empty vault (share guard on the measured share
///         increase), the request with id 0, a vault in the instant payout mode (refused by the fuses) and two Valdora
///         vaults with one asset (the asset balance of the executor is counted once).
///         Fork block offset 6, no `vm.warp`.
contract ValdoraFreshVaultForkTest is ValdoraForkTestBase {
    uint256 private constant DEPOSIT = 10_000e18;

    /// @dev Shares of the first deposit that Valdora mints to the dead address.
    uint256 private constant MINIMUM_LIQUIDITY = 1000;
    address private constant DEAD = 0x000000000000000000000000000000000000dEaD;

    function _forkBlock() internal pure override returns (uint256) {
        return A.BLOCK_BASE + 6;
    }

    /// @dev The first deposit into an empty vault mints `amount - 1000` shares to the executor and 1000 to the dead
    ///      address. The share guard compares with the measured increase of the executor balance: asking for `amount`
    ///      reverts, asking for `amount - 1000` passes, and the event carries the measured increase.
    function testShouldGuardFirstDepositOnShareDelta() external {
        address fresh = _deployFreshValdoraVault(A.USDT, 1);
        _addValdoraSubstrate(fresh);
        uint256 expected = DEPOSIT - MINIMUM_LIQUIDITY;

        uint256 vaultUsdt = IERC20(A.USDT).balanceOf(address(vault));
        bytes memory failing = abi.encodeWithSelector(
            ValdoraSupplyFuse.ValdoraSupplyFuseInsufficientShares.selector,
            expected,
            DEPOSIT
        );
        vm.expectRevert(failing);
        _execute(_actDeposit(fresh, DEPOSIT, DEPOSIT));
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultUsdt, "the failed deposit left the vault untouched");
        assertEq(IERC20(fresh).totalSupply(), 0, "the fresh vault is still empty");

        vm.recordLogs();
        _execute(_actDeposit(fresh, DEPOSIT, expected));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (address version, address valdoraVault, address asset, uint256 amount, uint256 sharesReceived) = abi.decode(
            _find(logs, ValdoraSupplyFuse.ValdoraSupplyFuseEnter.selector).data,
            (address, address, address, uint256, uint256)
        );
        assertEq(version, address(supplyFuse), "enter event version");
        assertEq(valdoraVault, fresh, "enter event vault");
        assertEq(asset, A.USDT, "enter event asset");
        assertEq(amount, DEPOSIT, "enter event amount");
        assertEq(sharesReceived, expected, "enter event carries the measured share increase");

        assertEq(IERC20(fresh).balanceOf(_executor()), expected, "executor holds amount - 1000 shares");
        assertEq(IERC20(fresh).balanceOf(DEAD), MINIMUM_LIQUIDITY, "1000 shares went to the dead address");
        assertEq(IERC20(fresh).totalSupply(), DEPOSIT, "supply = amount");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultUsdt - DEPOSIT, "USDT left the vault");
        assertEq(IERC20(A.USDT).allowance(_executor(), fresh), 0, "executor approval is reset");
        _assertNav("after the first deposit");
    }

    /// @dev The first request of a fresh vault has id 0. The id is tracked, valued while pending, survives a refresh,
    ///      and the approval and the claim close it.
    function testShouldHandleRequestIdZero() external {
        address fresh = _deployFreshValdoraVault(A.USDT, 1);
        _addValdoraSubstrate(fresh);
        _execute(_actDeposit(fresh, DEPOSIT, DEPOSIT - MINIMUM_LIQUIDITY));
        address executor = _executor();
        uint256 shares = IERC20(fresh).balanceOf(executor);
        assertEq(IValdoraVaultTest(fresh).requestCounter(), 0, "no request yet");

        vm.recordLogs();
        _execute(_actRequestRedeem(fresh, shares, 0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, address valdoraVault, uint64 id, uint256 eventShares, uint256 eventAmount) = abi.decode(
            _find(logs, ValdoraSupplyFuse.ValdoraSupplyFuseExit.selector).data,
            (address, address, uint64, uint256, uint256)
        );

        ValdoraRedemptionRequest memory record = _request(fresh, 0);
        assertEq(valdoraVault, fresh, "exit event vault");
        assertEq(id, 0, "exit event request id is 0");
        assertEq(eventShares, shares, "exit event shares");
        assertEq(eventAmount, record.assetAmount, "exit event amount equals the Valdora record");
        assertEq(IValdoraVaultTest(fresh).requestCounter(), 1, "counter moved past 0");
        assertEq(record.id, 0, "record id");
        assertEq(record.user, executor, "request 0 belongs to the executor");
        assertEq(record.status, 0, "request 0 is pending");
        assertEq(record.shares, shares, "request 0 shares");
        assertGt(record.assetAmount, 0, "request 0 has a recorded amount");
        assertEq(IERC20(fresh).balanceOf(executor), 0, "the shares left the executor");
        assertEq(ValdoraNavCalculator.pendingAmount(fresh, executor), record.assetAmount, "calculator sees request 0");
        _assertNav("after request 0");

        // the pending amount of id 0 is counted by the balance fuse: a refresh keeps the value
        uint256 navBefore = vault.totalAssets();
        _refreshMarkets();
        assertApproxEqAbs(vault.totalAssets(), navBefore, _navToleranceAbs(), "request 0 is valued after a refresh");
        assertGt(vault.totalAssetsInMarket(VALDORA_MARKET_ID), 0, "market 70 holds the value of request 0");

        // approval and claim close id 0
        _approve(fresh, 0);
        assertEq(_request(fresh, 0).status, 1, "request 0 fulfilled");
        assertEq(IERC20(A.USDT).balanceOf(executor), record.assetAmount, "payout on the executor");
        _refreshAndAssertNav("after approval of request 0");

        uint256 vaultBefore = IERC20(A.USDT).balanceOf(address(vault));
        _execute(_actClaim(fresh));
        assertEq(IERC20(A.USDT).balanceOf(executor), 0, "executor is empty after the claim");
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultBefore + record.assetAmount, "payout is in the vault");
        _assertNav("after the claim of request 0");

        // the closed id 0 was removed from the list: it cannot be cancelled any more
        vm.expectRevert(
            abi.encodeWithSelector(ValdoraSupplyFuse.ValdoraSupplyFuseRequestNotFound.selector, fresh, uint64(0))
        );
        _execute(_actCancel(fresh, 0));
    }

    /// @dev A pending request with id 0 can be cancelled: the shares come back and the value stays.
    function testShouldCancelRequestIdZero() external {
        address fresh = _deployFreshValdoraVault(A.USDT, 1);
        _addValdoraSubstrate(fresh);
        _execute(_actDeposit(fresh, DEPOSIT, DEPOSIT - MINIMUM_LIQUIDITY));
        uint256 shares = IERC20(fresh).balanceOf(_executor());
        _execute(_actRequestRedeem(fresh, shares, 0));
        assertEq(_request(fresh, 0).status, 0, "request 0 pending");

        vm.recordLogs();
        _execute(_actCancel(fresh, 0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (, address valdoraVault, uint64 id) = abi.decode(
            _find(logs, ValdoraSupplyFuse.ValdoraSupplyFuseCancel.selector).data,
            (address, address, uint64)
        );
        assertEq(valdoraVault, fresh, "cancel event vault");
        assertEq(id, 0, "cancel event id");
        assertEq(_request(fresh, 0).status, 3, "request 0 cancelled");
        assertEq(IERC20(fresh).balanceOf(_executor()), shares, "the shares are back on the executor");
        _assertNav("after cancelling request 0");
    }

    /// @dev A vault in the instant payout mode (type 0) is refused by deposit and by request with the named fuse error
    ///      and the type; nothing moves. Directly the same vault accepts a deposit and pays a request at once, returning
    ///      id 0 with no record behind it: the case the type check keeps out of the request list.
    function testShouldRevertOnInternallyManagedVault() external {
        address instant = _deployFreshValdoraVault(A.USDT, 0);
        _addValdoraSubstrate(instant);
        assertEq(IValdoraVaultTest(instant).vaultType(), 0, "instant payout type");

        // Valdora in this mode: a direct deposit works, a direct request pays at once and stores no record
        address holder = address(0xB0B);
        _fund(A.USDT, holder, DEPOSIT);
        vm.startPrank(holder);
        IERC20(A.USDT).approve(instant, DEPOSIT);
        IValdoraVault(instant).deposit(DEPOSIT);
        vm.stopPrank();
        assertGt(IERC20(instant).balanceOf(holder), 0, "the holder got shares");
        uint256 held = IERC20(instant).balanceOf(holder);
        uint256 holderUsdt = IERC20(A.USDT).balanceOf(holder);
        vm.prank(holder);
        (uint64 instantId, uint256 instantAmount) = IValdoraVault(instant).requestRedeem(held);
        assertEq(instantId, 0, "Valdora reports id 0 for the instant payout");
        assertEq(IValdoraVaultTest(instant).requestCounter(), 0, "Valdora stores no request in the instant mode");
        assertEq(_request(instant, 0).user, address(0), "there is no record behind the returned id 0");
        assertEq(IERC20(A.USDT).balanceOf(holder), holderUsdt + instantAmount, "the holder was paid at once");

        // deposit through the fuse
        uint256 vaultUsdt = IERC20(A.USDT).balanceOf(address(vault));
        bytes memory unsupported = abi.encodeWithSelector(
            ValdoraSupplyFuse.ValdoraSupplyFuseUnsupportedVaultType.selector,
            instant,
            uint8(0)
        );
        vm.expectRevert(unsupported);
        _execute(_actDeposit(instant, DEPOSIT, 0));
        assertEq(IERC20(A.USDT).balanceOf(address(vault)), vaultUsdt, "no USDT left the vault");
        assertEq(_executor(), address(0), "no executor was created by the refused deposit");

        // request through the fuse (the executor exists after a deployExecutor)
        _execute(_actDeployExecutor());
        vm.expectRevert(unsupported);
        _execute(_actRequestRedeem(instant, 1e18, 0));
        assertEq(IValdoraVaultTest(instant).requestCounter(), 0, "no request was created");
        _assertNav("after the refused actions");
    }

    /// @dev Two Valdora vaults with one asset: the shares of both and the asset balance of the executor are counted,
    ///      the asset balance once. The value of market 70 equals the sum of the two share values plus the payout
    ///      balance, and is below the value that counting the balance once per vault would give.
    function testShouldCountExecutorAssetBalanceOnceForTwoVaultsWithOneAsset() external {
        address second = _deployFreshValdoraVault(A.USDT, 1);
        _addValdoraSubstrate(second);
        assertEq(_valdoraVaults().length, 2, "two granted vaults");

        // position in both vaults, a request on the live one approved: its payout sits on the executor
        _execute(_actDeposit(valdora, DEPOSIT, 0));
        _execute(_actDeposit(second, DEPOSIT, DEPOSIT - MINIMUM_LIQUIDITY));
        uint64 id = _requestCounter();
        _execute(_actRequestRedeem(valdora, DEPOSIT / 2, 0));
        _approve(valdora, id);
        address executor = _executor();
        uint256 payout = _request(valdora, id).assetAmount;
        assertEq(IERC20(A.USDT).balanceOf(executor), payout, "payout is on the executor");

        _refreshAndAssertNav("two vaults, payout on the executor");

        uint256 liveShares = ValdoraNavCalculator.sharesValue(valdora, IERC20(valdora).balanceOf(executor));
        uint256 secondShares = ValdoraNavCalculator.sharesValue(second, IERC20(second).balanceOf(executor));
        uint256 expectedOnce = liveShares + secondShares + payout;

        // the market value is in underlying units (USDT is the underlying here)
        uint256 market = vault.totalAssetsInMarket(VALDORA_MARKET_ID);
        assertApproxEqAbs(market, expectedOnce, _navToleranceAbs(), "market 70 = shares of both vaults + payout once");
        assertLt(market, expectedOnce + payout / 2, "the payout balance is not counted once per vault");
    }

    function _find(Vm.Log[] memory logs_, bytes32 topic_) private view returns (Vm.Log memory) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics[0] == topic_) {
                return logs_[i];
            }
        }
        revert("event not found");
    }
}

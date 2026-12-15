// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {IPreHook} from "../../../contracts/handlers/pre_hooks/IPreHook.sol";
import {
    Erc4626SupplyFuse,
    Erc4626SupplyFuseEnterData,
    Erc4626SupplyFuseExitData
} from "../../../contracts/fuses/erc4626/Erc4626SupplyFuse.sol";
import {Erc4626BalanceFuse} from "../../../contracts/fuses/erc4626/Erc4626BalanceFuse.sol";
import {ReserveVaultSupplyFuse} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";

import {MockERC20} from "../../test_helpers/MockERC20.sol";
import {MockERC4626} from "../../test_helpers/MockErc4626.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Inner hook of the settlement wrapper: runs by delegatecall in the member vault and changes the vault's USDC
///      balance by a fixed amount, which is what the final balance check of the exit must catch
contract IdleMoverHook is IPreHook {
    address internal immutable TOKEN;
    address internal immutable SINK_ADDRESS;
    uint256 internal immutable AMOUNT;
    bool internal immutable MOVE_IN;

    constructor(address token_, address sink_, uint256 amount_, bool moveIn_) {
        TOKEN = token_;
        SINK_ADDRESS = sink_;
        AMOUNT = amount_;
        MOVE_IN = moveIn_;
    }

    function run(bytes4) external override {
        if (MOVE_IN) {
            MockERC20(TOKEN).mint(address(this), AMOUNT);
        } else {
            IERC20(TOKEN).transfer(SINK_ADDRESS, AMOUNT);
        }
    }
}

/// @dev The liquidity rule of the reserve vault exit: the member vault A must not pull liquidity from its markets while
///      the reserve vault C exits. Real clones, `C.execute`, the real settlement pre-hook, real instant-withdraw pulls.
contract ReserveVaultLiquidityGuardTest is ReserveVaultTestBase {
    bytes32 internal constant ERC4626_EXIT_FAILED =
        keccak256("Erc4626SupplyFuseExitFailed(address,address,address,uint256)");

    /// @dev Mirror of the offset that `PlasmaVault.withdraw` adds to the target when it checks its idle balance
    uint256 internal constant WITHDRAW_OFFSET = 10;

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev A parks its surplus USDC in C (standard ERC4626 market), so that its idle balance is `idle_` while its
    ///      total assets are unchanged
    function _moveIdleOutOfA(uint256 idle_) internal {
        _memberDepositToC(vaultA, usdc.balanceOf(address(vaultA)) - idle_);
        assertEq(usdc.balanceOf(address(vaultA)), idle_, "idle of A (parked)");
    }

    struct State {
        uint256 principal;
        uint256 idleA;
        uint256 sharesOfCInA;
        uint256 usdcC;
        uint256 supplyA;
        uint256 supplyC;
    }

    function _state() internal view returns (State memory s) {
        s.principal = _principal(vaultA);
        s.idleA = usdc.balanceOf(address(vaultA));
        s.sharesOfCInA = vaultA.balanceOf(address(vaultC));
        s.usdcC = usdc.balanceOf(address(vaultC));
        s.supplyA = vaultA.totalSupply();
        s.supplyC = vaultC.totalSupply();
    }

    function _assertSameState(State memory before_, string memory what_) internal view {
        State memory after_ = _state();
        assertEq(after_.principal, before_.principal, string.concat(what_, ": principal"));
        assertEq(after_.idleA, before_.idleA, string.concat(what_, ": idle of A"));
        assertEq(after_.sharesOfCInA, before_.sharesOfCInA, string.concat(what_, ": C shares in A"));
        assertEq(after_.usdcC, before_.usdcC, string.concat(what_, ": USDC of C"));
        assertEq(after_.supplyA, before_.supplyA, string.concat(what_, ": supply of A"));
        assertEq(after_.supplyC, before_.supplyC, string.concat(what_, ": supply of C"));
    }

    function _expectInsufficient(uint256 idle_, uint256 required_) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseInsufficientIdleLiquidity.selector,
                address(vaultA),
                idle_,
                required_
            )
        );
    }

    function _expectMismatch(uint256 expected_, uint256 actual_) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseIdleBalanceMismatch.selector,
                address(vaultA),
                expected_,
                actual_
            )
        );
    }

    function _countFailed(Vm.Log[] memory logs_) internal view returns (uint256 count) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultA) && logs_[i].topics[0] == ERC4626_EXIT_FAILED) {
                ++count;
            }
        }
    }

    /// @dev A's instant-withdraw list: the standard ERC4626 fuse on the market whose substrate is C. A is also exempted
    ///      from C's redemption delay, so the only thing that can stop A's pull from C is C's own reentrancy lock
    function _configureInstantWithdrawOfAOnC() internal {
        address[] memory exempt = new address[](1);
        exempt[0] = address(vaultA);
        vm.prank(OWNER);
        PlasmaVaultGovernance(address(vaultC)).setRedemptionDelayExemption(exempt, true);

        bytes32[] memory params = new bytes32[](2);
        params[0] = bytes32(0);
        params[1] = PlasmaVaultConfigLib.addressToBytes32(address(vaultC));
        InstantWithdrawalFusesParamsStruct[] memory list = new InstantWithdrawalFusesParamsStruct[](1);
        list[0] = InstantWithdrawalFusesParamsStruct(address(erc4626SupplyFuse), params);
        vm.prank(TestAddresses.CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        PlasmaVaultGovernance(address(vaultA)).configureInstantWithdrawalFuses(list);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // 1. Idle threshold: the exit needs idle > amount + 10
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRevertWhenIdleEqualsAmountPlusOffsetOnFullExit() public {
        // given: idle of A is exactly amount + 10
        _setUpPrincipalInA();
        _moveIdleOutOfA(PRINCIPAL + WITHDRAW_OFFSET);
        State memory before_ = _state();
        assertEq(before_.principal, PRINCIPAL, "principal recorded");
        assertGt(before_.sharesOfCInA, 0, "C holds shares");

        // when / then: the exit is refused with the idle balance and the threshold, nothing moves
        _expectInsufficient(PRINCIPAL + WITHDRAW_OFFSET, PRINCIPAL + WITHDRAW_OFFSET);
        _reserveExit(vaultA, PRINCIPAL);

        _assertSameState(before_, "full exit at the threshold");
    }

    function testShouldExitWhenIdleIsOneAboveAmountPlusOffsetOnFullExit() public {
        // given: idle of A is amount + 11
        _setUpPrincipalInA();
        _moveIdleOutOfA(PRINCIPAL + WITHDRAW_OFFSET + 1);
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));

        // when
        _reserveExit(vaultA, PRINCIPAL);

        // then: A paid exactly the amount from idle and pulled nothing, all principal and shares of C are gone
        assertEq(usdc.balanceOf(address(vaultC)) - usdcCBefore, PRINCIPAL, "C got the principal");
        assertEq(usdc.balanceOf(address(vaultA)), WITHDRAW_OFFSET + 1, "A paid only the amount");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "all C shares burned");
    }

    function testShouldRevertWhenIdleEqualsAmountPlusOffsetOnPartialExit() public {
        // given
        uint256 amount = 40_000_000;
        _setUpPrincipalInA();
        _moveIdleOutOfA(amount + WITHDRAW_OFFSET);
        State memory before_ = _state();

        // when / then
        _expectInsufficient(amount + WITHDRAW_OFFSET, amount + WITHDRAW_OFFSET);
        _reserveExit(vaultA, amount);

        _assertSameState(before_, "partial exit at the threshold");
    }

    function testShouldExitPartiallyWhenIdleIsOneAboveAmountPlusOffset() public {
        // given
        uint256 amount = 40_000_000;
        _setUpPrincipalInA();
        _moveIdleOutOfA(amount + WITHDRAW_OFFSET + 1);
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));

        // when
        _reserveExit(vaultA, amount);

        // then: the rest of the principal stays, backed by shares
        assertEq(usdc.balanceOf(address(vaultC)) - usdcCBefore, amount, "C got the amount");
        assertEq(usdc.balanceOf(address(vaultA)), WITHDRAW_OFFSET + 1, "A paid only the amount");
        assertEq(_principal(vaultA), PRINCIPAL - amount, "principal lowered by the amount");
        assertGt(vaultA.balanceOf(address(vaultC)), 0, "C keeps shares for the rest of the principal");
    }

    function testShouldRevertWhenMemberVaultHoldsNoIdleAssets() public {
        // given: all of A's cash is parked in C
        _setUpPrincipalInA();
        _moveIdleOutOfA(0);
        State memory before_ = _state();

        // when / then
        _expectInsufficient(0, PRINCIPAL + WITHDRAW_OFFSET);
        _reserveExit(vaultA, PRINCIPAL);

        _assertSameState(before_, "no idle");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // 2. A full exit in profit needs no buffer above amount + 10
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldExitFullyInProfitWithIdleOneAboveAmountPlusOffset() public {
        // given: A gained, so C's shares are worth more than the principal until the settlement trims them
        _setUpPrincipalInA();
        _gain(vaultA, GAIN);
        _moveIdleOutOfA(PRINCIPAL + WITHDRAW_OFFSET + 1);
        assertGt(vaultA.convertToAssets(vaultA.balanceOf(address(vaultC))), PRINCIPAL, "position above the principal");
        uint256 priceBefore = _sharePrice(vaultA);
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));

        // when: idle is only one above the threshold, no 2% buffer
        _reserveExit(vaultA, PRINCIPAL);

        // then: C took exactly the principal, A pulled nothing, no share of C is left, the profit stays in A
        assertEq(usdc.balanceOf(address(vaultC)) - usdcCBefore, PRINCIPAL, "C got exactly the principal");
        assertEq(usdc.balanceOf(address(vaultA)), WITHDRAW_OFFSET + 1, "A paid only the amount");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "no C share left");
        assertGt(_sharePrice(vaultA), priceBefore, "the surplus of C went to the other holders");
    }

    function testShouldRevertInProfitWhenIdleEqualsAmountPlusOffset() public {
        // given: profit does not change the threshold, it is the amount and not the value of the position
        _setUpPrincipalInA();
        _gain(vaultA, GAIN);
        _moveIdleOutOfA(PRINCIPAL + WITHDRAW_OFFSET);
        State memory before_ = _state();

        // when / then
        _expectInsufficient(PRINCIPAL + WITHDRAW_OFFSET, PRINCIPAL + WITHDRAW_OFFSET);
        _reserveExit(vaultA, PRINCIPAL);

        _assertSameState(before_, "profit at the threshold");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // 3. Final balance check: an inner hook that moves A's asset during withdraw
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRevertWithMismatchWhenInnerHookTakesAssetOutOfMemberVaultDuringWithdraw() public {
        // given: plenty of idle cash, so the threshold passes; the inner hook of the settlement wrapper moves 7 wei
        //        out of A on every flow selector
        _setUpPrincipalInA();
        _gain(vaultA, GAIN);
        uint256 idle = 20_000_000;
        _moveIdleOutOfA(PRINCIPAL + idle);
        _wireSettlementHook(vaultA, _newSettlementHook(address(new IdleMoverHook(address(usdc), SINK, 7, false))));
        State memory before_ = _state();

        // when / then: expected = balance before minus the amount, actual is 7 below
        _expectMismatch(idle, idle - 7);
        _reserveExit(vaultA, PRINCIPAL);

        _assertSameState(before_, "idle mismatch (out)");
    }

    function testShouldRevertWithMismatchWhenInnerHookAddsAssetToMemberVaultDuringWithdraw() public {
        // given: the inner hook mints 7 wei into A
        _setUpPrincipalInA();
        uint256 idle = 1_000_000;
        _moveIdleOutOfA(PRINCIPAL + idle);
        _wireSettlementHook(vaultA, _newSettlementHook(address(new IdleMoverHook(address(usdc), SINK, 7, true))));
        State memory before_ = _state();

        // when / then
        _expectMismatch(idle, idle + 7);
        _reserveExit(vaultA, PRINCIPAL);

        _assertSameState(before_, "idle mismatch (in)");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // 4. Released withdraw requests: A pulls from its markets, the final check is the guarantee
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRevertWithMismatchWhenMemberVaultPullsForReleasedRequestShares() public {
        // given: A has an extra market with a mock ERC4626 on its instant-withdraw list, holding most of A's cash
        _setUpPrincipalInA();
        MockERC4626 mock = new MockERC4626(IERC20(address(usdc)), "Mock", "MOCK");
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

        uint256 idle0 = 150_000_000;
        uint256 inMock = usdc.balanceOf(address(vaultA)) - idle0;
        _execute(
            vaultA,
            address(mockSupplyFuse),
            abi.encodeCall(Erc4626SupplyFuse.enter, (Erc4626SupplyFuseEnterData(address(mock), inMock, 0)))
        );
        assertEq(usdc.balanceOf(address(vaultA)), idle0, "idle of A");

        // and: a released withdraw request of USER (200 USDC of shares)
        vm.warp(block.timestamp + DELAY + 1);
        vm.prank(ATOMIST);
        withdrawManagerA.updateWithdrawWindow(DELAY);
        uint256 requested = 20_000_000_000;
        vm.prank(USER);
        withdrawManagerA.requestShares(requested);
        vm.warp(block.timestamp + 2);
        vm.prank(ALPHA);
        withdrawManagerA.releaseFunds(block.timestamp - 1, requested);
        assertEq(withdrawManagerA.getSharesToRelease(), requested, "shares released");

        // and: idle is above amount + 10 (the fuse threshold passes) but below the real target of the vault, which
        //      also reserves the released shares
        uint256 target = PRINCIPAL + WITHDRAW_OFFSET + (vaultA.convertToAssets(requested) * 10001) / 10000;
        assertGt(idle0, PRINCIPAL + WITHDRAW_OFFSET, "the fuse threshold passes");
        assertLt(idle0, target, "A would pull for the released shares");
        State memory before_ = _state();

        // when / then: A pulls from the mock during withdraw, its balance moves, the final check reverts the exit. The
        //        balance after the pull is the target priced after the settlement, 2 wei below the target above.
        assertApproxEqAbs(target - PRINCIPAL, 200_020_008, 2, "target before the exit");
        _expectMismatch(idle0 - PRINCIPAL, 200_020_008);
        _reserveExit(vaultA, PRINCIPAL);

        _assertSameState(before_, "pull for released request");
        assertEq(usdc.balanceOf(address(mock)), inMock, "mock market untouched after the revert");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // 5. Characterization: the locked reserve vault never pays a pull of the member vault
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldKeepFundsInLockedReserveVaultWhenMemberVaultPullsDuringStandardErc4626Exit() public {
        // given: C holds A shares through the standard ERC4626 market (not the reserve fuse); A holds C shares in its
        //        ERC4626 market, with C on its instant-withdraw list. C has no principal in A, so the settlement hook
        //        is unwired: it would trim shares that C holds without principal.
        _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        address[] memory memberSubstrate = new address[](1);
        memberSubstrate[0] = address(vaultA);
        _addFuse(vaultC, address(erc4626SupplyFuse));
        _addMarket(vaultC, ERC4626_MARKET, address(erc4626BalanceFuse), _toSubstrates(memberSubstrate));
        _execute(
            vaultC,
            address(erc4626SupplyFuse),
            abi.encodeCall(Erc4626SupplyFuse.enter, (Erc4626SupplyFuseEnterData(address(vaultA), PRINCIPAL, 0)))
        );
        _unwireFlowHooks(vaultA);
        _configureInstantWithdrawOfAOnC();

        // and: A's idle is in the band [amount, amount + 10]: enough for the withdrawal, but A still tries to pull
        uint256 amount = 60_000_000;
        _moveIdleOutOfA(amount + 5);
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));
        uint256 supplyCBefore = vaultC.totalSupply();
        uint256 sharesOfAInCBefore = vaultC.balanceOf(address(vaultA));
        vm.recordLogs();

        // when: C exits A with the standard fuse
        _execute(
            vaultC,
            address(erc4626SupplyFuse),
            abi.encodeCall(Erc4626SupplyFuse.exit, (Erc4626SupplyFuseExitData(address(vaultA), amount, 0, 0)))
        );

        // then: A tried to pull from C, the attempt failed on C's lock and was reported, the withdrawal came from idle
        assertEq(_countFailed(vm.getRecordedLogs()), 1, "A's pull from C failed (C is locked)");
        assertEq(usdc.balanceOf(address(vaultC)) - usdcCBefore, amount, "C received the amount from A's idle cash");
        assertEq(usdc.balanceOf(address(vaultA)), 5, "A paid from idle");

        // and: C's funds never left C
        assertEq(vaultC.totalSupply(), supplyCBefore, "C supply unchanged");
        assertEq(vaultC.balanceOf(address(vaultA)), sharesOfAInCBefore, "A kept its C shares");
    }

    function testShouldPayPullOfMemberVaultWhenReserveVaultIsNotLocked() public {
        // given: the same setup as the locked characterization (A is exempt from C's delay, C is on A's list)
        _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _configureInstantWithdrawOfAOnC();
        uint256 amount = 10_000_000;
        _moveIdleOutOfA(amount + 5);
        uint256 usdcCBefore = usdc.balanceOf(address(vaultC));
        uint256 usdcABefore = usdc.balanceOf(address(vaultA));
        uint256 sharesOfAInCBefore = vaultC.balanceOf(address(vaultA));
        vm.recordLogs();

        // when: the same pull of A from C, outside C's execute
        _execute(
            vaultA,
            address(erc4626SupplyFuse),
            abi.encodeCall(Erc4626SupplyFuse.exit, (Erc4626SupplyFuseExitData(address(vaultC), amount, 0, 0)))
        );

        // then: it is paid and moves C's funds, so in the locked case only C's reentrancy lock stops it
        assertEq(_countFailed(vm.getRecordedLogs()), 0, "A's pull from C did not fail");
        assertEq(usdc.balanceOf(address(vaultA)) - usdcABefore, amount, "A received the amount from C");
        assertEq(usdcCBefore - usdc.balanceOf(address(vaultC)), amount, "C paid the amount");
        assertLt(vaultC.balanceOf(address(vaultA)), sharesOfAInCBefore, "A's C shares were burned");
    }
}

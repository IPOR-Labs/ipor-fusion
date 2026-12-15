// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {RedemptionDelayLib} from "../../../contracts/managers/access/RedemptionDelayLib.sol";
import {UpdateBalancesPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/UpdateBalancesPreHook.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev C is not exempt from the redemption delay of A and B: the exit in the block of the enter is locked
contract ReserveVaultSettlementRedemptionLockTest is ReserveVaultTestBase {
    function _cExemptFromRedemptionDelay() internal pure override returns (bool) {
        return false;
    }

    function testShouldRevertExitInTheBlockOfTheEnterWhenReserveVaultIsNotExempt() public {
        // given: C entered the principal in this block
        _setUpPrincipalInA();

        // when / then: the redemption lock of A refuses the withdraw, the settlement does not change that
        vm.expectRevert(abi.encodeWithSelector(RedemptionDelayLib.AccountIsLocked.selector, block.timestamp + DELAY));
        _reserveExit(vaultA, PRINCIPAL);

        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
        assertEq(vaultA.balanceOf(address(vaultC)), 10_000_000_000, "C shares unchanged");

        // and: once the delay has passed the same exit pays the whole principal
        vm.warp(block.timestamp + DELAY);
        uint256 usdcBeforeC = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, PRINCIPAL);

        assertEq(usdc.balanceOf(address(vaultC)) - usdcBeforeC, PRINCIPAL, "C received the principal after the delay");
        assertEq(_principal(vaultA), 0, "principal zero after the delay");
    }
}

/// @dev A charges a performance fee, which the settlement does not model: the zero-fee assumption is not vacuous
contract ReserveVaultSettlementFeeNegativeControlTest is ReserveVaultTestBase {
    function _configureFeesA() internal override {
        _setPerformanceFee(vaultA, 1000);
    }

    /// @dev High-water mark 1.0 (the first deposit), C enters at 1.0, then A gains 20% that no call has realised yet
    function _setUpFeeScenario() internal {
        _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _gain(vaultA, (USERS_DEPOSIT * 2) / 10);
    }

    function testShouldRevertFullExitWhenPerformanceFeeDilutesTheSettledShares() public {
        // given
        _setUpFeeScenario();
        address feeAccount = PlasmaVaultGovernance(address(vaultA)).getPerformanceFeeData().feeAccount;
        assertEq(vaultA.balanceOf(feeAccount), 0, "no fee shares yet");

        // when / then: the fee shares minted inside the call dilute the shares that the settlement sized
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector,
                address(vaultC),
                PRINCIPAL,
                FULL_EXIT_MAX_WITHDRAW
            )
        );
        _reserveExit(vaultA, PRINCIPAL);

        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
        assertEq(vaultA.balanceOf(feeAccount), 0, "the reverted call minted no fee shares");
    }

    function testShouldPayFullPrincipalInTheSameScenarioWhenTheFeeIsZero() public {
        // given: the same scenario with the fee removed before anything happens
        _setPerformanceFee(vaultA, 0);
        _setUpFeeScenario();
        uint256 usdcBeforeC = usdc.balanceOf(address(vaultC));

        // when
        _reserveExit(vaultA, PRINCIPAL);

        // then: only the fee made the difference
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBeforeC, PRINCIPAL, "C received exactly the principal");
        assertEq(_principal(vaultA), 0, "principal zero");
    }

    /// @dev Value of the shares that the settlement left to C after the fee shares of the same call diluted them: 100 USDC
    ///      less the 10% fee on the 20% gain, spread over the supply
    uint256 internal constant FULL_EXIT_MAX_WITHDRAW = 98_333_333;
}

/// @dev Real clones, zero fees, C exempt from the redemption delay and without `UPDATE_MARKETS_BALANCES_ROLE` on A
contract ReserveVaultSettlementConfigTest is ReserveVaultTestBase {
    /// @dev Shares of C in A right after the enter of 100 USDC (offset 2)
    uint256 internal constant C_SHARES = 10_000_000_000;

    function _positionOfAInC() internal view returns (uint256) {
        return vaultC.convertToAssets(vaultC.balanceOf(address(vaultA)));
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Update role
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldPayFullPrincipalInLossWhenReserveVaultHasNoUpdateRole() public {
        // given: C has no role that refreshes market balances on A
        (bool isMember, ) = accessManagerA.hasRole(Roles.UPDATE_MARKETS_BALANCES_ROLE, address(vaultC));
        assertFalse(isMember, "C has no update role on A");
        _setUpPrincipalInA();
        _loss(vaultA, LOSS);

        uint256 usdcBeforeC = usdc.balanceOf(address(vaultC));

        // when
        _reserveExit(vaultA, PRINCIPAL);

        // then: C is made whole without ever refreshing a market of A
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBeforeC, PRINCIPAL, "C received exactly the principal");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "all C shares burned");
    }

    function testShouldPayFullPrincipalInProfitWhenReserveVaultHasNoUpdateRole() public {
        // given
        _setUpPrincipalInA();
        _gain(vaultA, GAIN);
        uint256 usdcBeforeC = usdc.balanceOf(address(vaultC));

        // when
        _reserveExit(vaultA, PRINCIPAL);

        // then
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBeforeC, PRINCIPAL, "C received exactly the principal");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "all C shares burned");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Substrate of the settlement market
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldPriceReserveVaultAsPlainHolderWhenSettlementMarketHasNoSubstrateC() public {
        // given: C entered, then the settlement market of A is granted to B only
        _setUpPrincipalInA();
        address[] memory onlyB = new address[](1);
        onlyB[0] = address(vaultB);
        _grantReserveVaults(vaultA, onlyB);
        _loss(vaultA, LOSS);

        // when: a settlement runs on A
        _triggerSettlement(vaultA, 1_000_000);

        // then: C's shares are not touched, so C is worth only its pro rata part
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES, "C shares unchanged by the settlement");
        assertLt(vaultA.convertToAssets(C_SHARES), PRINCIPAL, "C position is below the principal");

        // and: the full exit is refused by the vault because the value of the shares is below the principal
        uint256 maxWithdraw = vaultA.maxWithdraw(address(vaultC));
        assertLt(maxWithdraw, PRINCIPAL, "max withdraw below the principal");
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector,
                address(vaultC),
                PRINCIPAL,
                maxWithdraw
            )
        );
        _reserveExit(vaultA, PRINCIPAL);

        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Refreshing inner hook
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev A holds C shares (50 USDC), C holds 100 USDC of principal in A, A gains
    function _setUpHookScenario() internal {
        _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
        _memberDepositToC(vaultA, 50_000_000);
        _reserveEnter(vaultA, PRINCIPAL);
        _gain(vaultA, GAIN);
    }

    function testShouldKeepCPositionCurrentAfterFullExitWithRefreshingInnerHook() public {
        // given
        _setUpHookScenario();
        uint256 snapshot = vm.snapshotState();

        // baseline: the plain wrapper without an inner hook
        _reserveExit(vaultA, PRINCIPAL);
        uint256 usdcA = usdc.balanceOf(address(vaultA));
        uint256 usdcC = usdc.balanceOf(address(vaultC));
        uint256 supplyA = vaultA.totalSupply();
        vm.revertToState(snapshot);

        _wireSettlementHook(vaultA, _newSettlementHook(address(new UpdateBalancesPreHook())));

        // when: the inner hook refreshes every market of A first, then the settlement runs, then the withdraw
        vm.expectCall(address(vaultA), abi.encodeWithSelector(PlasmaVault.updateMarketsBalances.selector));
        _reserveExit(vaultA, PRINCIPAL);

        // then
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "C shares burned");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertGt(_positionOfAInC(), 0, "A still holds a position in C");
        assertEq(
            vaultA.totalAssetsInMarket(ERC4626_MARKET),
            _positionOfAInC(),
            "A caches the value of its C position that C reports"
        );

        // then: the outcome of the exit does not depend on the inner hook
        assertEq(usdc.balanceOf(address(vaultA)), usdcA, "A USDC same as without the inner hook");
        assertEq(usdc.balanceOf(address(vaultC)), usdcC, "C USDC same as without the inner hook");
        assertEq(vaultA.totalSupply(), supplyA, "A supply same as without the inner hook");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Surplus without other holders
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldHandOrphanedSurplusToNextDepositorAndKeepCCovered() public {
        // given: C is the only holder of A, A gains 10 USDC that belong to nobody
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _gain(vaultA, 10_000_000);

        assertEq(vaultA.balanceOf(address(vaultC)), vaultA.totalSupply(), "C holds every share of A");
        assertEq(_principal(vaultA), PRINCIPAL, "principal recorded");
        uint256 supplyBefore = vaultA.totalSupply();

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.otherShares, 0, "no other holder");
        assertEq(preview.currentShares[0], C_SHARES, "C shares before the deposit");
        assertEq(preview.targetShares[0], C_SHARES, "clean state: no change without other holders");
        assertFalse(preview.insolvent, "solvent");

        // when: the next depositor puts in 1 USDC; the hook of this call sees no other holder and leaves C alone
        uint256 shares = _triggerSettlement(vaultA, 1_000_000);

        // then: the deposit alone changes nothing for C; the surplus still sits in C's shares
        assertEq(vaultA.balanceOf(address(vaultC)), C_SHARES, "C shares unchanged by the deposit");
        assertEq(vaultA.convertToAssets(shares), 999_999, "depositor owns about what it paid in");
        assertEq(vaultA.totalSupply(), 10_090_909_090, "supply after the deposit");

        // and: the settlement of the next call already shows C's shares cut to its principal
        IReserveVaultSettlementPreHook.SettlementPreview memory after_ = _previewSettlement(vaultA);
        assertEq(after_.otherShares, shares, "the depositor is the only other holder");
        assertEq(after_.targetShares[0], 826_447_116, "preview: target shares of C");

        // when: the next call settles
        _triggerSettlement(vaultA, 1_000);

        // then: the depositor's shares carry the whole surplus, C keeps its coverage
        assertEq(vaultA.balanceOf(address(vaultC)), 826_447_116, "C shares cut");
        assertEq(vaultA.convertToAssets(shares), 10_999_988, "depositor value");
        assertGe(vaultA.convertToAssets(vaultA.balanceOf(address(vaultC))), PRINCIPAL, "C stays covered");

        // and: the share count of A fell by an order of magnitude
        assertLt(vaultA.totalSupply() * 10, supplyBefore, "share count dropped");
    }
}

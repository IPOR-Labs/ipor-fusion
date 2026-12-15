// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Roles} from "../../../contracts/libraries/Roles.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev C enters A at a share price that is not a round number ("off-grid"). The vault rounds the entry shares down,
///      so C's shares are worth the principal minus 1 wei right after the enter. The next settlement tops the position
///      up, so a flat full exit passes without any role of C in A. Expected values are recomputed with the vault
///      formulas (offset 2, one virtual asset, zero fees).
contract ReserveVaultOffGridEntryTest is ReserveVaultTestBase {
    /// @dev A gain before C enters, so the share price of A is not a round number
    uint256 internal constant PRE_GAIN = 111_111_111;
    /// @dev The share-supply offset of the vault (10^2) added to the total supply
    uint256 internal constant VIRTUAL_SHARES = 100;
    uint256 internal constant TRIGGER_AMOUNT = 1_000_000;

    bytes32 internal constant SETTLED_TOPIC =
        keccak256("ReserveVaultSettlementPreHookSettled(address,address,uint256,uint256,uint256,uint256,bool)");

    function _cShares() internal view returns (uint256) {
        return vaultA.balanceOf(address(vaultC));
    }

    function _cPosition() internal view returns (uint256) {
        return vaultA.convertToAssets(_cShares());
    }

    /// @dev Pre-gain, then C funds and enters A: C's shares are floor(P * D / (G + 1))
    function _setUpOffGridEntry(uint256 preGain_) internal returns (uint256 shares) {
        _userDeposit(USERS_DEPOSIT);
        _gain(vaultA, preGain_);
        _fundC(PRINCIPAL);

        uint256 expectedShares = Math.mulDiv(
            PRINCIPAL,
            vaultA.totalSupply() + VIRTUAL_SHARES,
            vaultA.totalAssets() + 1
        );

        _reserveEnter(vaultA, PRINCIPAL);

        shares = _cShares();
        assertEq(shares, expectedShares, "entry shares are floor(P * D / (G + 1))");
        assertEq(_principal(vaultA), PRINCIPAL, "principal recorded");
    }

    /// @dev Shares of C before and after the single settlement event of C in `logs_`; count of events
    function _settledShares(
        Vm.Log[] memory logs_
    ) internal view returns (uint256 before_, uint256 after_, uint256 count) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultA) && logs_[i].topics[0] == SETTLED_TOPIC) {
                (, address reserve, , uint256 b, uint256 a, , bool insolvent) = abi.decode(
                    logs_[i].data,
                    (address, address, uint256, uint256, uint256, uint256, bool)
                );
                assertEq(reserve, address(vaultC), "settled event: reserve vault");
                assertFalse(insolvent, "settled event: solvent");
                before_ = b;
                after_ = a;
                ++count;
            }
        }
    }

    function testShouldValuePositionOneWeiBelowPrincipalRightAfterOffGridEntry() public {
        // when
        uint256 shares = _setUpOffGridEntry(PRE_GAIN);

        // then: the entry rounded the shares down, the position is worth the principal minus 1 wei
        assertEq(shares, 9_009_900_991, "entry shares");
        assertEq(vaultA.totalAssets(), 1_222_222_222, "A total assets");
        assertEq(vaultA.totalSupply(), 110_121_012_091, "A supply");
        assertEq(_cPosition(), PRINCIPAL - 1, "C position is the principal minus 1 wei");
        assertEq(
            _cPosition(),
            Math.mulDiv(shares, vaultA.totalAssets() + 1, vaultA.totalSupply() + VIRTUAL_SHARES),
            "model: C position"
        );
    }

    function testShouldTopUpPositionAtNextSettlementAfterOffGridEntry() public {
        // given
        uint256 shares = _setUpOffGridEntry(PRE_GAIN);
        assertEq(_cPosition(), PRINCIPAL - 1, "position below the principal before the settlement");

        // when: the next deposit settles first
        vm.recordLogs();
        _triggerSettlement(vaultA, TRIGGER_AMOUNT);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: C gets one more share and its position is worth the principal
        (uint256 sharesBefore, uint256 sharesAfter, uint256 count) = _settledShares(logs);
        assertEq(count, 1, "one settlement event");
        assertEq(sharesBefore, shares, "event shares before");
        assertEq(sharesAfter, shares + 1, "event shares after: one share minted");
        assertEq(_cShares(), shares + 1, "C shares");
        assertEq(_cPosition(), PRINCIPAL, "C position equals the principal");
        assertEq(_principal(vaultA), PRINCIPAL, "principal unchanged");
    }

    function testShouldExitFlatFullyWithoutAnyRoleWhenEnteredOffGrid() public {
        // given: no gain and no loss after the enter, and C has no role in A
        uint256 shares = _setUpOffGridEntry(PRE_GAIN);
        assertLt(_cPosition(), PRINCIPAL, "position is below the principal without any loss");
        (bool hasRole, ) = accessManagerA.hasRole(Roles.UPDATE_MARKETS_BALANCES_ROLE, address(vaultC));
        assertFalse(hasRole, "C has no refresh role in A");
        uint256 usdcC = usdc.balanceOf(address(vaultC));
        uint256 usdcA = usdc.balanceOf(address(vaultA));

        // when
        vm.recordLogs();
        _reserveExit(vaultA, PRINCIPAL);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: the settlement topped C up inside the exit, the withdraw paid the whole principal
        (uint256 sharesBefore, uint256 sharesAfter, uint256 count) = _settledShares(logs);
        assertEq(count, 1, "one settlement event");
        assertEq(sharesBefore, shares, "settlement: shares before");
        assertEq(sharesAfter, shares + 1, "settlement: one share minted");
        assertEq(usdc.balanceOf(address(vaultC)) - usdcC, PRINCIPAL, "C received exactly the principal");
        assertEq(usdc.balanceOf(address(vaultA)), usdcA - PRINCIPAL, "A paid exactly the principal");
        assertEq(_cShares(), 0, "C holds no A shares");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(vaultC.totalAssets(), PRINCIPAL, "C total assets");
    }

    /// @dev Any share price at the entry: the flat full exit passes and pays exactly the principal
    function testFuzzShouldExitFlatFullyAtAnyEntryPrice(uint256 preGain_) public {
        // given
        preGain_ = bound(preGain_, 0, 1_000_000_000_000);
        _setUpOffGridEntry(preGain_);
        uint256 usdcC = usdc.balanceOf(address(vaultC));

        // when
        _reserveExit(vaultA, PRINCIPAL);

        // then
        assertEq(usdc.balanceOf(address(vaultC)) - usdcC, PRINCIPAL, "C received exactly the principal");
        assertEq(_principal(vaultA), 0, "principal zero");
        assertEq(_cShares(), 0, "C holds no A shares");
    }
}

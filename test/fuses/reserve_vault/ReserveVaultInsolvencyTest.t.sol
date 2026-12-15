// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {ReserveVaultSupplyFuse} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev Member vault A that cannot cover the principal of the reserve vault C (total assets G below the principal P).
///      Real clones, real `C.execute`, real settlement hook: the loss is an asset transfer out of A.
///      Common scenario (USDC, 6 decimals; A has a share scale of 100): the old holder X deposits 100 into A, C enters
///      a principal of 100, so A holds 200, and the loss takes A down to the assets of the test. In the insolvent
///      state a deposit is priced after the settlement with `d = floor(a * (S* + k) / (G + 1))`, where `S*` is the
///      supply after the settlement and `k` the share scale.
contract ReserveVaultInsolvencyTest is ReserveVaultTestBase {
    bytes32 internal constant SETTLED_EVENT =
        keccak256("ReserveVaultSettlementPreHookSettled(address,address,uint256,uint256,uint256,uint256,bool)");
    bytes32 internal constant EXIT_EVENT =
        keccak256("ReserveVaultSupplyFuseExit(address,address,address,uint256,uint256,uint256)");

    /// @dev Deposit of the old holder X into A
    uint256 internal constant X_DEPOSIT = 100_000_000;
    /// @dev Assets of A before the loss: X's deposit plus C's principal
    uint256 internal constant ASSETS_BEFORE_LOSS = 200_000_000;
    /// @dev Deposit of every step of the series that runs the share count into the arithmetic limit
    uint256 internal constant LIMIT_STEP = 1_000_000;
    /// @dev Number of deposits of `LIMIT_STEP` after which the settlement of the insolvent state (assets 80) is at the limit
    uint256 internal constant EXPECTED_DEPOSITS_TO_LIMIT = 10;

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev X deposits, C is funded and enters the principal; returns X's shares
    function _openPosition() internal returns (uint256 xShares) {
        xShares = _userDeposit(X_DEPOSIT);
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
    }

    /// @dev A holds `assets_` after the loss; the redemption locks of the deposits are over
    function _insolventAt(uint256 assets_) internal returns (uint256 xShares) {
        xShares = _openPosition();
        _loss(vaultA, ASSETS_BEFORE_LOSS - assets_);
        _passTheRedemptionLock();
    }

    function _passTheRedemptionLock() internal {
        vm.warp(block.timestamp + 2 days);
    }

    /// @dev Supply of A after the settlement of the current state, taken from the preview
    function _supplyAfterSettlement() internal view returns (uint256 supply) {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        supply = preview.otherShares;
        for (uint256 i; i < preview.targetShares.length; ++i) {
            supply += preview.targetShares[i];
        }
    }

    /// @dev Value of `holder_`'s shares of A right after the settlement of the current state: the shares of a reserve
    ///      vault are the target of the preview, the shares of anybody else are their balance
    function _valueAfterSettlement(address holder_) internal view returns (uint256) {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        uint256 shares = vaultA.balanceOf(holder_);
        uint256 supply = preview.otherShares;
        for (uint256 i; i < preview.targetShares.length; ++i) {
            supply += preview.targetShares[i];
            if (preview.reserveVaults[i] == holder_) {
                shares = preview.targetShares[i];
            }
        }
        return Math.mulDiv(shares, preview.totalAssets + 1, supply + preview.shareScale);
    }

    /// @dev Shares that a deposit of `assets_` mints right now (after the settlement of the current state)
    function _depositFormula(uint256 assets_) internal view returns (uint256) {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        return Math.mulDiv(assets_, _supplyAfterSettlement() + preview.shareScale, preview.totalAssets + 1);
    }

    function _expectInsolvent(uint256 assets_, uint256 principal_) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookMemberInsolvent.selector,
                assets_,
                principal_
            )
        );
    }

    function _expectShareCountLimit() internal {
        vm.expectRevert(
            abi.encodeWithSelector(IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookShareCountLimit.selector)
        );
    }

    /// @dev `who_` redeems all of its shares of A; returns the assets
    function _redeemAll(address who_) internal returns (uint256 assets) {
        uint256 shares = vaultA.balanceOf(who_);
        vm.prank(who_);
        assets = vaultA.redeem(shares, who_, who_);
    }

    function _settledCount(Vm.Log[] memory logs_) internal view returns (uint256 count) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultA) && logs_[i].topics[0] == SETTLED_EVENT) {
                ++count;
            }
        }
    }

    /// @dev Deposits `LIMIT_STEP` until the settlement of the current state reaches the arithmetic limit
    function _depositToLimit() internal returns (uint256 steps) {
        while (!_previewSettlement(vaultA).limitReached) {
            assertLt(steps, 20, "the limit is reached within a few deposits");
            _triggerSettlement(vaultA, LIMIT_STEP);
            ++steps;
        }
    }

    /// @dev Deposits `LIMIT_STEP` as long as the state after it is not at the limit; returns the number of deposits
    function _depositToJustBeforeLimit() internal returns (uint256 steps) {
        while (true) {
            uint256 snapshot = vm.snapshotState();
            _triggerSettlement(vaultA, LIMIT_STEP);
            if (_previewSettlement(vaultA).limitReached) {
                vm.revertToState(snapshot);
                return steps;
            }
            ++steps;
            assertLt(steps, 20, "the limit is reached within a few deposits");
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Who bears what (X = old holder, C = reserve vault with a principal of 100, A fell to 80)
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldGiveCAllRemainingAssetsAndOldHoldersNothingWhenNobodyDeposits() public {
        // given: A holds 80 against a principal of 100
        uint256 xShares = _insolventAt(80_000_000);

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertTrue(preview.insolvent, "preview: insolvent");
        assertFalse(preview.limitReached, "preview: limit not reached");
        assertEq(preview.totalAssets, 80_000_000, "preview: total assets");
        assertEq(preview.totalPrincipal, 100_000_000, "preview: principal");
        assertEq(preview.otherShares, xShares, "preview: other shares");

        // then: after the settlement C is worth all 80 and the old holder 0
        assertEq(_valueAfterSettlement(address(vaultC)), 80_000_000, "C after the settlement");
        assertEq(_valueAfterSettlement(USER), 0, "X after the settlement");

        // when: C redeems all of its settled shares in one call
        uint256 cShares = preview.targetShares[0];
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        vm.prank(address(vaultC));
        uint256 assets = vaultA.redeem(cShares, address(vaultC), address(vaultC));

        // then: C got all 80 and A is empty
        assertEq(assets, 80_000_000, "C got all the assets");
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 80_000_000, "C received 80");
        assertEq(vaultA.totalAssets(), 0, "nothing left for the old holder");
        assertEq(vaultA.balanceOf(address(vaultC)), 0, "C has no shares left");
    }

    function testShouldCoverTheShortfallFromTheDepositAndLeaveTheRestToTheDepositorWhenDepositExceedsShortfall()
        public
    {
        // given: A holds 80 against a principal of 100
        _insolventAt(80_000_000);
        uint256 expectedShares = _depositFormula(50_000_000);

        // when: another account deposits 50 (more than the shortfall of 20)
        uint256 depositorShares = _triggerSettlement(vaultA, 50_000_000);

        // then: the depositor got the shares of the formula and A holds 130
        assertEq(depositorShares, expectedShares, "depositor shares");
        assertEq(vaultA.totalAssets(), 130_000_000, "A total assets");

        // and: after the next settlement C is worth 100, the depositor 30 and the old holder 0
        assertEq(_valueAfterSettlement(address(vaultC)), 100_000_000, "C after the settlement");
        assertEq(_valueAfterSettlement(TRIGGERER), 30_000_000, "depositor after the settlement");
        assertEq(_valueAfterSettlement(USER), 0, "X after the settlement");

        // when: C exits its whole principal and the others redeem everything
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 100_000_000);
        _passTheRedemptionLock();
        uint256 depositorAssets = _redeemAll(TRIGGERER);
        uint256 xAssets = _redeemAll(USER);

        // then: C got exactly 100, the depositor 30 and the old holder 0
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 100_000_000, "C got the principal");
        assertEq(depositorAssets, 30_000_000, "depositor got 30");
        assertEq(xAssets, 0, "X got 0");
        assertEq(vaultA.balanceOf(USER), 0, "X shares are gone");
    }

    function testShouldGiveTheWholeDepositToCWhenDepositIsBelowTheShortfall() public {
        // given: A holds 80 against a principal of 100
        _insolventAt(80_000_000);

        // when: another account deposits 10 (less than the shortfall of 20)
        uint256 depositorShares = _triggerSettlement(vaultA, 10_000_000);

        // then: A still does not cover the principal and the deposit is all C's: C 90, depositor 0, X 0
        assertEq(vaultA.totalAssets(), 90_000_000, "A total assets");
        assertTrue(_previewSettlement(vaultA).insolvent, "still insolvent");
        assertEq(_valueAfterSettlement(address(vaultC)), 90_000_000, "C after the settlement");
        assertEq(_valueAfterSettlement(TRIGGERER), 0, "depositor after the settlement");
        assertEq(_valueAfterSettlement(USER), 0, "X after the settlement");

        // and: the depositor cannot take it out
        _passTheRedemptionLock();
        _expectInsolvent(90_000_000, 100_000_000);
        vm.prank(TRIGGERER);
        vaultA.redeem(depositorShares, TRIGGERER, TRIGGERER);

        // when: C redeems all of its settled shares
        uint256 cShares = _previewSettlement(vaultA).targetShares[0];
        vm.prank(address(vaultC));
        uint256 assets = vaultA.redeem(cShares, address(vaultC), address(vaultC));

        // then: C got all 90
        assertEq(assets, 90_000_000, "C got all the assets");
    }

    function testShouldReturnTheShortfallToOldHoldersWhenMarketReboundsWithoutDeposit() public {
        // given: A holds 80 against a principal of 100, then recovers to 150
        _insolventAt(80_000_000);
        _gain(vaultA, 70_000_000);
        assertEq(vaultA.totalAssets(), 150_000_000, "A total assets");
        assertFalse(_previewSettlement(vaultA).insolvent, "solvent again");

        // then: after the settlement C is worth 100 and the old holder 50
        assertEq(_valueAfterSettlement(address(vaultC)), 100_000_000, "C after the settlement");
        assertEq(_valueAfterSettlement(USER), 50_000_000, "X after the settlement");

        // when: C exits its whole principal and the old holder redeems
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 100_000_000);
        uint256 xAssets = _redeemAll(USER);

        // then: C got exactly 100 and the old holder 50
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 100_000_000, "C got the principal");
        assertEq(xAssets, 50_000_000, "X got 50");
    }

    function testShouldSplitTheReboundWithTheDepositorWhenADepositComesBeforeIt() public {
        // given: A holds 80, another account deposits 30 and A recovers to 150
        _insolventAt(80_000_000);
        _triggerSettlement(vaultA, 30_000_000);
        assertEq(vaultA.totalAssets(), 110_000_000, "A after the deposit");
        _gain(vaultA, 40_000_000);
        assertEq(vaultA.totalAssets(), 150_000_000, "A total assets");

        // then: after the settlement C is worth 100, the depositor 49.999999 and the old holder 1 wei
        assertEq(_valueAfterSettlement(address(vaultC)), 100_000_000, "C after the settlement");
        assertEq(_valueAfterSettlement(TRIGGERER), 49_999_999, "depositor after the settlement");
        assertEq(_valueAfterSettlement(USER), 1, "X after the settlement");

        // when: C exits its whole principal and the others redeem
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 100_000_000);
        _passTheRedemptionLock();
        uint256 depositorAssets = _redeemAll(TRIGGERER);
        uint256 xAssets = _redeemAll(USER);

        // then: the amounts are those of the table
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 100_000_000, "C got the principal");
        assertEq(depositorAssets, 49_999_999, "depositor got 49.999999");
        assertEq(xAssets, 1, "X got 1 wei");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Selectors
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldBlockWithdrawRedeemAndRedeemFromRequestOfOtherHolders() public {
        uint256 xShares = _insolventAt(80_000_000);

        _expectInsolvent(80_000_000, 100_000_000);
        vm.prank(USER);
        vaultA.withdraw(1_000_000, USER, USER);

        _expectInsolvent(80_000_000, 100_000_000);
        vm.prank(USER);
        vaultA.redeem(xShares, USER, USER);

        _expectInsolvent(80_000_000, 100_000_000);
        vm.prank(USER);
        vaultA.redeemFromRequest(xShares, USER, USER);

        assertEq(vaultA.balanceOf(USER), xShares, "X keeps the shares");
    }

    function testShouldKeepDepositOpenAndPriceItByTheFormula() public {
        uint256 xShares = _insolventAt(80_000_000);
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);

        // S* = O * (G + 2), the deposit mints a * (S* + k) / (G + 1)
        uint256 supplyAfter = _supplyAfterSettlement();
        assertEq(supplyAfter, xShares * 80_000_002, "supply after the settlement is O * (G + 2)");
        uint256 expected = Math.mulDiv(50_000_000, supplyAfter + preview.shareScale, 80_000_001);

        uint256 shares = _triggerSettlement(vaultA, 50_000_000);

        assertEq(shares, expected, "deposit shares");
        assertEq(vaultA.balanceOf(TRIGGERER), expected, "depositor balance");
        assertGe(shares, xShares, "a deposit gets at least as many shares as the old holders have");
    }

    function testShouldMintDepositorSharesAtTheCostOfTheFormula() public {
        uint256 xShares = _insolventAt(80_000_000);
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        uint256 supplyAfter = _supplyAfterSettlement();

        uint256 sharesWanted = 50_000_000 * xShares;
        uint256 expectedCost = Math.mulDiv(
            sharesWanted,
            80_000_001,
            supplyAfter + preview.shareScale,
            Math.Rounding.Ceil
        );

        usdc.mint(TRIGGERER, 1_000_000_000);
        vm.startPrank(TRIGGERER);
        usdc.approve(address(vaultA), 1_000_000_000);
        uint256 cost = vaultA.mint(sharesWanted, TRIGGERER);
        vm.stopPrank();

        assertEq(cost, expectedCost, "mint cost");
        assertEq(vaultA.balanceOf(TRIGGERER), sharesWanted, "depositor balance");
        assertEq(usdc.balanceOf(TRIGGERER), 1_000_000_000 - expectedCost, "assets taken");
        assertEq(vaultA.totalAssets(), 80_000_000 + expectedCost, "A total assets");
    }

    function testShouldKeepDepositWithPermitOpenAndPriceItByTheFormula() public {
        _insolventAt(80_000_000);
        uint256 expected = _depositFormula(50_000_000);

        // the mock asset has no permit: the call falls back to the allowance, as for any asset without permit
        usdc.mint(USER_2, 50_000_000);
        vm.startPrank(USER_2);
        usdc.approve(address(vaultA), 50_000_000);
        uint256 shares = vaultA.depositWithPermit(50_000_000, USER_2, block.timestamp + 1, 0, bytes32(0), bytes32(0));
        vm.stopPrank();

        assertEq(shares, expected, "deposit shares");
        assertEq(vaultA.balanceOf(USER_2), expected, "depositor balance");
    }

    function testShouldMintAtLeastTheOtherSharesForTheSmallestDeposit() public {
        uint256 xShares = _insolventAt(80_000_000);

        uint256 shares = _triggerSettlement(vaultA, 1);

        assertEq(shares, _depositOfOneWei(xShares), "shares of one unit of the asset");
        assertGe(shares, xShares, "at least the shares of the other holders");
    }

    /// @dev Formula of a deposit of one unit at G = 80, P = 100: floor((O * 80_000_002 + k) / 80_000_001), k = 100
    function _depositOfOneWei(uint256 xShares_) internal pure returns (uint256) {
        return (xShares_ * 80_000_002 + 100) / 80_000_001;
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Shares of C
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldSettleCToTheOtherSharesTimesAssetsPlusOneWhenInsolvent() public {
        // given
        uint256 xShares = _insolventAt(80_000_000);
        uint256 cSharesBefore = vaultA.balanceOf(address(vaultC));
        uint256 expected = xShares * 80_000_001;

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.targetShares[0], expected, "preview target");

        // when
        vm.recordLogs();
        _triggerSettlement(vaultA, 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: one settlement event carries the numbers
        assertEq(_settledCount(logs), 1, "one settlement event");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vaultA) && logs[i].topics[0] == SETTLED_EVENT) {
                (
                    address version,
                    address reserveVault,
                    uint256 principal,
                    uint256 sharesBefore,
                    uint256 sharesAfter,
                    uint256 totalAssets,
                    bool insolvent
                ) = abi.decode(logs[i].data, (address, address, uint256, uint256, uint256, uint256, bool));
                assertEq(version, settlementHook, "event: version");
                assertEq(reserveVault, address(vaultC), "event: reserve vault");
                assertEq(principal, 100_000_000, "event: principal");
                assertEq(sharesBefore, cSharesBefore, "event: shares before");
                assertEq(sharesAfter, expected, "event: shares after");
                assertEq(totalAssets, 80_000_000, "event: total assets");
                assertTrue(insolvent, "event: insolvent");
            }
        }

        // then: C holds exactly O * (G + 1)
        assertEq(vaultA.balanceOf(address(vaultC)), expected, "C shares");
    }

    function testShouldNotChangeTheLedgerOrThePriceOfCWhileMemberIsInsolvent() public {
        // given
        _insolventAt(80_000_000);
        uint256 priceBefore = _sharePrice(vaultC);
        uint256 totalAssetsBefore = vaultC.totalAssets();
        assertEq(priceBefore, 1_000_000, "C price is 1:1");

        // when: the settlement runs on a deposit that leaves A insolvent and C refreshes its balances
        _triggerSettlement(vaultA, 10_000_000);
        uint256[] memory markets = new uint256[](1);
        markets[0] = RESERVE_MARKET;
        vm.prank(ATOMIST);
        vaultC.updateMarketsBalances(markets);

        // then: C's ledger and its price are untouched, although only 90 can be recovered
        assertEq(_valueAfterSettlement(address(vaultC)), 90_000_000, "recoverable by C");
        assertEq(_principal(vaultA), 100_000_000, "principal of C");
        assertEq(vaultC.totalAssetsInMarket(RESERVE_MARKET), 100_000_000, "C market balance");
        assertEq(_sharePrice(vaultC), priceBefore, "price of C");
        assertEq(vaultC.totalAssets(), totalAssetsBefore, "total assets of C");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Exit of C
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldLetCExitUpToTheValueOfItsSharesAndNoFurther() public {
        // given: A holds 80 against a principal of 100 (the settled shares of C are worth 80)
        _insolventAt(80_000_000);

        // then: more than the value of the shares reverts, the principal being larger
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector,
                address(vaultC),
                80_000_001,
                80_000_000
            )
        );
        vm.prank(address(vaultC));
        vaultA.withdraw(80_000_001, address(vaultC), address(vaultC));

        // when: C exits through the fuse what the idle rule of the fuse allows
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 79_999_000);

        // then: C got it and the principal went down by it
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 79_999_000, "C received the amount");
        assertEq(_principal(vaultA), 100_000_000 - 79_999_000, "principal");

        // when: C withdraws the rest of the value directly
        vm.prank(address(vaultC));
        vaultA.withdraw(1_000, address(vaultC), address(vaultC));

        // then
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 80_000_000, "C received all 80");
    }

    function testShouldRejectAnExitAbovePrincipalWhileInsolvent() public {
        _insolventAt(80_000_000);

        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector,
                address(vaultA),
                100_000_001,
                100_000_000
            )
        );
        _reserveExit(vaultA, 100_000_001);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // The block lifts and does not lift
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldLiftTheBlockAfterADepositThatCoversThePrincipal() public {
        uint256 xShares = _insolventAt(80_000_000);

        // a deposit that leaves A one unit short keeps the block
        _triggerSettlement(vaultA, 19_999_999);
        assertEq(vaultA.totalAssets(), 99_999_999, "A is one short");
        _expectInsolvent(99_999_999, 100_000_000);
        vm.prank(USER);
        vaultA.redeem(xShares, USER, USER);

        // one more unit lifts it
        _triggerSettlement(vaultA, 1);
        assertEq(vaultA.totalAssets(), 100_000_000, "A covers the principal");
        uint256 assets = _redeemAll(USER);
        assertEq(assets, 0, "the old holder's shares are worth nothing");
        assertEq(vaultA.balanceOf(USER), 0, "the old holder could redeem");
    }

    function testShouldLiftTheBlockAfterTheMarketRebounds() public {
        uint256 xShares = _insolventAt(80_000_000);

        _gain(vaultA, 19_999_999);
        _expectInsolvent(99_999_999, 100_000_000);
        vm.prank(USER);
        vaultA.redeem(xShares, USER, USER);

        _gain(vaultA, 1);
        _redeemAll(USER);
        assertEq(vaultA.balanceOf(USER), 0, "the old holder could redeem");
    }

    function testShouldLiftTheBlockAfterAPlainAssetTransfer() public {
        uint256 xShares = _insolventAt(80_000_000);

        usdc.mint(OUTSIDER, 20_000_000);
        vm.prank(OUTSIDER);
        usdc.transfer(address(vaultA), 19_999_999);
        _expectInsolvent(99_999_999, 100_000_000);
        vm.prank(USER);
        vaultA.redeem(xShares, USER, USER);

        vm.prank(OUTSIDER);
        usdc.transfer(address(vaultA), 1);
        _redeemAll(USER);
        assertEq(vaultA.balanceOf(USER), 0, "the old holder could redeem");
    }

    function testShouldNotLiftTheBlockWhenCEntersAgain() public {
        // given: C enters another 10 while A holds 80 against a principal of 100
        uint256 xShares = _insolventAt(80_000_000);
        _fundC(10_000_000);
        _reserveEnter(vaultA, 10_000_000);

        // then: assets and principal grew together (90 against 110), so the block stays
        assertEq(_principal(vaultA), 110_000_000, "principal");
        assertEq(vaultA.totalAssets(), 90_000_000, "A total assets");
        _expectInsolvent(90_000_000, 110_000_000);
        vm.prank(USER);
        vaultA.redeem(xShares, USER, USER);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Thresholds and zero assets
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldTreatAssetsEqualToPrincipalAsSolventAndLetOthersRedeemForNothing() public {
        // given: A holds exactly the principal
        _insolventAt(100_000_000);
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertFalse(preview.insolvent, "G = P is solvent");

        // when: the old holder redeems all shares
        uint256 assets = _redeemAll(USER);

        // then: it burns them and gets nothing, and A keeps all assets for C
        assertEq(assets, 0, "assets");
        assertEq(vaultA.balanceOf(USER), 0, "shares are burned");
        assertEq(vaultA.totalAssets(), 100_000_000, "A total assets");
    }

    function testShouldBlockOthersWhenAssetsAreOneBelowThePrincipal() public {
        uint256 xShares = _insolventAt(99_999_999);
        assertTrue(_previewSettlement(vaultA).insolvent, "G = P - 1 is insolvent");

        _expectInsolvent(99_999_999, 100_000_000);
        vm.prank(USER);
        vaultA.redeem(xShares, USER, USER);

        assertEq(vaultA.balanceOf(USER), xShares, "X keeps the shares");
    }

    function testShouldSettleWithoutDivisionByZeroWhenAssetsAreZeroAndOthersHoldShares() public {
        // given: A lost everything
        uint256 xShares = _insolventAt(0);
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertTrue(preview.insolvent, "insolvent");
        assertEq(preview.totalAssets, 0, "total assets");
        assertEq(preview.targetShares[0], xShares, "C holds O * (G + 1) = O");

        // when: a deposit comes in
        uint256 expected = _depositFormula(1_000_000);
        uint256 shares = _triggerSettlement(vaultA, 1_000_000);

        // then: it is priced by the formula (S* + k per unit) and the old holder is blocked
        assertEq(shares, expected, "deposit shares");
        assertEq(shares, 1_000_000 * (2 * xShares + 100), "deposit shares by hand");
        _expectInsolvent(1_000_000, 100_000_000);
        vm.prank(USER);
        vaultA.withdraw(1, USER, USER);
    }

    function testShouldSettleWithoutDivisionByZeroWhenAssetsAreZeroAndNobodyElseHoldsShares() public {
        // given: C is the only holder of A and A lost everything
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        uint256 cShares = vaultA.balanceOf(address(vaultC));
        _loss(vaultA, PRINCIPAL);
        _passTheRedemptionLock();
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertTrue(preview.insolvent, "insolvent");
        assertEq(preview.otherShares, 0, "nobody else holds shares");
        assertEq(preview.totalAssets, 0, "total assets");
        assertEq(preview.targetShares[0], cShares, "the shares of C stay");

        // when: a deposit comes in
        uint256 expected = _depositFormula(1_000_000);
        uint256 shares = _triggerSettlement(vaultA, 1_000_000);

        // then: it is priced by the formula and the shares of C did not change
        assertEq(shares, expected, "deposit shares");
        assertEq(shares, 1_000_000 * (cShares + 100), "deposit shares by hand");
        assertEq(vaultA.balanceOf(address(vaultC)), cShares, "C shares");

        // and: the next settlement has another holder and is computed without a division by zero as well
        _passTheRedemptionLock();
        _expectInsolvent(1_000_000, 100_000_000);
        vm.prank(TRIGGERER);
        vaultA.withdraw(1, TRIGGERER, TRIGGERER);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Supply cap
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRejectDepositAndMintWhenTheSupplyCapIsFinite() public {
        // given: a cap just above today's supply; the settlement of the insolvent state raises the supply far above it
        _insolventAt(80_000_000);
        uint256 cap = vaultA.totalSupply() + 1_000_000;
        vm.prank(ATOMIST);
        PlasmaVaultGovernance(address(vaultA)).setTotalSupplyCap(cap);
        usdc.mint(TRIGGERER, 100_000_000);
        vm.prank(TRIGGERER);
        usdc.approve(address(vaultA), 100_000_000);

        // then: deposit and mint are rejected by the vault, the room being zero
        vm.expectRevert(
            abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, TRIGGERER, 10_000_000, 0)
        );
        vm.prank(TRIGGERER);
        vaultA.deposit(10_000_000, TRIGGERER);

        vm.expectRevert(
            abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxMint.selector, TRIGGERER, 1_000_000, 0)
        );
        vm.prank(TRIGGERER);
        vaultA.mint(1_000_000, TRIGGERER);

        // and: the exit of C is not affected by the cap
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        vm.prank(address(vaultC));
        vaultA.withdraw(1_000_000, address(vaultC), address(vaultC));
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 1_000_000, "C exits");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Arithmetic limit
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldKeepAllCallsWorkingOnTheWayToTheArithmeticLimit() public {
        uint256 xShares = _insolventAt(80_000_000);
        uint256 steps;

        while (!_previewSettlement(vaultA).limitReached) {
            assertLt(steps, 20, "the limit is reached within a few deposits");

            // every step is a deposit that settles and prices on the new supply
            uint256 shares = _triggerSettlement(vaultA, LIMIT_STEP);
            assertGt(shares, 0, "the deposit mints");
            ++steps;

            if (steps == 3) {
                _runTheOtherCallsBeforeTheLimit();
            }
        }

        assertGt(steps, 3, "the limit is not immediate");
        assertGt(vaultA.balanceOf(USER), 0, "X still holds shares");
        assertEq(vaultA.balanceOf(USER), xShares, "X shares are unchanged");
    }

    function _runTheOtherCallsBeforeTheLimit() internal {
        // execute of A by its alpha: A lends 1 to C through the standard ERC4626 market
        _memberDepositToC(vaultA, 1_000_000);

        // updateMarketsBalances of A
        uint256[] memory markets = new uint256[](1);
        markets[0] = ERC4626_MARKET;
        vm.prank(ATOMIST);
        vaultA.updateMarketsBalances(markets);

        // exit of C
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, 1_000_000);
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, 1_000_000, "C exits before the limit");
    }

    function testShouldLetCExitAtTheLimitWithoutSettlingAndRejectAnAmountAboveItsShares() public {
        // given: A is at the arithmetic limit
        _insolventAt(80_000_000);
        _depositToLimit();
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertTrue(preview.limitReached, "limit reached");
        assertTrue(preview.insolvent, "insolvent");
        assertEq(preview.targetShares[0], preview.currentShares[0], "nothing would be settled");

        uint256 cShares = vaultA.balanceOf(address(vaultC));
        uint256 supply = vaultA.totalSupply();
        uint256 userShares = vaultA.balanceOf(USER);
        uint256 depositorShares = vaultA.balanceOf(TRIGGERER);
        uint256 value = vaultA.maxWithdraw(address(vaultC));
        assertGt(value, 0, "the shares of C have a value");
        assertLt(value, 100_000_000, "the value is below the principal");

        // then: more than the value of the shares reverts in the vault, and more than the principal in the fuse
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector,
                address(vaultC),
                value + 1,
                value
            )
        );
        _reserveExit(vaultA, value + 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseAmountExceedsPrincipal.selector,
                address(vaultA),
                100_000_001,
                100_000_000
            )
        );
        _reserveExit(vaultA, 100_000_001);

        // when: C exits the value of its shares through the fuse
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        vm.recordLogs();
        _reserveExit(vaultA, value);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: C got the value, no settlement event was emitted and only C's own shares were burned
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, value, "C received the value");
        assertEq(_settledCount(logs), 0, "no settlement event");
        uint256 burned = _exitSharesBurned(logs);
        assertGt(burned, 0, "shares burned");
        assertEq(vaultA.balanceOf(address(vaultC)), cShares - burned, "only the exit burned C's shares");
        assertEq(vaultA.totalSupply(), supply - burned, "the hook did not change the supply");
        assertEq(vaultA.balanceOf(USER), userShares, "X shares");
        assertEq(vaultA.balanceOf(TRIGGERER), depositorShares, "depositor shares");
        assertEq(_principal(vaultA), 100_000_000 - value, "principal");
    }

    function testShouldLetCRedeemDirectlyAtTheLimitWithoutSettling() public {
        // given: A is at the arithmetic limit
        _insolventAt(80_000_000);
        _depositToLimit();
        uint256 cShares = vaultA.balanceOf(address(vaultC));
        uint256 supply = vaultA.totalSupply();
        uint256 sharesToRedeem = cShares / 2;
        uint256 expectedAssets = vaultA.previewRedeem(sharesToRedeem);
        assertGt(expectedAssets, 0, "the shares have a value");

        // when: the reserve vault redeems half of its shares itself
        vm.recordLogs();
        vm.prank(address(vaultC));
        uint256 assets = vaultA.redeem(sharesToRedeem, address(vaultC), address(vaultC));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        // then: it is paid on the shares of the last settlement and nothing was settled
        assertEq(assets, expectedAssets, "assets");
        assertEq(_settledCount(logs), 0, "no settlement event");
        assertEq(vaultA.balanceOf(address(vaultC)), cShares - sharesToRedeem, "only the redeemed shares are gone");
        assertEq(vaultA.totalSupply(), supply - sharesToRedeem, "the hook did not change the supply");
    }

    function testShouldRejectEnterOfCAndEverySelectorOfOthersAtTheLimit() public {
        // given: A is at the arithmetic limit
        _insolventAt(80_000_000);
        _depositToLimit();
        uint256 xShares = vaultA.balanceOf(USER);
        usdc.mint(USER, 10_000_000);
        vm.prank(USER);
        usdc.approve(address(vaultA), 10_000_000);

        // then: C cannot enter
        _fundC(1_000_000);
        _expectShareCountLimit();
        _reserveEnter(vaultA, 1_000_000);

        // and: none of the six selectors works for the others
        _expectShareCountLimit();
        vm.prank(USER);
        vaultA.deposit(1_000_000, USER);

        _expectShareCountLimit();
        vm.prank(USER);
        vaultA.mint(1_000_000, USER);

        _expectShareCountLimit();
        vm.prank(USER);
        vaultA.depositWithPermit(1_000_000, USER, block.timestamp + 1, 0, bytes32(0), bytes32(0));

        _expectShareCountLimit();
        vm.prank(USER);
        vaultA.withdraw(1_000_000, USER, USER);

        _expectShareCountLimit();
        vm.prank(USER);
        vaultA.redeem(xShares, USER, USER);

        _expectShareCountLimit();
        vm.prank(USER);
        vaultA.redeemFromRequest(xShares, USER, USER);

        // and: the reserve vault's deposits and its redeemFromRequest are refused as well
        usdc.mint(address(vaultC), 1_000_000);
        vm.prank(address(vaultC));
        usdc.approve(address(vaultA), 1_000_000);
        _expectShareCountLimit();
        vm.prank(address(vaultC));
        vaultA.deposit(1_000_000, address(vaultC));

        _expectShareCountLimit();
        vm.prank(address(vaultC));
        vaultA.mint(1_000_000, address(vaultC));

        _expectShareCountLimit();
        vm.prank(address(vaultC));
        vaultA.redeemFromRequest(1, address(vaultC), address(vaultC));
    }

    function testShouldRevertInTheVaultWhenADepositOrMintWouldOverflowTheSupply() public {
        // given: the last state before the limit
        _insolventAt(80_000_000);
        uint256 steps = _depositToJustBeforeLimit();
        assertGt(steps, 3, "the limit is not immediate");
        assertFalse(_previewSettlement(vaultA).limitReached, "limit not reached");

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        uint256 supplyAfter = _supplyAfterSettlement();
        uint256 room = type(uint256).max - supplyAfter;
        uint256 assetsPlusOne = preview.totalAssets + 1;

        // when: a deposit whose shares would not fit the supply
        uint256 assets = Math.mulDiv(room, assetsPlusOne, supplyAfter + preview.shareScale) + 2;
        usdc.mint(TRIGGERER, assets);
        vm.prank(TRIGGERER);
        usdc.approve(address(vaultA), assets);

        // then: the hook lets it pass and the vault rejects it
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector,
                TRIGGERER,
                assets,
                Math.mulDiv(room, assetsPlusOne, supplyAfter + preview.shareScale)
            )
        );
        vm.prank(TRIGGERER);
        vaultA.deposit(assets, TRIGGERER);

        // and: so is a mint of more shares than fit
        vm.expectRevert(
            abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxMint.selector, TRIGGERER, room + 1, room)
        );
        vm.prank(TRIGGERER);
        vaultA.mint(room + 1, TRIGGERER);
    }

    function testShouldReachTheLimitAfterAnExactNumberOfOneUsdcDeposits() public {
        // given: A holds 80 against a principal of 100 and the deposits are 1 USDC each
        _insolventAt(80_000_000);
        uint256 supplyBefore = vaultA.totalSupply();

        // when: 1 USDC is deposited until the settlement reaches the arithmetic limit
        uint256 steps = _depositToLimit();

        // then: the number of deposits is pinned, and the state one deposit earlier was not at the limit
        assertEq(steps, EXPECTED_DEPOSITS_TO_LIMIT, "deposits that reach the limit");
        assertGt(vaultA.totalSupply(), supplyBefore, "the supply grew with the deposits");
        assertTrue(_previewSettlement(vaultA).limitReached, "limit reached");
    }

    function testShouldLockEveryFlowOfAWhenTheLastMintFillsTheUnlimitedCap() public {
        // given: the last state before the limit with the default cap of 2^256 - 1
        _insolventAt(80_000_000);
        uint256 steps = _depositToJustBeforeLimit();
        assertEq(steps, EXPECTED_DEPOSITS_TO_LIMIT - 1, "deposits before the limit");
        assertEq(PlasmaVaultGovernance(address(vaultA)).getTotalSupplyCap(), type(uint256).max, "unlimited cap");
        uint256 room = type(uint256).max - _supplyAfterSettlement();
        usdc.mint(TRIGGERER, 1_000_000_000_000_000);
        vm.prank(TRIGGERER);
        usdc.approve(address(vaultA), type(uint256).max);

        // when: the whitelisted depositor mints exactly the room that the vault offers
        vm.prank(TRIGGERER);
        vaultA.mint(room, TRIGGERER);

        // then: the supply is 2^256 - 1
        assertEq(vaultA.totalSupply(), type(uint256).max, "supply fills the integer range");

        // and: the exit of C at the limit cannot be priced, the share scale added to the supply overflows
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", 0x11));
        _reserveExit(vaultA, 1);
    }

    function testShouldKeepCExitWorkingWhenTheCapLeavesRoomForTheShareScale() public {
        // given: the last state before the limit
        _insolventAt(80_000_000);
        _depositToJustBeforeLimit();
        uint256 shareScale = _previewSettlement(vaultA).shareScale;
        uint256 supplyAfter = _supplyAfterSettlement();
        uint256 room = type(uint256).max - supplyAfter;
        usdc.mint(TRIGGERER, 1_000_000_000_000_000);
        vm.prank(TRIGGERER);
        usdc.approve(address(vaultA), type(uint256).max);

        // and: the cap is 2^256 - 1 - k
        vm.prank(ATOMIST);
        PlasmaVaultGovernance(address(vaultA)).setTotalSupplyCap(type(uint256).max - shareScale);

        // then: the mint of the whole room is rejected by the vault, the room being k shorter
        vm.expectRevert(
            abi.encodeWithSelector(
                ERC4626Upgradeable.ERC4626ExceededMaxMint.selector,
                TRIGGERER,
                room,
                room - shareScale
            )
        );
        vm.prank(TRIGGERER);
        vaultA.mint(room, TRIGGERER);

        // when: the depositor mints the maximum the vault offers
        vm.prank(TRIGGERER);
        vaultA.mint(room - shareScale, TRIGGERER);

        // then: the supply plus the share scale still fits the integer range
        assertEq(vaultA.totalSupply() + shareScale, type(uint256).max, "supply plus k is the top of the range");

        // and: C exits the value of its shares at the limit
        uint256 value = vaultA.maxWithdraw(address(vaultC));
        assertGt(value, 0, "the shares of C have a value");
        uint256 usdcBefore = usdc.balanceOf(address(vaultC));
        _reserveExit(vaultA, value);
        assertEq(usdc.balanceOf(address(vaultC)) - usdcBefore, value, "C received the value");
    }

    function _exitSharesBurned(Vm.Log[] memory logs_) internal view returns (uint256 burned) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultC) && logs_[i].topics[0] == EXIT_EVENT) {
                (, , , , burned, ) = abi.decode(logs_[i].data, (address, address, address, uint256, uint256, uint256));
            }
        }
    }
}

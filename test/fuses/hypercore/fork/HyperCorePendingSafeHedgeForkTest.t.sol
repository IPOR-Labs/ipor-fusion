// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {PlasmaVaultGovernance} from "../../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {HyperlendSupplyFuse} from "../../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {HyperlendBorrowFuse} from "../../../../contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
import {HyperlendCollateralFuse} from "../../../../contracts/fuses/hyperlend/HyperlendCollateralFuse.sol";
import {
    UniversalTokenSwapperFuse,
    UniversalTokenSwapperEnterData,
    UniversalTokenSwapperData
} from "../../../../contracts/fuses/universal_token_swapper/UniversalTokenSwapperFuse.sol";
import {FeeAccount} from "../../../../contracts/managers/fee/FeeAccount.sol";
import {HyperlendForkConstants as C} from "../../hyperlend/HyperlendForkConstants.sol";
import {HyperCorePendingSafeHedgeForkBase} from "./HyperCorePendingSafeHedgeForkBase.sol";

/// @title HyperCorePendingSafeHedgeForkTest
/// @notice IL-9778: the hedged strategy vault on a HyperEVM fork (real Hyperlend pool, mocked HyperCore) with a real
///         pending window opened by `HyperCoreSendFuse`. Through the entry contract `HyperCorePendingSafeExecutor` the
///         alpha can repay, repay with aTokens and supply on Hyperlend (and cancel an order) in the window; everything
///         else is rejected by the entry contract, and a direct `execute` by the alpha is refused as before. The
///         suite never warps: the window stays open for the whole test.
contract HyperCorePendingSafeHedgeForkTest is HyperCorePendingSafeHedgeForkBase {
    /// @dev Reduction through the entry contract must fit a small HyperEVM block (3M gas) with a margin
    uint256 internal constant SMALL_BLOCK_GAS_BOUND = 2_700_000;

    uint256 internal constant BUFFER_USDC = 5_000e6;

    event HyperCorePendingSafeExecutorExecuted(address caller, address vault, uint256 callsCount);
    event HyperCoreCancelFuseCancelByOid(address version, uint32 asset, uint64 oid);

    /// @dev Own fork block offset 40
    function _forkBlock() internal pure override returns (uint256) {
        return 40;
    }

    // ------------------------------------------------------------------ allowed actions

    /// @notice In the window each of repay, repay with aTokens and supply passes through the entry contract alone and in
    ///         one batch with a cancel; the debt and the supply move by exactly the requested amounts, and the
    ///         collateral flag of the unflagged USDC buffer does not change. The window is still open at the end.
    function testWindowAllowsRepayRepayWithATokensAndSupply() public {
        _createUsdcBuffer(BUFFER_USDC, true);
        assertFalse(_collateralFlag(C.USDC), "the buffer is not collateral");
        _openPendingWindow();

        // the window is real: a direct execute by the alpha is refused
        _directExpectPending(_arr(_repayAction(C.USDC, 1e6)));

        Position memory p0 = _position();

        // 1. plain repay, alone
        vm.expectEmit(false, false, false, true, address(executor));
        emit HyperCorePendingSafeExecutorExecuted(ALPHA, address(vault), 1);
        _viaExecutor(_repayAction(C.USDC, 1_000e6));
        Position memory p1 = _position();
        assertApproxEqAbs(
            p0.usdcDebt - p1.usdcDebt,
            1_000e6,
            ROUNDING_TOLERANCE,
            "repay lowers the debt by 1,000 USDC"
        );
        assertEq(p0.usdcWallet - p1.usdcWallet, 1_000e6, "repay pulls 1,000 USDC from the wallet");
        assertEq(p1.usdcSupplied, p0.usdcSupplied, "repay leaves the supply");

        // 2. repay with aTokens, alone
        _viaExecutor(_repayWithATokensAction(C.USDC, 800e6, 800e6));
        Position memory p2 = _position();
        assertApproxEqAbs(p1.usdcDebt - p2.usdcDebt, 800e6, ROUNDING_TOLERANCE, "aToken repay lowers the debt by 800");
        assertApproxEqAbs(
            p1.usdcSupplied - p2.usdcSupplied,
            800e6,
            ROUNDING_TOLERANCE,
            "and burns 800 USDC of aTokens"
        );
        assertEq(p2.usdcWallet, p1.usdcWallet, "the wallet is not touched by an aToken repay");

        // 3. supply, alone: tops up the existing unflagged buffer
        _viaExecutor(_supplyAction(C.USDC, 1_500e6));
        Position memory p3 = _position();
        assertApproxEqAbs(p3.usdcSupplied - p2.usdcSupplied, 1_500e6, ROUNDING_TOLERANCE, "supply adds 1,500 USDC");
        assertEq(p2.usdcWallet - p3.usdcWallet, 1_500e6, "supply takes 1,500 USDC from the wallet");
        assertEq(p3.usdcDebt, p2.usdcDebt, "supply leaves the debt");
        assertFalse(_collateralFlag(C.USDC), "a top-up keeps the flag off");

        // 4. cancel + repay in one batch
        FuseAction[] memory withCancel = new FuseAction[](2);
        withCancel[0] = _cancelAction(12_345);
        withCancel[1] = _repayAction(C.USDC, 500e6);
        vm.expectEmit(false, false, false, true, address(vault));
        emit HyperCoreCancelFuseCancelByOid(address(cancelFuse), PERP_INDEX, 12_345);
        _viaExecutor(withCancel);
        Position memory p4 = _position();
        assertApproxEqAbs(p3.usdcDebt - p4.usdcDebt, 500e6, ROUNDING_TOLERANCE, "batch with a cancel repays 500");

        // 5. everything in one batch: cancel, repay, repay with aTokens, supply
        FuseAction[] memory all = new FuseAction[](4);
        all[0] = _cancelAction(12_346);
        all[1] = _repayAction(C.USDC, 200e6);
        all[2] = _repayWithATokensAction(C.USDC, 300e6, 300e6);
        all[3] = _supplyAction(C.USDC, 400e6);
        _viaExecutor(all);
        Position memory p5 = _position();
        assertApproxEqAbs(p4.usdcDebt - p5.usdcDebt, 500e6, 2 * ROUNDING_TOLERANCE, "debt -200 -300");
        assertApproxEqAbs(
            p5.usdcSupplied,
            p4.usdcSupplied - 300e6 + 400e6,
            2 * ROUNDING_TOLERANCE,
            "supply -300 aTokens +400 supplied"
        );
        assertEq(p4.usdcWallet - p5.usdcWallet, 200e6 + 400e6, "wallet -200 repay -400 supply");
        assertEq(p5.whypeSupplied, p0.whypeSupplied, "the WHYPE collateral is untouched");
        assertFalse(_collateralFlag(C.USDC), "the flag stays off");
        assertTrue(_collateralFlag(C.WHYPE), "the WHYPE collateral flag stays on");

        // the window is still open: a direct execute is still refused
        _directExpectPending(_arr(_repayAction(C.USDC, 1e6)));
    }

    // ------------------------------------------------------------------ forbidden list

    /// @notice In the window borrow, withdraw, both directions of the collateral flag, the transient variants and a
    ///         swapper are rejected by the entry contract with `...ActionNotAllowed(index, fuse, selector)`, a mixed batch
    ///         with one allowed and one forbidden action is rejected whole, and the same actions sent directly by the
    ///         alpha revert with `HyperCoreActionPending(pendingUntil)`.
    function testWindowRejectsBorrowWithdrawCollateralFlagAndSwapper() public {
        UniversalTokenSwapperFuse swapperFuse = new UniversalTokenSwapperFuse(_swapperMarketId());
        address[] memory swapperFuses = new address[](1);
        swapperFuses[0] = address(swapperFuse);
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).addFuses(swapperFuses);

        _openPendingWindow();

        FuseAction[] memory forbidden = new FuseAction[](12);
        forbidden[0] = _borrowAction(C.USDC, 100e6);
        forbidden[1] = _withdrawAction(C.WHYPE, 1e18);
        forbidden[2] = _enableCollateralAction(C.USDC);
        forbidden[3] = _disableCollateralAction(C.WHYPE);
        forbidden[4] = FuseAction(
            address(supplyFuse),
            abi.encodeWithSelector(HyperlendSupplyFuse.enterTransient.selector)
        );
        forbidden[5] = FuseAction(
            address(supplyFuse),
            abi.encodeWithSelector(HyperlendSupplyFuse.exitTransient.selector)
        );
        forbidden[6] = FuseAction(
            address(borrowFuse),
            abi.encodeWithSelector(HyperlendBorrowFuse.enterTransient.selector)
        );
        forbidden[7] = FuseAction(
            address(borrowFuse),
            abi.encodeWithSelector(HyperlendBorrowFuse.exitTransient.selector)
        );
        forbidden[8] = FuseAction(
            address(collateralFuse),
            abi.encodeWithSelector(HyperlendCollateralFuse.enterTransient.selector)
        );
        forbidden[9] = FuseAction(
            address(collateralFuse),
            abi.encodeWithSelector(HyperlendCollateralFuse.exitTransient.selector)
        );
        forbidden[10] = FuseAction(
            address(swapperFuse),
            abi.encodeCall(
                UniversalTokenSwapperFuse.enter,
                (
                    UniversalTokenSwapperEnterData({
                        tokenIn: C.USDC,
                        tokenOut: C.WHYPE,
                        amountIn: 100e6,
                        minAmountOut: 0,
                        data: UniversalTokenSwapperData({
                            targets: new address[](0),
                            data: new bytes[](0),
                            tokensToReturn: new address[](0)
                        })
                    })
                )
            )
        );
        // `HyperlendBorrowFuse.enter` and `HyperlendSupplyFuse.enter` share a selector: only the supply entry is marked
        forbidden[11] = FuseAction(address(borrowFuse), _supplyAction(C.USDC, 100e6).data);
        assertEq(bytes4(forbidden[11].data), bytes4(_supplyAction(C.USDC, 100e6).data), "same selector as the supply");

        Position memory before_ = _position();

        for (uint256 i; i < forbidden.length; ++i) {
            FuseAction[] memory one = _arr(forbidden[i]);
            _viaExecutorExpectRevert(one, 0);
            _directExpectPending(one);
        }

        // transient batches: the inputs action is the first one rejected, the fuse of the batch is the inputs fuse
        FuseAction[] memory transientRepay = _repayTransientActions(C.USDC, 100e6);
        _viaExecutorExpectRevert(transientRepay, 0);
        _directExpectPending(transientRepay);

        // an allowed repay followed by a forbidden borrow: the whole batch is rejected at index 1
        FuseAction[] memory mixed = new FuseAction[](2);
        mixed[0] = _repayAction(C.USDC, 100e6);
        mixed[1] = _borrowAction(C.USDC, 100e6);
        _viaExecutorExpectRevert(mixed, 1);
        _directExpectPending(mixed);

        // the entry contract wrote nothing
        Position memory after_ = _position();
        assertEq(after_.usdcDebt, before_.usdcDebt, "debt unchanged");
        assertEq(after_.usdcSupplied, before_.usdcSupplied, "USDC supply unchanged");
        assertEq(after_.whypeSupplied, before_.whypeSupplied, "WHYPE supply unchanged");
        assertEq(after_.usdcWallet, before_.usdcWallet, "wallet unchanged");
    }

    // ------------------------------------------------------------------ collateral flag on supply

    /// @notice Top-up and first supply (K8, risk 15). Branch A: an unflagged USDC buffer exists before the window, a
    ///         supply through the entry contract tops it up and the flag stays off (README recipe, hl/README.md:144).
    ///         Branch B: no USDC supply exists; the first supply in the window turns the flag on by itself
    ///         (hl/README.md:141, :269), and a batch that also disables it is rejected, so a fresh unflagged buffer
    ///         cannot be created in the window.
    function testSupplyInWindowKeepsFlagOnTopUpAndSetsItOnFirstSupply() public {
        uint256 snapshotId = vm.snapshotState();

        // branch A: top-up of an existing unflagged buffer
        _createUsdcBuffer(BUFFER_USDC, true);
        assertFalse(_collateralFlag(C.USDC), "A: the buffer starts without the flag");
        _openPendingWindow();
        Position memory a0 = _position();
        _viaExecutor(_supplyAction(C.USDC, 1_000e6));
        Position memory a1 = _position();
        assertApproxEqAbs(
            a1.usdcSupplied - a0.usdcSupplied,
            1_000e6,
            ROUNDING_TOLERANCE,
            "A: the buffer grew by 1,000"
        );
        assertFalse(_collateralFlag(C.USDC), "A: the top-up did not change the flag");

        vm.revertToState(snapshotId);

        // branch B: first supply from a zero balance
        assertEq(_supplied(C.USDC), 0, "B: no USDC supply before");
        assertFalse(_collateralFlag(C.USDC), "B: flag off before");
        _openPendingWindow();
        Position memory b0 = _position();
        _viaExecutor(_supplyAction(C.USDC, 1_000e6));
        Position memory b1 = _position();
        assertApproxEqAbs(b1.usdcSupplied - b0.usdcSupplied, 1_000e6, ROUNDING_TOLERANCE, "B: first supply of 1,000");
        assertTrue(_collateralFlag(C.USDC), "B: the first supply turned the collateral flag on by itself");

        // the explicit flag action is not allowed in the window, so the recipe batch is rejected whole
        FuseAction[] memory recipe = new FuseAction[](2);
        recipe[0] = _supplyAction(C.USDC, 100e6);
        recipe[1] = _disableCollateralAction(C.USDC);
        _viaExecutorExpectRevert(recipe, 1);
    }

    // ------------------------------------------------------------------ performance fee

    /// @notice Known limitation pinned by this test: in the window market 55 keeps the value stored at the send
    ///         while market 63 is priced live, so when HYPE rises in the window a repay through the entry contract books
    ///         the gain of the long leg alone and mints performance fee shares. The behaviour is a limitation, not a
    ///         wish: the fix is a requirement of the follow-up ticket (D3), and this test must then change.
    function testPerformanceFeeInWindowIsChargedOnFrozenCoreLeg() public {
        address feeAccount = _enablePerformanceFee();
        _cycleWhype(); // initialises the high-water mark at the base price
        assertEq(vault.balanceOf(feeAccount), 0, "no fee at the base price");

        _openPendingWindow();
        uint256 frozenShort = vault.totalAssetsInMarket(CORE_MARKET_ID);
        uint256 navBefore = vault.totalAssets();
        assertEq(vault.balanceOf(feeAccount), 0, "opening the window mints no fee");

        // HYPE +20%, mark premium +50 bp: the mocked Core mark and oracle move, market 55 does not
        uint256 markRaw = _setMarket((BASE_PRICE_RAW * 120) / 100, 50);
        uint256 liveLong = _hypeValueUsd6(HYPE_COUNT, markRaw) - DEBT_USDC;

        _viaExecutor(_repayAction(C.USDC, 1_000e6));

        assertEq(vault.totalAssetsInMarket(CORE_MARKET_ID), frozenShort, "market 55 returns the stored value");
        // repaid 1,000 USDC of debt: the long leg (collateral minus debt) is worth 1,000 more, the wallet 1,000 less
        assertApproxEqAbs(
            vault.totalAssetsInMarket(HYPERLEND_MARKET_ID),
            liveLong + 1_000e6,
            NAV_TOLERANCE,
            "market 63 is priced live at the new mark"
        );
        uint256 gain = vault.totalAssets() - navBefore;
        assertApproxEqAbs(
            gain,
            _hypeValueUsd6(HYPE_COUNT, markRaw) - _hypeValueUsd6(HYPE_COUNT, BASE_PRICE_RAW),
            NAV_TOLERANCE,
            "the vault books the long gain alone: the short leg is frozen"
        );

        uint256 feeShares = vault.balanceOf(feeAccount);
        assertGt(feeShares, 0, "performance fee shares are minted on the frozen-leg gain");
        emit log_named_uint("gain booked in the window (USDC6)", gain);
        emit log_named_uint("performance fee shares minted", feeShares);
        emit log_named_uint("performance fee value (USDC6)", vault.convertToAssets(feeShares));
        // 10% of the gain, valued at the post-mint share price
        assertApproxEqRel(vault.convertToAssets(feeShares), gain / 10, 0.02e18, "fee is about 10% of the phantom gain");
    }

    // ------------------------------------------------------------------ gas

    /// @notice A reduction through the entry contract (repay with the 55 <-> 63 <-> 7 graph refresh, cold fork
    ///         state) fits the small HyperEVM block. The measured value is logged; mocked precompiles cost differently
    ///         from mainnet, so the real cost comes from the mainnet cycle of IL-9779.
    function testReduceViaExecutorFitsSmallBlock() public {
        _openPendingWindow();
        _setMarket((BASE_PRICE_RAW * 105) / 100, 0);

        FuseAction[] memory actions = _arr(_repayAction(C.USDC, 1_000e6));
        vm.prank(ALPHA);
        executor.execute(address(vault), actions);
        uint64 gasUsed = vm.lastCallGas().gasTotalUsed;

        emit log_named_uint("executor.execute repay in the window, gas", gasUsed);
        assertLt(gasUsed, SMALL_BLOCK_GAS_BOUND, "the reduction fits the small HyperEVM block");
        assertGt(gasUsed, 100_000, "the call really ran the repay and the refresh");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Sets a 10% performance fee through the fee manager of the vault; returns the fee account
    function _enablePerformanceFee() internal returns (address feeAccount_) {
        feeAccount_ = PlasmaVaultGovernance(address(vault)).getPerformanceFeeData().feeAccount;
        address feeManager = FeeAccount(feeAccount_).FEE_MANAGER();
        vm.prank(feeManager);
        PlasmaVaultGovernance(address(vault)).configurePerformanceFee(feeAccount_, 1_000);
    }

    /// @dev `execute` that only touches Hyperlend and leaves the position as it was: withdraw 10% of the WHYPE and
    ///      supply it back (before the window, through a plain `execute`)
    function _cycleWhype() internal {
        uint256 part = HYPE_WEI / 10;
        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _withdrawAction(C.WHYPE, part);
        actions[1] = _supplyAction(C.WHYPE, part);
        _execute(actions);
    }
}

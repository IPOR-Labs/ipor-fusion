// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {HyperCoreEffectSettlementBase} from "./HyperCoreEffectSettlementBase.sol";
import {NavJumpFloorFixture} from "./HyperCoreNavJumpFloorFixture.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {ReadResult} from "../../../contracts/universal_reader/UniversalReader.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {
    HyperCoreOrderFuse,
    HyperCoreOrderFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {
    HyperCoreCancelFuse,
    HyperCoreCancelFuseCancelByOidData
} from "../../../contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
import {
    HyperCoreSendFuse,
    HyperCoreSendFuseSendAssetData
} from "../../../contracts/fuses/hypercore/HyperCoreSendFuse.sol";
import {
    HyperCoreBuilderFeeFuse,
    HyperCoreBuilderFeeFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreBuilderFeeFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCorePendingReader} from "../../../contracts/fuses/hypercore/HyperCorePendingReader.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCorePendingSafeActionPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {PrecompileLib} from "./simulation/src/PrecompileLib.sol";
import {HyperCore} from "./simulation/HyperCore.sol";

/// @dev Local copy of the CoreDepositWallet test double of `HyperCoreUnattributedSettlementNoFreeInflowTest`: `depositFor`
///      pulls the USDC on the EVM side at once, but Core credits the recipient only when the test calls `land()`
///      (the long window with a late credit from the ticket).
contract PendingSafeLaggingCoreDepositWallet {
    HyperCore private constant HYPER_CORE = HyperCore(payable(0x9999999999999999999999999999999999999999));

    address public immutable token;
    uint64 public immutable tokenIndex;
    address public pendingRecipient;
    uint256 public pendingAmount;

    constructor(address token_, uint64 tokenIndex_) {
        token = token_;
        tokenIndex = tokenIndex_;
    }

    function paused() external pure returns (bool) {
        return false;
    }

    function depositFor(address recipient_, uint256 amount_, uint32) external {
        IERC20(token).transferFrom(msg.sender, address(this), amount_);
        pendingRecipient = recipient_;
        pendingAmount += amount_;
    }

    function land() external {
        uint256 amount = pendingAmount;
        pendingAmount = 0;
        HYPER_CORE.executeTokenTransfer(address(0), tokenIndex, pendingRecipient, amount);
    }
}

/// @notice IL-9778: the ticket scenario on the offline HyperCore simulator. A vault with an open HYPE short is
///         topped up with margin in two windows (a deposit whose Core credit lags, then a margin move); Alpha reduces
///         and then closes the short through `HyperCorePendingSafeExecutor` while the transfer is pending, everything
///         else stays refused, and the vault value after the window is the Core account value minus the order fee.
/// @dev The simulator values an open short wrongly when the mark price moves (case a), so the mark is fixed and the
///      order fee is applied through `CoreSimulatorLib.setPerpMakerFee`. The simulator has no order book and does not
///      execute cancels (actions 10 and 11 are no-ops), so "cancel passes" means: `execute` does not revert and the
///      fuse event is emitted. A reduce-only order sent in a window is executed by `CoreSimulatorLib.nextBlock()`
///      inside the window (it advances time by 1 s, the window lasts 2 s and the lagging credit keeps it open anyway).
contract HyperCorePendingSafeReductionFlowTest is HyperCoreEffectSettlementBase {
    uint64 internal constant HYPE_MARK_PX = 400_000;
    uint16 internal constant MAKER_FEE = 2_000;
    uint64 internal constant LIMIT_PX_BUY = 45e8;
    uint64 internal constant LIMIT_PX_SELL = 35e8;
    /// @dev Order sizes in the 1e8 order scale: 1000 HYPE short, reduced by 400, then the remaining 600 closed.
    uint64 internal constant SZ_OPEN = 1_000e8;
    uint64 internal constant SZ_PART = 400e8;
    uint64 internal constant SZ_REST = 600e8;
    uint256 internal constant ACTIVATION_DEPOSIT = 100_000e6;
    uint256 internal constant WINDOW_DEPOSIT = 10_000e6;
    uint256 internal constant WINDOW_MARGIN = 5_000e6;

    HyperCorePendingSafeExecutor internal _entry;
    HyperCorePendingSafeActionPreHook internal _hook;
    HyperCorePendingReader internal _pendingReader;
    PendingSafeLaggingCoreDepositWallet internal _laggingWallet;

    function setUp() public override {
        super.setUp();
        _pendingReader = new HyperCorePendingReader();
        _entry = new HyperCorePendingSafeExecutor();
        _hook = new HyperCorePendingSafeActionPreHook(address(_entry));

        // Alpha (this test) reaches Core's USDC through a wallet whose credit lags until `land()`.
        _laggingWallet = new PendingSafeLaggingCoreDepositWallet(address(_usdc), USDC_TOKEN);
        PrecompileLib.TokenInfo memory usdcInfo = PrecompileLib.TokenInfo({
            name: "USDC",
            spots: new uint64[](0),
            deployerTradingFeeShare: 0,
            deployer: address(0),
            evmContract: address(_laggingWallet),
            szDecimals: 8,
            weiDecimals: 8,
            evmExtraWeiDecimals: -2
        });
        _hyperCore.registerTokenInfo(USDC_TOKEN, usdcInfo);

        _grantMarket55();

        vm.startPrank(_atomist);
        _accessManager.grantRole(Roles.ALPHA_ROLE, address(_entry), 0);
        vm.stopPrank();
        _rewireExecuteHooks();

        // Activate the vault's Core account with a deposit that lands at once, then move margin to perp.
        _coreDeposit(ACTIVATION_DEPOSIT);
        _laggingWallet.land();
        _passWindow();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "activation settled");

        _vault.execute(_margin(50_000e6));
        _settle(2);
        _passWindow();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "margin settled");

        // Fixed mark price, explicit fee, short 1000 HYPE.
        CoreSimulatorLib.forcePerpLeverage(address(_vault), HYPE_PERP, 10);
        CoreSimulatorLib.setMarkPx(HYPE_PERP, HYPE_MARK_PX);
        CoreSimulatorLib.setOraclePx(HYPE_PERP, HYPE_MARK_PX);
        CoreSimulatorLib.setPerpMakerFee(MAKER_FEE);
        _vault.execute(_order(false, LIMIT_PX_SELL, SZ_OPEN, false, CLOID_1));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), -100_000, "setup: short 1000 HYPE");
        vm.roll(block.number + 1);
    }

    // ------------------------------------------------------------------
    // 1. the ticket scenario: reduce in the deposit window, close in the margin window
    // ------------------------------------------------------------------

    function testTopUpInTwoWindowsReducesThenClosesShort() public {
        // window 1: a deposit whose Core credit lags
        _coreDeposit(WINDOW_DEPOSIT);
        assertTrue(_isPendingLive(), "window 1 open");
        uint64 spotBeforeReduction = _spotTotal();
        assertLt(
            uint256(spotBeforeReduction),
            _expectedBalance(),
            "the credit has not landed: spot is below the record"
        );

        // Alpha reduces the short by 400 HYPE through the entry contract
        _entry.execute(address(_vault), _order(true, LIMIT_PX_BUY, SZ_PART, true, CLOID_2));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), -60_000, "window 1: short reduced from 1000 to 600 HYPE");
        assertEq(_spotTotal(), spotBeforeReduction, "the reduction left the Core spot USDC balance untouched");
        assertLt(uint256(_spotTotal()), _expectedBalance(), "spot stays below the record threshold after the fill");
        assertTrue(_isPendingLive(), "window 1 still open after the reduction");

        // the window passes but the credit has not landed: still pending
        _passWindow();
        assertTrue(_isPendingLive(), "the late credit keeps the window open past its seconds");
        _laggingWallet.land();
        assertFalse(_isPendingLive(), "the credit settles the record");
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "record latched and cleared");

        // window 2: margin top-up (Alpha directly, outside any window)
        _vault.execute(_margin(WINDOW_MARGIN));
        assertTrue(_isPendingLive(), "window 2 open");

        // Alpha closes the remaining 600 HYPE through the entry contract
        _entry.execute(address(_vault), _order(true, LIMIT_PX_BUY, SZ_REST, true, CLOID_3));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), 0, "window 2: short closed");

        _passWindow();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "window 2 settled");
        assertFalse(_isPendingLive(), "no pending state after the second window");
    }

    /// @notice C-019 (IL-9778 round 2): a reduce-only close with a realized profit, after the closing fee, of at least
    ///         the in-transit deposit settles on the perp balance only. The spot USDC balance that
    ///         `HyperCorePendingLib.isEffectObserved` reads does not move, so the record keeps waiting for the real
    ///         credit even after the window seconds and the L1 block have passed.
    /// @dev Pins the simulator model, which matches the mainnet measurement of 2026-12-03 for the `default` account
    ///      mode (separate spot and perp balances). It does not pin unified or portfolio account mode (one USDC
    ///      balance, IL-9862) nor HIP-3 and isolated margin (cycle IL-9779). The simulator values an OPEN short wrongly
    ///      after a mark move (case a), so the perp balance is read only while the mark equals the entry price (no
    ///      unrealized result) and after the position is fully closed.
    function testProfitableReductionInDepositWindowLeavesSpotUsdcAndRecordUntouched() public {
        _coreDeposit(WINDOW_DEPOSIT);
        uint64 pendingUntil = _pendingUntil();
        assertTrue(_isPendingLive(), "the deposit window is open");
        uint256 expectedBalance = _expectedBalance();
        uint64 spotBefore = _spotTotal();
        assertLt(uint256(spotBefore), expectedBalance, "the credit has not landed: spot is below the record");
        assertEq(
            expectedBalance - uint256(spotBefore),
            WINDOW_DEPOSIT * 100,
            "the record waits for exactly the deposit"
        );

        // perp balance while the mark equals the entry price: no unrealized result, the simulator values it exactly
        int64 perpBefore = PrecompileLib.accountMarginSummary(0, address(_vault)).accountValue;

        // the price falls so that closing the whole short realizes a profit (after the closing fee) >= the deposit
        uint64 closePx = 280_000;
        uint256 lots = uint256(SZ_OPEN) / 1e6;
        uint256 grossProfit = lots * (uint256(HYPE_MARK_PX) - uint256(closePx));
        uint256 closeFee = (lots * uint256(closePx) * uint256(MAKER_FEE)) / 1e6;
        uint256 netProfit = grossProfit - closeFee;
        assertGe(netProfit, WINDOW_DEPOSIT, "the realized profit after the closing fee covers the in-transit deposit");
        CoreSimulatorLib.setMarkPx(HYPE_PERP, closePx);
        CoreSimulatorLib.setOraclePx(HYPE_PERP, closePx);

        _entry.execute(address(_vault), _order(true, LIMIT_PX_BUY, SZ_OPEN, true, CLOID_2));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), 0, "the whole short is closed inside the window");

        int64 perpAfter = PrecompileLib.accountMarginSummary(0, address(_vault)).accountValue;
        assertEq(uint256(uint64(perpAfter - perpBefore)), netProfit, "the net profit went to the perp balance");
        assertEq(_spotTotal(), spotBefore, "the profit did not reach the Core spot USDC balance");
        assertLt(uint256(_spotTotal()), expectedBalance, "spot is still below the record threshold");

        // window seconds and the L1 block pass: only the credit settles the record
        _passWindow();
        assertTrue(_isPendingLive(), "the record still waits for the credit after the window");
        assertEq(_pendingUntil(), pendingUntil, "the record was not replaced");

        _usdc.mint(_secondUser, 1_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();

        _laggingWallet.land();
        assertFalse(_isPendingLive(), "the real credit settles the record");
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "record latched and cleared");
    }

    // ------------------------------------------------------------------
    // 2. what the window refuses
    // ------------------------------------------------------------------

    function testWindowRejectsOpenIncreaseTransfersAndUserFlows() public {
        _coreDeposit(WINDOW_DEPOSIT);
        uint64 pendingUntil = _pendingUntil();
        assertTrue(_isPendingLive(), "window open");
        bytes memory pendingErr = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            pendingUntil
        );

        // opening and increasing orders through the entry contract: the order fuse's own pending guard
        vm.expectRevert(pendingErr);
        _entry.execute(address(_vault), _order(true, LIMIT_PX_BUY, SZ_PART, false, CLOID_2));
        vm.expectRevert(pendingErr);
        _entry.execute(address(_vault), _order(false, LIMIT_PX_SELL, SZ_PART, false, CLOID_2));

        // reduce-only on the position's side (a sell against the short)
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreOrderFuse.HyperCoreOrderFusePendingReductionWrongSide.selector,
                HYPE_PERP,
                int64(-100_000),
                false
            )
        );
        _entry.execute(address(_vault), _order(false, LIMIT_PX_SELL, SZ_PART, true, CLOID_2));

        // transfers and builder fee are not pending-safe: refused by the entry contract with the fuse and selector
        _expectNotAllowed(address(_depositFuse), HyperCoreDepositFuse.enter.selector, _deposit(1_000e6));
        _expectNotAllowed(address(_marginFuse), HyperCoreMarginFuse.enter.selector, _margin(1_000e6));
        _expectNotAllowed(address(_sendFuse), HyperCoreSendFuse.enterSendAsset.selector, _sendAsset());
        _expectNotAllowed(address(_builderFeeFuse), HyperCoreBuilderFeeFuse.enter.selector, _builderFee());

        // Alpha straight to the vault: the hook refuses everything, even a reduce-only order and a cancel
        vm.expectRevert(pendingErr);
        _vault.execute(_order(true, LIMIT_PX_BUY, SZ_PART, true, CLOID_2));
        vm.expectRevert(pendingErr);
        _vault.execute(_cancelByOid(1));
        vm.prank(_atomist);
        vm.expectRevert(pendingErr);
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));

        // users: deposit and withdraw wait for the credit
        _usdc.mint(_secondUser, 1_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectRevert(pendingErr);
        _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();
        vm.prank(_user);
        vm.expectRevert(pendingErr);
        _vault.withdraw(1_000e6, _user, _user);
        vm.prank(_user);
        vm.expectRevert(pendingErr);
        _vault.redeem(1_000e6, _user, _user);

        // the cancel passes through the entry contract
        vm.expectEmit(false, false, false, true, address(_vault));
        emit HyperCoreCancelFuse.HyperCoreCancelFuseCancelByOid(address(_cancelFuse), HYPE_PERP, 1);
        _entry.execute(address(_vault), _cancelByOid(1));

        // a legal reduction passes, and once the position is flat a reduce-only order has no position to reduce
        _entry.execute(address(_vault), _order(true, LIMIT_PX_BUY, SZ_OPEN, true, CLOID_2));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), 0, "the short is closed inside the window");
        vm.roll(block.number + 1);
        assertTrue(_isPendingLive(), "still pending: the credit has not landed");

        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreOrderFuse.HyperCoreOrderFusePendingReductionNoPosition.selector, HYPE_PERP)
        );
        _entry.execute(address(_vault), _order(true, LIMIT_PX_BUY, SZ_PART, true, CLOID_3));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreOrderFuse.HyperCoreOrderFusePendingReductionNoPosition.selector, HYPE_PERP)
        );
        _entry.execute(address(_vault), _order(false, LIMIT_PX_SELL, SZ_PART, true, CLOID_3));
    }

    // ------------------------------------------------------------------
    // 3. value after the window
    // ------------------------------------------------------------------

    function testValueAfterWindowEqualsCoreAccountMinusOrderFee() public {
        _coreDeposit(WINDOW_DEPOSIT);
        // the credit lands inside the 2 s window: the record stays pending until the window passes
        _laggingWallet.land();
        assertTrue(_isPendingLive(), "window 1 open although the credit landed");

        uint256 valueBefore = _coreAccountValueUsd6();
        _entry.execute(address(_vault), _order(true, LIMIT_PX_BUY, SZ_OPEN, true, CLOID_2));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), 0, "the short is closed inside the window");
        uint256 valueAfterClose = _coreAccountValueUsd6();
        assertLt(valueAfterClose, valueBefore, "the close cost an order fee");
        uint256 fee = valueBefore - valueAfterClose;
        assertEq(fee, 80e6, "1000 HYPE at 40 USD and 20 bps is an 80 USD fee");
        assertEq(fee, _expectedFeeUsd6(SZ_OPEN), "the fee is the simulator's maker fee on the closed size");

        // the window passes: first the value stays as the cache says, then the first deposit settles and prices live
        _passWindow();
        assertFalse(_isPendingLive(), "window settled");

        // independent NAV inputs, read before the deposit: the frozen stored NAV and the live Core account value
        uint256 supplyBefore = _vault.totalSupply();
        uint256 frozenNav = _vault.totalAssets();
        uint256 liveNav = frozenNav - _vault.totalAssetsInMarket(MARKET_ID) + _coreAccountValueUsd6();
        uint256 offsetScale = 10 ** (uint256(_vault.decimals()) - uint256(_usdc.decimals()));
        uint256 expectedLiveShares = (1_000e6 * (supplyBefore + offsetScale)) / (liveNav + 1);
        uint256 frozenShares = (1_000e6 * (supplyBefore + offsetScale)) / (frozenNav + 1);
        assertEq(frozenNav - liveNav, fee, "the frozen NAV overstates the live NAV by exactly the order fee");
        assertTrue(expectedLiveShares > frozenShares, "the live price differs from the frozen-cache price");

        _usdc.mint(_secondUser, 1_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1_000e6);
        uint256 minted = _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();
        assertFalse(_isPending(), "the first deposit latched the settled record");
        assertEq(minted, _vault.balanceOf(_secondUser), "the returned shares are the whole balance");
        assertEq(minted, expectedLiveShares, "the first post-window deposit is priced on the live NAV, fee included");
        assertTrue(minted != frozenShares, "the deposit was not priced on the frozen cache");

        uint256 marketValue = _vault.totalAssetsInMarket(MARKET_ID);
        assertApproxEqAbs(marketValue, _coreAccountValueUsd6(), 1, "market 55 equals the Core account value");
        assertApproxEqAbs(
            marketValue,
            valueBefore - fee,
            1,
            "market 55 equals the value before the close minus the fee"
        );
    }

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------

    function _rewireExecuteHooks() internal {
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = PlasmaVault.execute.selector;
        selectors[1] = PlasmaVault.updateMarketsBalances.selector;
        address[] memory implementations = new address[](2);
        implementations[0] = address(_hook);
        implementations[1] = address(_hook);
        bytes32[][] memory substrates = new bytes32[][](2);
        substrates[0] = new bytes32[](0);
        substrates[1] = new bytes32[](0);
        vm.prank(_atomist);
        PlasmaVaultGovernance(address(_vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _grantMarket55() internal {
        bytes32[] memory substrates = new bytes32[](9);
        substrates[0] = HyperCoreSubstrateLib.encodeSpotToken(USDC_TOKEN, address(_usdc));
        substrates[1] = HyperCoreSubstrateLib.encodePerpMarket(HYPE_PERP, 1_000_000e6, false);
        substrates[2] = HyperCoreSubstrateLib.encodeDestination(HyperCoreLib.systemAddress(USDC_TOKEN));
        substrates[3] = HyperCoreSubstrateLib.encodeDestination(address(_vault));
        substrates[4] = HyperCoreSubstrateLib.encodeBuilder(_builder, 100);
        substrates[5] = HyperCoreSubstrateLib.encodeSendCap(USDC_TOKEN, type(uint128).max);
        substrates[6] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, 2);
        substrates[7] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxUsdClassTransferUsd6,
            1_000_000e6
        );
        substrates[8] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxNavJumpBps,
            type(uint64).max
        );
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(
            MARKET_ID,
            NavJumpFloorFixture.withFloor(substrates)
        );
    }

    function _expectNotAllowed(address fuse_, bytes4 selector_, FuseAction[] memory actions_) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                fuse_,
                selector_
            )
        );
        _entry.execute(address(_vault), actions_);
    }

    function _coreDeposit(uint256 amount_) internal {
        _vault.execute(_deposit(amount_));
    }

    function _deposit(uint256 amount_) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_depositFuse),
                abi.encodeWithSelector(
                    HyperCoreDepositFuse.enter.selector,
                    HyperCoreDepositFuseEnterData({tokenIndex: USDC_TOKEN, amount: amount_})
                )
            );
    }

    function _margin(uint256 usd6_) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_marginFuse),
                abi.encodeWithSelector(
                    HyperCoreMarginFuse.enter.selector,
                    HyperCoreMarginFuseEnterData({usd6: uint64(usd6_), toPerp: true})
                )
            );
    }

    function _sendAsset() internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_sendFuse),
                abi.encodeWithSelector(
                    HyperCoreSendFuse.enterSendAsset.selector,
                    HyperCoreSendFuseSendAssetData({
                        destination: address(_vault),
                        sourceDex: 0,
                        destinationDex: 0,
                        tokenIndex: USDC_TOKEN,
                        amountWei: 1e8
                    })
                )
            );
    }

    function _builderFee() internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_builderFeeFuse),
                abi.encodeWithSelector(
                    HyperCoreBuilderFeeFuse.enter.selector,
                    HyperCoreBuilderFeeFuseEnterData({builder: _builder, maxFeeRateDecibps: 100})
                )
            );
    }

    function _cancelByOid(uint64 oid_) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_cancelFuse),
                abi.encodeWithSelector(
                    HyperCoreCancelFuse.enterCancelByOid.selector,
                    HyperCoreCancelFuseCancelByOidData({asset: HYPE_PERP, oid: oid_})
                )
            );
    }

    function _order(
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint128 cloid_
    ) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_orderFuse),
                abi.encodeWithSelector(
                    HyperCoreOrderFuse.enter.selector,
                    HyperCoreOrderFuseEnterData({
                        asset: HYPE_PERP,
                        isBuy: isBuy_,
                        limitPx: limitPx_,
                        sz: sz_,
                        reduceOnly: reduceOnly_,
                        tif: HyperCoreLib.TIF_IOC,
                        cloid: cloid_
                    })
                )
            );
    }

    function _one(address fuse_, bytes memory data_) internal pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(fuse_, data_);
    }

    function _szi() internal view returns (int64) {
        return HyperCoreLib.position(address(_vault), HYPE_PERP).szi;
    }

    /// @dev Core account value in USDC (6 decimals): spot USDC (8 Core decimals) plus perp account value.
    function _coreAccountValueUsd6() internal view returns (uint256) {
        uint256 spot = uint256(HyperCoreLib.spotBalance(address(_vault), USDC_TOKEN).total) / 100;
        int64 perp = PrecompileLib.accountMarginSummary(0, address(_vault)).accountValue;
        return spot + uint256(uint64(perp));
    }

    /// @dev The simulator's fee: `lots * markPx * perpMakerFee / 1e6`, with the order size converted from the 1e8
    ///      order scale to position lots (HYPE has szDecimals 2, one lot is 1e6 in the order scale).
    function _expectedFeeUsd6(uint64 sz_) internal pure returns (uint256) {
        return ((uint256(sz_) / 1e6) * uint256(HYPE_MARK_PX) * uint256(MAKER_FEE)) / 1e6;
    }

    function _spotTotal() internal view returns (uint64) {
        return HyperCoreLib.spotBalance(address(_vault), USDC_TOKEN).total;
    }

    function _expectedBalance() internal view returns (uint256) {
        ReadResult memory r = _vault.read(
            address(_pendingReader),
            abi.encodeCall(HyperCorePendingReader.pendingState, ())
        );
        return abi.decode(r.data, (HyperCorePendingReader.PendingStateResult)).state.expectedBalance;
    }

    function _passWindow() internal {
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
    }

    function _pendingUntil() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(_vault), PENDING_SLOT)));
    }

    function _isPendingLive() internal view returns (bool) {
        ReadResult memory r = _vault.read(
            address(_pendingReader),
            abi.encodeCall(HyperCorePendingReader.isActionPending, ())
        );
        return abi.decode(r.data, (bool));
    }
}

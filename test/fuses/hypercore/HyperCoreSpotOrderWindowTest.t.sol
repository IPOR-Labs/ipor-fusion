// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {HyperCoreSpotFlowTestBase} from "./HyperCoreSpotFlowTestBase.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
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
import {HyperCoreSpotOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCorePendingReader} from "../../../contracts/fuses/hypercore/HyperCorePendingReader.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreSpotSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {HyperCore} from "./simulation/HyperCore.sol";
import {PrecompileLib} from "./simulation/src/PrecompileLib.sol";

/// @dev Local copy of the CoreDepositWallet test double of `HyperCorePendingSafeReductionFlowTest`: `depositFor`
///      pulls the USDC on the EVM side at once, but Core credits the recipient only when the test calls `land()`.
contract SpotWindowLaggingCoreDepositWallet {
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

/// @notice IL-9771: the rules of the window that a spot order opens (and of the deposit window around it) on the
///         offline HyperCore simulator, driven through the pending-safe entry contract and hooks of PR #86.
/// @dev Facts the tests rely on (read from the code, proven below):
///      - a spot order opens a Transfer-class record that settles by time alone (`window` seconds and a later Core
///        block); the spot fuse carries no `isHyperCorePendingSafe` marker, so the entry contract refuses it and the
///        hook refuses every direct `execute` of it;
///      - `CoreSimulatorLib.nextBlock()` advances one block and one second, so with the default window of 2 s exactly
///        one `nextBlock()` after the order still leaves the record open;
///      - refused actions are proven not to reach Core by the record words, the stored market value and the Core
///        balances and position being unchanged after the next simulator block.
contract HyperCoreSpotOrderWindowTest is HyperCoreSpotFlowTestBase {
    uint256 internal constant CORE_FUNDING = 20_000e6;
    uint64 internal constant BUY_SZ = 100_5e7;
    uint64 internal constant BUY_LIMIT = 40_10e6;
    uint64 internal constant SELL_LIMIT = 39_90e6;
    uint64 internal constant LIMIT_PX_BUY = 45e8;
    uint64 internal constant LIMIT_PX_SELL = 35e8;
    /// @dev Perp short of 10 HYPE (1000 lots at szDecimals 2), reduced by 4 HYPE.
    uint64 internal constant SZ_SHORT = 10e8;
    uint64 internal constant SZ_REDUCE = 4e8;
    uint256 internal constant PERP_MARGIN = 5_000e6;
    uint256 internal constant WINDOW_DEPOSIT = 10_000e6;
    uint256 internal constant RECORD_WORDS = 12;
    uint256 internal constant NONCE_SLOT_OFFSET = 5;

    HyperCorePendingReader internal _pendingReader;
    SpotWindowLaggingCoreDepositWallet internal _laggingWallet;

    function setUp() public override {
        super.setUp();
        _pendingReader = new HyperCorePendingReader();
        _coreDeposit(CORE_FUNDING);
    }

    // ------------------------------------------------------------------
    // 1. everything is refused in the spot window
    // ------------------------------------------------------------------

    function testSpotWindowRefusesEveryOtherActionAndNothingReachesCore() public {
        _sendSpotOrder(true, BUY_LIMIT, BUY_SZ);
        assertTrue(_isPendingLive(), "the spot window is open");
        uint64 until = _pendingUntil();
        bytes memory pendingErr = abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, until);
        bytes32 recordBefore = _recordHash();
        uint256 valueBefore = _marketValueUsd6();
        uint256 hypeBefore = _hypeWei();
        uint256 usdcBefore = _usdcWei();

        // straight to the vault: the hook refuses every action of the batch, whatever the fuse
        _expectDirectRefused(pendingErr, _deposit(1_000e6));
        _expectDirectRefused(pendingErr, _margin(1_000e6));
        _expectDirectRefused(pendingErr, _sendAsset());
        _expectDirectRefused(pendingErr, _builderFee());
        _expectDirectRefused(pendingErr, _perpOrder(true, LIMIT_PX_BUY, SZ_REDUCE, false, CLOID_2));
        _expectDirectRefused(pendingErr, _perpOrder(false, LIMIT_PX_SELL, SZ_REDUCE, false, CLOID_2));
        _expectDirectRefused(pendingErr, _perpOrder(true, LIMIT_PX_BUY, SZ_REDUCE, true, CLOID_2));
        _expectDirectRefused(pendingErr, _cancelByOid(1));
        _expectDirectRefused(pendingErr, _spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid));
        _expectDirectRefused(pendingErr, _spotOrder(false, SELL_LIMIT, BUY_SZ, _nextCloid));

        // through the entry contract: no marker, no execution
        _expectNotAllowed(0, address(_depositFuse), HyperCoreDepositFuse.enter.selector, _deposit(1_000e6));
        _expectNotAllowed(0, address(_marginFuse), HyperCoreMarginFuse.enter.selector, _margin(1_000e6));
        _expectNotAllowed(0, address(_sendFuse), HyperCoreSendFuse.enterSendAsset.selector, _sendAsset());
        _expectNotAllowed(0, address(_builderFeeFuse), HyperCoreBuilderFeeFuse.enter.selector, _builderFee());
        _expectNotAllowed(
            0,
            address(_spotFuse),
            HyperCoreSpotOrderFuse.enter.selector,
            _spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid)
        );
        _expectNotAllowed(
            0,
            address(_spotFuse),
            HyperCoreSpotOrderFuse.enter.selector,
            _spotOrder(false, SELL_LIMIT, BUY_SZ, _nextCloid)
        );

        // an opening perp order is marked pending-safe (the fuse allows reduce-only orders), so the entry contract
        // forwards it and the order fuse refuses it itself
        vm.expectRevert(pendingErr);
        _entry.execute(address(_vault), _perpOrder(true, LIMIT_PX_BUY, SZ_REDUCE, false, CLOID_2));
        vm.expectRevert(pendingErr);
        _entry.execute(address(_vault), _perpOrder(false, LIMIT_PX_SELL, SZ_REDUCE, false, CLOID_2));

        // a batch with one action without the marker is refused as a whole, with the index of that action
        _expectNotAllowed(
            1,
            address(_spotFuse),
            HyperCoreSpotOrderFuse.enter.selector,
            _concat(_cancelByOid(1), _spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid))
        );

        // users and the public refresh wait for the window
        _usdc.mint(_secondUser, 2_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 2_000e6);
        vm.expectRevert(pendingErr);
        _vault.deposit(1_000e6, _secondUser);
        vm.expectRevert(pendingErr);
        _vault.mint(1_000e18, _secondUser);
        vm.stopPrank();
        vm.prank(_user);
        vm.expectRevert(pendingErr);
        _vault.withdraw(1_000e6, _user, _user);
        vm.prank(_user);
        vm.expectRevert(pendingErr);
        _vault.redeem(1_000e18, _user, _user);
        vm.prank(_atomist);
        vm.expectRevert(pendingErr);
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));

        // nothing was recorded, nothing was queued for Core
        assertEq(_recordHash(), recordBefore, "no new record and no change of the open one");
        assertEq(_pendingUntil(), until, "the window end is untouched");
        assertEq(_marketValueUsd6(), valueBefore, "the stored market value is untouched");
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), hypeBefore, "no refused action reached Core: HYPE");
        assertEq(_usdcWei(), usdcBefore, "no refused action reached Core: USDC");
        assertEq(_szi(), 0, "no refused action reached Core: no perp position");
    }

    // ------------------------------------------------------------------
    // 2. rules of PR #86 (K12) still hold in the spot window
    // ------------------------------------------------------------------

    function testReduceOnlyPerpOrderAndCancelPassThroughEntryInSpotWindow() public {
        _openShort();
        assertEq(_szi(), -1_000, "setup: short 10 HYPE");

        _vault.execute(_spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid++));

        // same Core block as the spot order: the shared one-order-per-block counter refuses the perp order
        vm.expectRevert(
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderRateLimited.selector, uint64(block.number))
        );
        _entry.execute(address(_vault), _perpOrder(true, LIMIT_PX_BUY, SZ_REDUCE, true, CLOID_2));
        assertEq(_szi(), -1_000, "the refused perp order left the position");

        // next Core block: the spot order is executed and its window is open
        CoreSimulatorLib.nextBlock();
        assertTrue(_isPendingLive(), "the spot window is open");
        assertEq(_hypeWei(), _buyNetHypeWei(BUY_SZ), "the spot order was executed");

        // a batch with a spot order next to a reduce-only order is refused as a whole, index of the spot action
        _expectNotAllowed(
            1,
            address(_spotFuse),
            HyperCoreSpotOrderFuse.enter.selector,
            _concat(
                _perpOrder(true, LIMIT_PX_BUY, SZ_REDUCE, true, CLOID_2),
                _spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid)
            )
        );

        // the cancel passes
        vm.expectEmit(false, false, false, true, address(_vault));
        emit HyperCoreCancelFuse.HyperCoreCancelFuseCancelByOid(address(_cancelFuse), HYPE_PERP, 1);
        _entry.execute(address(_vault), _cancelByOid(1));

        // the reduce-only order passes (a buy against the short) and is executed in the next Core block
        vm.expectEmit(false, false, false, true, address(_vault));
        emit HyperCoreOrderFuse.HyperCoreOrderFuseEnter(
            address(_orderFuse),
            HYPE_PERP,
            true,
            LIMIT_PX_BUY,
            SZ_REDUCE,
            true,
            HyperCoreLib.TIF_IOC,
            CLOID_2
        );
        _entry.execute(address(_vault), _perpOrder(true, LIMIT_PX_BUY, SZ_REDUCE, true, CLOID_2));
        assertEq(_szi(), -1_000, "the reduction is queued, not yet executed");
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), -600, "the short was reduced from 10 to 6 HYPE");
    }

    // ------------------------------------------------------------------
    // 3. spot order in the deposit window
    // ------------------------------------------------------------------

    function testSpotOrderInDepositWindowIsRefusedByHookAndEntry() public {
        _useLaggingWallet();
        _vault.execute(_deposit(WINDOW_DEPOSIT));
        assertTrue(_isPendingLive(), "the deposit window is open");
        uint64 until = _pendingUntil();
        bytes memory pendingErr = abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, until);
        bytes32 recordBefore = _recordHash();
        uint256 usdcBefore = _usdcWei();

        _expectDirectRefused(pendingErr, _spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid));
        _expectDirectRefused(pendingErr, _spotOrder(false, SELL_LIMIT, BUY_SZ, _nextCloid));
        _expectNotAllowed(
            0,
            address(_spotFuse),
            HyperCoreSpotOrderFuse.enter.selector,
            _spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid)
        );
        _expectNotAllowed(
            0,
            address(_spotFuse),
            HyperCoreSpotOrderFuse.enter.selector,
            _spotOrder(false, SELL_LIMIT, BUY_SZ, _nextCloid)
        );

        assertEq(_recordHash(), recordBefore, "the deposit record is untouched");
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), 0, "no spot order reached Core");
        assertEq(_usdcWei(), usdcBefore, "the deposit credit has not landed and no order moved USDC");

        // once the credit has landed and the record is closed the same order goes through
        _laggingWallet.land();
        _settleWindow();
        _sendSpotOrder(true, BUY_LIMIT, BUY_SZ);
        assertEq(_hypeWei(), _buyNetHypeWei(BUY_SZ), "the order after the window reached Core");
    }

    // ------------------------------------------------------------------
    // 4. shared one-order-per-Core-block counter
    // ------------------------------------------------------------------

    function testSpotOrderInSameCoreBlockAsPerpOrderIsRateLimited() public {
        _prepareMargin();
        _vault.execute(_perpOrder(false, LIMIT_PX_SELL, SZ_SHORT, false, CLOID_1));

        vm.expectRevert(
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreOrderRateLimited.selector, uint64(block.number))
        );
        _vault.execute(_spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid));
        assertFalse(_isPending(), "the refused spot order opened no record");

        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), -1_000, "the perp order was executed");
        assertEq(_hypeWei(), 0, "the refused spot order did not reach Core");

        // the next Core block is free again
        _sendSpotOrder(true, BUY_LIMIT, BUY_SZ);
        assertTrue(_isPending(), "the spot order opened its record");
        assertEq(_hypeWei(), _buyNetHypeWei(BUY_SZ), "the spot order reached Core");
    }

    function testSecondSpotOrderInSameCoreBlockIsRefusedByPendingGuard() public {
        // a spot order followed in the same Core block by another one: the first opens a record, so the
        // second one is refused by the pending guard, which runs before the counter
        _vault.execute(_spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid++));
        uint64 until = _pendingUntil();
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, until));
        _vault.execute(_spotOrder(false, SELL_LIMIT, BUY_SZ, _nextCloid));
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), _buyNetHypeWei(BUY_SZ), "only the first order reached Core");
    }

    // ------------------------------------------------------------------
    // 5. window length from the substrate
    // ------------------------------------------------------------------

    function testRecordSettlesOnlyAfterWindowSecondsFromSubstrate() public {
        uint32 window = 10;
        _grantSpotSubstratesWindow(window);
        uint256 t0 = block.timestamp;
        uint256 b0 = block.number;
        _vault.execute(_spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid++));
        assertEq(_pendingUntil(), t0 + window, "the window end is the order time plus the substrate window");

        vm.roll(b0 + 1);
        vm.warp(t0 + window - 1);
        assertTrue(_isPendingLive(), "one second before the end: pending");
        vm.expectRevert(
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, uint64(t0 + window))
        );
        vm.prank(_atomist);
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));

        vm.warp(t0 + window);
        assertFalse(_isPendingLive(), "at the end of the window and a later Core block: settled");
    }

    function testRecordWaitsForNextCoreBlockAfterWindowSeconds() public {
        uint256 t0 = block.timestamp;
        uint256 b0 = block.number;
        _vault.execute(_spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid++));
        assertEq(_pendingUntil(), t0 + SPOT_WINDOW, "default window of the fixture");

        vm.warp(t0 + SPOT_WINDOW + 5);
        assertTrue(_isPendingLive(), "the seconds passed but no later Core block yet: pending");
        vm.expectRevert(
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, uint64(t0 + SPOT_WINDOW))
        );
        vm.prank(_atomist);
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));

        vm.roll(b0 + 1);
        assertFalse(_isPendingLive(), "a later Core block: settled");
    }

    // ------------------------------------------------------------------
    // 6. first hook after the window closes the record and the deposit is priced live
    // ------------------------------------------------------------------

    function testFirstHookAfterWindowClosesRecordAndDepositIsPricedLive() public {
        uint256 valueBeforeOrder = _marketValueUsd6();
        _sendSpotOrder(true, BUY_LIMIT, BUY_SZ);
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        assertTrue(_isPending(), "the record is still stored: no hook has run since the window passed");
        assertFalse(_isPendingLive(), "the window has passed");
        assertEq(_marketValueUsd6(), valueBeforeOrder, "the stored value is still the value before the order");

        // independent NAV inputs: the stored NAV and the live Core value computed from the simulator balances
        uint256 supplyBefore = _vault.totalSupply();
        uint256 frozenNav = _vault.totalAssets();
        uint256 liveNav = frozenNav - _marketValueUsd6() + _expectedValueUsd6();
        uint256 offsetScale = 10 ** (uint256(_vault.decimals()) - uint256(_usdc.decimals()));
        uint256 expectedLiveShares = (1_000e6 * (supplyBefore + offsetScale)) / (liveNav + 1);
        uint256 frozenShares = (1_000e6 * (supplyBefore + offsetScale)) / (frozenNav + 1);
        assertTrue(expectedLiveShares != frozenShares, "the live price differs from the stored price");

        _usdc.mint(_secondUser, 1_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectEmit(false, false, false, true, address(_vault));
        emit HyperCorePendingLib.HyperCoreActionSettled(_nonce());
        uint256 minted = _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();

        assertFalse(_isPending(), "the first hook closed the record");
        assertEq(minted, expectedLiveShares, "the deposit is priced on the live value");
        assertEq(_marketValueUsd6(), _expectedValueUsd6(), "market 55 equals the simulator balances");
    }

    // ------------------------------------------------------------------
    // 7. ticket scenario: spot sell, window passes, deposit with a late credit
    // ------------------------------------------------------------------

    function testSellThenDepositWithLateCreditSettlesOnlyWithOwnCredit() public {
        _sendSpotOrder(true, BUY_LIMIT, BUY_SZ);
        _settleWindow();
        uint64 sellSz = uint64((_hypeWei() / HYPE_LOT) * HYPE_LOT);
        uint256 usdcBeforeSell = _usdcWei();
        _sendSpotOrder(false, SELL_LIMIT, sellSz);
        assertEq(_usdcWei() - usdcBeforeSell, _sellNetUsdcWei(sellSz), "the sell reached Core");
        _settleWindow();
        assertFalse(_isPendingLive(), "the sell window has passed");

        // the deposit credit lags
        _useLaggingWallet();
        uint256 usdcBeforeDeposit = _usdcWei();
        _vault.execute(_deposit(WINDOW_DEPOSIT));
        assertTrue(_isPendingLive(), "the deposit opens its own record");
        uint64 until = _pendingUntil();

        // the window seconds and a Core block pass, but the credit has not landed
        CoreSimulatorLib.nextBlock();
        vm.warp(until + 5);
        vm.roll(block.number + 1);
        CoreSimulatorLib.nextBlock();
        assertEq(_usdcWei(), usdcBeforeDeposit, "the credit has not landed");
        assertTrue(_isPendingLive(), "the deposit record waits for its own credit");
        assertEq(_pendingUntil(), until, "the record is the same one");
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, until));
        _vault.execute(_spotOrder(true, BUY_LIMIT, BUY_SZ, _nextCloid));

        // the credit lands: the record settles and the value is the Core balances
        _laggingWallet.land();
        assertEq(_usdcWei(), usdcBeforeDeposit + WINDOW_DEPOSIT * 100, "the credit is exactly the deposit");
        assertFalse(_isPendingLive(), "the credit settles the record");
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "record closed");
        assertEq(_marketValueUsd6(), _expectedValueUsd6(), "market 55 equals the simulator balances");
    }

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------

    function _expectDirectRefused(bytes memory err_, FuseAction[] memory actions_) internal {
        vm.expectRevert(err_);
        _vault.execute(actions_);
    }

    function _expectNotAllowed(uint256 index_, address fuse_, bytes4 selector_, FuseAction[] memory actions_) internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                index_,
                fuse_,
                selector_
            )
        );
        _entry.execute(address(_vault), actions_);
    }

    /// @dev Margin for the perp account and the leverage the simulator needs for a short.
    function _prepareMargin() internal {
        _vault.execute(_margin(PERP_MARGIN));
        _settleWindow();
        CoreSimulatorLib.forcePerpLeverage(address(_vault), HYPE_PERP, 10);
    }

    /// @dev Opens a short of 10 HYPE outside any window and runs the Core block.
    function _openShort() internal {
        _prepareMargin();
        _vault.execute(_perpOrder(false, LIMIT_PX_SELL, SZ_SHORT, false, CLOID_1));
        CoreSimulatorLib.nextBlock();
    }

    /// @dev Switches Core USDC to a deposit wallet whose credit lands only on `land()`.
    function _useLaggingWallet() internal {
        _laggingWallet = new SpotWindowLaggingCoreDepositWallet(address(_usdc), USDC_TOKEN);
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
    }

    /// @dev Local copy of `_grantSpotSubstrates` of the base with another spot window.
    function _grantSpotSubstratesWindow(uint32 window_) internal {
        bytes32[] memory substrates = new bytes32[](12);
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
        substrates[8] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.NavJumpFloorUsd6, 0);
        substrates[9] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_TOKEN, address(_whype));
        substrates[10] = HyperCoreSpotSubstrateLib.encodeSpotMarket(SPOT_MARKET, MAX_NOTIONAL_USD6, BAND_BPS, window_);
        substrates[11] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(HYPE_TOKEN, BALANCE_CAP_USD6);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(MARKET_ID, substrates);
    }

    function _recordHash() internal view returns (bytes32) {
        bytes memory words;
        for (uint256 i; i < RECORD_WORDS; ++i) {
            words = abi.encodePacked(words, vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + i)));
        }
        return keccak256(words);
    }

    /// @dev Nonce of the open record (`HyperCoreActionSettled` data), read from the vault storage.
    function _nonce() internal view returns (uint256) {
        return uint256(vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + NONCE_SLOT_OFFSET)));
    }

    function _isPendingLive() internal view returns (bool) {
        ReadResult memory r = _vault.read(
            address(_pendingReader),
            abi.encodeCall(HyperCorePendingReader.isActionPending, ())
        );
        return abi.decode(r.data, (bool));
    }

    function _szi() internal view returns (int64) {
        return HyperCoreLib.position(address(_vault), HYPE_PERP).szi;
    }

    function _concat(
        FuseAction[] memory first_,
        FuseAction[] memory second_
    ) internal pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](2);
        actions[0] = first_[0];
        actions[1] = second_[0];
    }

    function _one(address fuse_, bytes memory data_) internal pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(fuse_, data_);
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

    function _perpOrder(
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
}

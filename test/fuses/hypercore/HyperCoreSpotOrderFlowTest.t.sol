// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreSpotFlowTestBase} from "./HyperCoreSpotFlowTestBase.sol";
import {HyperCoreSpotOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreSpotOrderFuse.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";

/// @notice IL-9771: deposit, spot buy and spot sell of HYPE on the offline HyperCore simulator with the real
///         mark price feed, the capital flow hook and the pending-safe hook. After every step the stored market 55
///         value is compared with a number derived here from the simulator balances and the mark (no valuation code).
contract HyperCoreSpotOrderFlowTest is HyperCoreSpotFlowTestBase {
    uint256 internal constant CORE_FUNDING = 20_000e6;
    /// @dev The simulator charges 1 USDC (8 Core decimals) on the first credit of a new Core account.
    uint256 internal constant ACTIVATION_FEE_WEI = 1e8;
    /// @dev 100.5 HYPE in the 1e8 order scale (a multiple of the 0.01 HYPE lot).
    uint64 internal constant BUY_SZ = 100_5e7;
    /// @dev Limit prices inside the 1% band around the 40 USDC reference.
    uint64 internal constant BUY_LIMIT = 40_10e6;
    uint64 internal constant SELL_LIMIT = 39_90e6;

    function testDepositBuySellValueAfterEachStep() public {
        // user deposit, then funding of the Core account
        _usdc.mint(_secondUser, 50_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 50_000e6);
        _vault.deposit(50_000e6, _secondUser);
        vm.stopPrank();

        _coreDeposit(CORE_FUNDING);
        assertEq(
            _usdcWei(),
            CORE_FUNDING * 100 - ACTIVATION_FEE_WEI,
            "Core USDC after funding, net of the activation fee"
        );
        assertEq(_marketValueUsd6(), CORE_FUNDING - ACTIVATION_FEE_WEI / 100, "value after funding");
        assertEq(_marketValueUsd6(), _expectedValueUsd6(), "value equals the simulator balances");

        // buy
        uint256 valueBeforeBuy = _marketValueUsd6();
        uint256 usdcBeforeBuy = _usdcWei();
        _sendSpotOrder(true, BUY_LIMIT, BUY_SZ);
        assertTrue(_isPending(), "buy opens a record");
        assertEq(_marketValueUsd6(), valueBeforeBuy, "stored value before the refresh");
        _expectRefreshRefused();
        assertEq(_marketValueUsd6(), valueBeforeBuy, "inside the window the value is the value before the order");

        uint256 hypeAfterBuy = _buyNetHypeWei(BUY_SZ);
        assertEq(_hypeWei(), hypeAfterBuy, "HYPE credited net of the fee");
        assertEq(usdcBeforeBuy - _usdcWei(), _spotFillUsdcWei(BUY_SZ), "USDC debited at the spot price");

        _settleWindow();
        uint256 valueAfterBuy = _marketValueUsd6();
        assertEq(
            valueAfterBuy,
            (usdcBeforeBuy - _spotFillUsdcWei(BUY_SZ) + hypeAfterBuy * MARK_USD) / 100,
            "value after the buy, derived from the balances and the mark"
        );
        assertEq(valueAfterBuy, _expectedValueUsd6(), "value equals the simulator balances");

        // drop = fee (HYPE valued at the mark) + (fill price - mark) * size
        uint256 feeValueWei = (uint256(BUY_SZ) - hypeAfterBuy) * MARK_USD;
        uint256 priceDiffWei = _spotFillUsdcWei(BUY_SZ) - uint256(BUY_SZ) * MARK_USD;
        assertEq(feeValueWei, 281_400_000, "fee value in 1e-8 USDC");
        assertEq(priceDiffWei, 201_000_000, "price difference in 1e-8 USDC");
        assertEq(
            (valueBeforeBuy - valueAfterBuy) * 100,
            feeValueWei + priceDiffWei,
            "drop equals the fee plus the fill price difference"
        );
        uint256 notionalUsd6 = (uint256(BUY_SZ) * MARK_USD) / 100;
        assertLe(
            valueBeforeBuy - valueAfterBuy,
            (notionalUsd6 * BAND_BPS) / 10_000 + feeValueWei / 100,
            "drop within band times notional plus the fee"
        );

        // sell the HYPE rounded down to the lot; the dust stays
        uint64 sellSz = uint64((hypeAfterBuy / HYPE_LOT) * HYPE_LOT);
        assertEq(sellSz, 100_42e6, "100.42 HYPE");
        uint256 usdcBeforeSell = _usdcWei();
        uint256 hypeBeforeSell = _hypeWei();
        _sendSpotOrder(false, SELL_LIMIT, sellSz);
        _expectRefreshRefused();
        assertEq(_marketValueUsd6(), valueAfterBuy, "inside the window the value is the value before the order");

        assertEq(_hypeWei(), hypeBeforeSell - sellSz, "HYPE debited by the sold size");
        assertEq(_usdcWei() - usdcBeforeSell, _sellNetUsdcWei(sellSz), "USDC credited net of the fee");

        _settleWindow();
        uint256 dust = hypeAfterBuy - sellSz;
        assertEq(_hypeWei(), dust, "dust below the lot remains");
        assertLt(dust, HYPE_LOT, "dust is below the lot");
        assertEq(
            _marketValueUsd6(),
            (usdcBeforeSell + _sellNetUsdcWei(sellSz) + dust * MARK_USD) / 100,
            "value after the sell, derived from the balances and the mark"
        );
        assertEq(_marketValueUsd6(), _expectedValueUsd6(), "value equals the simulator balances");
    }

    /// @dev A refresh inside the window is refused by the pending hook with the end of the window as data, so the
    ///      stored market value cannot move while Core balances already changed.
    function _expectRefreshRefused() internal {
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, _pendingUntil()));
        _refreshAndTotalAssets();
    }

    function testSellOfFullBalanceWithDustRevertsOnLot() public {
        _coreDeposit(CORE_FUNDING);
        _sendSpotOrder(true, BUY_LIMIT, BUY_SZ);
        _settleWindow();

        uint64 fullBalance = uint64(_hypeWei());
        assertGt(fullBalance % HYPE_LOT, 0, "the balance carries dust below the lot");

        uint256 usdcBefore = _usdcWei();
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreSpotOrderFuse.HyperCoreSpotOrderFuseInvalidLot.selector,
                fullBalance,
                HYPE_LOT
            )
        );
        _vault.execute(_spotOrder(false, SELL_LIMIT, fullBalance, _nextCloid++));
        assertFalse(_isPending(), "a refused order opens no record");
        CoreSimulatorLib.nextBlock();
        assertEq(_hypeWei(), fullBalance, "no order reached Core: HYPE");
        assertEq(_usdcWei(), usdcBefore, "no order reached Core: USDC");

        // the rounded-down size passes
        _sendSpotOrder(false, SELL_LIMIT, uint64((uint256(fullBalance) / HYPE_LOT) * HYPE_LOT));
        _settleWindow();
        assertLt(_hypeWei(), HYPE_LOT, "only dust is left");
        assertEq(_marketValueUsd6(), _expectedValueUsd6(), "value equals the simulator balances");
    }
}

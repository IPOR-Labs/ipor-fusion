// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {
    HyperCoreSendFuse,
    HyperCoreSendFuseSendAssetData
} from "../../../../contracts/fuses/hypercore/HyperCoreSendFuse.sol";
import {HyperCoreLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreSubstrateLib} from "../../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperlendForkConstants as C} from "../../hyperlend/HyperlendForkConstants.sol";
import {HyperCoreMockState} from "../mocks/MockHyperCorePrecompiles.sol";
import {HyperCorePendingSafeHedgeForkBase} from "./HyperCorePendingSafeHedgeForkBase.sol";

/// @title HyperCorePendingSafeBridgeWindowForkBase
/// @notice IL-9778 shared setup: the hedged vault with a real Core -> EVM bridge window. The window record comes from a
///         real `HyperCoreSendFuse.enterSendAsset` to the USDC system address (effect `EFFECT_EVM_BALANCE` on USDC,
///         threshold = vault USDC at the send + the bridged amount); the credit of the bridge is modelled with `deal`.
/// @dev Five concrete suites below, one test each, each on its own fork block (41..45) because they use `vm.warp`.
abstract contract HyperCorePendingSafeBridgeWindowForkBase is HyperCorePendingSafeHedgeForkBase {
    /// @dev Bridged amount: 1,000 USDC = 1,000e8 Core wei (USDC weiDecimals 8, evmExtraWeiDecimals -2)
    uint64 internal constant BRIDGE_WEI = 1_000e8;
    uint256 internal constant BRIDGE_USDC = 1_000e6;
    /// @dev Transfer timeout default of `HyperCoreSendFuse` (`TransferTimeoutSeconds` unset), added to `pendingUntil`
    uint64 internal constant TRANSFER_TIMEOUT = 600;
    uint256 internal constant BUFFER_USDC = 5_000e6;
    uint256 internal constant REPAY_USDC = 1_000e6;

    /// @dev Vault USDC balance read at the bridge send (before the credit)
    uint256 internal walletAtSend;
    /// @dev Nonce of the bridge record, taken from `HyperCoreActionEnqueued`
    uint256 internal bridgeNonce;
    uint64 internal timeoutAt;
    uint64 internal l1Block = 100;

    function setUp() public virtual override {
        super.setUp();
        _prepareBridge();
    }

    /// @dev The USDC token links to the real USDC ERC20 (the bridge baseline checks the link), and the system address of
    ///      USDC is granted as a destination next to the six substrates of the hedged base.
    function _prepareBridge() internal {
        core.setTokenInfo(
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.TokenInfo({
                name: "USDC",
                spots: new uint64[](0),
                deployerTradingFeeShare: 0,
                deployer: address(0),
                evmContract: C.USDC,
                szDecimals: 8,
                weiDecimals: 8,
                evmExtraWeiDecimals: -2
            })
        );

        bytes32[] memory coreSubstrates = new bytes32[](7);
        coreSubstrates[0] = HyperCoreSubstrateLib.encodeSpotToken(HyperCoreLib.USDC_TOKEN, C.USDC);
        coreSubstrates[1] = HyperCoreSubstrateLib.encodePerpMarket(PERP_INDEX, 1_000_000e6, false);
        coreSubstrates[2] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxMarkOracleDeviationBps,
            uint240(CORE_MARK_ORACLE_BAND_BPS)
        );
        coreSubstrates[3] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.NavJumpFloorUsd6, 0);
        coreSubstrates[4] = HyperCoreSubstrateLib.encodeDestination(address(vault));
        coreSubstrates[5] = HyperCoreSubstrateLib.encodeSendCap(HyperCoreLib.USDC_TOKEN, 1_000_000e8);
        coreSubstrates[6] = HyperCoreSubstrateLib.encodeDestination(
            HyperCoreLib.systemAddress(HyperCoreLib.USDC_TOKEN)
        );
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).grantMarketSubstrates(CORE_MARKET_ID, coreSubstrates);
    }

    function _bridgeAction() internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(sendFuse),
                abi.encodeCall(
                    HyperCoreSendFuse.enterSendAsset,
                    (
                        HyperCoreSendFuseSendAssetData({
                            destination: HyperCoreLib.systemAddress(HyperCoreLib.USDC_TOKEN),
                            sourceDex: HyperCoreLib.SPOT_DEX,
                            destinationDex: HyperCoreLib.SPOT_DEX,
                            tokenIndex: HyperCoreLib.USDC_TOKEN,
                            amountWei: BRIDGE_WEI
                        })
                    )
                )
            );
    }

    /// @notice Opens a real Core -> EVM bridge window. The bridged USDC is first moved from the vault wallet to the Core
    ///         spot balance so that the vault value stays flat; the send then leaves the wallet untouched and the
    ///         record waits for `walletAtSend + 1,000 USDC` (or `timeoutAt`).
    function _openBridgeWindow() internal {
        core.setSpotBalance(
            address(vault),
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: BRIDGE_WEI, hold: 0, entryNtl: 0})
        );
        _setUsdcBalance(_usdcBalance() - BRIDGE_USDC);
        walletAtSend = _usdcBalance();

        vm.recordLogs();
        _execute(_bridgeAction());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(vault) &&
                logs[i].topics[0] == HyperCorePendingLib.HyperCoreActionEnqueued.selector
            ) {
                (bridgeNonce, , , ) = abi.decode(logs[i].data, (uint256, uint8, uint8, uint64));
                found = true;
            }
        }
        assertTrue(found, "the bridge send enqueued a window record");
        assertEq(bridgeNonce, 1, "the bridge record is the first record of the vault");

        pendingUntil = uint64(block.timestamp + 2);
        timeoutAt = pendingUntil + TRANSFER_TIMEOUT;
    }

    /// @notice Models the Core -> EVM credit: the spot balance leaves Core and the vault wallet gains the USDC
    function _creditBridge() internal {
        core.setSpotBalance(
            address(vault),
            HyperCoreLib.USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: 0, hold: 0, entryNtl: 0})
        );
        _setUsdcBalance(_usdcBalance() + BRIDGE_USDC);
    }

    /// @notice Moves time to `timestamp_` and the Core L1 block one forward, and refreshes the mocked reference price
    function _advanceTo(uint256 timestamp_) internal {
        vm.warp(timestamp_);
        core.setL1BlockNumber(++l1Block);
        _mockReference(BASE_PRICE_RAW);
    }

    function _userDeposit(uint256 amount_) internal {
        _depositUsdc(amount_);
    }

    function _userDepositExpectPending(uint256 amount_) internal {
        deal(C.USDC, USER, amount_);
        vm.startPrank(USER);
        IERC20(C.USDC).approve(address(vault), amount_);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        vault.deposit(amount_, USER);
        vm.stopPrank();
    }

    function _countSettled(Vm.Log[] memory logs_) internal view returns (uint256 count_, uint256 nonce_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(vault) &&
                logs_[i].topics[0] == HyperCorePendingLib.HyperCoreActionSettled.selector
            ) {
                ++count_;
                nonce_ = abi.decode(logs_[i].data, (uint256));
            }
        }
    }
}

/// @title HyperCorePendingSafeBridgeRepayBeforeCreditForkTest
/// @notice (1) a plain USDC repay through the entry contract passes in a bridge window and does not open the gate
///         before the credit.
contract HyperCorePendingSafeBridgeRepayBeforeCreditForkTest is HyperCorePendingSafeBridgeWindowForkBase {
    function _forkBlock() internal pure override returns (uint256) {
        return 41;
    }

    function testPlainRepayInBridgeWindowPassesAndDoesNotOpenGateBeforeCredit() public {
        _openBridgeWindow();
        _directExpectPending(_arr(_repayAction(C.USDC, 1e6)));
        Position memory p0 = _position();
        assertEq(p0.usdcWallet, walletAtSend, "the send itself does not touch the wallet");

        vm.recordLogs();
        _viaExecutor(_repayAction(C.USDC, REPAY_USDC));
        (uint256 settledCount, ) = _countSettled(vm.getRecordedLogs());
        assertEq(settledCount, 0, "the repay does not settle the record");

        Position memory p1 = _position();
        assertEq(p0.usdcWallet - p1.usdcWallet, REPAY_USDC, "the plain repay pulls exactly 1,000 USDC from the wallet");
        assertApproxEqAbs(p0.usdcDebt - p1.usdcDebt, REPAY_USDC, ROUNDING_TOLERANCE, "and lowers the debt by 1,000");

        // time and L1 block conditions are met, the credit is not: the record stays and user flows stay blocked
        _advanceTo(pendingUntil + 1);
        assertLt(block.timestamp, timeoutAt, "still before the transfer timeout");
        assertEq(_usdcBalance(), walletAtSend - REPAY_USDC, "no credit: the balance is below the threshold");
        _userDepositExpectPending(1_000e6);

        // a second repay still passes through the entry contract
        _viaExecutor(_repayAction(C.USDC, 100e6));
        assertEq(_usdcBalance(), walletAtSend - REPAY_USDC - 100e6, "the second repay went through");
        _userDepositExpectPending(1_000e6);
    }
}

/// @title HyperCorePendingSafeBridgeRepayAfterCreditForkTest
/// @notice (2) after the credit a plain repay keeps the balance below the threshold, so the record settles only
///         at `timeoutAt`; until then a user deposit reverts `HyperCoreActionPending(pendingUntil)`.
contract HyperCorePendingSafeBridgeRepayAfterCreditForkTest is HyperCorePendingSafeBridgeWindowForkBase {
    function _forkBlock() internal pure override returns (uint256) {
        return 42;
    }

    function testPlainRepayDelaysBridgeSettlementToTimeout() public {
        _openBridgeWindow();

        _viaExecutor(_repayAction(C.USDC, REPAY_USDC));
        _creditBridge();
        assertEq(_usdcBalance(), walletAtSend, "balance = send balance + credit - repay, 1,000 below the threshold");

        _advanceTo(pendingUntil + 1);
        _userDepositExpectPending(1_000e6);

        _advanceTo(timeoutAt - 1);
        _userDepositExpectPending(1_000e6);

        _advanceTo(timeoutAt);
        vm.recordLogs();
        _userDeposit(1_000e6);
        (uint256 settledCount, uint256 settledNonce) = _countSettled(vm.getRecordedLogs());
        assertEq(settledCount, 1, "exactly one HyperCoreActionSettled at timeoutAt");
        assertEq(settledNonce, bridgeNonce, "for the bridge record");
        assertEq(timeoutAt - pendingUntil, TRANSFER_TIMEOUT, "settled exactly at pendingUntil + 600 s");
    }
}

/// @title HyperCorePendingSafeBridgeRepayWithATokensForkTest
/// @notice (3) a repay with aTokens does not touch the USDC wallet balance, so the record settles right after the
///         credit.
contract HyperCorePendingSafeBridgeRepayWithATokensForkTest is HyperCorePendingSafeBridgeWindowForkBase {
    function _forkBlock() internal pure override returns (uint256) {
        return 43;
    }

    function testRepayWithATokensSettlesRightAfterCredit() public {
        _createUsdcBuffer(BUFFER_USDC, true);
        _openBridgeWindow();

        Position memory p0 = _position();
        _viaExecutor(_repayWithATokensAction(C.USDC, 800e6, 800e6));
        Position memory p1 = _position();
        assertEq(p1.usdcWallet, p0.usdcWallet, "the aToken repay does not touch the USDC wallet balance");
        assertApproxEqAbs(p0.usdcDebt - p1.usdcDebt, 800e6, ROUNDING_TOLERANCE, "it lowers the debt by 800");
        assertApproxEqAbs(p0.usdcSupplied - p1.usdcSupplied, 800e6, ROUNDING_TOLERANCE, "and burns 800 of aTokens");

        _creditBridge();
        assertEq(_usdcBalance(), walletAtSend + BRIDGE_USDC, "balance equals the threshold");

        _advanceTo(pendingUntil + 1);
        assertLt(block.timestamp, timeoutAt, "well before the transfer timeout");
        vm.recordLogs();
        _userDeposit(1_000e6);
        (uint256 settledCount, uint256 settledNonce) = _countSettled(vm.getRecordedLogs());
        assertEq(settledCount, 1, "the first vault call after the credit settles the record");
        assertEq(settledNonce, bridgeNonce, "the bridge record");
    }
}

/// @title HyperCorePendingSafeBridgeRepayAfterSettledForkTest
/// @notice (4) the settlement is latched before the caller check, so a repay after the credit does not
///         re-open the window.
contract HyperCorePendingSafeBridgeRepayAfterSettledForkTest is HyperCorePendingSafeBridgeWindowForkBase {
    function _forkBlock() internal pure override returns (uint256) {
        return 44;
    }

    function testRepayAfterCreditLatchesSettlementAndDoesNotReopenWindow() public {
        _openBridgeWindow();
        _creditBridge();
        _advanceTo(pendingUntil + 1);
        assertLt(block.timestamp, timeoutAt, "before the transfer timeout: only the effect can settle the record");
        assertEq(_usdcBalance(), walletAtSend + BRIDGE_USDC, "time, L1 block and credit conditions are met");

        // no vault call after the credit: the record is still not cleared; the repay is the first call
        vm.recordLogs();
        _viaExecutor(_repayAction(C.USDC, REPAY_USDC));
        (uint256 settledCount, uint256 settledNonce) = _countSettled(vm.getRecordedLogs());
        assertEq(settledCount, 1, "exactly one HyperCoreActionSettled");
        assertEq(settledNonce, bridgeNonce, "for the bridge record");

        assertEq(_usdcBalance(), walletAtSend, "the repay left the balance 1,000 below the old threshold");

        // the window did not re-open: a user deposit passes and emits no second settlement
        vm.recordLogs();
        _userDeposit(1_000e6);
        (uint256 settledAgain, ) = _countSettled(vm.getRecordedLogs());
        assertEq(settledAgain, 0, "the record is cleared, nothing settles again");
    }
}

/// @title HyperCorePendingSafeBridgeSupplyAfterCreditForkTest
/// @notice (5) a supply of the bridged token through the entry contract passes in a bridge
///         window and, like a plain repay, keeps the wallet balance below the threshold after the credit, so the record
///         settles only at `timeoutAt`.
contract HyperCorePendingSafeBridgeSupplyAfterCreditForkTest is HyperCorePendingSafeBridgeWindowForkBase {
    uint256 internal constant SUPPLY_USDC = 1_000e6;

    function _forkBlock() internal pure override returns (uint256) {
        return 45;
    }

    function testSupplyOfBridgedTokenDelaysBridgeSettlementToTimeout() public {
        _openBridgeWindow();
        Position memory p0 = _position();
        assertEq(p0.usdcWallet, walletAtSend, "the send itself does not touch the wallet");

        vm.recordLogs();
        _viaExecutor(_supplyAction(C.USDC, SUPPLY_USDC));
        (uint256 settledOnSupply, ) = _countSettled(vm.getRecordedLogs());
        assertEq(settledOnSupply, 0, "the supply does not settle the record");

        Position memory p1 = _position();
        assertEq(p0.usdcWallet - p1.usdcWallet, SUPPLY_USDC, "the supply pulls exactly 1,000 USDC from the wallet");
        assertApproxEqAbs(
            p1.usdcSupplied - p0.usdcSupplied,
            SUPPLY_USDC,
            ROUNDING_TOLERANCE,
            "and raises the aUSDC balance by 1,000"
        );

        _creditBridge();
        assertEq(_usdcBalance(), walletAtSend, "balance = send balance + credit - supply, 1,000 below the threshold");

        _advanceTo(pendingUntil + 1);
        assertLt(block.timestamp, timeoutAt, "before the transfer timeout");
        _userDepositExpectPending(1_000e6);

        _advanceTo(timeoutAt - 1);
        _userDepositExpectPending(1_000e6);

        _advanceTo(timeoutAt);
        vm.recordLogs();
        _userDeposit(1_000e6);
        (uint256 settledCount, uint256 settledNonce) = _countSettled(vm.getRecordedLogs());
        assertEq(settledCount, 1, "exactly one HyperCoreActionSettled at timeoutAt");
        assertEq(settledNonce, bridgeNonce, "for the bridge record");
        assertEq(timeoutAt - pendingUntil, TRANSFER_TIMEOUT, "settled exactly at pendingUntil + 600 s");
    }
}

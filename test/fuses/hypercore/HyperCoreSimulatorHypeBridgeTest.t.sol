// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {HyperCore} from "./simulation/HyperCore.sol";
import {CoreState} from "./simulation/hyper-core/CoreState.sol";
import {PrecompileLib} from "./simulation/src/PrecompileLib.sol";

/// @notice Receiver of a HYPE delivery that spends a fixed amount of gas in `receive` (no storage write: a cold
///         SSTORE alone costs more than the whole delivery budget).
contract HypeDeliveryReceiver {
    uint256 public immutable BURN;

    constructor(uint256 burn_) {
        BURN = burn_;
    }

    receive() external payable {
        uint256 start = gasleft();
        while (start - gasleft() < BURN) {}
    }
}

/// @notice Pins the offline simulator's HYPE bridge behaviour: the native credit from HyperEVM, the fees measured on
///         HyperEVM mainnet on 2026-12-09 (HYPE Core to Core 0, HYPE Core to HyperEVM 0, new account activation 1
///         USDC charged to the sender in USDC), the test-only sender-side bridge-out fee and the gas budget of the
///         delivery (9 000 gas in total for the receiver, not the 32 300 of the upstream simulator).
contract HyperCoreSimulatorHypeBridgeTest is Test {
    address internal constant HYPE_SYSTEM = 0x2222222222222222222222222222222222222222;
    uint64 internal constant HYPE_TOKEN = 150;
    uint64 internal constant USDC_TOKEN = 0;

    HyperCore internal _core;
    address internal _alice = makeAddr("ALICE");
    address internal _bob = makeAddr("BOB");

    function setUp() public {
        _core = CoreSimulatorLib.init();
        CoreSimulatorLib.setOfflineMode(true);
        CoreSimulatorLib.setRevertOnFailure(true);
        CoreSimulatorLib.forceAccountActivation(_alice);
        CoreSimulatorLib.forceSpotBalance(_alice, HYPE_TOKEN, 5e8);
        CoreSimulatorLib.forceSpotBalance(_alice, USDC_TOKEN, 10e8);
    }

    function _hype(address account_) internal view returns (uint256) {
        return PrecompileLib.spotBalance(account_, HYPE_TOKEN).total;
    }

    function _usdc(address account_) internal view returns (uint256) {
        return PrecompileLib.spotBalance(account_, USDC_TOKEN).total;
    }

    function _send(address sender_, address destination_, uint64 wei_) internal {
        _core.executeSpotSend(
            sender_,
            CoreState.SpotSendAction({destination: destination_, token: HYPE_TOKEN, _wei: wei_})
        );
        vm.stopPrank();
    }

    function _receiver(uint256 burn_) internal returns (HypeDeliveryReceiver r_) {
        r_ = new HypeDeliveryReceiver(burn_);
        CoreSimulatorLib.forceAccountActivation(address(r_));
        CoreSimulatorLib.forceSpotBalance(address(r_), HYPE_TOKEN, 1e8);
    }

    // credit from HyperEVM

    function testNativeCreditIsFlooredToEightDecimalsAndDustIsNotCredited() public {
        vm.deal(_alice, 1 ether);
        vm.prank(_alice);
        (bool ok, ) = HYPE_SYSTEM.call{value: 48_000_000_000_001_234}("");
        assertTrue(ok);
        CoreSimulatorLib.nextBlock();
        assertEq(_hype(_alice), 5e8 + 4_800_000, "credit is floor(value / 1e10): the 1 234 wei remainder is lost");
    }

    // fees

    function testHypeTransferBetweenActiveAccountsHasNoFee() public {
        CoreSimulatorLib.forceAccountActivation(_bob);
        uint256 usdc = _usdc(_alice);
        _send(_alice, _bob, 300_000);
        assertEq(_hype(_alice), 5e8 - 300_000, "sender debited exactly the amount");
        assertEq(_hype(_bob), 300_000, "receiver credited in full");
        assertEq(_usdc(_alice), usdc, "no USDC fee for an active receiver");
    }

    function testActivatingNewAccountCostsOneUsdcToTheSenderAndNoHype() public {
        uint256 usdc = _usdc(_alice);
        _send(_alice, _bob, 2_200_000);
        assertEq(_hype(_alice), 5e8 - 2_200_000, "sender HYPE debited exactly the amount");
        assertEq(_hype(_bob), 2_200_000, "new account credited in full");
        assertEq(_usdc(_alice), usdc - 1e8, "activation fee is 1 USDC from the sender in USDC");
    }

    function testDeliveryToEvmHasNoFeeByDefault() public {
        HypeDeliveryReceiver r = _receiver(0);
        _send(address(r), HYPE_SYSTEM, 2_300_000);
        assertEq(_hype(address(r)), 1e8 - 2_300_000, "Core debit is exactly the amount, fee 0");
        assertEq(address(r).balance, 23_000_000_000_000_000, "delivered exactly amount * 1e10 wei");
    }

    function testBridgeOutFeeSetterChargesHypeOnTopOfTheAmount() public {
        HypeDeliveryReceiver r = _receiver(0);
        _core.setHypeBridgeOutFee(50_000);
        _send(address(r), HYPE_SYSTEM, 1_000_000);
        assertEq(_hype(address(r)), 1e8 - 1_000_000 - 50_000, "fee below the amount is charged on top");
        assertEq(address(r).balance, 1e16, "the delivered amount is not reduced by the fee");
    }

    function testBridgeOutFeeEqualToOrAboveTheAmountStillChargedWhenAffordable() public {
        HypeDeliveryReceiver r = _receiver(0);
        _core.setHypeBridgeOutFee(1_000_000);
        _send(address(r), HYPE_SYSTEM, 1_000_000);
        assertEq(_hype(address(r)), 1e8 - 2_000_000, "fee equal to the amount");

        _core.setHypeBridgeOutFee(3_000_000);
        _send(address(r), HYPE_SYSTEM, 1_000_000);
        assertEq(_hype(address(r)), 1e8 - 2_000_000 - 4_000_000, "fee above the amount");
        assertEq(address(r).balance, 2e16, "both deliveries are the amounts only");
    }

    function testBridgeOutIsRefusedWhenAmountPlusFeeExceedsBalance() public {
        HypeDeliveryReceiver r = _receiver(0);
        _core.setHypeBridgeOutFee(1);
        uint256 balance = _hype(address(r));
        vm.expectRevert(bytes("insufficient balance"));
        _core.executeSpotSend(
            address(r),
            CoreState.SpotSendAction({destination: HYPE_SYSTEM, token: HYPE_TOKEN, _wei: uint64(balance)})
        );
        vm.stopPrank();
        assertEq(_hype(address(r)), balance, "nothing debited");
        assertEq(address(r).balance, 0, "nothing delivered");
    }

    function testBridgeOutFeeDoesNotApplyToCoreTransfers() public {
        CoreSimulatorLib.forceAccountActivation(_bob);
        _core.setHypeBridgeOutFee(50_000);
        _send(_alice, _bob, 300_000);
        assertEq(_hype(_alice), 5e8 - 300_000, "Core to Core transfer has no HYPE fee");
    }

    // gas budget of the delivery: 9 000 in total for the receiver

    function testDeliveryToEmptyReceivePasses() public {
        HypeDeliveryReceiver r = _receiver(0);
        _send(address(r), HYPE_SYSTEM, 1_000_000);
        assertEq(address(r).balance, 1e16);
    }

    function testDeliveryToReceiverUsingJustUnderNineThousandGasPasses() public {
        HypeDeliveryReceiver r = _receiver(7_500);
        _send(address(r), HYPE_SYSTEM, 1_000_000);
        assertEq(address(r).balance, 1e16, "a receiver within the 9 000 gas budget gets the delivery");
    }

    function testDeliveryToReceiverUsingBetweenNineAndElevenThousandThreeHundredFails() public {
        HypeDeliveryReceiver r = _receiver(10_500);
        uint256 balance = _hype(address(r));
        vm.expectRevert(bytes("transfer failed"));
        _core.executeSpotSend(
            address(r),
            CoreState.SpotSendAction({destination: HYPE_SYSTEM, token: HYPE_TOKEN, _wei: 1_000_000})
        );
        vm.stopPrank();
        assertEq(address(r).balance, 0, "a receiver above 9 000 gas is not delivered to");
        assertEq(_hype(address(r)), balance, "the failed delivery is rolled back");
    }

    function testDeliveryToReceiverUsingFarAboveBudgetFails() public {
        HypeDeliveryReceiver r = _receiver(25_000);
        vm.expectRevert(bytes("transfer failed"));
        _core.executeSpotSend(
            address(r),
            CoreState.SpotSendAction({destination: HYPE_SYSTEM, token: HYPE_TOKEN, _wei: 1_000_000})
        );
        vm.stopPrank();
    }
}

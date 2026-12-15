// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {HyperCoreHypeLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHypeLib.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {MockWrappedHype} from "./mocks/MockWrappedHype.sol";

/// @dev Exposes the internal library functions so that reverts can be asserted.
contract HyperCoreHypeLibHarness {
    function evmToCore(uint256 amountEvm_) external pure returns (uint64, uint256) {
        return HyperCoreHypeLib.evmToCore(amountEvm_);
    }

    function coreToEvm(uint64 amountCore_) external pure returns (uint256) {
        return HyperCoreHypeLib.coreToEvm(amountCore_);
    }

    function systemAddress() external pure returns (address) {
        return HyperCoreHypeLib.HYPE_SYSTEM_ADDRESS;
    }

    function coreDecimals() external pure returns (uint8) {
        return HyperCoreHypeLib.CORE_DECIMALS;
    }

    function evmDecimals() external pure returns (uint8) {
        return HyperCoreHypeLib.EVM_DECIMALS;
    }

    function extraDecimals() external pure returns (int8) {
        return HyperCoreHypeLib.EVM_EXTRA_WEI_DECIMALS;
    }

    function weiPerCoreUnit() external pure returns (uint256) {
        return HyperCoreHypeLib.WEI_PER_CORE_UNIT;
    }

    function minTransfer() external pure returns (uint64) {
        return HyperCoreHypeLib.MIN_TRANSFER_CORE_UNITS;
    }
}

/// @dev Recipient that rejects native value, to pin the revert of the WETH9-style `withdraw`.
contract RejectingHypeHolder {
    function depositTo(MockWrappedHype whype_) external payable {
        whype_.deposit{value: msg.value}();
    }

    function withdrawFrom(MockWrappedHype whype_, uint256 amount_) external {
        whype_.withdraw(amount_);
    }
}

/// @dev Recipient whose `receive` spends more than the 2300 gas stipend of `transfer`.
contract GreedyHypeHolder {
    uint256 public counter;

    function depositTo(MockWrappedHype whype_) external payable {
        whype_.deposit{value: msg.value}();
    }

    function withdrawFrom(MockWrappedHype whype_, uint256 amount_) external {
        whype_.withdraw(amount_);
    }

    receive() external payable {
        // a cold storage write costs far more than 2300 gas
        counter += 1;
    }
}

/// @dev Recipient with an empty `receive`, which fits into the 2300 gas stipend.
contract EmptyHypeHolder {
    function depositTo(MockWrappedHype whype_) external payable {
        whype_.deposit{value: msg.value}();
    }

    function withdrawFrom(MockWrappedHype whype_, uint256 amount_) external {
        whype_.withdraw(amount_);
    }

    receive() external payable {}
}

contract HyperCoreHypeLibTest is Test {
    uint64 private constant HYPE_TOKEN_INDEX = 150;

    HyperCoreHypeLibHarness private _lib;

    function setUp() public {
        _lib = new HyperCoreHypeLibHarness();
    }

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    function testShouldPinEveryConstantToItsLiteralValue() public view {
        assertEq(_lib.systemAddress(), address(0x2222222222222222222222222222222222222222), "system address");
        assertEq(_lib.coreDecimals(), 8, "core decimals");
        assertEq(_lib.evmDecimals(), 18, "evm decimals");
        assertEq(_lib.extraDecimals(), int8(10), "extra decimals");
        assertEq(_lib.weiPerCoreUnit(), 10_000_000_000, "wei per core unit");
        assertEq(_lib.minTransfer(), 1_000_000, "min transfer");
    }

    function testShouldKeepConstantsInternallyConsistent() public view {
        assertEq(uint256(_lib.evmDecimals()) - uint256(_lib.coreDecimals()), uint256(int256(_lib.extraDecimals())));
        assertEq(_lib.weiPerCoreUnit(), 10 ** uint256(int256(_lib.extraDecimals())));
    }

    function testShouldExpressMinimumTransferAsOneHundredthOfHype() public view {
        // 1_000_000 Core units at 8 decimals = 0.01 HYPE = 1e16 wei
        assertEq(_lib.coreToEvm(_lib.minTransfer()), 1e16);
        assertEq(uint256(_lib.minTransfer()), 10 ** uint256(_lib.coreDecimals()) / 100);
    }

    function testShouldDifferFromTokenSystemAddressDerivedFromTokenIndex() public view {
        address derived = HyperCoreLib.systemAddress(HYPE_TOKEN_INDEX);
        assertEq(derived, address(0x2000000000000000000000000000000000000096), "derived address literal");
        assertTrue(derived != _lib.systemAddress(), "HYPE must not use the derived token address");
    }

    // ---------------------------------------------------------------------
    // evmToCore
    // ---------------------------------------------------------------------

    function testShouldConvertExactWholeCoreUnitsWithoutDust() public view {
        (uint64 core, uint256 rounded) = _lib.evmToCore(1 ether);
        assertEq(core, 100_000_000, "1 HYPE = 1e8 units");
        assertEq(rounded, 1 ether, "no dust");
    }

    function testShouldRoundDownAndExposeDustForMainnetCase() public view {
        // 0.048 HYPE + 1234 wei, the amount observed in the mainnet probe
        uint256 amountWei = 48_000_000_000_000_000 + 1234;
        (uint64 core, uint256 rounded) = _lib.evmToCore(amountWei);
        assertEq(core, 4_800_000, "4_800_000 units credited");
        assertEq(rounded, 48_000_000_000_000_000, "rounded wei amount");
        assertEq(amountWei - rounded, 1234, "1234 wei dropped");
    }

    function testShouldDropEverythingBelowOneCoreUnit() public view {
        (uint64 core, uint256 rounded) = _lib.evmToCore(0);
        assertEq(core, 0);
        assertEq(rounded, 0);

        (core, rounded) = _lib.evmToCore(1);
        assertEq(core, 0, "1 wei credits nothing");
        assertEq(rounded, 0);

        (core, rounded) = _lib.evmToCore(1e10 - 1);
        assertEq(core, 0, "1e10 - 1 wei credits nothing");
        assertEq(rounded, 0);
    }

    function testShouldCreditOneUnitAtExactlyOneCoreUnitInWei() public view {
        (uint64 core, uint256 rounded) = _lib.evmToCore(1e10);
        assertEq(core, 1);
        assertEq(rounded, 1e10);

        (core, rounded) = _lib.evmToCore(2e10 - 1);
        assertEq(core, 1, "just below two units rounds down to one");
        assertEq(rounded, 1e10);
    }

    function testShouldAcceptLargestRepresentableAmount() public view {
        uint256 maxWei = uint256(type(uint64).max) * 1e10;
        (uint64 core, uint256 rounded) = _lib.evmToCore(maxWei);
        assertEq(core, type(uint64).max);
        assertEq(rounded, maxWei);

        // dust on top of the maximum still rounds down to the maximum
        (core, rounded) = _lib.evmToCore(maxWei + 1e10 - 1);
        assertEq(core, type(uint64).max);
        assertEq(rounded, maxWei);
    }

    function testShouldRevertWhenCoreAmountOverflowsUint64() public {
        uint256 overflowWei = (uint256(type(uint64).max) + 1) * 1e10;
        vm.expectRevert(HyperCoreLib.HyperCoreDecimalConversionOverflow.selector);
        _lib.evmToCore(overflowWei);

        vm.expectRevert(HyperCoreLib.HyperCoreDecimalConversionOverflow.selector);
        _lib.evmToCore(type(uint256).max);
    }

    // ---------------------------------------------------------------------
    // coreToEvm
    // ---------------------------------------------------------------------

    function testShouldConvertCoreUnitsToWei() public view {
        assertEq(_lib.coreToEvm(0), 0);
        assertEq(_lib.coreToEvm(1), 1e10);
        assertEq(_lib.coreToEvm(100_000_000), 1 ether);
        assertEq(_lib.coreToEvm(4_800_000), 48_000_000_000_000_000);
    }

    function testShouldConvertMaxUint64CoreAmountWithoutOverflow() public view {
        assertEq(_lib.coreToEvm(type(uint64).max), uint256(type(uint64).max) * 1e10);
    }

    function testShouldRoundTripFromCoreToEvmAndBack() public view {
        uint64[5] memory samples = [uint64(0), 1, 4_800_000, 1_000_000, type(uint64).max];
        for (uint256 i; i < samples.length; ++i) {
            (uint64 back, uint256 rounded) = _lib.evmToCore(_lib.coreToEvm(samples[i]));
            assertEq(back, samples[i], "core -> evm -> core");
            assertEq(rounded, _lib.coreToEvm(samples[i]), "no dust after a core -> evm conversion");
        }
    }

    function testFuzzRoundTripCoreToEvmToCore(uint64 amountCore_) public view {
        uint256 amountEvm = _lib.coreToEvm(amountCore_);
        assertEq(amountEvm % 1e10, 0, "core amounts are whole multiples of 1e10 wei");
        (uint64 back, uint256 rounded) = _lib.evmToCore(amountEvm);
        assertEq(back, amountCore_);
        assertEq(rounded, amountEvm);
    }

    function testFuzzEvmToCoreRoundsDownAndNeverCreatesValue(uint256 amountEvm_) public view {
        amountEvm_ = bound(amountEvm_, 0, uint256(type(uint64).max) * 1e10 + 1e10 - 1);
        (uint64 core, uint256 rounded) = _lib.evmToCore(amountEvm_);

        assertLe(rounded, amountEvm_, "rounded amount never exceeds the input");
        assertLt(amountEvm_ - rounded, 1e10, "dust is below one core unit");
        assertEq(rounded, uint256(core) * 1e10, "rounded wei is core units times 1e10");
        assertEq(_lib.coreToEvm(core), rounded, "coreToEvm inverts the rounded amount");
    }

    function testFuzzEvmToCoreRevertsAboveUint64Range(uint256 amountEvm_) public {
        amountEvm_ = bound(amountEvm_, (uint256(type(uint64).max) + 1) * 1e10, type(uint256).max);
        vm.expectRevert(HyperCoreLib.HyperCoreDecimalConversionOverflow.selector);
        _lib.evmToCore(amountEvm_);
    }

    // ---------------------------------------------------------------------
    // MockWrappedHype (WETH9 behaviour)
    // ---------------------------------------------------------------------

    function testMockShouldExposeWeth9Metadata() public {
        MockWrappedHype whype = new MockWrappedHype();
        assertEq(whype.decimals(), 18);
        assertEq(whype.symbol(), "WHYPE");
        assertEq(whype.name(), "Wrapped HYPE");
    }

    function testMockShouldMintOneToOneOnDepositAndOnPlainTransfer() public {
        MockWrappedHype whype = new MockWrappedHype();
        address alice = makeAddr("alice");
        vm.deal(alice, 10 ether);

        vm.prank(alice);
        whype.deposit{value: 3 ether}();
        assertEq(whype.balanceOf(alice), 3 ether, "deposit mints 1:1");

        vm.prank(alice);
        (bool ok, ) = address(whype).call{value: 2 ether}("");
        assertTrue(ok, "receive accepts value");
        assertEq(whype.balanceOf(alice), 5 ether, "receive mints 1:1");

        assertEq(address(whype).balance, 5 ether, "native backing");
        assertEq(whype.totalSupply(), 5 ether, "supply equals native balance");
        assertEq(alice.balance, 5 ether);
    }

    function testMockShouldKeepBackingInvariantAcrossDepositAndWithdraw() public {
        MockWrappedHype whype = new MockWrappedHype();
        EmptyHypeHolder holder = new EmptyHypeHolder();
        vm.deal(address(this), 10 ether);

        holder.depositTo{value: 4 ether}(whype);
        assertEq(whype.balanceOf(address(holder)), 4 ether);
        assertEq(address(whype).balance, whype.totalSupply());

        holder.withdrawFrom(whype, 1.5 ether);
        assertEq(whype.balanceOf(address(holder)), 2.5 ether, "WHYPE burned");
        assertEq(address(holder).balance, 1.5 ether, "native returned");
        assertEq(address(whype).balance, 2.5 ether, "backing reduced");
        assertEq(whype.totalSupply(), address(whype).balance, "supply equals native balance");
    }

    function testMockShouldRevertWithdrawAboveBalance() public {
        MockWrappedHype whype = new MockWrappedHype();
        EmptyHypeHolder holder = new EmptyHypeHolder();
        holder.depositTo{value: 0}(whype);
        vm.deal(address(holder), 1 ether);

        vm.expectCall(address(whype), abi.encodeCall(MockWrappedHype.withdraw, (1)), 1);
        vm.expectRevert(bytes(""));
        holder.withdrawFrom(whype, 1);
    }

    function testMockWithdrawShouldWorkForRecipientWithinTwoThousandThreeHundredGas() public {
        MockWrappedHype whype = new MockWrappedHype();
        EmptyHypeHolder holder = new EmptyHypeHolder();
        vm.deal(address(this), 1 ether);
        holder.depositTo{value: 1 ether}(whype);

        holder.withdrawFrom(whype, 1 ether);
        assertEq(address(holder).balance, 1 ether);
    }

    function testMockWithdrawShouldRevertWhenRecipientExceedsStipend() public {
        MockWrappedHype whype = new MockWrappedHype();
        GreedyHypeHolder holder = new GreedyHypeHolder();
        vm.deal(address(this), 1 ether);
        holder.depositTo{value: 1 ether}(whype);

        vm.expectRevert(bytes(""));
        holder.withdrawFrom(whype, 1 ether);

        assertEq(holder.counter(), 0, "receive did not complete");
        assertEq(whype.balanceOf(address(holder)), 1 ether, "WHYPE untouched after revert");
        assertEq(address(whype).balance, 1 ether, "backing untouched after revert");
    }

    function testMockWithdrawShouldRevertWhenRecipientRejectsValue() public {
        MockWrappedHype whype = new MockWrappedHype();
        RejectingHypeHolder holder = new RejectingHypeHolder();
        vm.deal(address(this), 1 ether);
        holder.depositTo{value: 1 ether}(whype);

        vm.expectRevert(bytes(""));
        holder.withdrawFrom(whype, 1 ether);

        assertEq(whype.balanceOf(address(holder)), 1 ether);
        assertEq(address(whype).balance, 1 ether);
    }

    function testMockShouldTransferAndSpendAllowanceLikeWeth9() public {
        MockWrappedHype whype = new MockWrappedHype();
        address alice = makeAddr("alice");
        address bob = makeAddr("bob");
        address spender = makeAddr("spender");
        vm.deal(alice, 5 ether);

        vm.startPrank(alice);
        whype.deposit{value: 5 ether}();
        assertTrue(whype.transfer(bob, 1 ether));
        whype.approve(spender, 2 ether);
        vm.stopPrank();

        assertEq(whype.balanceOf(bob), 1 ether);

        vm.prank(spender);
        whype.transferFrom(alice, bob, 1.5 ether);
        assertEq(whype.allowance(alice, spender), 0.5 ether, "allowance decreased");
        assertEq(whype.balanceOf(alice), 2.5 ether);
        assertEq(whype.balanceOf(bob), 2.5 ether);

        vm.prank(spender);
        vm.expectRevert(bytes(""));
        whype.transferFrom(alice, bob, 1 ether);
    }

    function testMockShouldNotDecreaseMaxAllowance() public {
        MockWrappedHype whype = new MockWrappedHype();
        address alice = makeAddr("alice");
        address spender = makeAddr("spender");
        vm.deal(alice, 1 ether);

        vm.startPrank(alice);
        whype.deposit{value: 1 ether}();
        whype.approve(spender, type(uint256).max);
        vm.stopPrank();

        vm.prank(spender);
        whype.transferFrom(alice, spender, 1 ether);
        assertEq(whype.allowance(alice, spender), type(uint256).max);
    }

    function testFuzzMockBackingInvariant(uint96 deposit_, uint96 withdraw_) public {
        MockWrappedHype whype = new MockWrappedHype();
        EmptyHypeHolder holder = new EmptyHypeHolder();
        vm.deal(address(this), deposit_);
        holder.depositTo{value: deposit_}(whype);

        uint256 toWithdraw = bound(withdraw_, 0, deposit_);
        holder.withdrawFrom(whype, toWithdraw);

        assertEq(whype.balanceOf(address(holder)), uint256(deposit_) - toWithdraw);
        assertEq(address(holder).balance, toWithdraw);
        assertEq(address(whype).balance, whype.totalSupply());
    }
}

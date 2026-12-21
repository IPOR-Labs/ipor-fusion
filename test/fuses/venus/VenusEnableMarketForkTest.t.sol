// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Test.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {MoonwellEnableMarketFuse} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusComptroller} from "./VenusTestInterfaces.sol";

/// @title VenusEnableMarketForkTest
/// @notice IL-9833. `MoonwellEnableMarketFuse` on the Venus core pool (market 64): a non-zero code from
///         `enterMarkets` or `exitMarket` reverts the whole `execute` with the mToken and the vendor code, the batch
///         is all or nothing, and the transient variants behave the same way. The `exitMarket` refusals are real
///         Venus refusals; `enterMarkets` only returns codes from a mock (the Venus core pool reverts instead of
///         returning a code for the cases reachable on the fork, see `VenusSoftSpotsForkTest`).
contract VenusEnableMarketForkTest is VenusForkTestBase {
    /// @dev Measured on the fork: `exitMarket(vBTC)` while vBTC backs the USDT debt returns REJECTION
    uint256 private constant CODE_REJECTION = 14;
    bytes32 private constant TOPIC_ENABLED = keccak256("MoonwellMarketEnabled(address,address[])");
    bytes32 private constant TOPIC_DISABLED = keccak256("MoonwellMarketDisabled(address,address)");

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 53;
    }

    // ------------------------------------------------------------------ helpers

    function _enterFailed(address vToken_, uint256 code_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseEnterMarketFailed.selector,
                vToken_,
                code_
            );
    }

    function _exitFailed(address vToken_, uint256 code_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseExitMarketFailed.selector,
                vToken_,
                code_
            );
    }

    function _two(address a_, address b_) private pure returns (address[] memory r_) {
        r_ = new address[](2);
        r_[0] = a_;
        r_[1] = b_;
    }

    /// @dev Makes the Comptroller answer `enterMarkets(vTokens_)` with `codes_`
    function _mockEnter(address[] memory vTokens_, uint256[] memory codes_) private {
        vm.mockCall(C.COMPTROLLER, abi.encodeCall(IVenusComptroller.enterMarkets, (vTokens_)), abi.encode(codes_));
    }

    function _codes(uint256 a_) private pure returns (uint256[] memory r_) {
        r_ = new uint256[](1);
        r_[0] = a_;
    }

    function _codes(uint256 a_, uint256 b_) private pure returns (uint256[] memory r_) {
        r_ = new uint256[](2);
        r_[0] = a_;
        r_[1] = b_;
    }

    /// @dev [setInputs, fuse.<signature>] for `[length, vTokens...]`
    function _transientActions(
        address[] memory vTokens_,
        string memory signature_
    ) private view returns (FuseAction[] memory a_) {
        bytes32[] memory inputs = new bytes32[](1 + vTokens_.length);
        inputs[0] = bytes32(vTokens_.length);
        for (uint256 i; i < vTokens_.length; ++i) {
            inputs[1 + i] = _b(vTokens_[i]);
        }
        a_ = new FuseAction[](2);
        a_[0] = _setInputsAction(address(enableFuse), inputs);
        a_[1] = FuseAction(address(enableFuse), abi.encodeWithSignature(signature_));
    }

    function _expectExecActionsRevert(bytes memory revertData_, FuseAction[] memory actions_) private {
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(revertData_);
        vault.execute(actions_);
    }

    function _count(Vm.Log[] memory logs_, bytes32 topic_) private view returns (uint256 hits_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic_) {
                ++hits_;
            }
        }
    }

    /// @dev Supplies BTCB and USDC, enables both vTokens and borrows USDT against vBTC
    function _openTwoCollateralPosition() private {
        deal(C.BTCB, address(vault), OPEN_COLLATERAL_BTCB);
        deal(C.USDC, address(vault), 5_000e18);
        _supply(C.BTCB, OPEN_COLLATERAL_BTCB);
        _supply(C.USDC, 5_000e18);
        _exec(address(enableFuse), _enableData(_two(C.V_USDC, C.V_BTC)));
        _borrow(C.USDT, OPEN_BORROW_USDT);
    }

    // ------------------------------------------------------------------ enterMarkets

    function testEnterMarketsCodeRevertsWithMTokenAndCode() public {
        _mockEnter(_one(C.V_BTC), _codes(9));
        _expectExecRevert(_enterFailed(C.V_BTC, 9), address(enableFuse), _enableData(C.V_BTC));
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC was not entered");
    }

    function testEnterBatchNamesTheFailingMToken() public {
        address[] memory batch = _two(C.V_USDC, C.V_BTC);
        _mockEnter(batch, _codes(0, 9));
        _expectExecRevert(_enterFailed(C.V_BTC, 9), address(enableFuse), _enableData(batch));
    }

    function testEnterBatchReportsTheFirstFailureInArrayOrder() public {
        address[] memory batch = _two(C.V_USDC, C.V_BTC);
        _mockEnter(batch, _codes(9, 7));
        _expectExecRevert(_enterFailed(C.V_USDC, 9), address(enableFuse), _enableData(batch));
    }

    function testRealEnterBatchEnablesBothAndEmitsOneEvent() public {
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDC), "vUSDC not entered before");
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC not entered before");

        vm.recordLogs();
        _exec(address(enableFuse), _enableData(_two(C.V_USDC, C.V_BTC)));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDC), "vUSDC entered");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC entered");
        assertEq(_count(logs, TOPIC_ENABLED), 1, "exactly one MoonwellMarketEnabled");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics.length > 0 && logs[i].topics[0] == TOPIC_ENABLED) {
                (, address[] memory enabled) = abi.decode(logs[i].data, (address, address[]));
                assertEq(enabled.length, 2, "two vTokens in the event");
                assertEq(enabled[0], C.V_USDC, "first vToken");
                assertEq(enabled[1], C.V_BTC, "second vToken");
            }
        }
    }

    function testEnterTransientCodeRevertsWithMTokenAndCode() public {
        address[] memory batch = _one(C.V_BTC);
        _mockEnter(batch, _codes(9));
        _expectExecActionsRevert(_enterFailed(C.V_BTC, 9), _transientActions(batch, "enterTransient()"));
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC was not entered");
    }

    // ------------------------------------------------------------------ exitMarket

    function testExitBatchIsAllOrNothingOnRealState() public {
        _openTwoCollateralPosition();
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDC), "vUSDC entered");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC entered");

        // vUSDC alone could be left (the vault has no debt in it), vBTC backs the USDT debt: the batch reverts
        _expectExecRevert(
            _exitFailed(C.V_BTC, CODE_REJECTION),
            address(enableFuse),
            _disableData(_two(C.V_USDC, C.V_BTC))
        );
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_USDC), "vUSDC membership kept by the revert");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC membership kept");

        // control: the same exit of vUSDC alone succeeds
        vm.recordLogs();
        _exec(address(enableFuse), _disableData(C.V_USDC));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDC), "vUSDC left");
        assertEq(_count(logs, TOPIC_DISABLED), 1, "exactly one MoonwellMarketDisabled");
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC still entered");
    }

    function testExitTransientRefusalRevertsWithMTokenAndCode() public {
        _openTwoCollateralPosition();
        _expectExecActionsRevert(
            _exitFailed(C.V_BTC, CODE_REJECTION),
            _transientActions(_one(C.V_BTC), "exitTransient()")
        );
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "vBTC membership kept");
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {CallbackHandlerMoolah} from "../../../contracts/handlers/callbacks/CallbackHandlerMoolah.sol";
import {CallbackData} from "../../../contracts/libraries/CallbackHandlerLib.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";

/// @title CallbackHandlerMoolahTest
/// @notice Unit test (IL-9834, DA-10): CallbackHandlerMoolah answers only Moolah's flash-loan callback
///         `onMoolahFlashLoan(uint256,bytes)` (0x13a1a562) and returns the `CallbackData` it was given unchanged
contract CallbackHandlerMoolahTest is Test {
    /// @dev Selector Moolah calls in `flashLoan` and the vault registers the handler for
    bytes4 private constant _ON_MOOLAH_FLASH_LOAN = 0x13a1a562;
    address private constant _MOOLAH = 0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C;
    address private constant _TOKEN = address(0xA55E7);
    address private constant _FUSE_A = address(0xF05EA);
    address private constant _FUSE_B = address(0xF05EB);
    uint256 private constant _AMOUNT = 1_234_567e18;

    CallbackHandlerMoolah private _handler;

    function setUp() public {
        _handler = new CallbackHandlerMoolah();
    }

    /// @notice The registration key of the vault is (Moolah, 0x13a1a562); the Morpho callback name has another selector,
    ///         so a handler registered for Morpho never answers Moolah
    function testShouldKeepOnMoolahFlashLoanSelector() public pure {
        assertEq(CallbackHandlerMoolah.onMoolahFlashLoan.selector, _ON_MOOLAH_FLASH_LOAN, "handler selector");
        assertEq(
            bytes4(keccak256("onMoolahFlashLoan(uint256,bytes)")),
            _ON_MOOLAH_FLASH_LOAN,
            "Moolah callback signature"
        );
        assertNotEq(
            bytes4(keccak256("onMorphoFlashLoan(uint256,bytes)")),
            _ON_MOOLAH_FLASH_LOAN,
            "Morpho callback selector differs"
        );
    }

    /// @notice The handler returns every field of the payload, and the inner fuse actions decode back to the same list
    function testShouldReturnCallbackDataUnchanged() public view {
        CallbackData memory sent = _callbackData();

        CallbackData memory result = _handler.onMoolahFlashLoan(_AMOUNT, abi.encode(sent));

        _assertSameCallbackData(result, sent);

        FuseAction[] memory actions = abi.decode(result.actionData, (FuseAction[]));
        FuseAction[] memory expectedActions = _fuseActions();
        assertEq(actions.length, expectedActions.length, "actions length");
        for (uint256 i; i < actions.length; ++i) {
            assertEq(actions[i].fuse, expectedActions[i].fuse, "action fuse");
            assertEq(keccak256(actions[i].data), keccak256(expectedActions[i].data), "action data");
        }
    }

    /// @notice Same path as in the vault: Moolah sends `onMoolahFlashLoan(assets, data)`, `CallbackHandlerLib` forwards
    ///         that calldata unchanged to the handler and decodes the return data as `CallbackData`
    function testShouldAnswerTheCalldataMoolahSends() public {
        CallbackData memory sent = _callbackData();

        (bool success, bytes memory returnData) = address(_handler).call(
            abi.encodeWithSelector(_ON_MOOLAH_FLASH_LOAN, _AMOUNT, abi.encode(sent))
        );

        assertTrue(success, "call succeeds");
        _assertSameCallbackData(abi.decode(returnData, (CallbackData)), sent);
    }

    /// @notice Round trip for any payload; the flash-loaned amount does not change what is returned
    /// @param assets_ Flash-loaned amount passed by Moolah
    /// @param asset_ Token to approve
    /// @param addressToApprove_ Spender to approve
    /// @param amountToApprove_ Amount to approve
    /// @param actionData_ Encoded inner fuse actions
    function testFuzzShouldReturnCallbackDataUnchanged(
        uint256 assets_,
        address asset_,
        address addressToApprove_,
        uint256 amountToApprove_,
        bytes memory actionData_
    ) public view {
        CallbackData memory sent = CallbackData({
            asset: asset_,
            addressToApprove: addressToApprove_,
            amountToApprove: amountToApprove_,
            actionData: actionData_
        });

        CallbackData memory result = _handler.onMoolahFlashLoan(assets_, abi.encode(sent));

        _assertSameCallbackData(result, sent);
    }

    /// @notice A payload that is not `CallbackData` fails closed: the decoder reverts without data, nothing is returned
    function testShouldRevertWhenDataIsNotCallbackData() public {
        _assertCallFails(abi.encodeWithSelector(_ON_MOOLAH_FLASH_LOAN, _AMOUNT, bytes("")));
        _assertCallFails(abi.encodeWithSelector(_ON_MOOLAH_FLASH_LOAN, _AMOUNT, abi.encode(_TOKEN)));
    }

    /// @notice The handler has no other external function and no fallback: the other Moolah callbacks, the Morpho
    ///         callbacks and empty calldata all fail
    function testShouldNotAnswerOtherCallbacks() public {
        bytes memory payload = abi.encode(_callbackData());

        _assertCallFails(abi.encodeWithSignature("onMoolahSupply(uint256,bytes)", _AMOUNT, payload));
        _assertCallFails(abi.encodeWithSignature("onMoolahSupplyCollateral(uint256,bytes)", _AMOUNT, payload));
        _assertCallFails(abi.encodeWithSignature("onMoolahRepay(uint256,bytes)", _AMOUNT, payload));
        _assertCallFails(abi.encodeWithSignature("onMoolahLiquidate(uint256,bytes)", _AMOUNT, payload));
        _assertCallFails(abi.encodeWithSignature("onMorphoFlashLoan(uint256,bytes)", _AMOUNT, payload));
        _assertCallFails(abi.encodeWithSignature("onMorphoSupply(uint256,bytes)", _AMOUNT, payload));
        _assertCallFails("");
    }

    /// @notice Every selector other than `onMoolahFlashLoan` fails, with a well-formed payload
    /// @param selector_ Any selector except 0x13a1a562
    /// @param assets_ Any amount
    function testFuzzShouldRejectEverySelectorOtherThanOnMoolahFlashLoan(bytes4 selector_, uint256 assets_) public {
        vm.assume(selector_ != _ON_MOOLAH_FLASH_LOAN);

        _assertCallFails(abi.encodeWithSelector(selector_, assets_, abi.encode(_callbackData())));
    }

    function _assertCallFails(bytes memory callData_) private {
        (bool success, bytes memory returnData) = address(_handler).call(callData_);
        assertFalse(success, "call fails");
        assertEq(returnData.length, 0, "no revert data");
    }

    function _callbackData() private pure returns (CallbackData memory) {
        return
            CallbackData({
                asset: _TOKEN,
                addressToApprove: _MOOLAH,
                amountToApprove: _AMOUNT,
                actionData: abi.encode(_fuseActions())
            });
    }

    function _fuseActions() private pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](2);
        actions[0] = FuseAction({
            fuse: _FUSE_A,
            data: abi.encodeWithSignature("enter((bytes32,uint256))", bytes32(uint256(0xA1)), _AMOUNT)
        });
        actions[1] = FuseAction({
            fuse: _FUSE_B,
            data: abi.encodeWithSignature("enter((bytes32,uint256,uint256))", bytes32(uint256(0xB2)), _AMOUNT, 0)
        });
    }

    function _assertSameCallbackData(CallbackData memory result_, CallbackData memory expected_) private pure {
        assertEq(result_.asset, expected_.asset, "asset");
        assertEq(result_.addressToApprove, expected_.addressToApprove, "addressToApprove");
        assertEq(result_.amountToApprove, expected_.amountToApprove, "amountToApprove");
        assertEq(keccak256(result_.actionData), keccak256(expected_.actionData), "actionData");
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";

/// @dev Native BNB entry points used by the test
interface IVBnbNative {
    function mint() external payable;

    function transfer(address to_, uint256 amount_) external returns (bool);

    function redeemUnderlying(uint256 redeemAmount_) external returns (uint256);
}

/// @dev WBNB entry point used by the test
interface IWbnb {
    function deposit() external payable;

    function withdraw(uint256 wad_) external;
}

/// @title VenusVBnbForkTest
/// @notice IL-9833. `vBNB` (native BNB market of the Venus core pool, no `underlying()`) must never be granted
///         as a substrate: granted before the other vTokens it breaks the lookup of the supply and borrow fuses,
///         granted after them it breaks the valuation, and the vault itself cannot receive native BNB.
/// @dev calls that touch `vBNB.underlying()` carry a 10 million gas limit and are asserted as
///      `ok == false` plus the returned revert data; used gas is only logged, never asserted.
contract VenusVBnbForkTest is VenusForkTestBase {
    uint256 internal constant GAS_LIMIT = 10_000_000;
    uint256 internal constant SUPPLY_AMOUNT = 1_000e18;
    /// @dev Distinct from `SUPPLY_AMOUNT`, so `vm.expectCall` counts only the failing call, not the controls
    uint256 internal constant FAILING_AMOUNT = 1_234e18;

    struct VaultState {
        uint256 usdt;
        uint256 vUsdtBalance;
        uint256 vBtcBalance;
        uint256 allowanceVUsdt;
        uint256 allowanceVBtc;
        uint256 allowanceVBnb;
        uint256 marketBalance;
    }

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 51;
    }

    function testVBnbGrantedBeforeOtherVTokensBreaksLookup() public {
        // control: with the default substrates the USDT supply passes under the same gas cap
        (bool ok, bytes memory data) = _lowLevelExec(_supplyAction(C.USDT, SUPPLY_AMOUNT));
        assertTrue(ok, "control: supply passes under the gas cap");
        assertEq(data.length, 0, "control: supply returns no data");
        assertGt(IVenusVToken(C.V_USDT).balanceOf(address(vault)), 0, "control: supplied to vUSDT");

        address[] memory subs = new address[](3);
        subs[0] = C.V_BNB;
        subs[1] = C.V_USDT;
        subs[2] = C.V_BTC;
        _grantSubstrates(subs);

        VaultState memory before_ = _state();

        // the lookup walks vBNB first and fails before any vToken is touched: neither mint nor borrow is called
        vm.expectCall(C.V_USDT, abi.encodeWithSignature("mint(uint256)", FAILING_AMOUNT), 0);
        (ok, data) = _lowLevelExec(_supplyAction(C.USDT, FAILING_AMOUNT));
        assertFalse(ok, "supply with vBNB first must fail");
        assertEq(data, abi.encodeWithSignature("FailedInnerCall()"), "supply revert data");
        _assertStateEq(before_, _state(), "after failed supply");

        vm.expectCall(C.V_USDT, abi.encodeWithSignature("borrow(uint256)", FAILING_AMOUNT), 0);
        (ok, data) = _lowLevelExec(_borrowAction(C.USDT, FAILING_AMOUNT));
        assertFalse(ok, "borrow with vBNB first must fail");
        assertEq(data, abi.encodeWithSignature("FailedInnerCall()"), "borrow revert data");
        _assertStateEq(before_, _state(), "after failed borrow");

        // the refresh walks every substrate and reaches vBNB as well
        (ok, data) = _lowLevelRefresh();
        assertFalse(ok, "updateMarketsBalances with vBNB first must fail");
        assertEq(data, abi.encodeWithSignature("FailedInnerCall()"), "refresh revert data");
        _assertStateEq(before_, _state(), "after failed refresh");

        // removing vBNB restores supply and refresh
        subs = new address[](2);
        subs[0] = C.V_USDT;
        subs[1] = C.V_BTC;
        _grantSubstrates(subs);
        (ok, data) = _lowLevelExec(_supplyAction(C.USDT, SUPPLY_AMOUNT));
        assertTrue(ok, "supply passes after removing vBNB");
        assertGt(IVenusVToken(C.V_USDT).balanceOf(address(vault)), before_.vUsdtBalance, "supply passes again");
        (ok, data) = _lowLevelRefresh();
        assertTrue(ok, "refresh passes after removing vBNB");
        _assertNavMatchesVenus("after removing vBNB");
    }

    function testVBnbGrantedAfterOtherVTokensBreaksValuation() public {
        // control: with vBNB absent the supply passes under the same gas cap
        (bool ok, bytes memory data) = _lowLevelExec(_supplyAction(C.USDT, SUPPLY_AMOUNT));
        assertTrue(ok, "control: supply passes under the gas cap");

        address[] memory subs = new address[](3);
        subs[0] = C.V_USDT;
        subs[1] = C.V_BTC;
        subs[2] = C.V_BNB;
        _grantSubstrates(subs);

        VaultState memory before_ = _state();

        // the supply itself finds vUSDT before reaching vBNB, so mint is called once; the refresh after the
        // action walks every substrate, reaches vBNB and reverts the whole execute
        vm.expectCall(C.V_USDT, abi.encodeWithSignature("mint(uint256)", FAILING_AMOUNT), 1);
        (ok, data) = _lowLevelExec(_supplyAction(C.USDT, FAILING_AMOUNT));
        assertFalse(ok, "execute with vBNB last must fail");
        assertEq(data, abi.encodeWithSignature("FailedInnerCall()"), "execute revert data");
        _assertStateEq(before_, _state(), "after failed execute");

        (ok, data) = _lowLevelRefresh();
        assertFalse(ok, "updateMarketsBalances with vBNB last must fail");
        assertEq(data, abi.encodeWithSignature("FailedInnerCall()"), "refresh revert data");
        _assertStateEq(before_, _state(), "after failed refresh");

        // removing vBNB restores both paths, again under the same cap
        subs = new address[](2);
        subs[0] = C.V_USDT;
        subs[1] = C.V_BTC;
        _grantSubstrates(subs);
        (ok, data) = _lowLevelExec(_supplyAction(C.USDT, SUPPLY_AMOUNT));
        assertTrue(ok, "supply passes after removing vBNB");
        (ok, data) = _lowLevelRefresh();
        assertTrue(ok, "refresh passes after removing vBNB");
        assertGt(IVenusVToken(C.V_USDT).balanceOf(address(vault)), before_.vUsdtBalance, "supply passes again");
        _assertNavMatchesVenus("after removing vBNB");
    }

    function testVaultCannotReceiveNativeBnb() public {
        // control: a plain account unwraps WBNB
        address plain = address(0xB0B);
        vm.deal(plain, 3 ether);
        vm.startPrank(plain);
        IWbnb(C.WBNB).deposit{value: 1 ether}();
        IWbnb(C.WBNB).withdraw(1 ether);
        vm.stopPrank();
        assertEq(plain.balance, 3 ether, "plain account got its BNB back");
        assertEq(IERC20(C.WBNB).balanceOf(plain), 0, "plain account holds no WBNB");

        // the vault holds WBNB and a vBNB position received from a third party
        deal(C.WBNB, address(vault), 1 ether);
        vm.startPrank(plain);
        IVBnbNative(C.V_BNB).mint{value: 1 ether}();
        assertTrue(
            IVBnbNative(C.V_BNB).transfer(address(vault), IVenusVToken(C.V_BNB).balanceOf(plain)),
            "vBNB transfer"
        );
        vm.stopPrank();
        uint256 vBnbBalance = IVenusVToken(C.V_BNB).balanceOf(address(vault));
        assertGt(vBnbBalance, 0, "vault holds vBNB");
        uint256 wbnbBalance = IERC20(C.WBNB).balanceOf(address(vault));
        assertEq(address(vault).balance, 0, "vault holds no native BNB");

        // a plain BNB transfer to the vault is refused (the fallback is not payable)
        vm.deal(plain, 1 ether);
        vm.prank(plain);
        (bool ok, bytes memory data) = address(vault).call{value: 1 ether}("");
        assertFalse(ok, "BNB transfer to the vault");
        assertEq(data.length, 0, "BNB transfer revert data is empty");

        // WBNB.withdraw from the vault cannot deliver native BNB to it
        vm.prank(address(vault));
        (ok, data) = C.WBNB.call(abi.encodeCall(IWbnb.withdraw, (1 ether)));
        assertFalse(ok, "WBNB.withdraw from the vault");
        emit log_named_bytes("WBNB.withdraw revert data", data);
        assertEq(data, hex"", "WBNB.withdraw revert data");

        // vBNB.redeemUnderlying from the vault cannot deliver native BNB to it
        vm.prank(address(vault));
        (ok, data) = C.V_BNB.call(abi.encodeCall(IVBnbNative.redeemUnderlying, (0.5 ether)));
        assertFalse(ok, "vBNB.redeemUnderlying from the vault");
        emit log_named_bytes("vBNB.redeemUnderlying revert data", data);
        assertEq(data, hex"", "vBNB.redeemUnderlying revert data");

        assertEq(address(vault).balance, 0, "vault still holds no native BNB");
        assertEq(IERC20(C.WBNB).balanceOf(address(vault)), wbnbBalance, "vault WBNB unchanged");
        assertEq(IVenusVToken(C.V_BNB).balanceOf(address(vault)), vBnbBalance, "vault vBNB unchanged");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev `execute` as the alpha with a 10 million gas limit; returns the raw result
    function _lowLevelExec(FuseAction memory action_) private returns (bool ok_, bytes memory data_) {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        uint256 gasBefore = gasleft();
        vm.prank(TestAddresses.ALPHA);
        (ok_, data_) = address(vault).call{gas: GAS_LIMIT}(
            abi.encodeWithSignature("execute((address,bytes)[])", actions)
        );
        emit log_named_uint("gas used by a failed execute with vBNB granted", gasBefore - gasleft());
    }

    /// @dev `updateMarketsBalances` for the Venus market as the atomist with a 10 million gas limit
    function _lowLevelRefresh() private returns (bool ok_, bytes memory data_) {
        uint256[] memory ids = new uint256[](1);
        ids[0] = MARKET;
        uint256 gasBefore = gasleft();
        vm.prank(TestAddresses.ATOMIST);
        (ok_, data_) = address(vault).call{gas: GAS_LIMIT}(
            abi.encodeWithSignature("updateMarketsBalances(uint256[])", ids)
        );
        emit log_named_uint("gas used by updateMarketsBalances", gasBefore - gasleft());
    }

    function _state() private view returns (VaultState memory s_) {
        s_.usdt = IERC20(C.USDT).balanceOf(address(vault));
        s_.vUsdtBalance = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        s_.vBtcBalance = IVenusVToken(C.V_BTC).balanceOf(address(vault));
        s_.allowanceVUsdt = IERC20(C.USDT).allowance(address(vault), C.V_USDT);
        s_.allowanceVBtc = IERC20(C.BTCB).allowance(address(vault), C.V_BTC);
        s_.allowanceVBnb = IERC20(C.WBNB).allowance(address(vault), C.V_BNB);
        s_.marketBalance = _marketBalance();
    }

    function _assertStateEq(VaultState memory a_, VaultState memory b_, string memory step_) private pure {
        assertEq(b_.usdt, a_.usdt, string.concat(step_, ": vault USDT"));
        assertEq(b_.vUsdtBalance, a_.vUsdtBalance, string.concat(step_, ": vUSDT position"));
        assertEq(b_.vBtcBalance, a_.vBtcBalance, string.concat(step_, ": vBTC position"));
        assertEq(b_.allowanceVUsdt, a_.allowanceVUsdt, string.concat(step_, ": USDT allowance"));
        assertEq(b_.allowanceVBtc, a_.allowanceVBtc, string.concat(step_, ": BTCB allowance"));
        assertEq(b_.allowanceVBnb, a_.allowanceVBnb, string.concat(step_, ": WBNB allowance"));
        assertEq(b_.marketBalance, a_.marketBalance, string.concat(step_, ": cached market balance"));
    }
}

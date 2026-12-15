// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {Errors} from "../../../contracts/libraries/errors/Errors.sol";
import {ListaLendingSupplyFuse} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {ListaLendingCollateralFuse} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {ListaLendingBorrowFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {ListaLendingBalanceFuse} from "../../../contracts/fuses/lista_lending/ListaLendingBalanceFuse.sol";
import {ListaLendingFlashLoanFuse} from "../../../contracts/fuses/lista_lending/ListaLendingFlashLoanFuse.sol";

/// @title ListaLendingFuseConstructorsTest
/// @notice Unit tests of the constructors of the five Lista Lending fuses (DA-01): zero market id, zero Moolah
///         address and the immutables VERSION, MARKET_ID and MOOLAH. No RPC needed.
contract ListaLendingFuseConstructorsTest is Test {
    uint256 private constant MARKET_ID = 65;
    address private constant MOOLAH_ADDRESS = address(0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C);

    // ------------------------------------------------------------ Market ids

    function testMarketIdsShouldBePinned() public pure {
        assertEq(IporFusionMarkets.LISTA_LENDING, 65, "LISTA_LENDING");
        assertEq(IporFusionMarkets.LISTA_LENDING_FLASH_LOAN, 66, "LISTA_LENDING_FLASH_LOAN");
    }

    // ---------------------------------------------------------------- Supply

    function testSupplyFuseShouldSetImmutables() public {
        ListaLendingSupplyFuse fuse = new ListaLendingSupplyFuse(MARKET_ID, MOOLAH_ADDRESS);
        assertEq(fuse.VERSION(), address(fuse), "VERSION");
        assertEq(fuse.MARKET_ID(), MARKET_ID, "MARKET_ID");
        assertEq(address(fuse.MOOLAH()), MOOLAH_ADDRESS, "MOOLAH");
    }

    function testSupplyFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ListaLendingSupplyFuse(0, MOOLAH_ADDRESS);
    }

    function testSupplyFuseShouldRevertWhenMoolahZeroAddress() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongAddress.selector));
        new ListaLendingSupplyFuse(MARKET_ID, address(0));
    }

    // ------------------------------------------------------------ Collateral

    function testCollateralFuseShouldSetImmutables() public {
        ListaLendingCollateralFuse fuse = new ListaLendingCollateralFuse(MARKET_ID, MOOLAH_ADDRESS);
        assertEq(fuse.VERSION(), address(fuse), "VERSION");
        assertEq(fuse.MARKET_ID(), MARKET_ID, "MARKET_ID");
        assertEq(address(fuse.MOOLAH()), MOOLAH_ADDRESS, "MOOLAH");
    }

    function testCollateralFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ListaLendingCollateralFuse(0, MOOLAH_ADDRESS);
    }

    function testCollateralFuseShouldRevertWhenMoolahZeroAddress() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongAddress.selector));
        new ListaLendingCollateralFuse(MARKET_ID, address(0));
    }

    // ---------------------------------------------------------------- Borrow

    function testBorrowFuseShouldSetImmutables() public {
        ListaLendingBorrowFuse fuse = new ListaLendingBorrowFuse(MARKET_ID, MOOLAH_ADDRESS);
        assertEq(fuse.VERSION(), address(fuse), "VERSION");
        assertEq(fuse.MARKET_ID(), MARKET_ID, "MARKET_ID");
        assertEq(address(fuse.MOOLAH()), MOOLAH_ADDRESS, "MOOLAH");
    }

    function testBorrowFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ListaLendingBorrowFuse(0, MOOLAH_ADDRESS);
    }

    function testBorrowFuseShouldRevertWhenMoolahZeroAddress() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongAddress.selector));
        new ListaLendingBorrowFuse(MARKET_ID, address(0));
    }

    // --------------------------------------------------------------- Balance

    function testBalanceFuseShouldSetImmutables() public {
        ListaLendingBalanceFuse fuse = new ListaLendingBalanceFuse(MARKET_ID, MOOLAH_ADDRESS);
        assertEq(fuse.VERSION(), address(fuse), "VERSION");
        assertEq(fuse.MARKET_ID(), MARKET_ID, "MARKET_ID");
        assertEq(address(fuse.MOOLAH()), MOOLAH_ADDRESS, "MOOLAH");
    }

    function testBalanceFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ListaLendingBalanceFuse(0, MOOLAH_ADDRESS);
    }

    function testBalanceFuseShouldRevertWhenMoolahZeroAddress() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongAddress.selector));
        new ListaLendingBalanceFuse(MARKET_ID, address(0));
    }

    // ------------------------------------------------------------ Flash loan

    function testFlashLoanFuseShouldSetImmutables() public {
        uint256 flashLoanMarketId = 66;
        ListaLendingFlashLoanFuse fuse = new ListaLendingFlashLoanFuse(flashLoanMarketId, MOOLAH_ADDRESS);
        assertEq(fuse.VERSION(), address(fuse), "VERSION");
        assertEq(fuse.MARKET_ID(), flashLoanMarketId, "MARKET_ID");
        assertEq(address(fuse.MOOLAH()), MOOLAH_ADDRESS, "MOOLAH");
    }

    function testFlashLoanFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ListaLendingFlashLoanFuse(0, MOOLAH_ADDRESS);
    }

    function testFlashLoanFuseShouldRevertWhenMoolahZeroAddress() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongAddress.selector));
        new ListaLendingFlashLoanFuse(66, address(0));
    }

    // ------------------------------------------------------------- Ordering

    function testMarketIdCheckShouldRunBeforeAddressCheck() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ListaLendingSupplyFuse(0, address(0));
    }
}

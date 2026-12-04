// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

import {Errors} from "../../../contracts/libraries/errors/Errors.sol";
import {HyperlendSupplyFuse} from "../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {HyperlendBorrowFuse} from "../../../contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
import {HyperlendCollateralFuse} from "../../../contracts/fuses/hyperlend/HyperlendCollateralFuse.sol";
import {HyperlendRepayWithATokensFuse} from "../../../contracts/fuses/hyperlend/HyperlendRepayWithATokensFuse.sol";
import {HyperlendBalanceFuse} from "../../../contracts/fuses/hyperlend/HyperlendBalanceFuse.sol";

/// @title HyperlendFuseConstructorsTest
/// @notice Unit tests of the constructors of the five Hyperlend fuses (IL-9776); no fork, the constructors make no calls
contract HyperlendFuseConstructorsTest is Test {
    uint256 private constant MARKET_ID = 63;
    address private constant PROVIDER = address(0x72c98246a98bFe64022a3190e7710E157497170C);
    uint256 private constant MAX_LTV = 0.8e18;

    // ---------------------------------------------------------------- Supply

    function testSupplyFuseShouldStoreImmutables() public {
        HyperlendSupplyFuse fuse = new HyperlendSupplyFuse(MARKET_ID, PROVIDER, MAX_LTV);
        assertEq(fuse.VERSION(), address(fuse));
        assertEq(fuse.MARKET_ID(), MARKET_ID);
        assertEq(fuse.HYPERLEND_POOL_ADDRESSES_PROVIDER(), PROVIDER);
        assertEq(fuse.MAX_LTV(), MAX_LTV);
    }

    function testSupplyFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendSupplyFuse(0, PROVIDER, MAX_LTV);
    }

    function testSupplyFuseShouldRevertWhenProviderZero() public {
        vm.expectRevert(Errors.WrongAddress.selector);
        new HyperlendSupplyFuse(MARKET_ID, address(0), MAX_LTV);
    }

    function testSupplyFuseShouldRevertWhenMaxLtvZero() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendSupplyFuse(MARKET_ID, PROVIDER, 0);
    }

    function testSupplyFuseShouldRevertWhenMaxLtvAboveOne() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendSupplyFuse(MARKET_ID, PROVIDER, 1e18 + 1);
    }

    function testSupplyFuseShouldAcceptMaxLtvBoundaries() public {
        assertEq(new HyperlendSupplyFuse(MARKET_ID, PROVIDER, 1e18).MAX_LTV(), 1e18);
        assertEq(new HyperlendSupplyFuse(MARKET_ID, PROVIDER, 1).MAX_LTV(), 1);
    }

    // ---------------------------------------------------------------- Borrow

    function testBorrowFuseShouldStoreImmutables() public {
        HyperlendBorrowFuse fuse = new HyperlendBorrowFuse(MARKET_ID, PROVIDER, MAX_LTV);
        assertEq(fuse.VERSION(), address(fuse));
        assertEq(fuse.MARKET_ID(), MARKET_ID);
        assertEq(fuse.HYPERLEND_POOL_ADDRESSES_PROVIDER(), PROVIDER);
        assertEq(fuse.MAX_LTV(), MAX_LTV);
    }

    function testBorrowFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendBorrowFuse(0, PROVIDER, MAX_LTV);
    }

    function testBorrowFuseShouldRevertWhenProviderZero() public {
        vm.expectRevert(Errors.WrongAddress.selector);
        new HyperlendBorrowFuse(MARKET_ID, address(0), MAX_LTV);
    }

    function testBorrowFuseShouldRevertWhenMaxLtvZero() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendBorrowFuse(MARKET_ID, PROVIDER, 0);
    }

    function testBorrowFuseShouldRevertWhenMaxLtvAboveOne() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendBorrowFuse(MARKET_ID, PROVIDER, 1e18 + 1);
    }

    function testBorrowFuseShouldAcceptMaxLtvBoundaries() public {
        assertEq(new HyperlendBorrowFuse(MARKET_ID, PROVIDER, 1e18).MAX_LTV(), 1e18);
        assertEq(new HyperlendBorrowFuse(MARKET_ID, PROVIDER, 1).MAX_LTV(), 1);
    }

    // ------------------------------------------------------------ Collateral

    function testCollateralFuseShouldStoreImmutables() public {
        HyperlendCollateralFuse fuse = new HyperlendCollateralFuse(MARKET_ID, PROVIDER, MAX_LTV);
        assertEq(fuse.VERSION(), address(fuse));
        assertEq(fuse.MARKET_ID(), MARKET_ID);
        assertEq(fuse.HYPERLEND_POOL_ADDRESSES_PROVIDER(), PROVIDER);
        assertEq(fuse.MAX_LTV(), MAX_LTV);
    }

    function testCollateralFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendCollateralFuse(0, PROVIDER, MAX_LTV);
    }

    function testCollateralFuseShouldRevertWhenProviderZero() public {
        vm.expectRevert(Errors.WrongAddress.selector);
        new HyperlendCollateralFuse(MARKET_ID, address(0), MAX_LTV);
    }

    function testCollateralFuseShouldRevertWhenMaxLtvZero() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendCollateralFuse(MARKET_ID, PROVIDER, 0);
    }

    function testCollateralFuseShouldRevertWhenMaxLtvAboveOne() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendCollateralFuse(MARKET_ID, PROVIDER, 1e18 + 1);
    }

    function testCollateralFuseShouldAcceptMaxLtvBoundaries() public {
        assertEq(new HyperlendCollateralFuse(MARKET_ID, PROVIDER, 1e18).MAX_LTV(), 1e18);
        assertEq(new HyperlendCollateralFuse(MARKET_ID, PROVIDER, 1).MAX_LTV(), 1);
    }

    // ------------------------------------------------------ RepayWithATokens

    function testRepayFuseShouldStoreImmutables() public {
        HyperlendRepayWithATokensFuse fuse = new HyperlendRepayWithATokensFuse(MARKET_ID, PROVIDER);
        assertEq(fuse.VERSION(), address(fuse));
        assertEq(fuse.MARKET_ID(), MARKET_ID);
        assertEq(fuse.HYPERLEND_POOL_ADDRESSES_PROVIDER(), PROVIDER);
    }

    function testRepayFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendRepayWithATokensFuse(0, PROVIDER);
    }

    function testRepayFuseShouldRevertWhenProviderZero() public {
        vm.expectRevert(Errors.WrongAddress.selector);
        new HyperlendRepayWithATokensFuse(MARKET_ID, address(0));
    }

    // --------------------------------------------------------------- Balance

    function testBalanceFuseShouldStoreImmutables() public {
        HyperlendBalanceFuse fuse = new HyperlendBalanceFuse(MARKET_ID, PROVIDER);
        assertEq(fuse.VERSION(), address(fuse));
        assertEq(fuse.MARKET_ID(), MARKET_ID);
        assertEq(fuse.HYPERLEND_POOL_ADDRESSES_PROVIDER(), PROVIDER);
    }

    function testBalanceFuseShouldRevertWhenMarketIdZero() public {
        vm.expectRevert(Errors.WrongValue.selector);
        new HyperlendBalanceFuse(0, PROVIDER);
    }

    function testBalanceFuseShouldRevertWhenProviderZero() public {
        vm.expectRevert(Errors.WrongAddress.selector);
        new HyperlendBalanceFuse(MARKET_ID, address(0));
    }
}

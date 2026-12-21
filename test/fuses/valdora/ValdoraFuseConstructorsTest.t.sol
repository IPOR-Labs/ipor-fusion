// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ValdoraSupplyFuse} from "contracts/fuses/valdora/ValdoraSupplyFuse.sol";
import {ValdoraClaimFuse} from "contracts/fuses/valdora/ValdoraClaimFuse.sol";
import {ValdoraBalanceFuse} from "contracts/fuses/valdora/ValdoraBalanceFuse.sol";
import {Errors} from "contracts/libraries/errors/Errors.sol";

contract ValdoraFuseConstructorsTest is Test {
    uint256 private constant MARKET_ID = 70;

    function testShouldRevertSupplyFuseWhenMarketIdIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ValdoraSupplyFuse(0);
    }

    function testShouldRevertClaimFuseWhenMarketIdIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ValdoraClaimFuse(0);
    }

    function testShouldRevertBalanceFuseWhenMarketIdIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(Errors.WrongValue.selector));
        new ValdoraBalanceFuse(0);
    }

    function testShouldStoreVersionAndMarketIdInSupplyFuse() public {
        ValdoraSupplyFuse fuse = new ValdoraSupplyFuse(MARKET_ID);
        assertEq(fuse.VERSION(), address(fuse));
        assertEq(fuse.MARKET_ID(), MARKET_ID);
    }

    function testShouldStoreVersionAndMarketIdInClaimFuse() public {
        ValdoraClaimFuse fuse = new ValdoraClaimFuse(MARKET_ID);
        assertEq(fuse.VERSION(), address(fuse));
        assertEq(fuse.MARKET_ID(), MARKET_ID);
    }

    function testShouldStoreVersionAndMarketIdInBalanceFuse() public {
        ValdoraBalanceFuse fuse = new ValdoraBalanceFuse(MARKET_ID);
        assertEq(fuse.VERSION(), address(fuse));
        assertEq(fuse.MARKET_ID(), MARKET_ID);
    }
}

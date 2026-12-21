// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MoonwellSupplyFuse} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {MoonwellBorrowFuse} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {MoonwellEnableMarketFuse} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";

/// @notice Test-only comptroller: answers `oracle()` with a fixed address, nothing else
contract MoonwellConstructorTestComptroller {
    address public immutable ORACLE;

    constructor(address oracle_) {
        ORACLE = oracle_;
    }

    function oracle() external view returns (address) {
        return ORACLE;
    }
}

/// @title MoonwellHealthFactorConstructorTest
/// @notice IL-9860: the constructors of the supply, borrow and enable-market fuses validate the minimum health factor
///         (1e18 to 10e18), the comptroller (non-zero, with code, non-zero `oracle()`) and the market id (non-zero);
///         no fork
contract MoonwellHealthFactorConstructorTest is Test {
    uint256 private constant MARKET_ID = 64;
    uint256 private constant MIN_HEALTH_FACTOR = 1.15e18;
    address private constant ORACLE = address(0x0A);
    address private constant NO_CODE_COMPTROLLER = address(0xC0);

    address private _comptroller;

    function setUp() public {
        _comptroller = address(new MoonwellConstructorTestComptroller(ORACLE));
    }

    function testShouldRevertOnZeroMinimum() public {
        _expectInvalidMinimum(0);
    }

    function testShouldRevertOnMinimumBelowOne() public {
        _expectInvalidMinimum(1e18 - 1);
    }

    /// @dev 0.7e18 is a valid value of the LTV cap this parameter replaced; as a health factor it must be refused
    function testShouldRevertOnAnLtvStyleValue() public {
        _expectInvalidMinimum(0.7e18);
    }

    function testShouldRevertWhenMinimumAboveUpperBound() public {
        _expectInvalidMinimum(10e18 + 1);
        _expectInvalidMinimum(type(uint256).max);
    }

    function testShouldRevertWhenComptrollerIsZero() public {
        _expectInvalidComptroller(address(0));
    }

    function testShouldRevertWhenComptrollerHasNoCode() public {
        assertEq(NO_CODE_COMPTROLLER.code.length, 0, "address without code");
        _expectInvalidComptroller(NO_CODE_COMPTROLLER);
    }

    function testShouldRevertWhenComptrollerOracleIsZero() public {
        _expectInvalidComptroller(address(new MoonwellConstructorTestComptroller(address(0))));
    }

    function testShouldRevertWhenMarketIdIsZero() public {
        bytes memory err = abi.encodeWithSelector(MoonwellPositionLib.MoonwellInvalidMarketId.selector, uint256(0));
        vm.expectRevert(err);
        new MoonwellSupplyFuse(0, _comptroller, MIN_HEALTH_FACTOR);
        vm.expectRevert(err);
        new MoonwellBorrowFuse(0, _comptroller, MIN_HEALTH_FACTOR);
        vm.expectRevert(err);
        new MoonwellEnableMarketFuse(0, _comptroller, MIN_HEALTH_FACTOR);
    }

    function testShouldStoreMinimumAndComptroller() public {
        _assertStored(1e18);
        _assertStored(1.15e18);
        _assertStored(2e18);
        _assertStored(10e18);
    }

    function _expectInvalidMinimum(uint256 minHealthFactor_) private {
        bytes memory err = abi.encodeWithSelector(
            MoonwellPositionLib.MoonwellInvalidMinHealthFactor.selector,
            minHealthFactor_
        );
        vm.expectRevert(err);
        new MoonwellSupplyFuse(MARKET_ID, _comptroller, minHealthFactor_);
        vm.expectRevert(err);
        new MoonwellBorrowFuse(MARKET_ID, _comptroller, minHealthFactor_);
        vm.expectRevert(err);
        new MoonwellEnableMarketFuse(MARKET_ID, _comptroller, minHealthFactor_);
    }

    function _expectInvalidComptroller(address comptroller_) private {
        bytes memory err = abi.encodeWithSelector(
            MoonwellPositionLib.MoonwellInvalidComptroller.selector,
            comptroller_
        );
        vm.expectRevert(err);
        new MoonwellSupplyFuse(MARKET_ID, comptroller_, MIN_HEALTH_FACTOR);
        vm.expectRevert(err);
        new MoonwellBorrowFuse(MARKET_ID, comptroller_, MIN_HEALTH_FACTOR);
        vm.expectRevert(err);
        new MoonwellEnableMarketFuse(MARKET_ID, comptroller_, MIN_HEALTH_FACTOR);
    }

    function _assertStored(uint256 minHealthFactor_) private {
        MoonwellSupplyFuse supply = new MoonwellSupplyFuse(MARKET_ID, _comptroller, minHealthFactor_);
        MoonwellBorrowFuse borrow = new MoonwellBorrowFuse(MARKET_ID, _comptroller, minHealthFactor_);
        MoonwellEnableMarketFuse enable = new MoonwellEnableMarketFuse(MARKET_ID, _comptroller, minHealthFactor_);
        assertEq(supply.MIN_HEALTH_FACTOR(), minHealthFactor_, "supply minimum");
        assertEq(borrow.MIN_HEALTH_FACTOR(), minHealthFactor_, "borrow minimum");
        assertEq(enable.MIN_HEALTH_FACTOR(), minHealthFactor_, "enable minimum");
        assertEq(supply.COMPTROLLER(), _comptroller, "supply comptroller");
        assertEq(borrow.COMPTROLLER(), _comptroller, "borrow comptroller");
        assertEq(address(enable.COMPTROLLER()), _comptroller, "enable comptroller");
        assertEq(supply.MARKET_ID(), MARKET_ID, "supply market");
        assertEq(borrow.MARKET_ID(), MARKET_ID, "borrow market");
        assertEq(enable.MARKET_ID(), MARKET_ID, "enable market");
    }
}

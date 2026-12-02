// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {HyperlendSubstrateLib} from "../../../contracts/fuses/hyperlend/lib/HyperlendSubstrateLib.sol";

/// @dev Harness so that library reverts happen in an external call and can be caught.
contract HyperlendSubstrateLibHarness {
    function encodeMaxLtv(uint256 v_) external pure returns (bytes32) {
        return HyperlendSubstrateLib.encodeMaxLtv(v_);
    }

    function getEffectiveMaxLtv(bytes32[] memory s_, uint256 g_) external pure returns (uint256) {
        return HyperlendSubstrateLib.getEffectiveMaxLtv(s_, g_);
    }
}

contract HyperlendSubstrateLibTest is Test {
    HyperlendSubstrateLibHarness internal h;

    uint256 internal constant GLOBAL = 0.8e18;

    function setUp() public {
        h = new HyperlendSubstrateLibHarness();
    }

    function _maxLtv(uint256 v_) internal pure returns (bytes32) {
        return bytes32((uint256(1) << 248) | v_);
    }

    function _arr1(bytes32 a_) internal pure returns (bytes32[] memory r) {
        r = new bytes32[](1);
        r[0] = a_;
    }

    function _arr2(bytes32 a_, bytes32 b_) internal pure returns (bytes32[] memory r) {
        r = new bytes32[](2);
        r[0] = a_;
        r[1] = b_;
    }

    function testConstants() public pure {
        assertEq(HyperlendSubstrateLib.ASSET_SUBSTRATE_TYPE, 0x00);
        assertEq(HyperlendSubstrateLib.MAX_LTV_SUBSTRATE_TYPE, 0x01);
    }

    function testEncodeMaxLtvBitLayout() public view {
        bytes32 w = h.encodeMaxLtv(0.75e18);
        assertEq(uint256(w) >> 248, 1, "tag");
        assertEq((uint256(w) << 8) >> 72, 0, "reserved bits 247..64 zero");
        assertEq(uint256(w) & type(uint64).max, 0.75e18, "value in low bits");
        assertEq(w, _maxLtv(0.75e18));
    }

    function testEncodeAssetBitLayout() public pure {
        address a = address(0x1234567890AbcdEF1234567890aBcdef12345678);
        bytes32 w = HyperlendSubstrateLib.encodeAsset(a);
        assertEq(uint256(w) >> 160, 0);
        assertEq(HyperlendSubstrateLib.substrateToAsset(w), a);
        assertTrue(HyperlendSubstrateLib.isAssetSubstrate(w));
    }

    function testEncodeMaxLtvBoundariesAndRevert() public {
        assertEq(h.encodeMaxLtv(0), _maxLtv(0));
        assertEq(h.encodeMaxLtv(1e18), _maxLtv(1e18));
        vm.expectRevert(abi.encodeWithSelector(HyperlendSubstrateLib.HyperlendMaxLtvOutOfRange.selector, 1e18 + 1));
        h.encodeMaxLtv(1e18 + 1);
    }

    function testAddressIsNeverMaxLtv(address a_) public pure {
        bytes32 w = bytes32(uint256(uint160(a_)));
        assertFalse(HyperlendSubstrateLib.isMaxLtvSubstrate(w));
        assertFalse(HyperlendSubstrateLib.isCanonicalMaxLtvSubstrate(w));
        assertEq(HyperlendSubstrateLib.isAssetSubstrate(w), a_ != address(0));
    }

    function testMaxLtvIsNeverAsset(uint256 v_) public pure {
        v_ = bound(v_, 0, 1e18);
        bytes32 w = _maxLtv(v_);
        assertFalse(HyperlendSubstrateLib.isAssetSubstrate(w));
        assertTrue(HyperlendSubstrateLib.isMaxLtvSubstrate(w));
        assertTrue(HyperlendSubstrateLib.isCanonicalMaxLtvSubstrate(w));
    }

    function testUnknownTagsZeroAndDirtyAddressAreNeitherAndDoNotRevert() public view {
        bytes32 unknown = bytes32((uint256(2) << 248) | 5e17);
        bytes32 unknownFf = bytes32((uint256(0xff) << 248) | 1);
        bytes32 zero = bytes32(0);
        bytes32 dirty = bytes32((uint256(1) << 200) | uint256(uint160(address(0xBEEF)))); // tag 0x00, bit 200 set

        bytes32[4] memory words = [unknown, unknownFf, zero, dirty];
        for (uint256 i; i < 4; ++i) {
            assertFalse(HyperlendSubstrateLib.isAssetSubstrate(words[i]), "not asset");
            assertFalse(HyperlendSubstrateLib.isMaxLtvSubstrate(words[i]), "not maxLtv");
            assertFalse(HyperlendSubstrateLib.isCanonicalMaxLtvSubstrate(words[i]), "not canonical");
            assertEq(h.getEffectiveMaxLtv(_arr1(words[i]), GLOBAL), GLOBAL, "skipped");
        }
    }

    function testNoWordMeansGlobal() public view {
        assertEq(h.getEffectiveMaxLtv(new bytes32[](0), GLOBAL), GLOBAL);
        bytes32 asset = HyperlendSubstrateLib.encodeAsset(address(0xA1));
        assertEq(h.getEffectiveMaxLtv(_arr1(asset), GLOBAL), GLOBAL);
    }

    function testLowerSubstrateWins() public view {
        assertEq(h.getEffectiveMaxLtv(_arr1(_maxLtv(0.6e18)), GLOBAL), 0.6e18);
    }

    function testHigherSubstrateClippedToGlobal() public view {
        assertEq(h.getEffectiveMaxLtv(_arr1(_maxLtv(0.9e18)), GLOBAL), GLOBAL);
        // above 1e18 (raw 64-bit value) is clipped as well
        assertEq(h.getEffectiveMaxLtv(_arr1(_maxLtv(type(uint64).max)), GLOBAL), GLOBAL);
    }

    function testSeveralTakesLowestRegardlessOfOrder() public view {
        bytes32 asset = HyperlendSubstrateLib.encodeAsset(address(0xA1));
        bytes32[] memory s = new bytes32[](4);
        s[0] = _maxLtv(0.7e18);
        s[1] = asset;
        s[2] = _maxLtv(0.5e18);
        s[3] = _maxLtv(0.6e18);
        assertEq(h.getEffectiveMaxLtv(s, GLOBAL), 0.5e18);
        (s[0], s[2]) = (s[2], s[0]);
        assertEq(h.getEffectiveMaxLtv(s, GLOBAL), 0.5e18);
    }

    function testZeroValueGivesZero() public view {
        assertEq(h.getEffectiveMaxLtv(_arr2(_maxLtv(0), _maxLtv(0.5e18)), GLOBAL), 0);
    }

    function testMalformedWordReverts() public {
        // dirty reserved bit 64 (lowest reserved bit)
        bytes32 dirtyLow = bytes32((uint256(1) << 248) | (uint256(1) << 64) | 0.5e18);
        // dirty reserved bit 247 (highest reserved bit)
        bytes32 dirtyHigh = bytes32((uint256(1) << 248) | (uint256(1) << 247) | 0.5e18);

        vm.expectRevert(
            abi.encodeWithSelector(HyperlendSubstrateLib.HyperlendInvalidMaxLtvSubstrate.selector, dirtyLow)
        );
        h.getEffectiveMaxLtv(_arr1(dirtyLow), GLOBAL);

        vm.expectRevert(
            abi.encodeWithSelector(HyperlendSubstrateLib.HyperlendInvalidMaxLtvSubstrate.selector, dirtyHigh)
        );
        h.getEffectiveMaxLtv(_arr2(_maxLtv(0.4e18), dirtyHigh), GLOBAL);
    }

    function testFuzzEffectiveIsMinOfGlobalAndValues(uint64 a_, uint64 b_, uint256 global_) public view {
        global_ = bound(global_, 0, 1e18);
        uint256 expected = global_;
        if (a_ < expected) expected = a_;
        if (b_ < expected) expected = b_;
        assertEq(h.getEffectiveMaxLtv(_arr2(_maxLtv(a_), _maxLtv(b_)), global_), expected);
    }

    function testFuzzEncodeRoundTrip(uint256 v_) public view {
        v_ = bound(v_, 0, 1e18);
        bytes32 w = h.encodeMaxLtv(v_);
        assertTrue(HyperlendSubstrateLib.isCanonicalMaxLtvSubstrate(w));
        assertEq(HyperlendSubstrateLib.substrateToMaxLtv(w), v_);
    }

    function testFuzzEncodeAboveWadReverts(uint256 v_) public {
        v_ = bound(v_, 1e18 + 1, type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(HyperlendSubstrateLib.HyperlendMaxLtvOutOfRange.selector, v_));
        h.encodeMaxLtv(v_);
    }
}

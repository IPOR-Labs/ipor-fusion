// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {HyperCoreSpotSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";

/// @dev Own storage harness: grants substrates on the test contract's storage and exposes the library.
contract HyperCoreSpotSubstrateHarness {
    function grant(uint256 marketId_, bytes32[] memory substrates_) external {
        PlasmaVaultConfigLib.grantMarketSubstrates(marketId_, substrates_);
    }

    function encodeSpotMarket(uint32 i_, uint88 n_, uint16 d_, uint32 w_) external pure returns (bytes32) {
        return HyperCoreSpotSubstrateLib.encodeSpotMarket(i_, n_, d_, w_);
    }

    function decodeSpotMarket(bytes32 s_) external pure returns (uint32, uint88, uint16, uint32) {
        return HyperCoreSpotSubstrateLib.decodeSpotMarket(s_);
    }

    function encodeSpotBalanceCap(uint64 t_, uint128 c_) external pure returns (bytes32) {
        return HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(t_, c_);
    }

    function decodeSpotBalanceCap(bytes32 s_) external pure returns (uint64, uint128) {
        return HyperCoreSpotSubstrateLib.decodeSpotBalanceCap(s_);
    }

    function spotSubstrateType(bytes32 s_) external pure returns (uint8) {
        return HyperCoreSpotSubstrateLib.spotSubstrateType(s_);
    }

    function getSpotMarket(uint256 m_, uint32 i_) external view returns (bool, uint88, uint16, uint32) {
        return HyperCoreSpotSubstrateLib.getSpotMarket(m_, i_);
    }

    function getSpotBalanceCap(uint256 m_, uint64 t_) external view returns (bool, uint128) {
        return HyperCoreSpotSubstrateLib.getSpotBalanceCap(m_, t_);
    }

    // Existing library (old code path), used to prove the new words are invisible to it.
    function oldType(bytes32 s_) external pure returns (HyperCoreSubstrateLib.SubstrateType) {
        return HyperCoreSubstrateLib.substrateType(s_);
    }

    function oldSpotToken(uint256 m_, uint64 t_) external view returns (bytes memory) {
        (bool a, address b) = HyperCoreSubstrateLib.getSpotToken(m_, t_);
        return abi.encode(a, b);
    }

    function oldSpotTokens(uint256 m_) external view returns (bytes memory) {
        (uint64[] memory a, address[] memory b) = HyperCoreSubstrateLib.getSpotTokens(m_);
        return abi.encode(a, b);
    }

    function oldPerpMarket(uint256 m_, uint32 a_) external view returns (bytes memory) {
        (bool a, uint88 b, bool c) = HyperCoreSubstrateLib.getPerpMarket(m_, a_);
        return abi.encode(a, b, c);
    }

    function oldPerpMarketStats(uint256 m_) external view returns (bytes memory) {
        (uint256 a, bool b, uint32 c) = HyperCoreSubstrateLib.getPerpMarketStats(m_);
        return abi.encode(a, b, c);
    }

    function oldConfig(uint256 m_, HyperCoreSubstrateLib.ConfigKey k_) external view returns (bytes memory) {
        (bool a, uint240 b) = HyperCoreSubstrateLib.getConfig(m_, k_);
        return abi.encode(a, b);
    }

    function oldSendCap(uint256 m_, uint64 t_) external view returns (bytes memory) {
        (bool a, uint128 b) = HyperCoreSubstrateLib.getSendCap(m_, t_);
        return abi.encode(a, b);
    }

    function oldPerpPositionCap(uint256 m_, uint32 a_) external view returns (bytes memory) {
        (bool a, uint88 b) = HyperCoreSubstrateLib.getPerpPositionCap(m_, a_);
        return abi.encode(a, b);
    }

    function oldBuilder(uint256 m_, address b_) external view returns (bytes memory) {
        (bool a, uint64 b) = HyperCoreSubstrateLib.getBuilder(m_, b_);
        return abi.encode(a, b);
    }

    function oldDestination(uint256 m_, address d_) external view returns (bytes memory) {
        return abi.encode(HyperCoreSubstrateLib.isDestinationGranted(m_, d_));
    }
}

contract HyperCoreSpotSubstrateLibTest is Test {
    uint256 private constant _MARKET = 55;
    uint256 private constant _MARKET_WITH_SPOT = 56;

    // SDK contract: SpotMarket(107, 250_000e6, 100, 10) and SpotBalanceCap(150, 1_000_000e6)
    bytes32 private constant _GOLDEN_SPOT_MARKET = 0x080000006b0000000000003a3529440000640000000a00000000000000000000;
    bytes32 private constant _GOLDEN_SPOT_BALANCE_CAP =
        0x090000000000000000000000000000960000000000000000000000e8d4a51000;

    HyperCoreSpotSubstrateHarness private _h;

    function setUp() public {
        _h = new HyperCoreSpotSubstrateHarness();
    }

    function _one(bytes32 a_) private pure returns (bytes32[] memory arr_) {
        arr_ = new bytes32[](1);
        arr_[0] = a_;
    }

    function _two(bytes32 a_, bytes32 b_) private pure returns (bytes32[] memory arr_) {
        arr_ = new bytes32[](2);
        arr_[0] = a_;
        arr_[1] = b_;
    }

    function testGoldenWordsAndConstants() public view {
        assertEq(_h.encodeSpotMarket(107, 250_000e6, 100, 10), _GOLDEN_SPOT_MARKET);
        assertEq(_h.encodeSpotBalanceCap(150, 1_000_000e6), _GOLDEN_SPOT_BALANCE_CAP);

        (uint32 i, uint88 n, uint16 d, uint32 w) = _h.decodeSpotMarket(_GOLDEN_SPOT_MARKET);
        assertEq(i, 107);
        assertEq(n, 250_000e6);
        assertEq(d, 100);
        assertEq(w, 10);
        (uint64 t, uint128 c) = _h.decodeSpotBalanceCap(_GOLDEN_SPOT_BALANCE_CAP);
        assertEq(t, 150);
        assertEq(c, 1_000_000e6);

        assertEq(_h.spotSubstrateType(_GOLDEN_SPOT_MARKET), 8);
        assertEq(_h.spotSubstrateType(_GOLDEN_SPOT_BALANCE_CAP), 9);
        assertEq(HyperCoreSpotSubstrateLib.TYPE_SPOT_MARKET, 8);
        assertEq(HyperCoreSpotSubstrateLib.TYPE_SPOT_BALANCE_CAP, 9);
        assertEq(HyperCoreSpotSubstrateLib.MAX_DEVIATION_BPS_LIMIT, 500);
    }

    function testFuzzSpotMarketRoundTrip(uint32 i_, uint88 n_, uint16 d_, uint32 w_) public view {
        bytes32 word = _h.encodeSpotMarket(i_, n_, d_, w_);
        assertEq(_h.spotSubstrateType(word), 8);
        (uint32 i, uint88 n, uint16 d, uint32 w) = _h.decodeSpotMarket(word);
        assertEq(i, i_);
        assertEq(n, n_);
        assertEq(d, d_);
        assertEq(w, w_);
    }

    function testFuzzSpotBalanceCapRoundTrip(uint64 t_, uint128 c_) public view {
        bytes32 word = _h.encodeSpotBalanceCap(t_, c_);
        assertEq(_h.spotSubstrateType(word), 9);
        (uint64 t, uint128 c) = _h.decodeSpotBalanceCap(word);
        assertEq(t, t_);
        assertEq(c, c_);
    }

    function testDecodeSpotMarketRejectsWrongType() public {
        bytes32 capWord = _GOLDEN_SPOT_BALANCE_CAP;
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, capWord)
        );
        _h.decodeSpotMarket(capWord);

        bytes32 sendCap = HyperCoreSubstrateLib.encodeSendCap(1, 1);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, sendCap)
        );
        _h.decodeSpotMarket(sendCap);

        bytes32 zero = bytes32(0);
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, zero));
        _h.decodeSpotMarket(zero);
    }

    function testDecodeSpotBalanceCapRejectsWrongType() public {
        bytes32 marketWord = _GOLDEN_SPOT_MARKET;
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, marketWord)
        );
        _h.decodeSpotBalanceCap(marketWord);

        bytes32 sendCap = HyperCoreSubstrateLib.encodeSendCap(1, 1);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, sendCap)
        );
        _h.decodeSpotBalanceCap(sendCap);
    }

    function testDecodeSpotMarketRejectsEveryReservedBit() public {
        for (uint256 bit; bit < 80; ++bit) {
            bytes32 word = bytes32(uint256(_GOLDEN_SPOT_MARKET) | (uint256(1) << bit));
            vm.expectRevert(
                abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, word)
            );
            _h.decodeSpotMarket(word);
        }
    }

    function testDecodeSpotBalanceCapRejectsEveryReservedBit() public {
        for (uint256 bit = 192; bit < 248; ++bit) {
            bytes32 word = bytes32(uint256(_GOLDEN_SPOT_BALANCE_CAP) | (uint256(1) << bit));
            vm.expectRevert(
                abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, word)
            );
            _h.decodeSpotBalanceCap(word);
        }
    }

    function testGetSpotMarketNotGrantedReturnsFalse() public {
        (bool g, uint88 n, uint16 d, uint32 w) = _h.getSpotMarket(_MARKET, 107);
        assertFalse(g);
        assertEq(n, 0);
        assertEq(d, 0);
        assertEq(w, 0);

        // A grant for another pair does not match.
        _h.grant(_MARKET, _one(_GOLDEN_SPOT_MARKET));
        (g, n, d, w) = _h.getSpotMarket(_MARKET, 108);
        assertFalse(g);
        assertEq(n, 0);
    }

    function testGetSpotBalanceCapNotGrantedReturnsFalse() public {
        (bool s, uint128 c) = _h.getSpotBalanceCap(_MARKET, 150);
        assertFalse(s);
        assertEq(c, 0);

        _h.grant(_MARKET, _one(_GOLDEN_SPOT_BALANCE_CAP));
        (s, c) = _h.getSpotBalanceCap(_MARKET, 151);
        assertFalse(s);
        assertEq(c, 0);
    }

    function testGetSpotMarketAndCapFoundAmongOtherTypes() public {
        bytes32[] memory words = new bytes32[](6);
        words[0] = HyperCoreSubstrateLib.encodeSpotToken(150, address(0xAB));
        words[1] = HyperCoreSpotSubstrateLib.encodeSpotMarket(5, 1e6, 50, 4);
        words[2] = _GOLDEN_SPOT_BALANCE_CAP;
        words[3] = HyperCoreSubstrateLib.encodeSendCap(150, 77);
        words[4] = _GOLDEN_SPOT_MARKET;
        words[5] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(1, 0);
        _h.grant(_MARKET, words);

        (bool g, uint88 n, uint16 d, uint32 w) = _h.getSpotMarket(_MARKET, 107);
        assertTrue(g);
        assertEq(n, 250_000e6);
        assertEq(d, 100);
        assertEq(w, 10);

        (g, n, d, w) = _h.getSpotMarket(_MARKET, 5);
        assertTrue(g);
        assertEq(n, 1e6);
        assertEq(d, 50);
        assertEq(w, 4);

        (bool s, uint128 c) = _h.getSpotBalanceCap(_MARKET, 150);
        assertTrue(s);
        assertEq(c, 1_000_000e6);

        // A zero cap is a set cap (pair becomes sell-only), distinct from "not granted".
        (s, c) = _h.getSpotBalanceCap(_MARKET, 1);
        assertTrue(s);
        assertEq(c, 0);
    }

    function testDuplicateSpotMarketReverts() public {
        bytes32 second = HyperCoreSpotSubstrateLib.encodeSpotMarket(107, 1e6, 10, 3);
        _h.grant(_MARKET, _two(_GOLDEN_SPOT_MARKET, second));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateDuplicate.selector, second)
        );
        _h.getSpotMarket(_MARKET, 107);

        // The other pair index is not affected by the duplicate of 107.
        (bool g, , , ) = _h.getSpotMarket(_MARKET, 5);
        assertFalse(g);
    }

    function testDuplicateSpotBalanceCapReverts() public {
        bytes32 second = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(150, 5);
        _h.grant(_MARKET, _two(_GOLDEN_SPOT_BALANCE_CAP, second));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateDuplicate.selector, second)
        );
        _h.getSpotBalanceCap(_MARKET, 150);

        (bool s, ) = _h.getSpotBalanceCap(_MARKET, 7);
        assertFalse(s);
    }

    function testMalformedGrantedWordRevertsInLookup() public {
        // Type 8 word with a reserved bit set is rejected when the lookup reaches it, whatever pair is asked.
        bytes32 bad = bytes32(uint256(_GOLDEN_SPOT_MARKET) | 1);
        _h.grant(_MARKET, _one(bad));
        vm.expectRevert(abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, bad));
        _h.getSpotMarket(_MARKET, 999);

        bytes32 badCap = bytes32(uint256(_GOLDEN_SPOT_BALANCE_CAP) | (uint256(1) << 200));
        _h.grant(_MARKET, _one(badCap));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreSpotSubstrateLib.HyperCoreSpotSubstrateInvalid.selector, badCap)
        );
        _h.getSpotBalanceCap(_MARKET, 999);
    }

    function testOtherTypeWordsAreSkippedByNewLookups() public {
        bytes32[] memory words = new bytes32[](4);
        words[0] = HyperCoreSubstrateLib.encodeSendCap(150, 5);
        words[1] = HyperCoreSubstrateLib.encodePerpMarket(1, 1e6, false);
        words[2] = HyperCoreSubstrateLib.encodeDestination(address(0xD1));
        words[3] = bytes32(uint256(0xff) << 248);
        _h.grant(_MARKET, words);

        (bool g, , , ) = _h.getSpotMarket(_MARKET, 1);
        assertFalse(g);
        (bool s, ) = _h.getSpotBalanceCap(_MARKET, 150);
        assertFalse(s);
    }

    function testExistingLibraryDoesNotSeeSpotWords() public view {
        assertEq(uint8(_h.oldType(_GOLDEN_SPOT_MARKET)), uint8(HyperCoreSubstrateLib.SubstrateType.Undefined));
        assertEq(uint8(_h.oldType(_GOLDEN_SPOT_BALANCE_CAP)), uint8(HyperCoreSubstrateLib.SubstrateType.Undefined));
    }

    function testExistingLookupsIdenticalWithAndWithoutSpotWords() public {
        bytes32[] memory base = new bytes32[](8);
        base[0] = HyperCoreSubstrateLib.encodeSpotToken(0, address(0xC0));
        base[1] = HyperCoreSubstrateLib.encodeSpotToken(150, address(0xC1));
        base[2] = HyperCoreSubstrateLib.encodePerpMarket(1, 5e6, true);
        base[3] = HyperCoreSubstrateLib.encodeDestination(address(0xD1));
        base[4] = HyperCoreSubstrateLib.encodeBuilder(address(0xB1), 30);
        base[5] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, 120);
        base[6] = HyperCoreSubstrateLib.encodeSendCap(150, 999);
        base[7] = HyperCoreSubstrateLib.encodePerpPositionCap(1, 8e6);

        bytes32[] memory withSpot = new bytes32[](12);
        for (uint256 i; i < 8; ++i) withSpot[i] = base[i];
        withSpot[8] = _GOLDEN_SPOT_MARKET;
        withSpot[9] = _GOLDEN_SPOT_BALANCE_CAP;
        withSpot[10] = HyperCoreSpotSubstrateLib.encodeSpotMarket(1, 1, 1, 1);
        withSpot[11] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(0, 1);

        _h.grant(_MARKET, base);
        _h.grant(_MARKET_WITH_SPOT, withSpot);

        assertEq(_h.oldSpotTokens(_MARKET), _h.oldSpotTokens(_MARKET_WITH_SPOT));
        (uint64[] memory tA, ) = abi.decode(_h.oldSpotTokens(_MARKET), (uint64[], address[]));
        assertEq(tA.length, 2);

        for (uint64 t; t < 3; ++t) {
            assertEq(_h.oldSpotToken(_MARKET, t), _h.oldSpotToken(_MARKET_WITH_SPOT, t));
            assertEq(_h.oldSendCap(_MARKET, t), _h.oldSendCap(_MARKET_WITH_SPOT, t));
        }
        assertEq(_h.oldSpotToken(_MARKET, 150), abi.encode(true, address(0xC1)));
        assertEq(_h.oldSendCap(_MARKET, 150), abi.encode(true, uint128(999)));

        for (uint32 a; a < 3; ++a) {
            assertEq(_h.oldPerpMarket(_MARKET, a), _h.oldPerpMarket(_MARKET_WITH_SPOT, a));
            assertEq(_h.oldPerpPositionCap(_MARKET, a), _h.oldPerpPositionCap(_MARKET_WITH_SPOT, a));
        }
        assertEq(_h.oldPerpMarket(_MARKET, 1), abi.encode(true, uint88(5e6), true));
        assertEq(_h.oldPerpMarketStats(_MARKET), _h.oldPerpMarketStats(_MARKET_WITH_SPOT));
        assertEq(_h.oldBuilder(_MARKET, address(0xB1)), _h.oldBuilder(_MARKET_WITH_SPOT, address(0xB1)));
        assertEq(_h.oldBuilder(_MARKET, address(0xB1)), abi.encode(true, uint64(30)));
        assertEq(_h.oldDestination(_MARKET, address(0xD1)), _h.oldDestination(_MARKET_WITH_SPOT, address(0xD1)));
        assertEq(_h.oldDestination(_MARKET_WITH_SPOT, address(0xD1)), abi.encode(true));

        for (uint8 k = 1; k <= uint8(type(HyperCoreSubstrateLib.ConfigKey).max); ++k) {
            HyperCoreSubstrateLib.ConfigKey key = HyperCoreSubstrateLib.ConfigKey(k);
            assertEq(_h.oldConfig(_MARKET, key), _h.oldConfig(_MARKET_WITH_SPOT, key));
        }
        assertEq(
            _h.oldConfig(_MARKET, HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds),
            abi.encode(true, uint240(120))
        );

        // The new lookups still find the new words on the combined list.
        (bool g, uint88 n, , ) = _h.getSpotMarket(_MARKET_WITH_SPOT, 107);
        assertTrue(g);
        assertEq(n, 250_000e6);
    }
}

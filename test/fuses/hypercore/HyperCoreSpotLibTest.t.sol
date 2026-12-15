// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreTestHelper} from "./HyperCoreTestHelper.sol";
import {HyperCoreSpotRawFixtures} from "./fixtures/HyperCoreSpotRawFixtures.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";

/// @dev Exposes the internal library reader so reverts can be asserted with `vm.expectRevert`.
contract HyperCoreSpotLibHarness {
    function spotInfo(uint64 pairIndex_) external view returns (HyperCoreLib.SpotInfo memory) {
        return HyperCoreLib.spotInfo(pairIndex_);
    }
}

/// @title HyperCoreSpotLibTest
/// @notice Proves the `HyperCoreLib.spotInfo` reader (precompile 0x80B) matches the mainnet ABI and the mock.
contract HyperCoreSpotLibTest is Test {
    HyperCoreMockState internal state;
    HyperCoreSpotLibHarness internal harness;

    function setUp() public {
        state = HyperCoreTestHelper.etchPrecompiles(vm);
        harness = new HyperCoreSpotLibHarness();
    }

    function testPinnedConstants() public pure {
        assertEq(HyperCoreLib.SPOT_INFO_PRECOMPILE, address(uint160(0x80B)), "spotInfo precompile address");
        assertEq(HyperCoreLib.SPOT_ASSET_OFFSET, 10_000, "spot asset offset");
    }

    /// @dev The raw mainnet bytes decode with the reader's struct: proves the ABI shape matches mainnet.
    function testDecodesMainnetPair107Fixture() public pure {
        HyperCoreLib.SpotInfo memory info = abi.decode(
            HyperCoreSpotRawFixtures.spotInfoMainnetPair107(),
            (HyperCoreLib.SpotInfo)
        );
        assertEq(info.tokens[0], 150, "base token HYPE");
        assertEq(info.tokens[1], 0, "quote token USDC");
        assertEq(info.name, string(hex"31303700"), "name is the pair index text plus a zero byte");
    }

    /// @dev Pair 207 is quoted in token 268, not USDC.
    function testDecodesMainnetPair207Fixture() public pure {
        HyperCoreLib.SpotInfo memory info = abi.decode(
            HyperCoreSpotRawFixtures.spotInfoMainnetPair207(),
            (HyperCoreLib.SpotInfo)
        );
        assertEq(info.tokens[0], 150, "base token HYPE");
        assertEq(info.tokens[1], 268, "quote token differs from USDC");
    }

    /// @dev The reader returns the same value from the mainnet bytes as from the mock default.
    function testReaderReadsMainnetBytesServedAtPrecompile() public {
        vm.mockCall(
            HyperCoreLib.SPOT_INFO_PRECOMPILE,
            abi.encode(uint64(207)),
            HyperCoreSpotRawFixtures.spotInfoMainnetPair207()
        );
        HyperCoreLib.SpotInfo memory info = harness.spotInfo(207);
        assertEq(info.tokens[0], 150, "base token");
        assertEq(info.tokens[1], 268, "quote token");
        assertEq(bytes(info.name).length, 4, "name length");
    }

    function testReadsMockDefaultPair107() public view {
        HyperCoreLib.SpotInfo memory info = harness.spotInfo(107);
        assertEq(info.tokens[0], 150, "base token");
        assertEq(info.tokens[1], 0, "quote token");
        assertEq(info.name, string(hex"31303700"), "name");
    }

    function testReadsConfiguredPair() public {
        state.setSpotInfo(255, HyperCoreMockState.SpotInfo({name: "PAIR255", tokens: [uint64(150), uint64(360)]}));
        HyperCoreLib.SpotInfo memory info = harness.spotInfo(255);
        assertEq(info.name, "PAIR255", "name");
        assertEq(info.tokens[0], 150, "base token");
        assertEq(info.tokens[1], 360, "quote token");
    }

    /// @dev The precompile input is exactly `abi.encode(uint64(pair))`, with no selector and no padding changes.
    function testPrecompileInputIsExactlyAbiEncodedPairIndex() public {
        vm.expectCall(HyperCoreLib.SPOT_INFO_PRECOMPILE, abi.encode(uint64(107)));
        harness.spotInfo(107);
    }

    /// @dev Unknown pair: the mock reverts like mainnet (PrecompileError), the reader maps it to the lib error.
    function testUnknownPairRevertsWithPrecompileFailed() public {
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, HyperCoreLib.SPOT_INFO_PRECOMPILE)
        );
        harness.spotInfo(99_999_999);
    }

    /// @dev Empty answer (precompile without code) is treated as a failure.
    function testEmptyAnswerRevertsWithPrecompileFailed() public {
        vm.etch(HyperCoreLib.SPOT_INFO_PRECOMPILE, bytes(""));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreLib.HyperCorePrecompileFailed.selector, HyperCoreLib.SPOT_INFO_PRECOMPILE)
        );
        harness.spotInfo(107);
    }
}

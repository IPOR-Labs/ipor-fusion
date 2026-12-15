// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";

/// @dev Vault-like storage holder: grants substrates and runs the library checks in its own storage
contract ListaLendingSubstrateLibHarness {
    function grant(uint256 marketId_, bytes32[] memory words_) external {
        PlasmaVaultConfigLib.grantMarketSubstrates(marketId_, words_);
    }

    function isMarketGranted(uint256 marketId_, bytes32 id_) external view returns (bool) {
        return ListaLendingSubstrateLib.isMarketGranted(marketId_, id_);
    }

    function isCollateralGranted(uint256 marketId_, address token_) external view returns (bool) {
        return ListaLendingSubstrateLib.isCollateralGranted(marketId_, token_);
    }

    function isProviderGranted(uint256 marketId_, address provider_) external view returns (bool) {
        return ListaLendingSubstrateLib.isProviderGranted(marketId_, provider_);
    }

    function rawGranted(uint256 marketId_, bytes32 word_) external view returns (bool) {
        return PlasmaVaultConfigLib.isMarketSubstrateGranted(marketId_, word_);
    }

    function decodeCollateral(bytes32 word_) external pure returns (address) {
        return ListaLendingSubstrateLib.decodeCollateral(word_);
    }

    function decodeProvider(bytes32 word_) external pure returns (address) {
        return ListaLendingSubstrateLib.decodeProvider(word_);
    }
}

contract ListaLendingSubstrateLibTest is Test {
    uint256 private constant MARKET = 65;
    address private constant TOKEN = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d;
    address private constant PROVIDER = 0x1111111111111111111111111111111111111111;
    bytes32 private constant MARKET_ID_A = keccak256("lista market a");
    bytes32 private constant MARKET_ID_B = keccak256("lista market b");

    ListaLendingSubstrateLibHarness private _h;

    function setUp() public {
        _h = new ListaLendingSubstrateLibHarness();
    }

    function _grantDefault() private {
        bytes32[] memory words = new bytes32[](3);
        words[0] = MARKET_ID_A;
        words[1] = ListaLendingSubstrateLib.encodeCollateral(TOKEN);
        words[2] = ListaLendingSubstrateLib.encodeProvider(PROVIDER);
        _h.grant(MARKET, words);
    }

    function _isTyped(bytes32 word_, uint256 type_) private pure returns (bool) {
        return (uint256(word_) >> 160) == (type_ << 88);
    }

    function testEncodeCollateralLayout() public pure {
        bytes32 word = ListaLendingSubstrateLib.encodeCollateral(TOKEN);
        assertEq(word, bytes32(abi.encodePacked(bytes1(0x01), bytes11(0), TOKEN)));
        assertEq(uint256(word) >> 248, 1);
        assertEq((uint256(word) >> 160) & ((1 << 88) - 1), 0);
        assertEq(address(uint160(uint256(word))), TOKEN);
    }

    function testEncodeProviderLayout() public pure {
        bytes32 word = ListaLendingSubstrateLib.encodeProvider(PROVIDER);
        assertEq(word, bytes32(abi.encodePacked(bytes1(0x02), bytes11(0), PROVIDER)));
        assertEq(uint256(word) >> 248, 2);
        assertEq((uint256(word) >> 160) & ((1 << 88) - 1), 0);
        assertEq(address(uint160(uint256(word))), PROVIDER);
    }

    function testRoundTrip() public view {
        bytes32 c = ListaLendingSubstrateLib.encodeCollateral(TOKEN);
        bytes32 p = ListaLendingSubstrateLib.encodeProvider(PROVIDER);
        assertTrue(ListaLendingSubstrateLib.isCollateralWord(c));
        assertTrue(ListaLendingSubstrateLib.isProviderWord(p));
        assertEq(_h.decodeCollateral(c), TOKEN);
        assertEq(_h.decodeProvider(p), PROVIDER);
    }

    function testFuzzRoundTrip(address addr_) public view {
        bytes32 c = ListaLendingSubstrateLib.encodeCollateral(addr_);
        bytes32 p = ListaLendingSubstrateLib.encodeProvider(addr_);
        assertTrue(ListaLendingSubstrateLib.isCollateralWord(c));
        assertTrue(ListaLendingSubstrateLib.isProviderWord(p));
        assertEq(_h.decodeCollateral(c), addr_);
        assertEq(_h.decodeProvider(p), addr_);
        assertTrue(c != p);
    }

    function testZeroAddressWordsAreStillTyped() public view {
        bytes32 c = ListaLendingSubstrateLib.encodeCollateral(address(0));
        bytes32 p = ListaLendingSubstrateLib.encodeProvider(address(0));
        assertEq(c, bytes32(uint256(1) << 248));
        assertEq(p, bytes32(uint256(2) << 248));
        assertTrue(ListaLendingSubstrateLib.isCollateralWord(c));
        assertTrue(ListaLendingSubstrateLib.isProviderWord(p));
        assertEq(_h.decodeCollateral(c), address(0));
        assertEq(_h.decodeProvider(p), address(0));
    }

    function testTypedWordsAreNeverMarkets() public pure {
        assertFalse(ListaLendingSubstrateLib.isMarketWord(ListaLendingSubstrateLib.encodeCollateral(TOKEN)));
        assertFalse(ListaLendingSubstrateLib.isMarketWord(ListaLendingSubstrateLib.encodeProvider(PROVIDER)));
        assertFalse(ListaLendingSubstrateLib.isProviderWord(ListaLendingSubstrateLib.encodeCollateral(TOKEN)));
        assertFalse(ListaLendingSubstrateLib.isCollateralWord(ListaLendingSubstrateLib.encodeProvider(PROVIDER)));
    }

    function testRealMarketIdIsMarketWord() public pure {
        assertTrue(ListaLendingSubstrateLib.isMarketWord(MARKET_ID_A));
        assertTrue(ListaLendingSubstrateLib.isMarketWord(MARKET_ID_B));
        assertFalse(ListaLendingSubstrateLib.isCollateralWord(MARKET_ID_A));
        assertFalse(ListaLendingSubstrateLib.isProviderWord(MARKET_ID_A));
    }

    function testDirtyPaddingBitsMakeWordAMarket() public pure {
        for (uint256 t = 1; t <= 2; ++t) {
            for (uint256 bit = 160; bit < 248; ++bit) {
                bytes32 word = bytes32((t << 248) | (uint256(1) << bit) | uint256(uint160(TOKEN)));
                assertTrue(ListaLendingSubstrateLib.isMarketWord(word), "padding bit");
                assertFalse(ListaLendingSubstrateLib.isCollateralWord(word), "padding bit collateral");
                assertFalse(ListaLendingSubstrateLib.isProviderWord(word), "padding bit provider");
            }
        }
    }

    function testUnknownTypeBytesAreMarkets() public pure {
        for (uint256 t = 0; t < 256; ++t) {
            bytes32 word = bytes32((t << 248) | uint256(uint160(TOKEN)));
            if (t == 1 || t == 2) {
                assertFalse(ListaLendingSubstrateLib.isMarketWord(word), "typed");
            } else {
                assertTrue(ListaLendingSubstrateLib.isMarketWord(word), "unknown tag");
            }
        }
        assertTrue(ListaLendingSubstrateLib.isMarketWord(bytes32((uint256(0x00) << 248) | uint160(TOKEN))));
        assertTrue(ListaLendingSubstrateLib.isMarketWord(bytes32((uint256(0x03) << 248) | uint160(TOKEN))));
        assertTrue(ListaLendingSubstrateLib.isMarketWord(bytes32((uint256(0xff) << 248) | uint160(TOKEN))));
        assertTrue(ListaLendingSubstrateLib.isMarketWord(bytes32(0)));
    }

    function testFuzzClassification(bytes32 word_) public pure {
        bool isC = _isTyped(word_, 1);
        bool isP = _isTyped(word_, 2);
        assertEq(ListaLendingSubstrateLib.isCollateralWord(word_), isC);
        assertEq(ListaLendingSubstrateLib.isProviderWord(word_), isP);
        assertEq(ListaLendingSubstrateLib.isMarketWord(word_), !isC && !isP);
        assertFalse(isC && isP);
    }

    function testDecodeCollateralRevertsForOtherWords() public {
        bytes32[3] memory words = [
            MARKET_ID_A,
            ListaLendingSubstrateLib.encodeProvider(PROVIDER),
            bytes32((uint256(3) << 248) | uint256(uint160(TOKEN)))
        ];
        for (uint256 i; i < words.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    ListaLendingSubstrateLib.ListaLendingSubstrateLibNotCollateralWord.selector,
                    words[i]
                )
            );
            _h.decodeCollateral(words[i]);
        }
    }

    function testDecodeProviderRevertsForOtherWords() public {
        bytes32[3] memory words = [
            MARKET_ID_A,
            ListaLendingSubstrateLib.encodeCollateral(TOKEN),
            bytes32((uint256(3) << 248) | uint256(uint160(PROVIDER)))
        ];
        for (uint256 i; i < words.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    ListaLendingSubstrateLib.ListaLendingSubstrateLibNotProviderWord.selector,
                    words[i]
                )
            );
            _h.decodeProvider(words[i]);
        }
    }

    function testFuzzDecodeRevertsByKind(bytes32 word_) public {
        if (!ListaLendingSubstrateLib.isCollateralWord(word_)) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    ListaLendingSubstrateLib.ListaLendingSubstrateLibNotCollateralWord.selector,
                    word_
                )
            );
            _h.decodeCollateral(word_);
        }
        if (!ListaLendingSubstrateLib.isProviderWord(word_)) {
            vm.expectRevert(
                abi.encodeWithSelector(ListaLendingSubstrateLib.ListaLendingSubstrateLibNotProviderWord.selector, word_)
            );
            _h.decodeProvider(word_);
        }
    }

    function testGrantChecksOnVaultStorage() public {
        _grantDefault();
        assertTrue(_h.isMarketGranted(MARKET, MARKET_ID_A));
        assertFalse(_h.isMarketGranted(MARKET, MARKET_ID_B));
        assertTrue(_h.isCollateralGranted(MARKET, TOKEN));
        assertFalse(_h.isCollateralGranted(MARKET, address(0xBEEF)));
        assertTrue(_h.isProviderGranted(MARKET, PROVIDER));
        assertFalse(_h.isProviderGranted(MARKET, address(0xBEEF)));
    }

    function testGrantsAreScopedToMarketId() public {
        _grantDefault();
        assertFalse(_h.isMarketGranted(MARKET + 1, MARKET_ID_A));
        assertFalse(_h.isCollateralGranted(MARKET + 1, TOKEN));
        assertFalse(_h.isProviderGranted(MARKET + 1, PROVIDER));
    }

    function testTypedWordsAreNeverAcceptedAsMarketId() public {
        _grantDefault();
        bytes32 c = ListaLendingSubstrateLib.encodeCollateral(TOKEN);
        bytes32 p = ListaLendingSubstrateLib.encodeProvider(PROVIDER);
        // granted in storage, but must not pass as a market id
        assertTrue(_h.rawGranted(MARKET, c));
        assertTrue(_h.rawGranted(MARKET, p));
        assertFalse(_h.isMarketGranted(MARKET, c));
        assertFalse(_h.isMarketGranted(MARKET, p));
    }

    function testGrantOfOneKindDoesNotGrantOthers() public {
        bytes32[] memory words = new bytes32[](1);

        words[0] = MARKET_ID_A;
        _h.grant(MARKET, words);
        assertTrue(_h.isMarketGranted(MARKET, MARKET_ID_A));
        assertFalse(_h.isCollateralGranted(MARKET, TOKEN));
        assertFalse(_h.isProviderGranted(MARKET, PROVIDER));

        // same address in a collateral word does not grant a provider word and vice versa
        words[0] = ListaLendingSubstrateLib.encodeCollateral(TOKEN);
        _h.grant(MARKET + 1, words);
        assertTrue(_h.isCollateralGranted(MARKET + 1, TOKEN));
        assertFalse(_h.isProviderGranted(MARKET + 1, TOKEN));
        assertFalse(_h.isMarketGranted(MARKET + 1, MARKET_ID_A));

        words[0] = ListaLendingSubstrateLib.encodeProvider(TOKEN);
        _h.grant(MARKET + 2, words);
        assertTrue(_h.isProviderGranted(MARKET + 2, TOKEN));
        assertFalse(_h.isCollateralGranted(MARKET + 2, TOKEN));
    }
}

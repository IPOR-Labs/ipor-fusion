// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";

import {IHyperCorePendingSafeFuse} from "../../../contracts/interfaces/IHyperCorePendingSafeFuse.sol";
import {HyperCoreOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {HyperCoreMultiMarketOrderFuse} from "../../../contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
import {HyperCoreCancelFuse} from "../../../contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
import {HyperCoreDepositFuse} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {HyperCoreMarginFuse} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {HyperCoreSendFuse} from "../../../contracts/fuses/hypercore/HyperCoreSendFuse.sol";
import {HyperCoreBuilderFeeFuse} from "../../../contracts/fuses/hypercore/HyperCoreBuilderFeeFuse.sol";
import {HyperCoreBalanceFuse} from "../../../contracts/fuses/hypercore/HyperCoreBalanceFuse.sol";
import {HyperlendSupplyFuse} from "../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {HyperlendBorrowFuse} from "../../../contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
import {HyperlendRepayWithATokensFuse} from "../../../contracts/fuses/hyperlend/HyperlendRepayWithATokensFuse.sol";
import {HyperlendCollateralFuse} from "../../../contracts/fuses/hyperlend/HyperlendCollateralFuse.sol";
import {HyperlendBalanceFuse} from "../../../contracts/fuses/hyperlend/HyperlendBalanceFuse.sol";

/// @title HyperCorePendingSafeMarkerRegistryTest
/// @notice Pins the registry of pending-safe markers (IL-9778, K8 and K13). Part one scans `contracts/` and pins the
///         exact list of Solidity files that mention `isHyperCorePendingSafe`, so a new marker (or a removed one)
///         cannot appear unnoticed. Part two is the truth table: for each of the six fuses that carry the marker,
///         every external selector and a fuzzed random selector are checked against literals; fuses of both families
///         without the marker must not answer the marker call.
contract HyperCorePendingSafeMarkerRegistryTest is Test {
    string private constant CONTRACTS_DIR = "contracts";
    string private constant MARKER = "isHyperCorePendingSafe";
    string private constant MARKER_DECLARATION = "function isHyperCorePendingSafe(";

    uint256 private constant MARKET_ID = 61;
    address private constant PROVIDER = address(0xA11CE);
    uint256 private constant MAX_LTV = 0.8e18;

    // Literal selectors from the plan
    bytes4 private constant ORDER_ENTER = 0x7b91322b;
    bytes4 private constant CANCEL_BY_OID = 0xe27ed6ce;
    bytes4 private constant CANCEL_BY_CLOID = 0xd43b04d7;
    bytes4 private constant HYPERLEND_ENTER = 0xd5ee7916; // supply and borrow share it
    bytes4 private constant HYPERLEND_BORROW_EXIT = 0x92876ac8;
    bytes4 private constant REPAY_ENTER = 0x41b11ae7;
    bytes4 private constant MARKER_SELECTOR = 0xaa3c22d8;
    bytes4 private constant MARKET_ID_SELECTOR = bytes4(keccak256("MARKET_ID()"));
    bytes4 private constant VERSION_SELECTOR = bytes4(keccak256("VERSION()"));

    HyperCoreOrderFuse private _order;
    HyperCoreMultiMarketOrderFuse private _multiOrder;
    HyperCoreCancelFuse private _cancel;
    HyperlendSupplyFuse private _supply;
    HyperlendBorrowFuse private _borrow;
    HyperlendRepayWithATokensFuse private _repay;

    function setUp() public {
        _order = new HyperCoreOrderFuse(MARKET_ID);
        _multiOrder = new HyperCoreMultiMarketOrderFuse(MARKET_ID);
        _cancel = new HyperCoreCancelFuse(MARKET_ID);
        _supply = new HyperlendSupplyFuse(MARKET_ID, PROVIDER, MAX_LTV);
        _borrow = new HyperlendBorrowFuse(MARKET_ID, PROVIDER, MAX_LTV);
        _repay = new HyperlendRepayWithATokensFuse(MARKET_ID, PROVIDER);
    }

    // ---------------------------------------------------------------------------------------------
    // Part one: pinned list of files
    // ---------------------------------------------------------------------------------------------

    /// @dev Every Solidity file under contracts/ that mentions the marker name (code or NatSpec)
    function testMarkerMentionedInExactlyThePinnedFiles() public view {
        string[] memory expected = new string[](9);
        expected[0] = "contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
        expected[1] = "contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
        expected[2] = "contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
        expected[3] = "contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
        expected[4] = "contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
        expected[5] = "contracts/fuses/hyperlend/HyperlendRepayWithATokensFuse.sol";
        expected[6] = "contracts/interfaces/IHyperCorePendingSafeFuse.sol";
        expected[7] = "contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
        // Mentions the marker only in NatSpec, but is part of the registry surface
        expected[8] = "contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";

        string[] memory found = _scan(MARKER);
        _prefixWithRoot(expected);
        _assertSameSet(found, expected);
    }

    /// @dev Only the interface and the six fuses declare the marker function; the executor only calls it
    function testMarkerFunctionDeclaredInExactlySevenFiles() public view {
        string[] memory expected = new string[](7);
        expected[0] = "contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
        expected[1] = "contracts/fuses/hypercore/HyperCoreMultiMarketOrderFuse.sol";
        expected[2] = "contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
        expected[3] = "contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
        expected[4] = "contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
        expected[5] = "contracts/fuses/hyperlend/HyperlendRepayWithATokensFuse.sol";
        expected[6] = "contracts/interfaces/IHyperCorePendingSafeFuse.sol";

        string[] memory found = _scan(MARKER_DECLARATION);
        _prefixWithRoot(expected);
        _assertSameSet(found, expected);
    }

    // ---------------------------------------------------------------------------------------------
    // Part two: truth table
    // ---------------------------------------------------------------------------------------------

    function testLiteralSelectorsMatchCompiledSelectors() public pure {
        assertEq(HyperCoreOrderFuse.enter.selector, ORDER_ENTER, "order enter");
        assertEq(HyperCoreMultiMarketOrderFuse.enter.selector, ORDER_ENTER, "multi order enter");
        assertEq(HyperCoreCancelFuse.enterCancelByOid.selector, CANCEL_BY_OID, "cancel by oid");
        assertEq(HyperCoreCancelFuse.enterCancelByCloid.selector, CANCEL_BY_CLOID, "cancel by cloid");
        assertEq(HyperlendSupplyFuse.enter.selector, HYPERLEND_ENTER, "supply enter");
        assertEq(HyperlendBorrowFuse.enter.selector, HYPERLEND_ENTER, "borrow enter");
        assertEq(HyperlendBorrowFuse.exit.selector, HYPERLEND_BORROW_EXIT, "borrow exit");
        assertEq(HyperlendRepayWithATokensFuse.enter.selector, REPAY_ENTER, "repay enter");
        assertEq(IHyperCorePendingSafeFuse.isHyperCorePendingSafe.selector, MARKER_SELECTOR, "marker");
    }

    function testHyperCoreOrderFuseTruthTable() public view {
        _checkOrderFuse(address(_order));
    }

    function testHyperCoreMultiMarketOrderFuseTruthTable() public view {
        _checkOrderFuse(address(_multiOrder));
    }

    function testHyperCoreCancelFuseTruthTable() public view {
        address fuse = address(_cancel);
        bytes4[] memory all = _commonSelectors();
        _assertAnswer(fuse, CANCEL_BY_OID, true);
        _assertAnswer(fuse, CANCEL_BY_CLOID, true);
        _assertAnswer(fuse, MARKET_ID_SELECTOR, false);
        _assertAnswer(fuse, VERSION_SELECTOR, false);
        _assertAnswer(fuse, ORDER_ENTER, false);
        _assertAnswersFalse(fuse, all);
    }

    function testHyperlendSupplyFuseTruthTable() public view {
        address fuse = address(_supply);
        _assertAnswer(fuse, HYPERLEND_ENTER, true);
        _assertAnswer(fuse, HyperlendSupplyFuse.exit.selector, false);
        _assertAnswer(fuse, HyperlendSupplyFuse.enterTransient.selector, false);
        _assertAnswer(fuse, HyperlendSupplyFuse.exitTransient.selector, false);
        _assertAnswer(fuse, HyperlendSupplyFuse.instantWithdraw.selector, false);
        _assertAnswer(fuse, MARKET_ID_SELECTOR, false);
        _assertAnswer(fuse, VERSION_SELECTOR, false);
        _assertAnswer(fuse, HYPERLEND_BORROW_EXIT, false);
        _assertAnswer(fuse, REPAY_ENTER, false);
        _assertAnswersFalse(fuse, _commonSelectors());
    }

    function testHyperlendBorrowFuseTruthTable() public view {
        address fuse = address(_borrow);
        // Same selector as the supply fuse's enter, but borrowing adds debt, so the answer is false
        _assertAnswer(fuse, HYPERLEND_ENTER, false);
        _assertAnswer(fuse, HYPERLEND_BORROW_EXIT, true);
        _assertAnswer(fuse, HyperlendBorrowFuse.enterTransient.selector, false);
        _assertAnswer(fuse, HyperlendBorrowFuse.exitTransient.selector, false);
        _assertAnswer(fuse, MARKET_ID_SELECTOR, false);
        _assertAnswer(fuse, VERSION_SELECTOR, false);
        _assertAnswer(fuse, REPAY_ENTER, false);
        _assertAnswersFalse(fuse, _commonSelectors());
    }

    function testHyperlendRepayWithATokensFuseTruthTable() public view {
        address fuse = address(_repay);
        _assertAnswer(fuse, REPAY_ENTER, true);
        _assertAnswer(fuse, MARKET_ID_SELECTOR, false);
        _assertAnswer(fuse, VERSION_SELECTOR, false);
        _assertAnswer(fuse, HYPERLEND_ENTER, false);
        _assertAnswer(fuse, HYPERLEND_BORROW_EXIT, false);
        _assertAnswersFalse(fuse, _commonSelectors());
    }

    /// @dev Any selector outside the literal true set answers false, on every one of the six fuses
    function testFuzzRandomSelectorAnswersFalseOutsideTrueSet(bytes4 selector_) public view {
        _assertAnswer(address(_order), selector_, selector_ == ORDER_ENTER);
        _assertAnswer(address(_multiOrder), selector_, selector_ == ORDER_ENTER);
        _assertAnswer(address(_cancel), selector_, selector_ == CANCEL_BY_OID || selector_ == CANCEL_BY_CLOID);
        _assertAnswer(address(_supply), selector_, selector_ == HYPERLEND_ENTER);
        _assertAnswer(address(_borrow), selector_, selector_ == HYPERLEND_BORROW_EXIT);
        _assertAnswer(address(_repay), selector_, selector_ == REPAY_ENTER);
    }

    /// @dev Fuses without the marker do not answer it: the call reverts or does not return an exact 32-byte true
    function testFusesWithoutMarkerDoNotAnswer() public {
        address[8] memory fuses = [
            address(new HyperCoreDepositFuse(MARKET_ID)),
            address(new HyperCoreMarginFuse(MARKET_ID)),
            address(new HyperCoreSendFuse(MARKET_ID)),
            address(new HyperCoreBuilderFeeFuse(MARKET_ID)),
            address(new HyperCoreBalanceFuse(MARKET_ID)),
            address(new HyperlendCollateralFuse(MARKET_ID, PROVIDER, MAX_LTV)),
            address(new HyperlendBalanceFuse(MARKET_ID, PROVIDER)),
            // An address without code is also "not safe"
            address(0xDEAD)
        ];
        bytes4[] memory selectors = _commonSelectors();
        for (uint256 f; f < fuses.length; ++f) {
            for (uint256 s; s < selectors.length; ++s) {
                assertFalse(_marker(fuses[f], selectors[s]), "fuse without marker answered true");
            }
            // Also probe with the entry selectors that are true elsewhere
            assertFalse(_marker(fuses[f], ORDER_ENTER), "order selector");
            assertFalse(_marker(fuses[f], HYPERLEND_ENTER), "hyperlend enter selector");
            assertFalse(_marker(fuses[f], HYPERLEND_BORROW_EXIT), "borrow exit selector");
            assertFalse(_marker(fuses[f], REPAY_ENTER), "repay selector");
            // The raw call must not succeed with a 32-byte 1
            (bool ok, bytes memory ret) = fuses[f].staticcall(
                abi.encodeCall(IHyperCorePendingSafeFuse.isHyperCorePendingSafe, (ORDER_ENTER))
            );
            assertFalse(ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1, "raw marker answer");
        }
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _checkOrderFuse(address fuse_) private view {
        _assertAnswer(fuse_, ORDER_ENTER, true);
        _assertAnswer(fuse_, MARKET_ID_SELECTOR, false);
        _assertAnswer(fuse_, VERSION_SELECTOR, false);
        _assertAnswer(fuse_, CANCEL_BY_OID, false);
        _assertAnswer(fuse_, CANCEL_BY_CLOID, false);
        _assertAnswer(fuse_, HYPERLEND_ENTER, false);
        _assertAnswersFalse(fuse_, _commonSelectors());
    }

    /// @dev Selectors that no fuse in scope may mark safe: the marker itself, exit, transient variants,
    ///      instantWithdraw and the zero selector
    function _commonSelectors() private pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](8);
        selectors_[0] = MARKER_SELECTOR;
        selectors_[1] = bytes4(keccak256("exit(bytes32)"));
        selectors_[2] = bytes4(keccak256("enterTransient()"));
        selectors_[3] = bytes4(keccak256("exitTransient()"));
        selectors_[4] = bytes4(keccak256("instantWithdraw(bytes32[])"));
        selectors_[5] = bytes4(0);
        selectors_[6] = bytes4(0xffffffff);
        selectors_[7] = bytes4(keccak256("MARKET_ID()"));
    }

    function _assertAnswersFalse(address fuse_, bytes4[] memory selectors_) private view {
        for (uint256 i; i < selectors_.length; ++i) {
            _assertAnswer(fuse_, selectors_[i], false);
        }
    }

    function _assertAnswer(address fuse_, bytes4 selector_, bool expected_) private view {
        assertEq(IHyperCorePendingSafeFuse(fuse_).isHyperCorePendingSafe(selector_), expected_, "marker answer");
    }

    /// @dev Marker call with the same acceptance rule as the executor: exact 32-byte true
    function _marker(address fuse_, bytes4 selector_) private view returns (bool) {
        (bool ok, bytes memory ret) = fuse_.staticcall(
            abi.encodeCall(IHyperCorePendingSafeFuse.isHyperCorePendingSafe, (selector_))
        );
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1;
    }

    /// @dev Recursively collects every .sol file under contracts/ whose content contains `needle_`
    function _scan(string memory needle_) private view returns (string[] memory result_) {
        string[] memory buffer = new string[](64);
        (buffer, ) = _scanDir(CONTRACTS_DIR, needle_, buffer, 0);
        uint256 count;
        while (count < buffer.length && bytes(buffer[count]).length != 0) ++count;
        result_ = new string[](count);
        for (uint256 i; i < count; ++i) result_[i] = buffer[i];
    }

    function _scanDir(
        string memory dir_,
        string memory needle_,
        string[] memory buffer_,
        uint256 count_
    ) private view returns (string[] memory, uint256) {
        Vm.DirEntry[] memory entries = vm.readDir(dir_);
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].isDir) {
                (buffer_, count_) = _scanDir(entries[i].path, needle_, buffer_, count_);
            } else if (_endsWith(bytes(entries[i].path), bytes(".sol"))) {
                if (vm.contains(vm.readFile(entries[i].path), needle_)) {
                    require(count_ < buffer_.length, "scan buffer too small: marker registry grew");
                    buffer_[count_++] = entries[i].path;
                }
            }
        }
        return (buffer_, count_);
    }

    /// @dev vm.readDir returns absolute paths: expected entries are written relative to the project root
    function _prefixWithRoot(string[] memory relative_) private view {
        string memory root = vm.projectRoot();
        for (uint256 i; i < relative_.length; ++i) {
            relative_[i] = string.concat(root, "/", relative_[i]);
        }
    }

    function _assertSameSet(string[] memory found_, string[] memory expected_) private pure {
        assertEq(found_.length, expected_.length, "number of files with the marker changed");
        for (uint256 e; e < expected_.length; ++e) {
            bool present;
            for (uint256 f; f < found_.length; ++f) {
                if (keccak256(bytes(found_[f])) == keccak256(bytes(expected_[e]))) {
                    present = true;
                    break;
                }
            }
            assertTrue(present, string.concat("pinned file missing the marker: ", expected_[e]));
        }
    }

    function _endsWith(bytes memory s_, bytes memory suffix_) private pure returns (bool) {
        if (suffix_.length > s_.length) return false;
        uint256 offset = s_.length - suffix_.length;
        for (uint256 i; i < suffix_.length; ++i) {
            if (s_[offset + i] != suffix_[i]) return false;
        }
        return true;
    }
}

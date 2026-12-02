// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";

/// @title HyperlendFamilyIsolationTest
/// @notice Proof of decision D-006 (IL-9776): the Hyperlend family is dedicated and imports nothing from the
///         Aave V3 fuse family. Scans every Solidity file under contracts/fuses/hyperlend for the Aave V3 directory name.
contract HyperlendFamilyIsolationTest is Test {
    string private constant FAMILY_DIR = "contracts/fuses/hyperlend";

    function testHyperlendFamilyShouldNotReferenceAaveV3Family() public view {
        // Built from two parts so that this file does not contain the forbidden string in one piece
        string memory forbidden = string.concat("aave", "_v3");

        string[] memory files = new string[](64);
        uint256 count = _collectSolFiles(FAMILY_DIR, files, 0);

        // Expected content: 5 fuses + 2 libs + 3 ext interfaces; guards against a vacuous pass on an empty directory
        assertGe(count, 10, "expected at least 10 Hyperlend source files");

        for (uint256 i; i < count; ++i) {
            string memory content = vm.readFile(files[i]);
            assertFalse(
                _contains(bytes(content), bytes(forbidden)),
                string.concat("forbidden reference in ", files[i])
            );
        }
    }

    function testHyperlendFamilyShouldContainExpectedFiles() public view {
        string[] memory files = new string[](64);
        uint256 count = _collectSolFiles(FAMILY_DIR, files, 0);

        string[10] memory expected = [
            "HyperlendSupplyFuse.sol",
            "HyperlendBorrowFuse.sol",
            "HyperlendCollateralFuse.sol",
            "HyperlendRepayWithATokensFuse.sol",
            "HyperlendBalanceFuse.sol",
            "HyperlendPositionLib.sol",
            "HyperlendSubstrateLib.sol",
            "IHyperlendPool.sol",
            "IHyperlendPoolDataProvider.sol",
            "IHyperlendPoolAddressesProvider.sol"
        ];
        for (uint256 e; e < expected.length; ++e) {
            bool found;
            for (uint256 i; i < count; ++i) {
                if (_endsWith(bytes(files[i]), bytes(string.concat("/", expected[e])))) {
                    found = true;
                    break;
                }
            }
            assertTrue(found, string.concat("missing file ", expected[e]));
        }
    }

    function testContainsHelperShouldDetectNeedle() public pure {
        bytes memory needle = bytes(string.concat("aave", "_v3"));
        assertTrue(_contains(bytes(string.concat("import x/", string(needle), "/y")), needle));
        assertFalse(_contains(bytes("import x/hyperlend/y"), needle));
    }

    /// @dev Recursively collects .sol files of a directory into files_, returns the new count
    function _collectSolFiles(
        string memory dir_,
        string[] memory files_,
        uint256 count_
    ) private view returns (uint256) {
        Vm.DirEntry[] memory entries = vm.readDir(dir_);
        for (uint256 i; i < entries.length; ++i) {
            if (entries[i].isDir) {
                count_ = _collectSolFiles(entries[i].path, files_, count_);
            } else if (_endsWith(bytes(entries[i].path), bytes(".sol"))) {
                files_[count_++] = entries[i].path;
            }
        }
        return count_;
    }

    function _endsWith(bytes memory text_, bytes memory suffix_) private pure returns (bool) {
        if (suffix_.length > text_.length) return false;
        uint256 offset = text_.length - suffix_.length;
        for (uint256 i; i < suffix_.length; ++i) {
            if (text_[offset + i] != suffix_[i]) return false;
        }
        return true;
    }

    function _contains(bytes memory text_, bytes memory needle_) private pure returns (bool) {
        if (needle_.length == 0 || needle_.length > text_.length) return false;
        for (uint256 i; i <= text_.length - needle_.length; ++i) {
            bool matched = true;
            for (uint256 j; j < needle_.length; ++j) {
                if (text_[i + j] != needle_[j]) {
                    matched = false;
                    break;
                }
            }
            if (matched) return true;
        }
        return false;
    }
}

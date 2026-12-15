// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";

/// @title ListaLendingFamilyIsolationTest
/// @notice Proof of decision DA-03 (IL-9834): the Lista Lending family does not read Moolah through `extSloads`
///         (Moolah has none and its storage layout differs from Morpho Blue) and imports nothing from the Morpho
///         or Lido Lend fuse families. Scans every Solidity file under contracts/fuses/lista_lending and the
///         Moolah callback handler for the forbidden strings.
/// @dev `MorphoBalancesLib` (expectedMarketBalances, used by the borrow and balance fuses) is allowed: it reads
///      `market()` only. The rule for `MorphoLib` must not match it.
contract ListaLendingFamilyIsolationTest is Test {
    string private constant FAMILY_DIR = "contracts/fuses/lista_lending";
    string private constant HANDLER_FILE = "contracts/handlers/callbacks/CallbackHandlerMoolah.sol";

    /// @dev Forbidden strings are built from two parts so that this file does not contain them in one piece
    function _forbidden() private pure returns (string[7] memory rules_) {
        rules_[0] = string.concat("ext", "Sloads");
        rules_[1] = string.concat("Morpho", "Lib");
        rules_[2] = string.concat("Morpho", "StorageLib");
        rules_[3] = string.concat(".expectedBorrow", "Assets(");
        rules_[4] = string.concat(".expectedSupply", "Assets(");
        rules_[5] = string.concat("fuses/", "morpho/");
        rules_[6] = string.concat("lido", "_lend");
    }

    function testFamilyShouldNotUseForbiddenStrings() public view {
        string[] memory files = new string[](64);
        uint256 count = _collectSolFiles(FAMILY_DIR, files, 0);
        // Expected content: 5 fuses + substrate lib + 2 ext interfaces; guards against a vacuous pass
        assertGe(count, 8, "expected at least 8 Lista Lending source files");
        files[count++] = HANDLER_FILE;

        string[7] memory rules = _forbidden();
        for (uint256 i; i < count; ++i) {
            bytes memory content = bytes(vm.readFile(files[i]));
            for (uint256 r; r < rules.length; ++r) {
                assertFalse(
                    _contains(content, bytes(rules[r])),
                    string.concat("forbidden '", rules[r], "' in ", files[i])
                );
            }
        }
    }

    function testFamilyShouldContainExpectedFiles() public view {
        string[] memory files = new string[](64);
        uint256 count = _collectSolFiles(FAMILY_DIR, files, 0);
        assertGe(count, 8, "expected at least 8 Lista Lending source files");

        string[8] memory expected = [
            "ListaLendingSupplyFuse.sol",
            "ListaLendingCollateralFuse.sol",
            "ListaLendingBorrowFuse.sol",
            "ListaLendingBalanceFuse.sol",
            "ListaLendingFlashLoanFuse.sol",
            "ListaLendingSubstrateLib.sol",
            "IMoolah.sol",
            "IMoolahProvider.sol"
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
        // The handler lives outside the family directory
        assertGt(bytes(vm.readFile(HANDLER_FILE)).length, 0, "handler file is empty");
    }

    function testContainsHelperShouldDetectEveryPlantedRule() public pure {
        string[7] memory rules = _forbidden();
        for (uint256 r; r < rules.length; ++r) {
            bytes memory planted = bytes(string.concat("prefix text ", rules[r], " suffix text"));
            assertTrue(_contains(planted, bytes(rules[r])), string.concat("helper missed ", rules[r]));
        }
    }

    function testContainsHelperShouldNotMatchCleanText() public pure {
        string[7] memory rules = _forbidden();
        bytes memory clean = bytes("import {IMorpho} from 'IMorpho.sol'; uint256 x = position.supplyShares;");
        for (uint256 r; r < rules.length; ++r) {
            assertFalse(_contains(clean, bytes(rules[r])), string.concat("false positive for ", rules[r]));
        }
    }

    /// @dev MorphoBalancesLib is allowed (DA-03 relies on expectedMarketBalances): the MorphoLib rule must not match it
    function testAllowedBalancesLibShouldNotTriggerAnyRule() public pure {
        bytes memory allowed = bytes(
            string.concat(
                "import {MorphoBalancesLib} from 'x/MorphoBalancesLib.sol'; using MorphoBalancesLib for IMorpho; ",
                "MorphoBalancesLib.expectedMarketBalances(m, id);"
            )
        );
        string[7] memory rules = _forbidden();
        for (uint256 r; r < rules.length; ++r) {
            assertFalse(
                _contains(allowed, bytes(rules[r])),
                string.concat("rule wrongly matches allowed lib: ", rules[r])
            );
        }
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

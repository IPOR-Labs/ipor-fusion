// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ReserveVaultSettlementMathLib} from "../../../contracts/fuses/reserve_vault/lib/ReserveVaultSettlementMathLib.sol";

/// @dev Exposes the internal function of the library, so that the tests reach it through an external call.
contract ReserveVaultSettlementMathLibHarness {
    function computeTargets(
        uint256[] memory principals_,
        uint256[] memory shares_,
        uint256 totalAssets_,
        uint256 otherShares_,
        uint256 shareScale_
    ) external pure returns (uint256[] memory targets, bool insolvent, bool limitReached) {
        return
            ReserveVaultSettlementMathLib.computeTargets(principals_, shares_, totalAssets_, otherShares_, shareScale_);
    }
}

/// @dev Unit and fuzz tests of the settlement math, in three layers:
///      1. comparison with a model written in this file, independent of the library (plain arithmetic on a domain
///         where nothing overflows);
///      2. properties of the result, valued with a replica of the member vault's share conversions (including the
///         branch of an empty supply and the share scale), without the model;
///      3. literals and counterexamples.
contract ReserveVaultSettlementMathLibTest is Test {
    uint256 internal constant MAX = type(uint256).max;

    /// @dev State of one settlement: the arguments of `computeTargets`.
    struct State {
        uint256[] principals;
        uint256[] shares;
        uint256 totalAssets;
        uint256 otherShares;
        uint256 shareScale;
    }

    ReserveVaultSettlementMathLibHarness internal harness;

    function setUp() public {
        harness = new ReserveVaultSettlementMathLibHarness();
    }

    // ------------------------------------------------------------------------------------------------------------
    // Layer 1: comparison with the independent model
    // ------------------------------------------------------------------------------------------------------------

    /// forge-config: default.fuzz.runs = 2000
    function testFuzzTargetsMatchIndependentModel(
        uint256[4] memory principalsRaw_,
        uint256[4] memory sharesRaw_,
        uint256 totalAssetsRaw_,
        uint256 otherSharesRaw_,
        uint256 selector_,
        uint8 regime_,
        uint8 othersMode_
    ) public view {
        State memory st = _decode(
            principalsRaw_,
            sharesRaw_,
            totalAssetsRaw_,
            otherSharesRaw_,
            selector_,
            regime_,
            othersMode_
        );

        (uint256[] memory targets, bool insolvent, bool limitReached) = _compute(st);

        assertFalse(limitReached, "no limit inside the bounded domain");
        assertEq(insolvent, _sum(st.principals) > st.totalAssets, "insolvent flag");
        _assertEqArrays(targets, _modelTargets(st), "targets equal the model");
    }

    /// @dev Every combination of zeros and small values, one and two reserve vaults, two share scales: the library
    ///      never reverts, agrees with the model, never values the holders above the assets and is idempotent.
    function testExhaustiveSmallGrid() public view {
        uint256[3] memory principalValues = [uint256(0), 1, 5];
        uint256[3] memory shareValues = [uint256(0), 1, 7];
        uint256[5] memory assetValues = [uint256(0), 1, 4, 5, 6];
        uint256[3] memory otherValues = [uint256(0), 1, 3];
        uint256[2] memory scaleValues = [uint256(1), 10];

        for (uint256 n = 1; n <= 2; ++n) {
            for (uint256 pa; pa < 3; ++pa) {
                for (uint256 pb; pb < (n == 2 ? 3 : 1); ++pb) {
                    for (uint256 sa; sa < 3; ++sa) {
                        for (uint256 sb; sb < (n == 2 ? 3 : 1); ++sb) {
                            for (uint256 g; g < 5; ++g) {
                                for (uint256 o; o < 3; ++o) {
                                    for (uint256 k; k < 2; ++k) {
                                        State memory st;
                                        st.principals = new uint256[](n);
                                        st.shares = new uint256[](n);
                                        st.principals[0] = principalValues[pa];
                                        st.shares[0] = shareValues[sa];
                                        if (n == 2) {
                                            st.principals[1] = principalValues[pb];
                                            st.shares[1] = shareValues[sb];
                                        }
                                        st.totalAssets = assetValues[g];
                                        st.otherShares = otherValues[o];
                                        st.shareScale = scaleValues[k];
                                        _assertCommonProperties(st);
                                        (uint256[] memory targets, , bool limitReached) = _compute(st);
                                        assertFalse(limitReached, "no limit on the grid");
                                        _assertEqArrays(targets, _modelTargets(st), "grid targets equal the model");
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // ------------------------------------------------------------------------------------------------------------
    // Layer 2: properties on a replica of the vault conversions
    // ------------------------------------------------------------------------------------------------------------

    /// @dev Solvent state, any number of other holders: coverage of every reserve vault and, with other holders, the
    ///      upper bound of the reserve vaults' value and the price window of the other holders.
    /// forge-config: default.fuzz.runs = 2000
    function testFuzzSolventCoverageAndBounds(
        uint256[4] memory principalsRaw_,
        uint256[4] memory sharesRaw_,
        uint256 totalAssetsRaw_,
        uint256 otherSharesRaw_,
        uint256 selector_,
        uint8 othersMode_
    ) public view {
        State memory st = _decode(
            principalsRaw_,
            sharesRaw_,
            totalAssetsRaw_,
            otherSharesRaw_,
            selector_,
            1,
            othersMode_
        );
        (uint256[] memory targets, bool insolvent, bool limitReached) = _compute(st);
        assertFalse(insolvent, "solvent");
        assertFalse(limitReached, "no limit");

        uint256 supply = _supplyAfter(st, targets);
        uint256 length = st.principals.length;
        uint256 equity = st.totalAssets + 1 - _sum(st.principals);

        for (uint256 i; i < length; ++i) {
            uint256 value = _vaultValue(targets[i], supply, st.totalAssets, st.shareScale);
            // coverage of every reserve vault with a principal
            assertGe(value, st.principals[i], "reserve vault value covers its principal");
            if (st.otherShares > 0) {
                assertLe(
                    value,
                    st.principals[i] + ((length + 2) * equity) / (st.otherShares + st.shareScale) + 2,
                    "reserve vault value upper bound"
                );
            }
        }

        if (st.otherShares > 0) {
            uint256 othersValue = _vaultValue(st.otherShares, supply, st.totalAssets, st.shareScale);
            uint256 upper = (equity * st.otherShares) / (st.otherShares + st.shareScale);
            uint256 slack = (length + 2) * (equity / (st.otherShares + st.shareScale) + 1) + 1;
            assertLe(othersValue, upper, "other holders value upper bound");
            assertGe(othersValue + slack, upper, "other holders value lower bound");
        }
        _assertValuesWithinAssets(st, targets);
    }

    /// @dev Insolvent state with other holders: the reserve vaults hold exactly O * (G + 1) shares, the other holders
    ///      are worth nothing, the reserve vaults are worth nearly all the assets, and the split follows the weights.
    /// forge-config: default.fuzz.runs = 2000
    function testFuzzInsolventWithOtherHolders(
        uint256[4] memory principalsRaw_,
        uint256[4] memory sharesRaw_,
        uint256 totalAssetsRaw_,
        uint256 otherSharesRaw_,
        uint256 selector_
    ) public view {
        State memory st = _decode(principalsRaw_, sharesRaw_, totalAssetsRaw_, otherSharesRaw_, selector_, 2, 1);
        if (_sum(st.principals) == 0) {
            return;
        }
        (uint256[] memory targets, bool insolvent, bool limitReached) = _compute(st);
        assertTrue(insolvent, "insolvent");
        assertFalse(limitReached, "no limit");

        uint256 total = st.otherShares * (st.totalAssets + 1);
        assertEq(_sum(targets), total, "the reserve vaults hold O * (G + 1) shares");

        uint256 supply = _supplyAfter(st, targets);
        assertEq(supply, st.otherShares * (st.totalAssets + 2), "supply is O * (G + 2)");
        assertEq(_vaultValue(st.otherShares, supply, st.totalAssets, st.shareScale), 0, "other holders are worth zero");

        uint256 reserveValue;
        uint256 length = st.principals.length;
        for (uint256 i; i < length; ++i) {
            reserveValue += _vaultValue(targets[i], supply, st.totalAssets, st.shareScale);
        }
        assertLe(reserveValue, st.totalAssets, "reserve vaults are worth at most the assets");
        assertLe(
            st.totalAssets - reserveValue,
            st.shareScale / st.otherShares + length + 1,
            "reserve vaults are worth nearly all the assets"
        );

        _assertSplit(st, targets, total);
    }

    /// @dev No other holders: unchanged when P = 0 or when clean; an unclean state ends clean, the share count never
    ///      falls (solvent) or stays (insolvent), so the share price never rises.
    /// forge-config: default.fuzz.runs = 2000
    function testFuzzNoOtherHolders(
        uint256[4] memory principalsRaw_,
        uint256[4] memory sharesRaw_,
        uint256 totalAssetsRaw_,
        uint256 selector_,
        uint8 regime_
    ) public view {
        State memory st = _decode(principalsRaw_, sharesRaw_, totalAssetsRaw_, 0, selector_, regime_, 0);
        (uint256[] memory targets, bool insolvent, bool limitReached) = _compute(st);
        assertFalse(limitReached, "no limit");

        uint256 reserveShares = _sum(st.shares);
        uint256 targetShares = _sum(targets);
        bool clean = _isClean(st);

        if (_sum(st.principals) == 0 || clean) {
            _assertEqArrays(targets, st.shares, "unchanged");
        } else if (insolvent) {
            assertEq(targetShares, reserveShares, "insolvent: the share count stays");
            _assertSplit(st, targets, reserveShares);
        } else {
            assertGe(targetShares, reserveShares, "solvent: the share count does not fall");
        }
        if (!insolvent) {
            assertGe(targetShares, reserveShares, "the share count never falls");
        } else {
            assertEq(targetShares, reserveShares, "insolvent: the share count is constant");
        }

        // the result is clean
        State memory next = _copyWithShares(st, targets);
        assertTrue(_sum(st.principals) == 0 || _isClean(next), "the result is clean");

        // the share price does not rise (a non-empty supply is priced by the same formula before and after)
        if (reserveShares > 0 && targetShares > 0) {
            uint256 unit = 10 ** 30;
            assertLe(
                _vaultValue(unit, targetShares, st.totalAssets, st.shareScale),
                _vaultValue(unit, reserveShares, st.totalAssets, st.shareScale),
                "the share price does not rise"
            );
        }
        _assertValuesWithinAssets(st, targets);
    }

    /// @dev Properties that hold in every branch: no holder valuation above the assets (replica), a second run
    ///      returns the same targets, no shares for a reserve vault without principal while the state is not a
    ///      no-op, and the insolvent flag is P > G.
    /// forge-config: default.fuzz.runs = 2000
    function testFuzzCommonProperties(
        uint256[4] memory principalsRaw_,
        uint256[4] memory sharesRaw_,
        uint256 totalAssetsRaw_,
        uint256 otherSharesRaw_,
        uint256 selector_,
        uint8 regime_,
        uint8 othersMode_
    ) public view {
        State memory st = _decode(
            principalsRaw_,
            sharesRaw_,
            totalAssetsRaw_,
            otherSharesRaw_,
            selector_,
            regime_,
            othersMode_
        );
        _assertCommonProperties(st);

        (uint256[] memory targets, , ) = _compute(st);
        uint256 totalPrincipal = _sum(st.principals);
        if (st.otherShares > 0 || totalPrincipal > 0) {
            for (uint256 i; i < targets.length; ++i) {
                if (st.principals[i] == 0 && !(st.otherShares == 0 && _isClean(st))) {
                    assertEq(targets[i], 0, "a reserve vault without principal ends with zero shares");
                }
            }
        }
    }

    /// @dev Wide domain: every argument spans many orders of magnitude up to 2^256 - 1. The function never reverts,
    ///      the result is either the input shares with `limitReached` or satisfies O + sum t + k <= 2^256 - 1, and a
    ///      result without the limit keeps the properties.
    /// forge-config: default.fuzz.runs = 3000
    function testFuzzWideDomainNeverPanics(
        uint256[4] memory principalsRaw_,
        uint256[4] memory sharesRaw_,
        uint256 totalAssetsRaw_,
        uint256 otherSharesRaw_,
        uint256 shareScaleRaw_,
        uint256 shifts_,
        uint8 length_
    ) public view {
        State memory st;
        uint256 length = (length_ % 4) + 1;
        st.principals = new uint256[](length);
        st.shares = new uint256[](length);
        for (uint256 i; i < length; ++i) {
            st.principals[i] = principalsRaw_[i] >> uint8(shifts_ >> (8 * i));
            st.shares[i] = sharesRaw_[i] >> uint8(shifts_ >> (8 * (4 + i)));
        }
        st.totalAssets = Math.min(totalAssetsRaw_ >> uint8(shifts_ >> 64), MAX - 1);
        st.otherShares = otherSharesRaw_ >> uint8(shifts_ >> 72);
        st.shareScale = Math.max(shareScaleRaw_ >> uint8(shifts_ >> 80), 1);

        (uint256[] memory targets, bool insolvent, bool limitReached) = _compute(st);

        (bool principalFits, uint256 totalPrincipal) = _trySum(st.principals);
        assertEq(insolvent, !principalFits || totalPrincipal > st.totalAssets, "insolvent flag");

        if (limitReached) {
            _assertEqArrays(targets, st.shares, "the arithmetic limit returns the current shares");
            return;
        }

        (bool fits, uint256 supplyPlusScale) = Math.tryAdd(st.otherShares, st.shareScale);
        assertTrue(fits, "O + k fits");
        for (uint256 i; i < length; ++i) {
            (fits, supplyPlusScale) = Math.tryAdd(supplyPlusScale, targets[i]);
            assertTrue(fits, "O + sum t + k <= 2^256 - 1");
        }

        // the replica needs S + k to fit, which was just proven
        uint256 supply = supplyPlusScale - st.shareScale;
        uint256 valueSum = _vaultValue(st.otherShares, supply, st.totalAssets, st.shareScale);
        for (uint256 i; i < length; ++i) {
            valueSum += _vaultValue(targets[i], supply, st.totalAssets, st.shareScale);
        }
        assertLe(valueSum, st.totalAssets, "holders are worth at most the assets");

        (uint256[] memory again, , bool limitAgain) = _compute(_copyWithShares(st, targets));
        assertFalse(limitAgain, "a second run reaches no limit");
        _assertEqArrays(again, targets, "a second run changes nothing");
    }

    /// @dev The arithmetic limit is exactly O + sum t + k > 2^256 - 1. One reserve vault with principal 1, no shares,
    ///      G = 0 is insolvent and gets t = O, so the supply is 2 * O.
    function testFuzzLimitBoundaryOfInsolventState(uint256 shareScaleRaw_, int8 delta_) public view {
        uint256 shareScale = bound(shareScaleRaw_, 1, 10 ** 30);
        uint256 edge = (MAX - shareScale) / 2;
        uint256 otherShares = delta_ >= 0 ? edge + uint256(int256(delta_)) : edge - uint256(-int256(delta_));

        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr1(1),
            _arr1(0),
            0,
            otherShares,
            shareScale
        );

        assertTrue(insolvent, "insolvent");
        bool overflows = otherShares > edge;
        assertEq(limitReached, overflows, "the limit is hit exactly when 2 * O + k > 2^256 - 1");
        assertEq(targets[0], overflows ? 0 : otherShares, "result");
    }

    /// @dev A deposit in the insolvent state (replica of the vault conversion) never gets a share count below the
    ///      other holders' shares, is worth the deposit, grows the other shares by the factor 1 + a, and after the
    ///      rebound to a solvent state the settlement covers the reserve vaults and prices the depositor and the old
    ///      holders as expected.
    /// forge-config: default.fuzz.runs = 2000
    function testFuzzDepositInInsolvencyAndRebound(
        uint256[4] memory principalsRaw_,
        uint256[4] memory sharesRaw_,
        uint256 totalAssetsRaw_,
        uint256 otherSharesRaw_,
        uint256 selector_,
        uint256 depositRaw_,
        uint256 reboundRaw_
    ) public view {
        State memory st = _decode(principalsRaw_, sharesRaw_, totalAssetsRaw_, otherSharesRaw_, selector_, 2, 1);
        if (_sum(st.principals) == 0) {
            return;
        }
        (uint256[] memory targets, , bool limitReached) = _compute(st);
        assertFalse(limitReached, "no limit");

        uint256 deposit = bound(depositRaw_, 1, 10 ** 12);
        uint256 minted = _assertDeposit(st, targets, deposit);
        _assertRebound(st, targets, deposit, minted, bound(reboundRaw_, 0, 10 ** 12));
    }

    /// @dev The deposit at the vault rate right after the settlement; returns the shares minted for it.
    function _assertDeposit(
        State memory st_,
        uint256[] memory targets_,
        uint256 deposit_
    ) private pure returns (uint256 minted) {
        uint256 supply = _supplyAfter(st_, targets_);
        minted = _vaultShares(deposit_, supply, st_.totalAssets, st_.shareScale);

        assertGe(minted, st_.otherShares, "the depositor gets at least as many shares as the other holders have");
        uint256 depositValue = _vaultValue(minted, supply + minted, st_.totalAssets + deposit_, st_.shareScale);
        assertGe(depositValue + 1, deposit_, "deposit value lower bound");
        assertLe(depositValue, deposit_, "deposit value upper bound");
        assertGe(st_.otherShares + minted, st_.otherShares * (1 + deposit_), "the other shares grow by 1 + a");
    }

    /// @dev The assets rise above the principals and the settlement runs on the new state.
    function _assertRebound(
        State memory st_,
        uint256[] memory targets_,
        uint256 deposit_,
        uint256 minted_,
        uint256 surplus_
    ) private view {
        State memory next;
        next.principals = st_.principals;
        next.shares = targets_;
        next.totalAssets = _sum(st_.principals) + surplus_;
        next.otherShares = st_.otherShares + minted_;
        next.shareScale = st_.shareScale;
        (uint256[] memory targets, bool insolvent, bool limitReached) = _compute(next);
        assertFalse(insolvent, "solvent after the rebound");
        if (limitReached) {
            return;
        }

        uint256 supply = _supplyAfter(next, targets);
        for (uint256 i; i < targets.length; ++i) {
            if (st_.principals[i] > 0) {
                assertGe(
                    _vaultValue(targets[i], supply, next.totalAssets, next.shareScale),
                    st_.principals[i],
                    "reserve vault value covers its principal"
                );
            }
        }
        uint256 equity = next.totalAssets + 1 - _sum(st_.principals);
        assertLe(
            _vaultValue(minted_, supply, next.totalAssets, next.shareScale),
            (equity * minted_) / (st_.otherShares + minted_ + next.shareScale),
            "depositor value upper bound"
        );
        assertLe(
            _vaultValue(st_.otherShares, supply, next.totalAssets, next.shareScale),
            equity / (deposit_ + 1) + 1,
            "old holders value upper bound"
        );
    }

    // ------------------------------------------------------------------------------------------------------------
    // Layer 3: literals, counterexamples and the input domain
    // ------------------------------------------------------------------------------------------------------------

    /// @dev A reserve vault without principal that holds shares, no other holders, insolvent: its shares go to the
    ///      vault with principal and the total stays.
    function testZeroPrincipalSharesMoveToVaultWithPrincipal() public view {
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr2(100, 0),
            _arr2(100, 100),
            50,
            0,
            1
        );
        assertTrue(insolvent);
        assertFalse(limitReached);
        _assertEqArrays(targets, _arr2(200, 0), "[200, 0]");
    }

    /// @dev Only zero principals and no other holders: nothing changes, in either solvency state of the vault.
    function testOnlyZeroPrincipalsWithoutOthersStayUnchanged() public view {
        uint256[] memory shares = _arr2(5, 7);
        for (uint256 g; g < 3; ++g) {
            (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
                _arr2(0, 0),
                shares,
                g * 1000,
                0,
                10
            );
            assertFalse(insolvent, "P = 0 is never insolvent");
            assertFalse(limitReached);
            _assertEqArrays(targets, shares, "unchanged");
        }
    }

    /// @dev The drift of a state with a huge share count and no other holders: every settlement leaves it as it is.
    function testNoDriftWithoutOtherHolders() public view {
        uint256[] memory principals = _arr1(100);
        uint256[] memory shares = _arr1(10_000_000_001);
        for (uint256 round; round < 3; ++round) {
            (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
                principals,
                shares,
                150,
                0,
                1
            );
            assertFalse(insolvent);
            assertFalse(limitReached);
            _assertEqArrays(targets, shares, "no extra share per settlement");
            shares = targets;
        }
    }

    /// @dev Insolvent with other holders, large share count: R* = O * (G + 1).
    function testInsolventReserveSharesLiteral() public view {
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr1(100_000_000),
            _arr1(1),
            80_000_000,
            10 ** 10,
            1
        );
        assertTrue(insolvent);
        assertFalse(limitReached);
        assertEq(targets[0], 800_000_010_000_000_000, "R* = O * (G + 1)");
    }

    /// @dev The solvency threshold: G = P is solvent (other holders are worth zero but the vault is not insolvent),
    ///      G = P - 1 is insolvent.
    function testSolvencyThresholds() public view {
        (uint256[] memory solventTargets, bool solventFlag, bool solventLimit) = harness.computeTargets(
            _arr1(100),
            _arr1(0),
            100,
            5,
            1
        );
        assertFalse(solventFlag, "G = P is solvent");
        assertFalse(solventLimit);
        // T = ceil((5 + 1 + 1) * 101 / 1) = 707, t = ceil(100 * 707 / 101) = 700
        assertEq(solventTargets[0], 700, "solvent target");
        // the other holders are worth floor(5 * 101 / (705 + 1)) = 0
        assertEq(_vaultValue(5, 5 + solventTargets[0], 100, 1), 0, "other holders are worth zero at G = P");

        (uint256[] memory insolventTargets, bool insolventFlag, bool insolventLimit) = harness.computeTargets(
            _arr1(100),
            _arr1(0),
            99,
            5,
            1
        );
        assertTrue(insolventFlag, "G = P - 1 is insolvent");
        assertFalse(insolventLimit);
        assertEq(insolventTargets[0], 500, "insolvent target: O * (G + 1)");
    }

    /// @dev N is the array length, zero-principal vaults included: with one vault T = 24 and t = 12, with three
    ///      vaults T = 28 and t = 14.
    function testTargetSupplyCountsZeroPrincipalVaults() public view {
        (uint256[] memory single, , ) = harness.computeTargets(_arr1(100), _arr1(0), 200, 10, 1);
        assertEq(single[0], 12, "N = 1");

        uint256[] memory shares = new uint256[](3);
        shares[1] = 5;
        shares[2] = 5;
        uint256[] memory principals = new uint256[](3);
        principals[0] = 100;
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            principals,
            shares,
            200,
            10,
            1
        );
        assertFalse(insolvent);
        assertFalse(limitReached);
        assertEq(targets.length, 3);
        assertEq(targets[0], 14, "N = 3");
        assertEq(targets[1], 0, "no principal, no shares");
        assertEq(targets[2], 0, "no principal, no shares");
    }

    /// @dev The share of the last weighted vault takes the rounding remainder: it is above its exact share by less
    ///      than the number of the other weighted vaults, not by less than one.
    function testLastWeightedVaultTakesTheRemainder() public view {
        uint256[] memory ones = new uint256[](4);
        for (uint256 i; i < 4; ++i) {
            ones[i] = 1;
        }
        // G = 0, O = 103: total = 103 shares; every weight is 1, the exact share is 25.75
        (uint256[] memory targets, bool insolvent, ) = harness.computeTargets(ones, ones, 0, 103, 1);
        assertTrue(insolvent);
        _assertEqArrays(targets, _arr4(25, 25, 25, 28), "floors, then the remainder to the last");
        // 28 is above floor(25.75) = 25 by 3: more than one, less than the 3 other weighted vaults + 1
        assertEq(_sum(targets), 103);
    }

    /// @dev A vault with a principal that is worth less than the principal, insolvent, no other holders and no
    ///      reserve vault without principal that holds shares: the state is left as it is.
    function testCleanInsolventStateWithoutOthersStaysUnchanged() public view {
        uint256[] memory shares = _arr2(10, 0);
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr2(100, 0),
            shares,
            50,
            0,
            1
        );
        assertTrue(insolvent);
        assertFalse(limitReached);
        _assertEqArrays(targets, shares, "unchanged although the value is below the principal");
        assertLt(_vaultValue(shares[0], 10, 50, 1), 100, "the value is below the principal");
    }

    /// @dev Empty supply: the member vault prices by its empty-supply branch (shares / k, assets * k). A solvent
    ///      principal gets shares that cover it, an insolvent or zero principal changes nothing, and a deposit on an
    ///      empty supply mints assets * k.
    function testEmptySupply() public view {
        uint256 shareScale = 1000;
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr1(100),
            _arr1(0),
            150,
            0,
            shareScale
        );
        assertFalse(insolvent);
        assertFalse(limitReached);
        assertEq(targets[0], 1963, "ceil(100 * ceil(1001 * 151 / 51) / 151)");
        assertGe(_vaultValue(targets[0], targets[0], 150, shareScale), 100, "covers the principal");

        (targets, insolvent, limitReached) = harness.computeTargets(_arr1(100), _arr1(0), 50, 0, shareScale);
        assertTrue(insolvent);
        assertFalse(limitReached);
        assertEq(targets[0], 0, "insolvent and empty: unchanged");

        (targets, insolvent, limitReached) = harness.computeTargets(_arr2(0, 0), _arr2(0, 0), 150, 0, shareScale);
        assertFalse(insolvent);
        assertFalse(limitReached);
        _assertEqArrays(targets, _arr2(0, 0), "no principal and empty: unchanged");

        assertEq(_vaultShares(7, 0, 0, shareScale), 7 * shareScale, "a deposit on an empty supply mints assets * k");
        assertEq(_vaultValue(7 * shareScale, 0, 0, shareScale), 7, "an empty supply values shares / k");
        assertEq(_vaultValue(7 * shareScale, 7 * shareScale, 7, shareScale), 7, "after the first deposit");
    }

    /// @dev Counterexample of the arithmetic limit: O = floor(M / 2) - 1 and G = 0 reaches the limit, while the
    ///      largest O for which 2 * O + k fits does not.
    function testLimitCounterexampleOfInsolventState() public view {
        uint256 shareScale = 10 ** 18;

        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr1(1),
            _arr1(0),
            0,
            MAX / 2 - 1,
            shareScale
        );
        assertTrue(insolvent);
        assertTrue(limitReached, "floor(M / 2) - 1 reaches the limit");
        _assertEqArrays(targets, _arr1(0), "the targets equal the current shares");

        uint256 largest = (MAX - shareScale) / 2;
        (targets, insolvent, limitReached) = harness.computeTargets(_arr1(1), _arr1(0), 0, largest, shareScale);
        assertTrue(insolvent);
        assertFalse(limitReached, "(M - k) / 2 does not");
        assertEq(targets[0], largest);

        (targets, insolvent, limitReached) = harness.computeTargets(_arr1(1), _arr1(0), 0, largest + 1, shareScale);
        assertTrue(limitReached, "(M - k) / 2 + 1 does");
    }

    /// @dev Solvent limit: a thin equity (E = 1) multiplies the target supply by G + 1, which does not fit.
    function testSolventLimitReturnsTheShares() public view {
        uint256[] memory shares = _arr1(3);
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr1(10),
            shares,
            10,
            MAX / 11 + 1,
            1
        );
        assertFalse(insolvent);
        assertTrue(limitReached);
        _assertEqArrays(targets, shares, "the targets equal the current shares");
    }

    /// @dev Unchanged shares are subject to the limit too: the supply plus the share scale must fit.
    function testUnchangedResultIsSubjectToTheLimit() public view {
        uint256[] memory shares = _arr1(MAX - 5);
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr1(0),
            shares,
            10,
            0,
            10
        );
        assertFalse(insolvent);
        assertTrue(limitReached, "R + k does not fit");
        _assertEqArrays(targets, shares, "the targets equal the current shares");
    }

    /// @dev A sum of principals that overflows is insolvent and reaches the limit without a revert.
    function testPrincipalSumOverflowIsInsolventAndLimited() public view {
        uint256[] memory shares = _arr2(3, 4);
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr2(MAX, 1),
            shares,
            1000,
            5,
            1
        );
        assertTrue(insolvent, "insolvent");
        assertTrue(limitReached, "limit");
        _assertEqArrays(targets, shares, "copy of the shares");
    }

    /// @dev A sum of shares that overflows reaches the limit without a revert, solvent or insolvent.
    function testShareSumOverflowIsLimited() public view {
        uint256[] memory shares = _arr2(MAX, 1);
        (uint256[] memory targets, bool insolvent, bool limitReached) = harness.computeTargets(
            _arr2(1, 1),
            shares,
            10,
            0,
            1
        );
        assertFalse(insolvent);
        assertTrue(limitReached);
        _assertEqArrays(targets, shares, "copy of the shares");

        (targets, insolvent, limitReached) = harness.computeTargets(_arr2(10, 10), shares, 10, 3, 1);
        assertTrue(insolvent);
        assertTrue(limitReached);
        _assertEqArrays(targets, shares, "copy of the shares");
    }

    function testRevertsOnDifferentLengths() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSettlementMathLib.ReserveVaultSettlementMathLibLengthMismatch.selector,
                1,
                2
            )
        );
        harness.computeTargets(_arr1(1), _arr2(1, 1), 10, 1, 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSettlementMathLib.ReserveVaultSettlementMathLibLengthMismatch.selector,
                2,
                0
            )
        );
        harness.computeTargets(_arr2(1, 1), new uint256[](0), 10, 1, 1);
    }

    function testRevertsOnZeroShareScale() public {
        vm.expectRevert(
            abi.encodeWithSelector(ReserveVaultSettlementMathLib.ReserveVaultSettlementMathLibZeroShareScale.selector)
        );
        harness.computeTargets(_arr1(1), _arr1(1), 10, 1, 0);
    }

    function testRevertsOnTotalAssetsAtMax() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSettlementMathLib.ReserveVaultSettlementMathLibTotalAssetsTooLarge.selector,
                MAX
            )
        );
        harness.computeTargets(_arr1(1), _arr1(1), MAX, 1, 1);

        // the largest accepted value
        (, bool insolvent, ) = harness.computeTargets(_arr1(1), _arr1(1), MAX - 1, 0, 1);
        assertFalse(insolvent);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Replica of the member vault conversions (PlasmaVault._convertToAssetsWithSupply and
    // _convertToSharesWithSupply, rounding down)
    // ------------------------------------------------------------------------------------------------------------

    function _vaultValue(
        uint256 shares_,
        uint256 supply_,
        uint256 totalAssets_,
        uint256 shareScale_
    ) private pure returns (uint256) {
        return supply_ == 0 ? shares_ / shareScale_ : Math.mulDiv(shares_, totalAssets_ + 1, supply_ + shareScale_);
    }

    function _vaultShares(
        uint256 assets_,
        uint256 supply_,
        uint256 totalAssets_,
        uint256 shareScale_
    ) private pure returns (uint256) {
        return supply_ == 0 ? assets_ * shareScale_ : Math.mulDiv(assets_, supply_ + shareScale_, totalAssets_ + 1);
    }

    // ------------------------------------------------------------------------------------------------------------
    // Independent model: plain arithmetic, valid where no product overflows (the bounded fuzz domain)
    // ------------------------------------------------------------------------------------------------------------

    function _modelTargets(State memory st_) private pure returns (uint256[] memory targets) {
        uint256 assetsPlusOne = st_.totalAssets + 1;
        uint256 totalPrincipal = _sum(st_.principals);
        uint256 reserveShares = _sum(st_.shares);
        uint256 length = st_.principals.length;
        bool solvent = totalPrincipal < assetsPlusOne;

        if (st_.otherShares > 0) {
            if (!solvent) {
                return _modelSplit(st_.principals, st_.shares, st_.otherShares * assetsPlusOne);
            }
            uint256 targetSupply = _modelCeilDiv(
                (st_.otherShares + st_.shareScale + length) * assetsPlusOne,
                assetsPlusOne - totalPrincipal
            );
            return _modelScale(st_.principals, targetSupply, assetsPlusOne);
        }

        // no other holders
        if (totalPrincipal == 0) {
            return st_.shares;
        }
        if (!solvent) {
            bool dirty;
            for (uint256 i; i < length; ++i) {
                dirty = dirty || (st_.principals[i] == 0 && st_.shares[i] > 0);
            }
            return dirty ? _modelSplit(st_.principals, st_.shares, reserveShares) : st_.shares;
        }
        bool covered = true;
        for (uint256 i; i < length; ++i) {
            if (st_.principals[i] == 0) {
                covered = covered && st_.shares[i] == 0;
            } else {
                covered =
                    covered && (st_.shares[i] * assetsPlusOne) / (reserveShares + st_.shareScale) >= st_.principals[i];
            }
        }
        if (covered) {
            return st_.shares;
        }
        uint256 byCoverage = _modelCeilDiv((st_.shareScale + length) * assetsPlusOne, assetsPlusOne - totalPrincipal);
        uint256 byPrice = _modelCeilDiv(reserveShares * assetsPlusOne, totalPrincipal);
        return _modelScale(st_.principals, byCoverage > byPrice ? byCoverage : byPrice, assetsPlusOne);
    }

    function _modelScale(
        uint256[] memory principals_,
        uint256 targetSupply_,
        uint256 assetsPlusOne_
    ) private pure returns (uint256[] memory targets) {
        targets = new uint256[](principals_.length);
        for (uint256 i; i < principals_.length; ++i) {
            targets[i] = _modelCeilDiv(principals_[i] * targetSupply_, assetsPlusOne_);
        }
    }

    function _modelSplit(
        uint256[] memory principals_,
        uint256[] memory shares_,
        uint256 total_
    ) private pure returns (uint256[] memory targets) {
        uint256 length = principals_.length;
        targets = new uint256[](length);
        uint256[] memory weights = new uint256[](length);
        uint256 weightSum;
        for (uint256 i; i < length; ++i) {
            if (principals_[i] > 0) {
                weights[i] = shares_[i];
                weightSum += shares_[i];
            }
        }
        if (weightSum == 0) {
            for (uint256 i; i < length; ++i) {
                weights[i] = principals_[i];
                weightSum += principals_[i];
            }
        }
        uint256 last = length;
        for (uint256 i = length; i > 0 && last == length; --i) {
            if (weights[i - 1] > 0) {
                last = i - 1;
            }
        }
        uint256 assigned;
        for (uint256 i; i < length; ++i) {
            if (i != last) {
                targets[i] = (total_ * weights[i]) / weightSum;
                assigned += targets[i];
            }
        }
        targets[last] = total_ - assigned;
    }

    function _modelCeilDiv(uint256 numerator_, uint256 denominator_) private pure returns (uint256) {
        return numerator_ == 0 ? 0 : (numerator_ - 1) / denominator_ + 1;
    }

    // ------------------------------------------------------------------------------------------------------------
    // Assertions shared by the property tests
    // ------------------------------------------------------------------------------------------------------------

    /// @dev Holds in every branch inside the bounded domain: the insolvent flag, the valuation never above the
    ///      assets, and a second run on the result changes nothing.
    function _assertCommonProperties(State memory st_) private view {
        (uint256[] memory targets, bool insolvent, bool limitReached) = _compute(st_);
        assertFalse(limitReached, "no limit inside the bounded domain");
        assertEq(insolvent, _sum(st_.principals) > st_.totalAssets, "insolvent flag is P > G");
        _assertValuesWithinAssets(st_, targets);

        (uint256[] memory again, bool insolventAgain, bool limitAgain) = _compute(_copyWithShares(st_, targets));
        assertFalse(limitAgain, "second run: no limit");
        assertEq(insolventAgain, insolvent, "second run: same flag");
        _assertEqArrays(again, targets, "a second run on the result changes nothing");
    }

    /// @dev The sum of the values of all holders, each rounded down, is at most the member vault's total assets.
    function _assertValuesWithinAssets(State memory st_, uint256[] memory targets_) private pure {
        uint256 supply = _supplyAfter(st_, targets_);
        uint256 valueSum = _vaultValue(st_.otherShares, supply, st_.totalAssets, st_.shareScale);
        for (uint256 i; i < targets_.length; ++i) {
            valueSum += _vaultValue(targets_[i], supply, st_.totalAssets, st_.shareScale);
        }
        assertLe(valueSum, st_.totalAssets, "holders are worth at most the assets");
    }

    /// @dev The split by weights: weights are the shares of the reserve vaults with principal (the principals when
    ///      none holds shares); every weighted vault but the last gets floor(total * w / W); the last one gets the
    ///      remainder, which is at least its exact share and above it by less than the number of the other weighted
    ///      vaults; a vault without a principal gets nothing; the targets add up to `total_`.
    function _assertSplit(State memory st_, uint256[] memory targets_, uint256 total_) private pure {
        uint256 length = st_.principals.length;
        uint256[] memory weights = new uint256[](length);
        uint256 weightSum;
        for (uint256 i; i < length; ++i) {
            if (st_.principals[i] > 0) {
                weights[i] = st_.shares[i];
                weightSum += st_.shares[i];
            }
        }
        if (weightSum == 0) {
            for (uint256 i; i < length; ++i) {
                weights[i] = st_.principals[i];
                weightSum += st_.principals[i];
            }
        }

        uint256 last = length;
        uint256 weighted;
        for (uint256 i; i < length; ++i) {
            if (weights[i] > 0) {
                last = i;
                ++weighted;
            }
        }
        assertEq(_sum(targets_), total_, "the targets add up to the total");

        for (uint256 i; i < length; ++i) {
            if (weights[i] == 0) {
                assertEq(targets_[i], 0, "no weight, no shares");
            } else if (i != last) {
                assertEq(targets_[i], (total_ * weights[i]) / weightSum, "floor of the exact share");
            }
        }
        // t_last * W >= total * w_last and t_last * W < total * w_last + (weighted - 1) * W
        uint256 exactTimesSum = total_ * weights[last];
        assertGe(targets_[last] * weightSum, exactTimesSum, "the last vault is not below its exact share");
        assertLt(
            targets_[last] * weightSum,
            exactTimesSum + (weighted - 1) * weightSum + 1,
            "the last vault is above its exact share by at most the number of the other weighted vaults"
        );
    }

    // ------------------------------------------------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------------------------------------------------

    function _compute(State memory st_) private view returns (uint256[] memory, bool, bool) {
        return harness.computeTargets(st_.principals, st_.shares, st_.totalAssets, st_.otherShares, st_.shareScale);
    }

    /// @dev Whether a state without other holders is clean (see the library): no reserve vault without principal
    ///      holds shares and, while solvent, every reserve vault with principal is covered.
    function _isClean(State memory st_) private pure returns (bool) {
        uint256 reserveShares = _sum(st_.shares);
        bool solvent = _sum(st_.principals) <= st_.totalAssets;
        for (uint256 i; i < st_.principals.length; ++i) {
            if (st_.principals[i] == 0) {
                if (st_.shares[i] > 0) {
                    return false;
                }
            } else if (
                solvent &&
                Math.mulDiv(st_.shares[i], st_.totalAssets + 1, reserveShares + st_.shareScale) < st_.principals[i]
            ) {
                return false;
            }
        }
        return true;
    }

    function _supplyAfter(State memory st_, uint256[] memory targets_) private pure returns (uint256) {
        return st_.otherShares + _sum(targets_);
    }

    function _copyWithShares(State memory st_, uint256[] memory shares_) private pure returns (State memory copy) {
        copy.principals = st_.principals;
        copy.shares = shares_;
        copy.totalAssets = st_.totalAssets;
        copy.otherShares = st_.otherShares;
        copy.shareScale = st_.shareScale;
    }

    /// @dev Bounded domain of the property tests: principals up to 10^24, shares up to 10^26, other shares up to
    ///      10^24, total assets up to about 5 * 10^24, share scale 1, 10^6 or 10^18, one to four reserve vaults,
    ///      zeros common. `regime_` % 3: 0 any assets, 1 solvent, 2 insolvent (when there is a principal).
    ///      `othersMode_` % 3: 0 no other holders, 1 some, 2 either.
    function _decode(
        uint256[4] memory principalsRaw_,
        uint256[4] memory sharesRaw_,
        uint256 totalAssetsRaw_,
        uint256 otherSharesRaw_,
        uint256 selector_,
        uint8 regime_,
        uint8 othersMode_
    ) private pure returns (State memory st) {
        uint256 length = (selector_ % 4) + 1;
        uint256[3] memory scales = [uint256(1), 10 ** 6, 10 ** 18];
        st.shareScale = scales[(selector_ / 4) % 3];
        st.principals = new uint256[](length);
        st.shares = new uint256[](length);
        for (uint256 i; i < length; ++i) {
            st.principals[i] = principalsRaw_[i] % 3 == 0 ? 0 : _scaled(principalsRaw_[i], 24);
            st.shares[i] = sharesRaw_[i] % 3 == 0 ? 0 : _scaled(sharesRaw_[i], 26);
        }

        uint256 totalPrincipal = _sum(st.principals);
        if (regime_ % 3 == 1) {
            st.totalAssets = totalPrincipal + _scaled(totalAssetsRaw_, 24);
        } else if (regime_ % 3 == 2 && totalPrincipal > 0) {
            st.totalAssets = totalAssetsRaw_ % totalPrincipal;
        } else {
            st.totalAssets = _scaled(totalAssetsRaw_, 24);
        }

        uint256 mode = othersMode_ % 3;
        if (mode == 1 || (mode == 2 && otherSharesRaw_ % 4 != 0)) {
            st.otherShares = 1 + _scaled(otherSharesRaw_, 23);
        }
    }

    /// @dev A value below 10^e for an exponent e drawn from the top bits of the raw value, so that small and large
    ///      magnitudes are both common.
    function _scaled(uint256 raw_, uint256 maxExponent_) private pure returns (uint256) {
        return bound(raw_, 0, 10 ** (1 + ((raw_ >> 248) % maxExponent_)));
    }

    function _sum(uint256[] memory values_) private pure returns (uint256 total) {
        for (uint256 i; i < values_.length; ++i) {
            total += values_[i];
        }
    }

    function _trySum(uint256[] memory values_) private pure returns (bool fits, uint256 total) {
        fits = true;
        for (uint256 i; fits && i < values_.length; ++i) {
            (fits, total) = Math.tryAdd(total, values_[i]);
        }
    }

    function _assertEqArrays(
        uint256[] memory actual_,
        uint256[] memory expected_,
        string memory message_
    ) private pure {
        assertEq(actual_.length, expected_.length, message_);
        for (uint256 i; i < actual_.length; ++i) {
            assertEq(actual_[i], expected_[i], message_);
        }
    }

    function _arr1(uint256 a_) private pure returns (uint256[] memory result) {
        result = new uint256[](1);
        result[0] = a_;
    }

    function _arr2(uint256 a_, uint256 b_) private pure returns (uint256[] memory result) {
        result = new uint256[](2);
        result[0] = a_;
        result[1] = b_;
    }

    function _arr4(uint256 a_, uint256 b_, uint256 c_, uint256 d_) private pure returns (uint256[] memory result) {
        result = new uint256[](4);
        result[0] = a_;
        result[1] = b_;
        result[2] = c_;
        result[3] = d_;
    }
}

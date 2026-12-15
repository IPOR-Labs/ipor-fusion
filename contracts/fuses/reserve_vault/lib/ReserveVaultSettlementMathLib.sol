// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title ReserveVaultSettlementMathLib
/// @notice Pure computation of the settlement of a member vault: the number of member vault shares each reserve vault
///         must hold so that its shares are worth its principal while the other holders are priced on what is left
/// @dev No storage, no external calls. The caller reads the member vault state, calls `computeTargets` once, and only
///      after the complete result is known burns and mints shares (all burns before all mints, so that a mint of one
///      reserve vault cannot overflow the supply before the burn of another one lowers it).
/// @dev Notation used in this library:
///      - N: number of reserve vaults (array length; the caller passes distinct reserve vault addresses);
///      - P_i, P: principal recorded by reserve vault i for the member vault, in the member vault's asset; P = sum P_i;
///      - s_i, R: member vault shares held by reserve vault i; R = sum s_i;
///      - O: member vault shares held by everybody else (totalSupply - R);
///      - G, A1: member vault totalAssets; A1 = G + 1;
///      - k: share scale of the member vault (10 ** decimals offset); the member vault values `x` shares at
///        floor(x * A1 / (S + k)) for a supply S > 0 and at floor(x / k) for an empty supply;
///      - E = A1 - P: equity of the other holders while solvent;
///      - M = 2^256 - 1.
///      The member vault is solvent when P < A1 (P <= G) and insolvent when P >= A1 (P > G).
/// @dev Branches (t_i is the target share count of reserve vault i):
///      1. Solvent, O > 0: T = ceil((O + k + N) * A1 / E), t_i = ceil(P_i * T / A1).
///      2. Insolvent, O > 0: the reserve vaults hold R* = O * A1 shares together, split by weights (see below).
///      3. No other holders (O = 0): unchanged when P = 0 or when the state is clean; otherwise a reallocation that
///         never lowers the share count (see `_targetsWithoutOtherHolders`).
/// @dev Arithmetic limit: every product, sum and rounded result is checked, and the result, also an unchanged one,
///      must satisfy O + sum t_i + k <= M, because the member vault prices every conversion on its supply plus k.
///      When a check fails, `limitReached` is true and the targets equal the current shares; the function never panics
///      and never reverts from `Math` inside its input domain. With burns applied before mints, every intermediate
///      supply lies between the current supply O + R and the final supply O + sum t_i, so it fits as well.
/// @dev Input domain: equal array lengths, k >= 1 and G < M (each violation reverts with an error of this library),
///      and O + R equal to the member vault's total supply. A sum of principals or of shares that overflows is treated
///      as the arithmetic limit, not as a revert.
/// @dev Assumption: the member vault charges no management and no performance fee. The member vault prices on its
///      supply plus the virtual management fee shares and mints fee shares on deposits and withdrawals, so with a
///      non-zero fee the targets no longer give the properties listed on each branch.
/// @author IPOR Labs
library ReserveVaultSettlementMathLib {
    /// @notice Thrown when the principals and the shares arrays have different lengths
    /// @param principalsLength Length of the principals array
    /// @param sharesLength Length of the shares array
    error ReserveVaultSettlementMathLibLengthMismatch(uint256 principalsLength, uint256 sharesLength);

    /// @notice Thrown when the share scale of the member vault is zero
    error ReserveVaultSettlementMathLibZeroShareScale();

    /// @notice Thrown when the member vault's total assets leave no room for the virtual asset (G + 1 overflows)
    /// @param totalAssets The member vault's total assets
    error ReserveVaultSettlementMathLibTotalAssetsTooLarge(uint256 totalAssets);

    /// @dev Aggregates of one settlement, computed once and shared by the branches
    /// @param assetsPlusOne A1 = G + 1
    /// @param totalPrincipal P, the sum of the principals
    /// @param reserveShares R, the sum of the reserve vaults' shares
    /// @param otherShares O, the shares of every other holder
    /// @param shareScale k, the share scale of the member vault
    struct Totals {
        uint256 assetsPlusOne;
        uint256 totalPrincipal;
        uint256 reserveShares;
        uint256 otherShares;
        uint256 shareScale;
    }

    /// @notice Computes the member vault shares every reserve vault must hold after the settlement
    /// @dev The result depends only on the arguments. Rounding: in the solvent branches every division rounds up (in
    ///      favour of the reserve vaults' coverage); in the insolvent split every share but the rounding remainder
    ///      rounds down and the remainder goes to the last reserve vault with a positive weight, so the shares add up
    ///      exactly.
    ///      Running the function again on its own result (same G, O and principals, shares replaced by the targets)
    ///      returns the same targets in every branch.
    /// @param principals_ P_i, the principal of every reserve vault, in the member vault's asset
    /// @param shares_ s_i, the member vault shares held by every reserve vault, in the same order
    /// @param totalAssets_ G, the member vault's total assets
    /// @param otherShares_ O, the member vault shares held by every holder that is not in `shares_`
    /// @param shareScale_ k, the member vault's share scale
    /// @return targets The target share count of every reserve vault, in the order of the input; equal to `shares_`
    ///         (a copy) when `limitReached` is true
    /// @return insolvent True when P >= G + 1, including a sum of principals that does not fit in 256 bits
    /// @return limitReached True when a product, a sum or a rounded result does not fit in 256 bits or when the
    ///         resulting supply plus the share scale exceeds 2^256 - 1
    function computeTargets(
        uint256[] memory principals_,
        uint256[] memory shares_,
        uint256 totalAssets_,
        uint256 otherShares_,
        uint256 shareScale_
    ) internal pure returns (uint256[] memory targets, bool insolvent, bool limitReached) {
        if (principals_.length != shares_.length) {
            revert ReserveVaultSettlementMathLibLengthMismatch(principals_.length, shares_.length);
        }
        if (shareScale_ == 0) {
            revert ReserveVaultSettlementMathLibZeroShareScale();
        }
        if (totalAssets_ == type(uint256).max) {
            revert ReserveVaultSettlementMathLibTotalAssetsTooLarge(totalAssets_);
        }

        (bool principalFits, uint256 totalPrincipal) = _sum(principals_);
        insolvent = !principalFits || totalPrincipal > totalAssets_;

        (bool fits, uint256 reserveShares) = _sum(shares_);

        if (principalFits && fits) {
            Totals memory totals = Totals({
                assetsPlusOne: totalAssets_ + 1,
                totalPrincipal: totalPrincipal,
                reserveShares: reserveShares,
                otherShares: otherShares_,
                shareScale: shareScale_
            });
            (fits, targets) = _targets(principals_, shares_, totals, insolvent);
            if (fits) {
                fits = _finalSupplyFits(targets, otherShares_, shareScale_);
            }
        } else {
            fits = false;
        }

        if (!fits) {
            return (_copy(shares_), insolvent, true);
        }
    }

    /// @notice Dispatches to the branch that matches the state
    /// @param principals_ P_i
    /// @param shares_ s_i
    /// @param totals_ Aggregates of the settlement
    /// @param insolvent_ True when P >= A1
    /// @return fits False when an intermediate result does not fit in 256 bits
    /// @return targets The target share counts (meaningless when `fits` is false)
    function _targets(
        uint256[] memory principals_,
        uint256[] memory shares_,
        Totals memory totals_,
        bool insolvent_
    ) private pure returns (bool fits, uint256[] memory targets) {
        if (totals_.otherShares == 0) {
            return _targetsWithoutOtherHolders(principals_, shares_, totals_, insolvent_);
        }
        if (insolvent_) {
            return _insolventTargets(principals_, shares_, totals_);
        }
        return _solventTargets(principals_, totals_);
    }

    /// @notice Solvent member vault with other holders (P < A1, O > 0)
    /// @dev T = ceil((O + k + N) * A1 / E) with E = A1 - P, then t_i = ceil(P_i * T / A1).
    ///      Properties of the result, with S' = O + sum t_i:
    ///      - coverage: sum t_i < P * T / A1 + N, so S' + k <= T and floor(t_i * A1 / (S' + k)) >= P_i;
    ///      - upper bound: the shares of reserve vault i are worth at most P_i + floor((N + 2) * E / (O + k)) + 2;
    ///      - the other holders together are worth at most floor(E * O / (O + k)) and at least
    ///        floor(E * O / (O + k)) - (N + 2) * (floor(E / (O + k)) + 1) - 1, so they are priced on E / (O + k);
    ///      - the targets depend on O, G, k, N and the principals only, never on the current shares, so a second run
    ///        changes nothing;
    ///      - P_i = 0 gives t_i = 0: shares donated to a reserve vault or left after its full exit are burned.
    /// @param principals_ P_i
    /// @param totals_ Aggregates of the settlement
    /// @return fits False when O + k + N or T does not fit in 256 bits
    /// @return targets The target share counts
    function _solventTargets(
        uint256[] memory principals_,
        Totals memory totals_
    ) private pure returns (bool fits, uint256[] memory targets) {
        uint256 targetSupply;
        (fits, targetSupply) = Math.tryAdd(totals_.otherShares, totals_.shareScale);
        if (fits) {
            (fits, targetSupply) = Math.tryAdd(targetSupply, principals_.length);
        }
        if (fits) {
            (fits, targetSupply) = _tryMulDivCeil(
                targetSupply,
                totals_.assetsPlusOne,
                totals_.assetsPlusOne - totals_.totalPrincipal
            );
        }
        if (fits) {
            targets = _scaleByPrincipal(principals_, targetSupply, totals_.assetsPlusOne);
        }
    }

    /// @notice Insolvent member vault with other holders (P >= A1, O > 0)
    /// @dev The reserve vaults hold R* = O * A1 shares together, split by `_splitByWeights` (weights: the current
    ///      shares of reserve vaults with principal, or the principals when none of them holds shares).
    ///      Properties of the result:
    ///      - sum t_i = O * A1 exactly, so the supply is S* = O * (G + 2);
    ///      - the other holders' shares are worth floor(O * A1 / (S* + k)) = 0, together and each one;
    ///      - the reserve vaults together are worth at least G - floor(k / O) - N - 1;
    ///      - a second run uses the targets as weights; they add up to R*, so every floored share is reproduced and the
    ///        remainder goes to the same last reserve vault (it always gets at least one share).
    /// @param principals_ P_i
    /// @param shares_ s_i
    /// @param totals_ Aggregates of the settlement
    /// @return fits False when O * A1 does not fit in 256 bits
    /// @return targets The target share counts
    function _insolventTargets(
        uint256[] memory principals_,
        uint256[] memory shares_,
        Totals memory totals_
    ) private pure returns (bool fits, uint256[] memory targets) {
        uint256 reserveTotal;
        (fits, reserveTotal) = Math.tryMul(totals_.otherShares, totals_.assetsPlusOne);
        if (fits) {
            targets = _splitByWeights(principals_, shares_, reserveTotal, totals_.totalPrincipal);
        }
    }

    /// @notice Member vault without other holders (O = 0), solvent or insolvent
    /// @dev Rules, in this order:
    ///      1. P = 0: unchanged. This is the only case in which reserve vaults without principal keep their shares:
    ///         burning them would empty the supply and raise the share price, while the absence of other holders must
    ///         never raise it. These shares go at the first settlement with another holder or with a reserve vault that
    ///         has principal.
    ///      2. Clean state: unchanged. Clean means no reserve vault with P_i = 0 holds shares and, while solvent, every
    ///         reserve vault with P_i > 0 is covered: floor(s_i * A1 / (R + k)) >= P_i. This is the usual state, a
    ///         reserve vault being the only holder after its own deposit.
    ///      3. Solvent, not clean: T = max(ceil((k + N) * A1 / E), ceil(R * A1 / P)), t_i = ceil(P_i * T / A1).
    ///         Gives t_i = 0 for P_i = 0, coverage for the others (sum t_i + k <= T as in the solvent branch) and
    ///         sum t_i >= R, so the share price does not rise.
    ///      4. Insolvent, not clean (a reserve vault without principal holds shares): the share count stays R and is
    ///         split by `_splitByWeights`, so the reserve vaults without principal end with zero.
    ///      After rules 3 and 4 the state is clean, so a second run changes nothing.
    /// @param principals_ P_i
    /// @param shares_ s_i
    /// @param totals_ Aggregates of the settlement
    /// @param insolvent_ True when P >= A1
    /// @return fits False when R + k or a rounded result does not fit in 256 bits
    /// @return targets The target share counts
    function _targetsWithoutOtherHolders(
        uint256[] memory principals_,
        uint256[] memory shares_,
        Totals memory totals_,
        bool insolvent_
    ) private pure returns (bool fits, uint256[] memory targets) {
        if (totals_.totalPrincipal == 0) {
            return (true, _copy(shares_));
        }
        if (insolvent_) {
            if (!_zeroPrincipalHoldsShares(principals_, shares_)) {
                return (true, _copy(shares_));
            }
            return (true, _splitByWeights(principals_, shares_, totals_.reserveShares, totals_.totalPrincipal));
        }

        uint256 supplyPlusScale;
        (fits, supplyPlusScale) = Math.tryAdd(totals_.reserveShares, totals_.shareScale);
        if (!fits) {
            return (false, targets);
        }
        if (_isCleanSolvent(principals_, shares_, totals_.assetsPlusOne, supplyPlusScale)) {
            return (true, _copy(shares_));
        }
        return _solventTargetsWithoutOtherHolders(principals_, totals_);
    }

    /// @notice Rule 3 of `_targetsWithoutOtherHolders`: solvent member vault without other holders, not clean
    /// @dev T = max(ceil((k + N) * A1 / E), ceil(R * A1 / P)), t_i = ceil(P_i * T / A1). Requires P > 0.
    /// @param principals_ P_i
    /// @param totals_ Aggregates of the settlement
    /// @return fits False when k + N or one of the two ceilings does not fit in 256 bits
    /// @return targets The target share counts
    function _solventTargetsWithoutOtherHolders(
        uint256[] memory principals_,
        Totals memory totals_
    ) private pure returns (bool fits, uint256[] memory targets) {
        uint256 coverageSupply;
        (fits, coverageSupply) = Math.tryAdd(totals_.shareScale, principals_.length);
        if (fits) {
            (fits, coverageSupply) = _tryMulDivCeil(
                coverageSupply,
                totals_.assetsPlusOne,
                totals_.assetsPlusOne - totals_.totalPrincipal
            );
        }
        uint256 priceSupply;
        if (fits) {
            (fits, priceSupply) = _tryMulDivCeil(totals_.reserveShares, totals_.assetsPlusOne, totals_.totalPrincipal);
        }
        if (fits) {
            targets = _scaleByPrincipal(principals_, Math.max(coverageSupply, priceSupply), totals_.assetsPlusOne);
        }
    }

    /// @notice t_i = ceil(P_i * T / A1) for every reserve vault
    /// @dev Requires every P_i < A1 (true in the solvent branches, where P < A1). Then P_i * T / A1 < T, so the
    ///      quotient and its ceiling never exceed T and `Math.mulDiv` cannot overflow. P_i = 0 gives 0.
    /// @param principals_ P_i
    /// @param targetSupply_ T
    /// @param assetsPlusOne_ A1
    /// @return targets The target share counts
    function _scaleByPrincipal(
        uint256[] memory principals_,
        uint256 targetSupply_,
        uint256 assetsPlusOne_
    ) private pure returns (uint256[] memory targets) {
        uint256 length = principals_.length;
        targets = new uint256[](length);
        for (uint256 i; i < length; ++i) {
            targets[i] = Math.mulDiv(principals_[i], targetSupply_, assetsPlusOne_, Math.Rounding.Ceil);
        }
    }

    /// @notice Splits `total_` shares between the reserve vaults by weight
    /// @dev w_i = s_i when P_i > 0, otherwise 0; when every w_i is 0, w_i = P_i instead. Every reserve vault but the
    ///      last one with w_i > 0 gets floor(total_ * w_i / sum w); the last one gets total_ minus the others, so the
    ///      shares add up to `total_` exactly. Reserve vaults with w_i = 0 get nothing, so P_i = 0 always gives 0.
    ///      Every floored share is below its exact share total_ * w_i / sum w by less than 1, so the last one exceeds
    ///      its exact share by less than the number of the other reserve vaults with w_i > 0 (by nothing when there is
    ///      none) and gets at least 1 whenever `total_` > 0 (both callers pass a positive `total_`).
    ///      Since w_i <= sum w, every quotient is at most `total_` and the floors add up to at most `total_`: no
    ///      overflow and no underflow. Requires P > 0 (`totalPrincipal_`), which guarantees a positive weight.
    /// @param principals_ P_i
    /// @param shares_ s_i
    /// @param total_ Number of shares to split
    /// @param totalPrincipal_ P, the sum of the principals
    /// @return targets The target share counts
    function _splitByWeights(
        uint256[] memory principals_,
        uint256[] memory shares_,
        uint256 total_,
        uint256 totalPrincipal_
    ) private pure returns (uint256[] memory targets) {
        uint256 length = principals_.length;
        targets = new uint256[](length);

        uint256 weightSum;
        for (uint256 i; i < length; ++i) {
            if (principals_[i] > 0) {
                // cannot overflow: bounded by R, whose sum was checked by the caller
                weightSum += shares_[i];
            }
        }
        bool byPrincipal = weightSum == 0;
        if (byPrincipal) {
            weightSum = totalPrincipal_;
        }

        uint256 lastWeighted;
        for (uint256 i; i < length; ++i) {
            if (_weight(principals_, shares_, i, byPrincipal) > 0) {
                lastWeighted = i;
            }
        }

        uint256 assigned;
        uint256 weight;
        for (uint256 i; i < lastWeighted; ++i) {
            weight = _weight(principals_, shares_, i, byPrincipal);
            if (weight > 0) {
                targets[i] = Math.mulDiv(total_, weight, weightSum);
                assigned += targets[i];
            }
        }
        targets[lastWeighted] = total_ - assigned;
    }

    /// @notice Weight of reserve vault `index_` in `_splitByWeights`
    /// @param principals_ P_i
    /// @param shares_ s_i
    /// @param index_ Index of the reserve vault
    /// @param byPrincipal_ True when the principals are the weights (no reserve vault with principal holds shares)
    /// @return The weight: P_i when `byPrincipal_`, otherwise s_i when P_i > 0 and 0 when P_i = 0
    function _weight(
        uint256[] memory principals_,
        uint256[] memory shares_,
        uint256 index_,
        bool byPrincipal_
    ) private pure returns (uint256) {
        if (byPrincipal_) {
            return principals_[index_];
        }
        return principals_[index_] > 0 ? shares_[index_] : 0;
    }

    /// @notice Whether a reserve vault without principal holds shares
    /// @param principals_ P_i
    /// @param shares_ s_i
    /// @return True when some P_i = 0 has s_i > 0
    function _zeroPrincipalHoldsShares(
        uint256[] memory principals_,
        uint256[] memory shares_
    ) private pure returns (bool) {
        uint256 length = principals_.length;
        for (uint256 i; i < length; ++i) {
            if (principals_[i] == 0 && shares_[i] > 0) {
                return true;
            }
        }
        return false;
    }

    /// @notice Whether a solvent member vault without other holders is in the clean state
    /// @dev Clean: no reserve vault with P_i = 0 holds shares and every reserve vault with P_i > 0 is covered,
    ///      floor(s_i * A1 / (R + k)) >= P_i (the member vault's own valuation with supply R; with R = 0 every s_i is 0
    ///      and the value is 0 in both of the member vault's formulas). Since s_i <= R < R + k, the quotient is below
    ///      A1 and `Math.mulDiv` cannot overflow.
    /// @param principals_ P_i
    /// @param shares_ s_i
    /// @param assetsPlusOne_ A1
    /// @param supplyPlusScale_ R + k
    /// @return True when the state is clean
    function _isCleanSolvent(
        uint256[] memory principals_,
        uint256[] memory shares_,
        uint256 assetsPlusOne_,
        uint256 supplyPlusScale_
    ) private pure returns (bool) {
        uint256 length = principals_.length;
        for (uint256 i; i < length; ++i) {
            if (principals_[i] == 0) {
                if (shares_[i] > 0) {
                    return false;
                }
            } else if (Math.mulDiv(shares_[i], assetsPlusOne_, supplyPlusScale_) < principals_[i]) {
                return false;
            }
        }
        return true;
    }

    /// @notice Whether the supply after the settlement plus the share scale fits in 256 bits
    /// @dev Checks O + sum t_i + k <= 2^256 - 1. The partial sums only grow, so the first overflow decides.
    /// @param targets_ t_i
    /// @param otherShares_ O
    /// @param shareScale_ k
    /// @return fits True when the sum fits
    function _finalSupplyFits(
        uint256[] memory targets_,
        uint256 otherShares_,
        uint256 shareScale_
    ) private pure returns (bool fits) {
        uint256 supplyPlusScale;
        (fits, supplyPlusScale) = Math.tryAdd(otherShares_, shareScale_);
        uint256 length = targets_.length;
        for (uint256 i; fits && i < length; ++i) {
            (fits, supplyPlusScale) = Math.tryAdd(supplyPlusScale, targets_[i]);
        }
    }

    /// @notice ceil(x * y / d) without reverting when it does not fit in 256 bits
    /// @dev Computes the high word of the 512-bit product x * y (the method used inside `Math.mulDiv`). The floor
    ///      quotient fits exactly when that word is below d (this also excludes d = 0); only then `Math.mulDiv` is
    ///      called. Rounding up adds 1 when the remainder is not zero, which overflows only when the floor is
    ///      2^256 - 1.
    /// @param x_ First factor
    /// @param y_ Second factor
    /// @param denominator_ Divisor
    /// @return fits False when the ceiling does not fit in 256 bits or the divisor is zero
    /// @return result ceil(x_ * y_ / denominator_) when `fits`, otherwise 0
    function _tryMulDivCeil(
        uint256 x_,
        uint256 y_,
        uint256 denominator_
    ) private pure returns (bool fits, uint256 result) {
        uint256 high;
        assembly ("memory-safe") {
            let low := mul(x_, y_)
            let mm := mulmod(x_, y_, not(0))
            high := sub(sub(mm, low), lt(mm, low))
        }
        if (high >= denominator_) {
            return (false, 0);
        }
        result = Math.mulDiv(x_, y_, denominator_);
        if (mulmod(x_, y_, denominator_) > 0) {
            if (result == type(uint256).max) {
                return (false, 0);
            }
            ++result;
        }
        fits = true;
    }

    /// @notice Sum of the values, or a flag when it does not fit in 256 bits
    /// @param values_ Values to add
    /// @return fits False when the sum overflows
    /// @return total The sum when `fits`
    function _sum(uint256[] memory values_) private pure returns (bool fits, uint256 total) {
        fits = true;
        uint256 length = values_.length;
        for (uint256 i; fits && i < length; ++i) {
            (fits, total) = Math.tryAdd(total, values_[i]);
        }
    }

    /// @notice Copy of an array, so the caller never receives the input array as the result
    /// @param values_ Array to copy
    /// @return copy A new array with the same values
    function _copy(uint256[] memory values_) private pure returns (uint256[] memory copy) {
        uint256 length = values_.length;
        copy = new uint256[](length);
        for (uint256 i; i < length; ++i) {
            copy[i] = values_[i];
        }
    }
}

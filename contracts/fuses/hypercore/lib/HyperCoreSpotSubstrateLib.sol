// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {PlasmaVaultConfigLib} from "../../../libraries/PlasmaVaultConfigLib.sol";

/// @title HyperCoreSpotSubstrateLib
/// @notice Strict typed substrates for HyperCore spot trading grants on market 55 (IL-9771).
/// @dev Substrate types 8 (`SpotMarket`) and 9 (`SpotBalanceCap`). They live in a separate library on purpose:
///      `HyperCoreSubstrateLib.substrateType` returns `Undefined` for every type byte above 7, so deployed code
///      skips these words and its bytecode stays unchanged. This library does not import `HyperCoreSubstrateLib`.
///      Type byte occupies bits 255..248.
///      `SpotMarket` layout: pair index (uint32) bits 247..216, max order notional USD6 (uint88) bits 215..128,
///      max deviation bps (uint16) bits 127..112, window seconds (uint32) bits 111..80, low 80 bits zero.
///      `SpotBalanceCap` layout: token index (uint64) bits 191..128, cap USD6 (uint128) bits 127..0, bits 247..192
///      zero. Encoders check field widths only (by type); value ranges are checked by the fuse at order time.
library HyperCoreSpotSubstrateLib {
    /// @dev Substrate type byte of `SpotMarket`
    uint8 internal constant TYPE_SPOT_MARKET = 8;
    /// @dev Substrate type byte of `SpotBalanceCap`
    uint8 internal constant TYPE_SPOT_BALANCE_CAP = 9;
    /// @dev Ceiling of the per-pair reference price deviation, in basis points (enforced by the fuse)
    uint16 internal constant MAX_DEVIATION_BPS_LIMIT = 500;

    uint256 private constant _FLAG_SHIFT = 248;
    uint256 private constant _DATA_MASK = (uint256(1) << 248) - 1;

    /// @dev Thrown when a word has the wrong type byte or non-zero reserved bits.
    error HyperCoreSpotSubstrateInvalid(bytes32 substrate);
    /// @dev Thrown when two grants exist for the same pair index or the same token index.
    error HyperCoreSpotSubstrateDuplicate(bytes32 substrate);

    /// @notice Encodes a spot pair grant.
    /// @param spotIndex_ Spot pair index (as returned by the 0x80B pair info key)
    /// @param maxNotionalUsd6_ Maximum notional of one order, USDC with 6 decimals
    /// @param maxDeviationBps_ Maximum deviation of the limit price from the reference price, in bps
    /// @param windowSeconds_ Pending-record window length in seconds
    function encodeSpotMarket(
        uint32 spotIndex_,
        uint88 maxNotionalUsd6_,
        uint16 maxDeviationBps_,
        uint32 windowSeconds_
    ) internal pure returns (bytes32) {
        return
            bytes32(
                (uint256(TYPE_SPOT_MARKET) << _FLAG_SHIFT) |
                    (uint256(spotIndex_) << 216) |
                    (uint256(maxNotionalUsd6_) << 128) |
                    (uint256(maxDeviationBps_) << 112) |
                    (uint256(windowSeconds_) << 80)
            );
    }

    /// @notice Strictly decodes a `SpotMarket` word; reverts on wrong type or non-zero reserved bits.
    function decodeSpotMarket(
        bytes32 substrate_
    )
        internal
        pure
        returns (uint32 spotIndex_, uint88 maxNotionalUsd6_, uint16 maxDeviationBps_, uint32 windowSeconds_)
    {
        if (spotSubstrateType(substrate_) != TYPE_SPOT_MARKET) revert HyperCoreSpotSubstrateInvalid(substrate_);
        uint256 data = uint256(substrate_) & _DATA_MASK;
        if ((data & ((uint256(1) << 80) - 1)) != 0) revert HyperCoreSpotSubstrateInvalid(substrate_);
        spotIndex_ = uint32(data >> 216);
        maxNotionalUsd6_ = uint88(data >> 128);
        maxDeviationBps_ = uint16(data >> 112);
        windowSeconds_ = uint32(data >> 80);
    }

    /// @notice Encodes a balance cap for one spot token.
    /// @param tokenIndex_ Core token index
    /// @param capUsd6_ Maximum value of the vault balance in that token, USD with 6 decimals
    function encodeSpotBalanceCap(uint64 tokenIndex_, uint128 capUsd6_) internal pure returns (bytes32) {
        return
            bytes32(
                (uint256(TYPE_SPOT_BALANCE_CAP) << _FLAG_SHIFT) | (uint256(tokenIndex_) << 128) | uint256(capUsd6_)
            );
    }

    /// @notice Strictly decodes a `SpotBalanceCap` word; reverts on wrong type or non-zero reserved bits.
    function decodeSpotBalanceCap(bytes32 substrate_) internal pure returns (uint64 tokenIndex_, uint128 capUsd6_) {
        if (spotSubstrateType(substrate_) != TYPE_SPOT_BALANCE_CAP) revert HyperCoreSpotSubstrateInvalid(substrate_);
        uint256 data = uint256(substrate_) & _DATA_MASK;
        if ((data >> 192) != 0) revert HyperCoreSpotSubstrateInvalid(substrate_);
        tokenIndex_ = uint64(data >> 128);
        capUsd6_ = uint128(data);
    }

    /// @notice Returns the type byte of a word (bits 255..248). Callers compare it with the two type constants.
    function spotSubstrateType(bytes32 substrate_) internal pure returns (uint8) {
        return uint8(uint256(substrate_) >> _FLAG_SHIFT);
    }

    /// @notice Looks up the `SpotMarket` grant of a pair; words of other types are skipped.
    /// @dev Two grants for the same pair revert: limits must not be picked silently.
    function getSpotMarket(
        uint256 marketId_,
        uint32 spotIndex_
    ) internal view returns (bool granted_, uint88 maxNotionalUsd6_, uint16 maxDeviationBps_, uint32 windowSeconds_) {
        bytes32[] memory substrates = PlasmaVaultConfigLib.getMarketSubstrates(marketId_);
        for (uint256 i; i < substrates.length; ++i) {
            if (spotSubstrateType(substrates[i]) != TYPE_SPOT_MARKET) continue;
            (uint32 index, uint88 notional, uint16 deviation, uint32 window) = decodeSpotMarket(substrates[i]);
            if (index != spotIndex_) continue;
            if (granted_) revert HyperCoreSpotSubstrateDuplicate(substrates[i]);
            (granted_, maxNotionalUsd6_, maxDeviationBps_, windowSeconds_) = (true, notional, deviation, window);
        }
    }

    /// @notice Looks up the `SpotBalanceCap` grant of a token; words of other types are skipped.
    /// @dev Two caps for the same token revert. `set_ == false` means no cap is granted.
    function getSpotBalanceCap(
        uint256 marketId_,
        uint64 tokenIndex_
    ) internal view returns (bool set_, uint128 capUsd6_) {
        bytes32[] memory substrates = PlasmaVaultConfigLib.getMarketSubstrates(marketId_);
        for (uint256 i; i < substrates.length; ++i) {
            if (spotSubstrateType(substrates[i]) != TYPE_SPOT_BALANCE_CAP) continue;
            (uint64 index, uint128 cap) = decodeSpotBalanceCap(substrates[i]);
            if (index != tokenIndex_) continue;
            if (set_) revert HyperCoreSpotSubstrateDuplicate(substrates[i]);
            (set_, capUsd6_) = (true, cap);
        }
    }
}

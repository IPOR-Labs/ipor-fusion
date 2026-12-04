// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title HyperlendSubstrateLib
/// @notice Encoding, recognition and effective-cap helpers for Hyperlend market substrates.
/// @dev Substrate word layout (bytes32):
///      - Asset:  plain address word, bits 255..160 are zero, bits 159..0 hold the asset address.
///      - MaxLtv: tag 0x01 in bits 255..248, zeros in bits 247..64, cap in WAD in bits 63..0.
///      The type tag is always compared as `uint8`, never cast to an enum, so a foreign word can never panic.
///      All functions are `internal` (inlined into the caller, no linked library).
library HyperlendSubstrateLib {
    /// @notice Type tag of an Asset substrate (a plain address word has tag 0x00).
    uint8 internal constant ASSET_SUBSTRATE_TYPE = 0x00;

    /// @notice Type tag of a MaxLtv substrate.
    uint8 internal constant MAX_LTV_SUBSTRATE_TYPE = 0x01;

    /// @notice 1.0 in WAD, the upper bound of a MaxLtv value.
    uint256 internal constant WAD = 1e18;

    uint256 private constant _TAG_SHIFT = 248;
    uint256 private constant _ADDRESS_BITS = 160;
    uint256 private constant _VALUE_BITS = 64;
    uint256 private constant _VALUE_MASK = type(uint64).max;

    /// @notice A MaxLtv value passed to `encodeMaxLtv` is above 1e18.
    /// @param value Rejected value.
    error HyperlendMaxLtvOutOfRange(uint256 value);

    /// @notice A MaxLtv word carries non-zero reserved bits 247..64.
    /// @param substrate The malformed word.
    error HyperlendInvalidMaxLtvSubstrate(bytes32 substrate);

    /// @notice Encodes a MaxLtv substrate.
    /// @param maxLtv_ Cap in WAD, 0..1e18 (0 is allowed).
    /// @return Canonical MaxLtv word.
    function encodeMaxLtv(uint256 maxLtv_) internal pure returns (bytes32) {
        if (maxLtv_ > WAD) {
            revert HyperlendMaxLtvOutOfRange(maxLtv_);
        }
        return bytes32((uint256(MAX_LTV_SUBSTRATE_TYPE) << _TAG_SHIFT) | maxLtv_);
    }

    /// @notice Encodes an Asset substrate.
    /// @param asset_ Asset address.
    /// @return Plain address word.
    function encodeAsset(address asset_) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(asset_)));
    }

    /// @notice Returns the raw type tag (bits 255..248) of a substrate word.
    /// @param substrate_ Substrate word.
    /// @return Type tag as `uint8` (never cast to an enum).
    function substrateType(bytes32 substrate_) internal pure returns (uint8) {
        return uint8(uint256(substrate_) >> _TAG_SHIFT);
    }

    /// @notice True if the word is an Asset substrate: non-zero, bits 255..160 all zero.
    /// @dev The zero word and a tag-0x00 word with dirty bits 247..160 are not assets.
    /// @param substrate_ Substrate word.
    /// @return True if the word is a valid Asset substrate.
    function isAssetSubstrate(bytes32 substrate_) internal pure returns (bool) {
        return substrate_ != bytes32(0) && (uint256(substrate_) >> _ADDRESS_BITS) == 0;
    }

    /// @notice True if the word carries the MaxLtv tag 0x01 (reserved bits are NOT checked here).
    /// @dev Use `isCanonicalMaxLtvSubstrate` to also check the reserved bits.
    /// @param substrate_ Substrate word.
    /// @return True if the type tag is `MAX_LTV_SUBSTRATE_TYPE`.
    function isMaxLtvSubstrate(bytes32 substrate_) internal pure returns (bool) {
        return substrateType(substrate_) == MAX_LTV_SUBSTRATE_TYPE;
    }

    /// @notice True if the word is a MaxLtv substrate whose reserved bits 247..64 are zero.
    /// @param substrate_ Substrate word.
    /// @return True if the word is a canonical MaxLtv substrate.
    function isCanonicalMaxLtvSubstrate(bytes32 substrate_) internal pure returns (bool) {
        return
            isMaxLtvSubstrate(substrate_) &&
            ((uint256(substrate_) & ~(uint256(0xff) << _TAG_SHIFT)) >> _VALUE_BITS) == 0;
    }

    /// @notice Reads the asset address of a word. Caller must check `isAssetSubstrate` first.
    /// @param substrate_ Asset substrate word.
    /// @return Asset address (bits 159..0).
    function substrateToAsset(bytes32 substrate_) internal pure returns (address) {
        return address(uint160(uint256(substrate_)));
    }

    /// @notice Reads the cap (bits 63..0) of a word. Caller must check `isMaxLtvSubstrate` first.
    /// @dev The value is not clipped to 1e18 here.
    /// @param substrate_ MaxLtv substrate word.
    /// @return Cap in WAD as stored in the word.
    function substrateToMaxLtv(bytes32 substrate_) internal pure returns (uint256) {
        return uint256(substrate_) & _VALUE_MASK;
    }

    /// @notice Effective LTV cap: `min(globalMaxLtv_, lowest MaxLtv substrate)`.
    /// @dev No MaxLtv word means `globalMaxLtv_`. Values above `globalMaxLtv_` are clipped. Words with other tags
    ///      (assets, zero word, unknown tags) are skipped.
    /// @param substrates_ Market substrates loaded once by the caller.
    /// @param globalMaxLtv_ Global limit (fuse constructor immutable).
    /// @return effective Effective cap in WAD.
    function getEffectiveMaxLtv(
        bytes32[] memory substrates_,
        uint256 globalMaxLtv_
    ) internal pure returns (uint256 effective) {
        effective = globalMaxLtv_;
        uint256 length = substrates_.length;
        bytes32 word;
        uint256 value;
        for (uint256 i; i < length; ++i) {
            word = substrates_[i];
            if (!isMaxLtvSubstrate(word)) {
                continue;
            }
            if (!isCanonicalMaxLtvSubstrate(word)) {
                revert HyperlendInvalidMaxLtvSubstrate(word);
            }
            value = substrateToMaxLtv(word);
            if (value < effective) {
                effective = value;
            }
        }
    }
}

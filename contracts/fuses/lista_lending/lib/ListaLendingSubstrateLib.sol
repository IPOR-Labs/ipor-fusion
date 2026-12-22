// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {PlasmaVaultConfigLib} from "../../../libraries/PlasmaVaultConfigLib.sol";

/// @title ListaLendingSubstrateLib
/// @notice Single source of the substrate rules of the Lista Lending market (IporFusionMarkets.LISTA_LENDING).
/// @dev A market substrate is a `bytes32` word of one of three kinds, decided only by this library:
///      - collateral word: `[0x01 (bits 255..248) | zeros (bits 247..160) | token address (bits 159..0)]`.
///        It approves the token as collateral in every granted market whose `collateralToken` equals it.
///      - provider word: `[0x02 (bits 255..248) | zeros (bits 247..160) | provider address (bits 159..0)]`.
///        It approves the provider contract as a counterparty of the collateral path.
///      - market word: any other word, i.e. the raw Lista market `Id`, `keccak256(abi.encode(MarketParams))`.
///      A word with type byte `0x01` or `0x02` and zero bits 247..160 is ALWAYS a collateral or provider
///      word and is never accepted as a market `Id`. Every other word, including type bytes `0x00`, `0x03`
///      and `0xff` or dirty bits 247..160, is a market `Id`. A real keccak256 `Id` matches a typed pattern
///      with probability about 2^-95, and markets are created only by the Lista operator.
library ListaLendingSubstrateLib {
    /// @notice Type byte of a collateral word (bits 255..248)
    uint256 internal constant COLLATERAL_TYPE = 0x01;

    /// @notice Type byte of a provider word (bits 255..248)
    uint256 internal constant PROVIDER_TYPE = 0x02;

    /// @dev Bits 255..160, i.e. the type byte and the zero padding above the address
    uint256 private constant _PREFIX_SHIFT = 160;

    /// @notice Thrown when a word that is not a collateral word is decoded as one
    /// @param word The offending word
    error ListaLendingSubstrateLibNotCollateralWord(bytes32 word);

    /// @notice Thrown when a word that is not a provider word is decoded as one
    /// @param word The offending word
    error ListaLendingSubstrateLibNotProviderWord(bytes32 word);

    /// @notice Encodes a collateral token into a collateral word
    /// @param token_ The collateral token address
    /// @return The collateral word `0x01 | zeros | token`
    function encodeCollateral(address token_) internal pure returns (bytes32) {
        return bytes32((COLLATERAL_TYPE << 248) | uint256(uint160(token_)));
    }

    /// @notice Encodes a provider address into a provider word
    /// @param provider_ The provider contract address
    /// @return The provider word `0x02 | zeros | provider`
    function encodeProvider(address provider_) internal pure returns (bytes32) {
        return bytes32((PROVIDER_TYPE << 248) | uint256(uint160(provider_)));
    }

    /// @notice Checks whether a word is a collateral word
    /// @param word_ The substrate word
    /// @return True when bits 255..248 equal 0x01 and bits 247..160 are zero
    function isCollateralWord(bytes32 word_) internal pure returns (bool) {
        return (uint256(word_) >> _PREFIX_SHIFT) == (COLLATERAL_TYPE << 88);
    }

    /// @notice Checks whether a word is a provider word
    /// @param word_ The substrate word
    /// @return True when bits 255..248 equal 0x02 and bits 247..160 are zero
    function isProviderWord(bytes32 word_) internal pure returns (bool) {
        return (uint256(word_) >> _PREFIX_SHIFT) == (PROVIDER_TYPE << 88);
    }

    /// @notice Checks whether a word is a market word (neither a collateral nor a provider word)
    /// @param word_ The substrate word
    /// @return True when the word is to be read as a raw Lista market `Id`
    function isMarketWord(bytes32 word_) internal pure returns (bool) {
        return !isCollateralWord(word_) && !isProviderWord(word_);
    }

    /// @notice Decodes the token address of a collateral word
    /// @param word_ The collateral word
    /// @return The collateral token address
    function decodeCollateral(bytes32 word_) internal pure returns (address) {
        if (!isCollateralWord(word_)) {
            revert ListaLendingSubstrateLibNotCollateralWord(word_);
        }
        return address(uint160(uint256(word_)));
    }

    /// @notice Decodes the provider address of a provider word
    /// @param word_ The provider word
    /// @return The provider address
    function decodeProvider(bytes32 word_) internal pure returns (address) {
        if (!isProviderWord(word_)) {
            revert ListaLendingSubstrateLibNotProviderWord(word_);
        }
        return address(uint160(uint256(word_)));
    }

    /// @notice Checks that a word is granted for the market and is a market `Id`
    /// @param marketId_ The Plasma Vault market id (LISTA_LENDING)
    /// @param id_ The Lista market `Id`
    /// @return True when `id_` is a market word and is granted
    function isMarketGranted(uint256 marketId_, bytes32 id_) internal view returns (bool) {
        return isMarketWord(id_) && PlasmaVaultConfigLib.isMarketSubstrateGranted(marketId_, id_);
    }

    /// @notice Checks that the collateral word of a token is granted for the market
    /// @param marketId_ The Plasma Vault market id (LISTA_LENDING)
    /// @param token_ The collateral token
    /// @return True when `encodeCollateral(token_)` is granted
    function isCollateralGranted(uint256 marketId_, address token_) internal view returns (bool) {
        return PlasmaVaultConfigLib.isMarketSubstrateGranted(marketId_, encodeCollateral(token_));
    }

    /// @notice Checks that the provider word of a provider is granted for the market
    /// @param marketId_ The Plasma Vault market id (LISTA_LENDING)
    /// @param provider_ The provider address
    /// @return True when `encodeProvider(provider_)` is granted
    function isProviderGranted(uint256 marketId_, address provider_) internal view returns (bool) {
        return PlasmaVaultConfigLib.isMarketSubstrateGranted(marketId_, encodeProvider(provider_));
    }
}

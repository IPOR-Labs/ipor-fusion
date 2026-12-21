// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title ValdoraEthereumAddresses
/// @notice Ethereum mainnet (chain id 1) addresses and the pinned fork block used by the Valdora 6 and 6 decimals fork
///         suite. All values were read on chain at the pinned block.
library ValdoraEthereumAddresses {
    /// @notice Chain id of Ethereum mainnet.
    uint256 internal constant CHAIN_ID = 1;

    /// @notice Pinned fork block of the Ethereum suite. At this block the last AUM update of the Meridian vault is
    ///         183396 seconds old, so the cooldown of 86400 seconds has passed and a first AUM update needs no
    ///         time shift. No other suite uses this block.
    uint256 internal constant BLOCK = 26_649_800;

    /// @notice Valdora vault "Meridian Gold & FX" (ERC-1967 proxy, share token with 6 decimals, USDC).
    address internal constant VALDORA_VAULT = 0x37cEEF7548335a81e5c8B79471d324166E3fDA60;

    /// @notice Valdora vault implementation behind the proxy at the pinned block (same source as on BNB Chain).
    address internal constant VALDORA_IMPLEMENTATION = 0xE1614E50A55A39642F46abae18489DAA3FB61ebF;

    /// @notice Admin of the Valdora vault (Safe 2 of 3, no timelock).
    address internal constant VALDORA_ADMIN = 0x20A5e3134578AE1C1dD1572424B609BC714dbfad;

    /// @notice Holder of the redeem manager role (a plain account).
    address internal constant VALDORA_REDEEM_MANAGER = 0x963a471Ba997a04B48bCe69E4A400E15Ffd8c628;

    /// @notice Holder of the aum updater role besides the admin Safe (the same plain account as the redeem manager).
    address internal constant VALDORA_AUM_UPDATER = 0x963a471Ba997a04B48bCe69E4A400E15Ffd8c628;

    /// @notice Funds manager of the Meridian vault: every deposit is forwarded to this account.
    address internal constant VALDORA_FUNDS_MANAGER = 0xD472E2b7a378708985e2eA2Bd00e09833D56871C;

    /// @notice USDC on Ethereum mainnet (6 decimals), the asset of the Meridian vault.
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;

    /// @notice Chainlink USDC / USD feed (8 decimals).
    address internal constant USDC_FEED = 0x8fFfFfd4AfB6115b954Bd326cbe7B4BA576818f6;
}

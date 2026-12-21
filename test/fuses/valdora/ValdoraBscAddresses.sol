// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title ValdoraBscAddresses
/// @notice BNB Chain (chain id 56) addresses and the pinned fork block base used by the Valdora fork tests. All
///         values were read on chain at the pinned block base.
library ValdoraBscAddresses {
    /// @notice Chain id of BNB Chain.
    uint256 internal constant CHAIN_ID = 56;

    /// @notice Pinned block base of the Valdora BNB fork suites; every suite forks `BLOCK_BASE + offset` with its own
    ///         offset (see the offset table in `ValdoraForkTestBase`).
    /// @dev The Lista Lending suites read the base 137153672 (offsets 0-39) and the Venus suites 137008884 (offsets
    ///      40-59), so no Valdora suite shares a fork backend with them. This constant is deliberately independent of
    ///      the `BSC_FORK_BLOCK_BASE` environment variable those suites read.
    uint256 internal constant BLOCK_BASE = 139_868_000;

    /// @notice Valdora vault "AI Bottleneck Basket" (ERC-1967 proxy, share token with 18 decimals, USDT).
    address internal constant VALDORA_VAULT = 0xf437576C77212E5d3Dc98CE64749A2E815dB950F;

    /// @notice Valdora vault implementation behind the proxy at the pinned block (verified source, `Vault`).
    address internal constant VALDORA_IMPLEMENTATION = 0xbcCbf4D476e75Ed055f446D5fBBDb29f119f0312;

    /// @notice Admin of the Valdora vault (Safe 2 of 3, no timelock): pauses, upgrades, changes roles and limits.
    address internal constant VALDORA_ADMIN = 0x20A5e3134578AE1C1dD1572424B609BC714dbfad;

    /// @notice Holder of the redeem manager role and of the aum updater role (a plain account).
    address internal constant VALDORA_REDEEM_MANAGER = 0x963a471Ba997a04B48bCe69E4A400E15Ffd8c628;

    /// @notice Holder of the aum updater role besides the admin Safe (the same plain account as the redeem manager).
    address internal constant VALDORA_AUM_UPDATER = 0x963a471Ba997a04B48bCe69E4A400E15Ffd8c628;

    /// @notice Funds manager of the vault: every deposit is forwarded to this plain account.
    address internal constant VALDORA_FUNDS_MANAGER = 0x0e53496d559D34DdEa89Aad5E97db53A6af7156E;

    /// @notice USDT on BNB Chain (BEP-20, 18 decimals), the asset of the Valdora vault.
    address internal constant USDT = 0x55d398326f99059fF775485246999027B3197955;

    /// @notice Chainlink USDT / USD feed (8 decimals).
    address internal constant USDT_FEED = 0xB97Ad0E74fa7d920791E90258A6E2085088b4320;

    /// @notice USD1 on BNB Chain (18 decimals), the underlying of the vault whose asset differs from the Valdora one.
    address internal constant USD1 = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d;

    /// @notice Chainlink USD1 / USD feed (8 decimals).
    address internal constant USD1_FEED = 0xaD8b4e59A7f25B68945fAf0f3a3EAF027832FFB0;
}

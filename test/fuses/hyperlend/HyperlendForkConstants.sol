// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title HyperlendForkConstants
/// @notice Addresses and fork block of the Hyperlend deployment on HyperEVM (chain 999) used by the fork suites
/// @dev IL-9776. Pool, data provider and oracle were read from the PoolAddressesProvider at BASE_FORK_BLOCK.
library HyperlendForkConstants {
    /// @dev Block the fork suites are pinned to; each suite adds its own offset to avoid sharing a fork backend
    uint256 internal constant BASE_FORK_BLOCK = 52_367_159;

    /// @dev Hyperlend PoolAddressesProvider (Aave V3 fork)
    address internal constant POOL_ADDRESSES_PROVIDER = 0x72c98246a98bFe64022a3190e7710E157497170C;

    /// @dev provider.getPool() at BASE_FORK_BLOCK
    address internal constant POOL = 0x00A89d7a5A02160f20150EbEA7a2b5E4879A1A8b;

    /// @dev provider.getPoolDataProvider() at BASE_FORK_BLOCK
    address internal constant POOL_DATA_PROVIDER = 0x4f4d4cA1e0a8A21FE0B460613bEbe917f2eb4326;

    /// @dev provider.getPriceOracle() at BASE_FORK_BLOCK (Aave-style oracle reading the RedStone feeds below)
    address internal constant HYPERLEND_ORACLE = 0xC9Fb4fbE842d57EAc1dF3e641a281827493A630e;

    /// @dev Wrapped HYPE (18 decimals)
    address internal constant WHYPE = 0x5555555555555555555555555555555555555555;

    /// @dev Native USDC on HyperEVM (6 decimals)
    address internal constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;

    /// @dev RedStone HYPE/USD feed (8 decimals), the Hyperlend oracle source of WHYPE
    address internal constant REDSTONE_HYPE_FEED = 0xb60224122830FD6cF5119f548477a190310D2c94;

    /// @dev RedStone USDC/USD feed (8 decimals), the Hyperlend oracle source of USDC
    address internal constant REDSTONE_USDC_FEED = 0xEdC6287D3D41b322AF600317628D7E226DD3add4;
}

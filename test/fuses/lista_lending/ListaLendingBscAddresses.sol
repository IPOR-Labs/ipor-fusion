// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title ListaLendingBscAddresses
/// @notice BNB Chain (chain id 56) addresses, market ids and the pinned fork block base used by the Lista Lending
///         (Moolah) fork tests of IL-9834. All values were read on chain at the pinned block base.
library ListaLendingBscAddresses {
    /// @notice Pinned block base of the Lista Lending fork tests (head - 100 when the task was done, 2026-12-03).
    /// @dev Every fork test contract uses `vm.envOr("BSC_FORK_BLOCK_BASE", BLOCK_BASE) + offset`, where the offset is
    ///      unique per test contract (offsets 0-39 belong to Lista Lending, see the fork test base). The same
    ///      variable is read by the Venus suites (IL-9833), which pin the base 137008884 and use offsets 40-59. The two
    ///      families never fork the same block as long as this value is either equal to 137008884 or more than 60
    ///      blocks away from it. Keep that rule when re-pinning.
    uint256 internal constant BLOCK_BASE = 137153672;

    /// @notice Lista Lending core (Moolah), a Morpho Blue fork.
    address internal constant MOOLAH = 0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C;

    // tokens
    address internal constant USD1 = 0x8d0D000Ee44948FC98c9B98A4FA4921476f08B0d;
    address internal constant BTCB = 0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c;
    address internal constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    address internal constant SLISBNB = 0xB0b84D294e0C75A6abe60171b70edEb2EFd14A1B;
    address internal constant XAUT = 0x21cAef8A43163Eea865baeE23b9C2E327696A3bf;
    address internal constant USDT = 0x55d398326f99059fF775485246999027B3197955;

    // price feeds (all 8 decimals, USD)
    address internal constant USD1_FEED = 0xaD8b4e59A7f25B68945fAf0f3a3EAF027832FFB0; // Chainlink USD1 / USD
    address internal constant BTC_FEED = 0x264990fbd0A4796A3E3d8E37C4d5F87a3aCa5Ebf; // Chainlink BTC / USD
    address internal constant BNB_FEED = 0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE; // Chainlink BNB / USD
    address internal constant SLISBNB_FEED = 0x125BCeA7Ae8fF45083e513fAF4913a14bC1Dc1a3; // Lista slisBNB price feed
    address internal constant XAU_FEED = 0x86896fEB19D8A607c3b11f2aF50A0f239Bd71CD0; // Chainlink XAU / USD

    /// @notice Oracle of the BTCB, XAUt and BNB markets (Lista ResilientOracle, `peek(asset)`, 8 decimals).
    address internal constant LISTA_RESILIENT_ORACLE = 0xf3afD82A4071f272F403dC176916141f44E6c750;

    // market ids
    /// @dev BTCB collateral, USD1 loan, plain (no provider, no broker).
    bytes32 internal constant ID_BTCB_USD1 = 0xd9c00925089bfdfa28fd1e9ee734da1461d0b1b9bed9647f6e7ec5acb9d20fc6;
    /// @dev XAUt collateral, USD1 loan, plain (no provider, no broker).
    bytes32 internal constant ID_XAUT_USD1 = 0x047b6180cb0027db078ecb51752b0a63a997ad31b79792b4c7365f746372a832;
    /// @dev slisBNB collateral, WBNB loan, collateral provider, no broker.
    bytes32 internal constant ID_SLISBNB_WBNB = 0x2bb68bc7f70186f3d4f16db6a19986df6c6cdea3e589c1ae3d30b56b0632c5ec;
    /// @dev slisBNB collateral, WBNB loan, with a broker (borrow and repay only through the broker).
    bytes32 internal constant ID_SLISBNB_WBNB_BROKER =
        0x226935103b730aefad53849e4cf7d92f30083cc417222f395478dabdd9ff3cac;
    /// @dev WBNB collateral (native BNB through BNBProvider), USD1 loan.
    bytes32 internal constant ID_BNB_USD1 = 0x699b2f053a8d301e47fdde812abaf36268b74d6f8e6b8e2d3164954b5ba8e3e5;

    // Moolah roles
    address internal constant MANAGER_SAFE = 0x8d388136d578dCD791D081c6042284CED6d9B0c6; // 3 of 6, no timelock
    address internal constant PAUSER_SAFE = 0xEEfebb1546d88EA0909435DF6f615084DD3c5Bd8; // 1 of 15

    // collateral providers (read with `providers(id, token)` at BLOCK_BASE)
    address internal constant SLISBNB_PROVIDER = 0x33f7A980a246f9B8FEA2254E3065576E127D4D5f;
    address internal constant BNB_PROVIDER = 0x367384C54756a25340c63057D87eA22d47Fd5701;
}

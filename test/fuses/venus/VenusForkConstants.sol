// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title VenusForkConstants
/// @notice Addresses of the Venus core pool on BNB Chain (chain id 56) and of the tokens and Chainlink feeds used by
///         the IL-9833 fork suites.
/// @dev `BASE_FORK_BLOCK` is the pinned research block. The fork block of a suite is this block plus the offset of the
///      suite, unless the base block is overridden for the run (see `VenusForkTestBase`).
library VenusForkConstants {
    /// @dev Block of the Venus research (the figures of the ticket brief come from it)
    uint256 internal constant BASE_FORK_BLOCK = 137_008_884;

    /// @dev Venus core pool comptroller (Diamond proxy)
    address internal constant COMPTROLLER = 0xfD36E2c2a6789Db23113685031d7F16329158384;

    /// @dev vUSDT, core pool
    address internal constant V_USDT = 0xfD5840Cd36d94D7229439859C0112a4185BC0255;
    /// @dev vUSDC, core pool
    address internal constant V_USDC = 0xecA88125a5ADbe82614ffC12D0DB554E2e2867C8;
    /// @dev vBTC (BTCB), core pool
    address internal constant V_BTC = 0x882C173bC7Ff3b7786CA16dfeD3DFFfb9Ee7847B;
    /// @dev vWBNB, core pool
    address internal constant V_WBNB = 0x6bCa74586218dB34cdB402295796b79663d816e9;
    /// @dev vBNB, core pool; native BNB market, has no `underlying()` and must never be granted as a substrate
    address internal constant V_BNB = 0xA07c5b74C9B40447a954e1466938b865b6BBea36;
    /// @dev vETH, core pool; a listed vToken that is NOT among the default substrates of the test vault
    address internal constant V_ETH = 0xf508fCD89b8bd15579dc79A6827cB4686A3592c8;

    /// @dev Binance-Peg USDT (18 decimals on BNB Chain)
    address internal constant USDT = 0x55d398326f99059fF775485246999027B3197955;
    /// @dev Binance-Peg USDC (18 decimals on BNB Chain)
    address internal constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    /// @dev BTCB
    address internal constant BTCB = 0x7130d2A12B9BCbFAe4f2634d864A1Ee1Ce3Ead9c;
    /// @dev WBNB
    address internal constant WBNB = 0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c;
    /// @dev Binance-Peg ETH
    address internal constant ETH = 0x2170Ed0880ac9A755fd29B2688956BD959F933F8;

    /// @dev Chainlink USDT / USD feed
    address internal constant CL_USDT = 0xB97Ad0E74fa7d920791E90258A6E2085088b4320;
    /// @dev Chainlink USDC / USD feed
    address internal constant CL_USDC = 0x51597f405303C4377E36123cBc172b13269EA163;
    /// @dev Chainlink BNB / USD feed (prices WBNB)
    address internal constant CL_BNB = 0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE;
    /// @dev Chainlink BTC / USD feed (prices BTCB)
    address internal constant CL_BTC = 0x264990fbd0A4796A3E3d8E37C4d5F87a3aCa5Ebf;
}

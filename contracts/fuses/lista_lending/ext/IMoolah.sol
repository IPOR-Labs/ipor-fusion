// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

/// @title IMoolah
/// @notice Subset of the Lista Lending core (Moolah, a Morpho Blue fork on BNB Chain) that Lista adds on top of the
///         Morpho Blue ABI and that the IPOR Fusion Lista Lending fuses use.
/// @dev The Morpho Blue functions (supply, withdraw, borrow, repay, supplyCollateral, withdrawCollateral, flashLoan,
///      position, market, idToMarketParams, ...) are NOT redeclared here: use `IMorpho` from the morpho-blue dependency.
///      Moolah has no batched raw storage reader, so positions are read through the public getters. Events are
///      intentionally omitted.
interface IMoolah {
    /// @notice Collateral provider registered for a collateral token of a market.
    /// @dev When non-zero, collateral of that token is supplied and withdrawn through the provider, not directly.
    /// @param id Market id.
    /// @param token Collateral token.
    /// @return Address of the provider, zero when the collateral is handled directly by Moolah.
    function providers(Id id, address token) external view returns (address);

    /// @notice Liquidation broker registered for a market.
    /// @param id Market id.
    /// @return Address of the broker, zero when none is set.
    function brokers(Id id) external view returns (address);
}

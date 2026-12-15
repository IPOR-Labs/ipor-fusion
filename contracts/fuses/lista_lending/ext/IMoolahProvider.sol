// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {MarketParams} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

/// @title IMoolahProvider
/// @notice Collateral provider of the Lista Lending core (Moolah), for example the slisBNB provider.
/// @dev A provider wraps collateral handling of one token: it pulls the token from the caller, supplies it to
///      Moolah on behalf of `onBehalf` and returns it to `receiver` on withdrawal. Events are intentionally omitted.
interface IMoolahProvider {
    /// @notice Supplies collateral to a Moolah market through the provider.
    /// @param marketParams The market parameters.
    /// @param assets Amount of collateral token, pulled from the caller (needs prior allowance).
    /// @param onBehalf Account whose Moolah collateral position is credited.
    /// @param data Extra data passed to the provider, empty for the Fusion fuses.
    function supplyCollateral(
        MarketParams memory marketParams,
        uint256 assets,
        address onBehalf,
        bytes calldata data
    ) external;

    /// @notice Withdraws collateral from a Moolah market through the provider.
    /// @param marketParams The market parameters.
    /// @param assets Amount of collateral token to withdraw.
    /// @param onBehalf Account whose Moolah collateral position is debited.
    /// @param receiver Receiver of the collateral token.
    function withdrawCollateral(
        MarketParams memory marketParams,
        uint256 assets,
        address onBehalf,
        address receiver
    ) external;

    /// @notice Collateral token handled by the provider.
    /// @return Address of the token.
    function TOKEN() external view returns (address);
}

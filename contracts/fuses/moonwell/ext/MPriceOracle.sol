// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

/// @notice Price oracle of a Compound V2 style venue (Moonwell, Venus), as returned by the comptroller's `oracle()`
interface MPriceOracle {
    /// @notice Price of the underlying of `mToken` in USD, scaled by 1e(36 - underlying decimals)
    function getUnderlyingPrice(address mToken) external view returns (uint256);
}

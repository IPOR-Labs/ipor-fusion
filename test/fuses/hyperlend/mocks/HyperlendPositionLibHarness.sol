// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {PlasmaVaultConfigLib} from "../../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "../../../../contracts/libraries/PlasmaVaultLib.sol";
import {HyperlendPositionLib} from "../../../../contracts/fuses/hyperlend/lib/HyperlendPositionLib.sol";

/// @title HyperlendPositionLibHarness
/// @notice Stands in for a Plasma Vault running a Hyperlend fuse by delegatecall.
/// @dev Market substrates and the price oracle middleware live in the harness's own storage at the Plasma Vault
///      storage slots (written through `PlasmaVaultConfigLib` and `PlasmaVaultLib`), and the library reads the
///      position for `address(this)`, exactly as a fuse sees it under delegatecall.
contract HyperlendPositionLibHarness {
    /// @notice Replaces the substrate list of `marketId_` (same semantics as the vault: the whole list is replaced).
    function grantMarketSubstrates(uint256 marketId_, bytes32[] calldata substrates_) external {
        PlasmaVaultConfigLib.grantMarketSubstrates(marketId_, substrates_);
    }

    /// @notice Sets the price oracle middleware of the vault.
    function setPriceOracleMiddleware(address priceOracleMiddleware_) external {
        PlasmaVaultLib.setPriceOracleMiddleware(priceOracleMiddleware_);
    }

    /// @notice Calls `HyperlendPositionLib.getPositionUsd` in the context of this harness.
    function getPositionUsd(
        uint256 marketId_,
        address poolAddressesProvider_
    ) external view returns (uint256 collateralUsd, uint256 freeSupplyUsd, uint256 debtUsd) {
        return HyperlendPositionLib.getPositionUsd(marketId_, poolAddressesProvider_);
    }

    /// @notice Calls `HyperlendPositionLib.checkLtvCap` in the context of this harness.
    function checkLtvCap(uint256 marketId_, address poolAddressesProvider_, uint256 globalMaxLtv_) external view {
        HyperlendPositionLib.checkLtvCap(marketId_, poolAddressesProvider_, globalMaxLtv_);
    }
}

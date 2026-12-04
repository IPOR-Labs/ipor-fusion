// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {PlasmaVaultConfigLib} from "../../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {
    HyperlendSupplyFuse,
    HyperlendSupplyFuseExitData
} from "../../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";

/// @title HyperlendSupplyFuseHarness
/// @notice Runs `HyperlendSupplyFuse` as a standalone contract and exposes the value returned by the internal `_exit`.
/// @dev The Plasma Vault discards the return value of `instantWithdraw`, so the returned amount can only be observed
///      through this wrapper. Market substrates live in the harness's own storage (same slots as in a Plasma Vault).
contract HyperlendSupplyFuseHarness is HyperlendSupplyFuse {
    constructor(
        uint256 marketId_,
        address poolAddressesProvider_,
        uint256 maxLtv_
    ) HyperlendSupplyFuse(marketId_, poolAddressesProvider_, maxLtv_) {}

    /// @notice Replaces the substrate list of the market (same semantics as the vault: the whole list is replaced)
    function grantMarketSubstrates(bytes32[] calldata substrates_) external {
        PlasmaVaultConfigLib.grantMarketSubstrates(MARKET_ID, substrates_);
    }

    /// @notice Runs the instant withdraw path of `_exit` and returns its result
    function exitInstant(address asset_, uint256 amount_) external returns (address asset, uint256 amount) {
        return _exit(HyperlendSupplyFuseExitData(asset_, amount_), true);
    }
}

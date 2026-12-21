// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ValdoraBalanceFuse} from "contracts/fuses/valdora/ValdoraBalanceFuse.sol";
import {ValdoraExecutorStorageLib} from "contracts/fuses/valdora/lib/ValdoraExecutorStorageLib.sol";
import {ValdoraPendingRequestsStorageLib} from "contracts/fuses/valdora/lib/ValdoraPendingRequestsStorageLib.sol";
import {PlasmaVaultConfigLib} from "contracts/libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "contracts/libraries/PlasmaVaultLib.sol";

/// @title ValdoraBalanceFuseHarness
/// @notice Inherits the balance fuse and writes the storage it reads; address(this) plays the PlasmaVault
contract ValdoraBalanceFuseHarness is ValdoraBalanceFuse {
    constructor(uint256 marketId_) ValdoraBalanceFuse(marketId_) {}

    /// @notice Replaces the substrates of the market with the given Valdora vaults
    function setSubstrateVaults(address[] memory vaults_) external {
        bytes32[] memory substrates = new bytes32[](vaults_.length);
        for (uint256 i; i < vaults_.length; ++i) {
            substrates[i] = PlasmaVaultConfigLib.addressToBytes32(vaults_[i]);
        }
        PlasmaVaultConfigLib.grantMarketSubstrates(MARKET_ID, substrates);
    }

    function createExecutor() external returns (address) {
        return ValdoraExecutorStorageLib.getOrCreateExecutor(address(this));
    }

    function setPriceOracle(address oracle_) external {
        PlasmaVaultLib.setPriceOracleMiddleware(oracle_);
    }

    function addRequest(address valdoraVault_, uint64 requestId_) external {
        ValdoraPendingRequestsStorageLib.add(valdoraVault_, requestId_);
    }
}

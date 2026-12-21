// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IFuseCommon} from "../IFuseCommon.sol";
import {ValdoraExecutor} from "./ValdoraExecutor.sol";
import {ValdoraExecutorStorageLib} from "./lib/ValdoraExecutorStorageLib.sol";
import {ValdoraRequestLib} from "./lib/ValdoraRequestLib.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {Errors} from "../../libraries/errors/Errors.sol";

/// @notice Data structure for entering ValdoraClaimFuse
struct ValdoraClaimFuseEnterData {
    /// @dev Address of the Valdora vault whose asset is claimed from the executor (must be a granted substrate)
    address valdoraVault;
}

/// @title ValdoraClaimFuse
/// @notice Fuse that moves the redemption payout of a Valdora vault from the ValdoraExecutor to the PlasmaVault
/// @dev Executes in PlasmaVault storage context via delegatecall. MUST NOT contain storage variables.
///      The call first prunes the closed requests of the Valdora vault from the tracked list and then transfers the
///      whole balance of the Valdora vault asset held by the executor to the PlasmaVault. A zero balance does not
///      revert, so the call also serves as a prune-only call, for example after a rejected request.
/// @author IPOR Labs
contract ValdoraClaimFuse is IFuseCommon {
    /// @notice Emitted when the asset of a Valdora vault is claimed from the executor
    /// @param version Address of this fuse
    /// @param valdoraVault Address of the Valdora vault
    /// @param asset Address of the claimed asset
    /// @param amount Amount transferred to the PlasmaVault (zero when the executor held none)
    event ValdoraClaimFuseEnter(address version, address valdoraVault, address asset, uint256 amount);

    /// @notice Emitted when the executor is deployed or already exists
    /// @param version Address of this fuse
    /// @param executor Address of the ValdoraExecutor of the PlasmaVault
    event ValdoraClaimFuseExecutorCreated(address version, address executor);

    /// @notice Thrown when the Valdora vault is not a granted substrate of the market
    /// @param valdoraVault Address of the Valdora vault
    error ValdoraClaimFuseUnsupportedVault(address valdoraVault);

    /// @notice Thrown when the executor has not been created yet
    error ValdoraClaimFuseExecutorNotDeployed();

    /// @notice Address of this fuse
    address public immutable VERSION;
    /// @notice Market id whose substrates are the granted Valdora vault addresses
    uint256 public immutable MARKET_ID;

    /// @param marketId_ Market id of the Valdora market (must not be zero)
    constructor(uint256 marketId_) {
        if (marketId_ == 0) revert Errors.WrongValue();
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    /// @notice Claims the whole balance of the Valdora vault asset from the executor to the PlasmaVault
    /// @dev Reverts when a tracked request of this Valdora vault is neither open nor closed (see ValdoraRequestLib).
    /// @param data_ The Valdora vault to claim from
    function enter(ValdoraClaimFuseEnterData memory data_) external {
        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, data_.valdoraVault)) {
            revert ValdoraClaimFuseUnsupportedVault(data_.valdoraVault);
        }

        address executor = ValdoraExecutorStorageLib.getExecutor();
        if (executor == address(0)) {
            revert ValdoraClaimFuseExecutorNotDeployed();
        }

        ValdoraRequestLib.prune(data_.valdoraVault, executor);

        (address asset, uint256 amount) = ValdoraExecutor(executor).claim(data_.valdoraVault);

        emit ValdoraClaimFuseEnter(VERSION, data_.valdoraVault, asset, amount);
    }

    /// @notice Deploys the ValdoraExecutor of the PlasmaVault if it does not exist yet
    /// @dev Lets the executor address be known before the first deposit. When the executor already exists the call
    ///      only emits the event with the existing address.
    function deployExecutor() external {
        address executor = ValdoraExecutorStorageLib.getOrCreateExecutor(address(this));

        emit ValdoraClaimFuseExecutorCreated(VERSION, executor);
    }
}

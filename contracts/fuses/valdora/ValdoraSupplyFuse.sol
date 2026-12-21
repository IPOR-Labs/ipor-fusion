// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import {IFuseCommon} from "../IFuseCommon.sol";
import {IValdoraVault, ValdoraRedemptionRequest} from "./ext/IValdoraVault.sol";
import {ValdoraExecutor} from "./ValdoraExecutor.sol";
import {ValdoraExecutorStorageLib} from "./lib/ValdoraExecutorStorageLib.sol";
import {ValdoraPendingRequestsStorageLib} from "./lib/ValdoraPendingRequestsStorageLib.sol";
import {ValdoraRequestLib} from "./lib/ValdoraRequestLib.sol";
import {
    VALDORA_VAULT_TYPE_EXTERNALLY_MANAGED,
    VALDORA_REQUEST_STATUS_PENDING,
    VALDORA_REQUEST_STATUS_CANCELLED
} from "./lib/ValdoraConstants.sol";
import {IporMath} from "../../libraries/math/IporMath.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {Errors} from "../../libraries/errors/Errors.sol";

/// @notice Data for entering ValdoraSupplyFuse (deposit into a Valdora vault)
struct ValdoraSupplyFuseEnterData {
    /// @dev Valdora vault address, must be a granted substrate
    address valdoraVault;
    /// @dev Amount of the Valdora vault asset to deposit (asset decimals), capped at the PlasmaVault balance
    uint256 amount;
    /// @dev Minimum Valdora shares the executor must receive (slippage protection)
    uint256 minSharesOut;
}

/// @notice Data for exiting ValdoraSupplyFuse (creating a redemption request)
struct ValdoraSupplyFuseExitData {
    /// @dev Valdora vault address, must be a granted substrate
    address valdoraVault;
    /// @dev Amount of Valdora shares held by the executor to redeem, capped at the executor balance
    uint256 shares;
    /// @dev Minimum asset amount recorded by Valdora for the request (asset decimals)
    uint256 minAssetAmount;
}

/// @notice Data for cancelling a pending redemption request
struct ValdoraSupplyFuseCancelData {
    /// @dev Valdora vault address, must be a granted substrate
    address valdoraVault;
    /// @dev Id of a request tracked for this Valdora vault
    uint64 requestId;
}

/// @title ValdoraSupplyFuse
/// @notice Deposits the PlasmaVault asset into an externally managed Valdora vault, creates redemption requests and
///         cancels pending ones. The Valdora position is held by the ValdoraExecutor of the PlasmaVault.
/// @dev Executes in PlasmaVault storage context via delegatecall. MUST NOT contain storage variables.
///      Shares and requests belong to the executor; payouts are moved to the PlasmaVault by ValdoraClaimFuse.
/// @author IPOR Labs
contract ValdoraSupplyFuse is IFuseCommon {
    using SafeERC20 for IERC20;

    /// @notice Emitted after a deposit into a Valdora vault
    /// @param version Address of this fuse version
    /// @param valdoraVault Address of the Valdora vault
    /// @param asset Deposited asset
    /// @param amount Amount of the asset deposited
    /// @param sharesReceived Increase of the executor's share balance
    event ValdoraSupplyFuseEnter(
        address version,
        address valdoraVault,
        address asset,
        uint256 amount,
        uint256 sharesReceived
    );

    /// @notice Emitted after a redemption request is created
    /// @param version Address of this fuse version
    /// @param valdoraVault Address of the Valdora vault
    /// @param requestId Id of the created request
    /// @param shares Amount of shares sent to redemption
    /// @param assetAmount Asset amount recorded by Valdora for the request
    event ValdoraSupplyFuseExit(
        address version,
        address valdoraVault,
        uint64 requestId,
        uint256 shares,
        uint256 assetAmount
    );

    /// @notice Emitted after a pending redemption request is cancelled
    /// @param version Address of this fuse version
    /// @param valdoraVault Address of the Valdora vault
    /// @param requestId Id of the cancelled request
    event ValdoraSupplyFuseCancel(address version, address valdoraVault, uint64 requestId);

    /// @notice Thrown when the Valdora vault is not a granted substrate of the market
    /// @param valdoraVault Address of the Valdora vault
    error ValdoraSupplyFuseUnsupportedVault(address valdoraVault);

    /// @notice Thrown when the Valdora vault is not externally managed (vaultType != 1)
    /// @param valdoraVault Address of the Valdora vault
    /// @param vaultType Vault type reported by the Valdora vault
    error ValdoraSupplyFuseUnsupportedVaultType(address valdoraVault, uint8 vaultType);

    /// @notice Thrown when the executor received fewer shares than required
    /// @param received Shares received
    /// @param min Minimum required
    error ValdoraSupplyFuseInsufficientShares(uint256 received, uint256 min);

    /// @notice Thrown when the amount recorded for a request is below the required minimum
    /// @param recorded Asset amount recorded by Valdora
    /// @param min Minimum required
    error ValdoraSupplyFuseInsufficientAssetAmount(uint256 recorded, uint256 min);

    /// @notice Thrown when the executor does not exist yet
    error ValdoraSupplyFuseExecutorNotDeployed();

    /// @notice Thrown when the record of a created request is not a pending request of the executor for the requested
    ///         shares
    /// @param valdoraVault Address of the Valdora vault
    /// @param requestId Id returned by Valdora
    error ValdoraSupplyFuseInvalidRequest(address valdoraVault, uint64 requestId);

    /// @notice Thrown when the request id is not in the tracked list of the Valdora vault
    /// @param valdoraVault Address of the Valdora vault
    /// @param requestId Id of the request
    error ValdoraSupplyFuseRequestNotFound(address valdoraVault, uint64 requestId);

    /// @notice Thrown when the record of a request is not Cancelled after the cancel call
    /// @param valdoraVault Address of the Valdora vault
    /// @param requestId Id of the request
    /// @param status Status read back from the Valdora vault after the cancel call
    error ValdoraSupplyFuseCancelNotApplied(address valdoraVault, uint64 requestId, uint8 status);

    /// @notice Address of this fuse contract version
    address public immutable VERSION;

    /// @notice Market id whose substrates are the granted Valdora vault addresses
    uint256 public immutable MARKET_ID;

    /// @notice Initializes the fuse with the Valdora market id
    /// @param marketId_ Market id of the Valdora market (must not be zero)
    constructor(uint256 marketId_) {
        if (marketId_ == 0) {
            revert Errors.WrongValue();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    /// @notice Deposits the asset of a Valdora vault into it, the shares go to the executor
    /// @dev Returns without effect when `amount` is zero or the PlasmaVault holds none of the asset. The slippage guard
    ///      uses the measured increase of the executor's share balance, not the value returned by Valdora.
    /// @param data_ Valdora vault, amount and minimum shares
    function enter(ValdoraSupplyFuseEnterData memory data_) external {
        if (data_.amount == 0) {
            return;
        }

        _validateSubstrate(data_.valdoraVault);
        _validateVaultType(data_.valdoraVault);

        address asset = IValdoraVault(data_.valdoraVault).asset();
        uint256 finalAmount = IporMath.min(IERC20(asset).balanceOf(address(this)), data_.amount);
        if (finalAmount == 0) {
            return;
        }

        address executor = ValdoraExecutorStorageLib.getOrCreateExecutor(address(this));
        IERC20(asset).safeTransfer(executor, finalAmount);

        uint256 sharesReceived = ValdoraExecutor(executor).deposit(data_.valdoraVault, finalAmount);
        if (sharesReceived < data_.minSharesOut) {
            revert ValdoraSupplyFuseInsufficientShares(sharesReceived, data_.minSharesOut);
        }

        emit ValdoraSupplyFuseEnter(VERSION, data_.valdoraVault, asset, finalAmount, sharesReceived);
    }

    /// @notice Creates a redemption request for shares held by the executor
    /// @dev Prunes closed requests first. Returns without effect when `shares` or the executor balance is zero. The
    ///      created request is read back and must belong to the executor, be pending and cover exactly the requested
    ///      shares. Reverts when the Valdora vault already has the maximum number of tracked requests.
    /// @param data_ Valdora vault, shares and minimum recorded asset amount
    function exit(ValdoraSupplyFuseExitData memory data_) external {
        _validateSubstrate(data_.valdoraVault);

        address executor = _getExecutor();
        ValdoraRequestLib.prune(data_.valdoraVault, executor);

        if (data_.shares == 0) {
            return;
        }

        _validateVaultType(data_.valdoraVault);

        uint256 finalShares = IporMath.min(IERC20(data_.valdoraVault).balanceOf(executor), data_.shares);
        if (finalShares == 0) {
            return;
        }

        (uint64 requestId, ) = ValdoraExecutor(executor).requestRedeem(data_.valdoraVault, finalShares);

        ValdoraRedemptionRequest memory record = IValdoraVault(data_.valdoraVault).request(requestId);
        if (
            record.user != executor || record.status != VALDORA_REQUEST_STATUS_PENDING || record.shares != finalShares
        ) {
            revert ValdoraSupplyFuseInvalidRequest(data_.valdoraVault, requestId);
        }
        if (record.assetAmount < data_.minAssetAmount) {
            revert ValdoraSupplyFuseInsufficientAssetAmount(record.assetAmount, data_.minAssetAmount);
        }

        ValdoraPendingRequestsStorageLib.add(data_.valdoraVault, requestId);

        emit ValdoraSupplyFuseExit(VERSION, data_.valdoraVault, requestId, finalShares, record.assetAmount);
    }

    /// @notice Cancels a pending redemption request, Valdora mints the shares back to the executor
    /// @dev Prunes closed requests first, so a request that is no longer pending is reported as not found. After the
    ///      call the record is read back and must be Cancelled, otherwise the call reverts and the id stays tracked.
    /// @param data_ Valdora vault and request id
    function cancel(ValdoraSupplyFuseCancelData memory data_) external {
        _validateSubstrate(data_.valdoraVault);

        address executor = _getExecutor();
        ValdoraRequestLib.prune(data_.valdoraVault, executor);

        if (!ValdoraPendingRequestsStorageLib.contains(data_.valdoraVault, data_.requestId)) {
            revert ValdoraSupplyFuseRequestNotFound(data_.valdoraVault, data_.requestId);
        }

        ValdoraExecutor(executor).cancelRedeem(data_.valdoraVault, data_.requestId);

        uint8 status = IValdoraVault(data_.valdoraVault).request(data_.requestId).status;
        if (status != VALDORA_REQUEST_STATUS_CANCELLED) {
            revert ValdoraSupplyFuseCancelNotApplied(data_.valdoraVault, data_.requestId, status);
        }

        ValdoraPendingRequestsStorageLib.remove(data_.valdoraVault, data_.requestId);

        emit ValdoraSupplyFuseCancel(VERSION, data_.valdoraVault, data_.requestId);
    }

    function _getExecutor() private view returns (address executor) {
        executor = ValdoraExecutorStorageLib.getExecutor();
        if (executor == address(0)) {
            revert ValdoraSupplyFuseExecutorNotDeployed();
        }
    }

    function _validateSubstrate(address valdoraVault_) private view {
        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, valdoraVault_)) {
            revert ValdoraSupplyFuseUnsupportedVault(valdoraVault_);
        }
    }

    function _validateVaultType(address valdoraVault_) private view {
        uint8 vaultType = IValdoraVault(valdoraVault_).vaultType();
        if (vaultType != VALDORA_VAULT_TYPE_EXTERNALLY_MANAGED) {
            revert ValdoraSupplyFuseUnsupportedVaultType(valdoraVault_, vaultType);
        }
    }
}

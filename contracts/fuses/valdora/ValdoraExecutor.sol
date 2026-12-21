// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IValdoraVault} from "./ext/IValdoraVault.sol";

/// @title ValdoraExecutor
/// @notice Per-vault custody contract that holds the whole Valdora position of one PlasmaVault: the Valdora shares,
///         the pending redemption requests (the executor is their requester) and the redemption payouts.
/// @dev This contract is NOT a fuse, it is called directly (not via delegatecall) and only by its PlasmaVault.
///      It is minimal and immutable on purpose: every function takes only the Valdora vault address and reads the
///      asset from `asset()`, there is no generic call, no share transfer, no receive and no fallback.
///      Any token other than the asset of a Valdora vault sent to this contract cannot be recovered.
/// @author IPOR Labs
contract ValdoraExecutor {
    using SafeERC20 for IERC20;

    /// @notice The PlasmaVault that controls this executor and receives every claimed amount
    address public immutable PLASMA_VAULT;

    /// @notice Thrown when the caller is not the PlasmaVault of this executor
    error ValdoraExecutorUnauthorizedCaller(address caller);

    /// @notice Thrown when the PlasmaVault address passed to the constructor is zero
    error ValdoraExecutorInvalidPlasmaVaultAddress();

    /// @notice Restricts access to the PlasmaVault of this executor
    modifier onlyPlasmaVault() {
        if (msg.sender != PLASMA_VAULT) {
            revert ValdoraExecutorUnauthorizedCaller(msg.sender);
        }
        _;
    }

    /// @notice Initializes the executor with its PlasmaVault
    /// @param plasmaVault_ Address of the PlasmaVault (must not be address(0))
    constructor(address plasmaVault_) {
        if (plasmaVault_ == address(0)) {
            revert ValdoraExecutorInvalidPlasmaVaultAddress();
        }
        PLASMA_VAULT = plasmaVault_;
    }

    /// @notice Deposits the asset held by this executor into a Valdora vault
    /// @dev Approves exactly `amount_`, deposits, then resets the approval to zero. Returns the measured increase of
    ///      the executor's share balance, not the value returned by Valdora: on the first deposit into a Valdora
    ///      vault the minted amount is smaller than the reported one (minimum liquidity is minted to a dead address).
    /// @param valdoraVault_ Address of the Valdora vault
    /// @param amount_ Amount of the vault asset to deposit (in asset decimals)
    /// @return sharesReceived Increase of the executor's share balance
    function deposit(address valdoraVault_, uint256 amount_) external onlyPlasmaVault returns (uint256 sharesReceived) {
        IERC20 asset = IERC20(IValdoraVault(valdoraVault_).asset());
        uint256 sharesBefore = IERC20(valdoraVault_).balanceOf(address(this));

        asset.forceApprove(valdoraVault_, amount_);
        IValdoraVault(valdoraVault_).deposit(amount_);
        asset.forceApprove(valdoraVault_, 0);

        sharesReceived = IERC20(valdoraVault_).balanceOf(address(this)) - sharesBefore;
    }

    /// @notice Creates a redemption request in a Valdora vault for shares held by this executor
    /// @param valdoraVault_ Address of the Valdora vault
    /// @param shares_ Amount of shares to redeem
    /// @return requestId Id of the created request
    /// @return assetAmount Asset amount fixed for the request by the Valdora vault
    function requestRedeem(
        address valdoraVault_,
        uint256 shares_
    ) external onlyPlasmaVault returns (uint64 requestId, uint256 assetAmount) {
        (requestId, assetAmount) = IValdoraVault(valdoraVault_).requestRedeem(shares_);
    }

    /// @notice Cancels a pending redemption request of this executor; Valdora mints the shares back to the executor
    /// @param valdoraVault_ Address of the Valdora vault
    /// @param requestId_ Id of the request
    function cancelRedeem(address valdoraVault_, uint64 requestId_) external onlyPlasmaVault {
        IValdoraVault(valdoraVault_).cancelRedeem(requestId_);
    }

    /// @notice Transfers the executor's whole balance of the Valdora vault asset to the PlasmaVault
    /// @dev A zero balance makes no transfer and does not revert.
    /// @param valdoraVault_ Address of the Valdora vault whose asset is claimed
    /// @return asset Address of the claimed asset
    /// @return amount Amount transferred to the PlasmaVault
    function claim(address valdoraVault_) external onlyPlasmaVault returns (address asset, uint256 amount) {
        asset = IValdoraVault(valdoraVault_).asset();
        amount = IERC20(asset).balanceOf(address(this));
        if (amount > 0) {
            IERC20(asset).safeTransfer(PLASMA_VAULT, amount);
        }
    }
}

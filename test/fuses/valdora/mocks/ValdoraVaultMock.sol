// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IValdoraVault, ValdoraRedemptionRequest} from "contracts/fuses/valdora/ext/IValdoraVault.sol";

/// @title ValdoraVaultMock
/// @notice Test double of a Valdora vault: it is the share token (same decimals as the asset) and exposes the
///         interface of IValdoraVault. Test controls let a test drive branches the real vault cannot show.
contract ValdoraVaultMock is ERC20, IValdoraVault {
    /// @notice Shares minted less than reported on the first deposit in "first deposit" mode
    uint256 public constant FIRST_DEPOSIT_MINIMUM_LIQUIDITY = 1000;

    error ValdoraVaultMockAssetForSharesReverted();
    error ValdoraVaultMockNotRequestOwner(address caller, address owner);
    error ValdoraVaultMockRequestNotPending(uint64 requestId);

    address private immutable _ASSET;
    uint8 private immutable _DECIMALS;

    uint8 public override vaultType = 1;
    uint256 public rateAum = 1;
    uint256 public rateSupply = 1;
    uint64 public nextRequestId;

    bool public firstDepositMode;
    bool public leftoverApprovalMode;
    bool public instantPayoutMode;
    bool public cancelNoOpMode;
    bool public assetForSharesReverts;
    bool public returnedIdOverridden;
    uint64 public returnedIdOverride;
    bool public returnedAssetAmountOverridden;
    uint256 public returnedAssetAmountOverride;

    mapping(uint64 requestId => ValdoraRedemptionRequest record) private _requests;

    constructor(address asset_, uint8 decimals_) ERC20("Valdora Vault Mock", "vMOCK") {
        _ASSET = asset_;
        _DECIMALS = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _DECIMALS;
    }

    function asset() external view override returns (address) {
        return _ASSET;
    }

    /// @notice Pulls the asset, mints shares to the caller and returns the gross shares (1:1 with the pulled amount).
    /// @dev In "leftover approval" mode only half of `amount_` is pulled, so an approval of `amount_` stays non-zero.
    ///      In "first deposit" mode FIRST_DEPOSIT_MINIMUM_LIQUIDITY less is minted than returned.
    function deposit(uint256 amount_) external override returns (uint256 shares) {
        uint256 pulled = leftoverApprovalMode ? amount_ / 2 : amount_;
        IERC20(_ASSET).transferFrom(msg.sender, address(this), pulled);
        shares = pulled;
        _mint(msg.sender, firstDepositMode ? shares - FIRST_DEPOSIT_MINIMUM_LIQUIDITY : shares);
    }

    /// @notice Burns shares and creates a pending request; in instant mode pays out and creates no record (id 0)
    function requestRedeem(uint256 shares_) external override returns (uint64 requestId, uint256 assetAmount) {
        assetAmount = _convert(shares_);
        _burn(msg.sender, shares_);

        if (instantPayoutMode) {
            IERC20(_ASSET).transfer(msg.sender, assetAmount);
            return (0, assetAmount);
        }

        requestId = nextRequestId++;
        _requests[requestId] = ValdoraRedemptionRequest({
            id: requestId,
            user: msg.sender,
            shares: shares_,
            assetAmount: assetAmount,
            originalNav: rateAum,
            timestamp: uint64(block.timestamp),
            status: 0,
            approvedAt: 0,
            approvedBy: address(0),
            overrideNav: 0,
            hasOverride: false
        });

        if (returnedIdOverridden) {
            requestId = returnedIdOverride;
        }
        if (returnedAssetAmountOverridden) {
            assetAmount = returnedAssetAmountOverride;
        }
    }

    /// @notice Cancels a pending request of the caller and mints the shares back
    /// @dev In "cancel no-op" mode the call succeeds without changing the record or minting shares back
    function cancelRedeem(uint64 requestId_) external override {
        if (cancelNoOpMode) {
            return;
        }
        ValdoraRedemptionRequest storage record = _requests[requestId_];
        if (record.user != msg.sender) {
            revert ValdoraVaultMockNotRequestOwner(msg.sender, record.user);
        }
        if (record.status != 0) {
            revert ValdoraVaultMockRequestNotPending(requestId_);
        }
        record.status = 3;
        _mint(msg.sender, record.shares);
    }

    function assetForShares(uint256 shares_) external view override returns (uint256) {
        return _convert(shares_);
    }

    function request(uint64 requestId_) external view override returns (ValdoraRedemptionRequest memory) {
        return _requests[requestId_];
    }

    // ============ Test controls ============

    function setVaultType(uint8 vaultType_) external {
        vaultType = vaultType_;
    }

    /// @notice Sets the rate: `assetForShares(s) = s * aum_ / supply_`
    function setRate(uint256 aum_, uint256 supply_) external {
        rateAum = aum_;
        rateSupply = supply_;
    }

    function setFirstRequestId(uint64 firstRequestId_) external {
        nextRequestId = firstRequestId_;
    }

    function setFirstDepositMode(bool enabled_) external {
        firstDepositMode = enabled_;
    }

    function setLeftoverApprovalMode(bool enabled_) external {
        leftoverApprovalMode = enabled_;
    }

    function setInstantPayoutMode(bool enabled_) external {
        instantPayoutMode = enabled_;
    }

    function setCancelNoOpMode(bool enabled_) external {
        cancelNoOpMode = enabled_;
    }

    function setAssetForSharesReverts(bool enabled_) external {
        assetForSharesReverts = enabled_;
    }

    /// @notice Makes `requestRedeem` return `requestId_` instead of the id it stored the record under
    function setReturnedId(bool enabled_, uint64 requestId_) external {
        returnedIdOverridden = enabled_;
        returnedIdOverride = requestId_;
    }

    /// @notice Makes `requestRedeem` return `assetAmount_` instead of the amount it stored in the record
    function setReturnedAssetAmount(bool enabled_, uint256 assetAmount_) external {
        returnedAssetAmountOverridden = enabled_;
        returnedAssetAmountOverride = assetAmount_;
    }

    /// @notice Approves a request: status 1 and the stored asset amount paid to the requester from the mock balance
    function approveWithPayout(uint64 requestId_) external {
        ValdoraRedemptionRequest storage record = _requests[requestId_];
        record.status = 1;
        record.approvedAt = uint64(block.timestamp);
        record.approvedBy = msg.sender;
        IERC20(_ASSET).transfer(record.user, record.assetAmount);
    }

    /// @notice Rejects a request: status 2 and the shares minted back to the requester
    function reject(uint64 requestId_) external {
        ValdoraRedemptionRequest storage record = _requests[requestId_];
        record.status = 2;
        _mint(record.user, record.shares);
    }

    function setStatus(uint64 requestId_, uint8 status_) external {
        _requests[requestId_].status = status_;
    }

    function setRecordUser(uint64 requestId_, address user_) external {
        _requests[requestId_].user = user_;
    }

    function setRecordShares(uint64 requestId_, uint256 shares_) external {
        _requests[requestId_].shares = shares_;
    }

    function setRecordAssetAmount(uint64 requestId_, uint256 assetAmount_) external {
        _requests[requestId_].assetAmount = assetAmount_;
    }

    function mintTo(address to_, uint256 amount_) external {
        _mint(to_, amount_);
    }

    function _convert(uint256 shares_) private view returns (uint256) {
        if (assetForSharesReverts) {
            revert ValdoraVaultMockAssetForSharesReverted();
        }
        return (shares_ * rateAum) / rateSupply;
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";

/// @title IValdoraVaultTest
/// @notice Role, admin and view functions of a Valdora vault that the production interface `IValdoraVault` does not
///         carry. Mirrors the verified source of the Valdora `Vault` (ABI only, nothing is shared with it).
/// @dev `vaultType` is passed to `initialize` as uint8: 0 is instant payout (internally managed), 1 is the request
///      queue (externally managed).
interface IValdoraVaultTest {
    // --- lifecycle of a fresh proxy ---

    function initialize(
        address admin_,
        address aumUpdater_,
        address redeemManager_,
        address fundsManager_,
        string memory name_,
        string memory symbol_,
        address asset_,
        uint256 maxSupply_,
        uint8 vaultType_
    ) external;

    // --- redeem manager ---

    function approveRequest(uint64 id_, uint256 overrideNav_, bool hasOverride_) external;

    function rejectRequest(uint64 id_) external;

    // --- aum updater ---

    function updateAum(uint256 newAum_) external;

    // --- admin ---

    function pause() external;

    function unpause() external;

    // --- views ---

    function asset() external view returns (address);

    function vaultType() external view returns (uint8);

    function admin() external view returns (address);

    function fundsManager() external view returns (address);

    function paused() external view returns (bool);

    function hasRole(bytes32 role_, address account_) external view returns (bool);

    function latestAum() external view returns (uint256);

    function pendingRedemptionAum() external view returns (uint256);

    function pendingRedemptionShares() external view returns (uint256);

    function lastAumUpdateAt() external view returns (uint64);

    function aumUpdateCooldownSecs() external view returns (uint64);

    function aumChangeLimit() external view returns (uint64);

    function overrideNavMaxDeviationBps() external view returns (uint64);

    function requestCounter() external view returns (uint64);

    function maxSupply() external view returns (uint256);

    function userRequestCount(address user_) external view returns (uint256);

    function userRequests(
        address user_,
        uint256 offset_,
        uint256 limit_
    ) external view returns (ValdoraRedemptionRequest[] memory);

    function lockedProfitNow() external view returns (uint256);
}

/// @title IValdoraVaultErrors
/// @notice Custom errors of the Valdora vault, for `vm.expectRevert(IValdoraVaultErrors.X.selector)` and
///         `abi.encodeWithSelector`. Names and parameters mirror the verified Valdora source.
interface IValdoraVaultErrors {
    error ZeroAmount();
    error Unauthorized();
    error ExceedsMaxSupply(uint256 current, uint256 max, uint256 requested);
    error ContractPaused();
    error AlreadyPaused();
    error NotPaused();
    error ZeroAum();
    error AumSupplyMismatch();
    error ZeroAssetReturn();
    error InsufficientFunds(uint256 required, uint256 available);
    error FirstDepositBelowMinimum(uint256 minimum);
    error RequestNotFound(uint64 id);
    error RequestNotPending();
    error NotRequestOwner();
    error AumChangeTooLarge(uint256 previous, uint256 newAum, uint64 limitBps);
    error AumUpdateCooldownNotElapsed(uint64 nextAllowedAt, uint64 nowTs);
    error OverrideNavDeviationTooLarge(uint256 original, uint256 overrideNav, uint64 limitBps);
    error FeeOnTransferNotSupported(uint256 expected, uint256 received);
    error NotSupportedForVaultType();
}

/// @title IChainlinkFeedTest
/// @notice Minimal Chainlink aggregator read used by the independent NAV calculator.
interface IChainlinkFeedTest {
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);

    function decimals() external view returns (uint8);
}

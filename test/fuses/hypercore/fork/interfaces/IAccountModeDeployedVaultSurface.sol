// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {FuseAction} from "../../../../../contracts/interfaces/IPlasmaVault.sol";

/// @title IAccountModeDeployedVaultSurface
/// @notice The deployed vault's governance and user entry points that the deployed-set fork suite calls, declared
///         locally so that the suite does not depend on the vault ABI of the working tree.
interface IAccountModeDeployedVaultSurface {
    function setPreHookImplementations(
        bytes4[] calldata selectors_,
        address[] calldata implementations_,
        bytes32[][] calldata substrates_
    ) external;

    function addFuses(address[] calldata fuses_) external;

    function addBalanceFuse(uint256 marketId_, address fuse_) external;

    function grantMarketSubstrates(uint256 marketId_, bytes32[] calldata substrates_) external;

    function execute(FuseAction[] calldata calls_) external;

    function updateMarketsBalances(uint256[] calldata marketIds_) external;

    function totalAssetsInMarket(uint256 marketId_) external view returns (uint256);

    function deposit(uint256 assets_, address receiver_) external returns (uint256);
}

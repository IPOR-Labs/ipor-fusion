// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {FuseAction} from "../../../../../contracts/vaults/PlasmaVault.sol";

/// @title IHypeBridgeForkVault
/// @notice The governance and user entry points of the deployed vault code, declared locally so that the fork test
///         does not depend on the HEAD vault ABI
interface IHypeBridgeForkVault {
    function setPreHookImplementations(
        bytes4[] calldata selectors_,
        address[] calldata implementations_,
        bytes32[][] calldata substrates_
    ) external;

    function addFuses(address[] calldata fuses_) external;

    function addBalanceFuse(uint256 marketId_, address fuse_) external;

    function grantMarketSubstrates(uint256 marketId_, bytes32[] calldata substrates_) external;

    function updateDependencyBalanceGraphs(uint256[] calldata marketIds_, uint256[][] calldata dependencies_) external;

    function execute(FuseAction[] calldata calls_) external;

    function updateMarketsBalances(uint256[] calldata marketIds_) external;

    function totalAssetsInMarket(uint256 marketId_) external view returns (uint256);

    function deposit(uint256 assets_, address receiver_) external returns (uint256);

    function balanceOf(address account_) external view returns (uint256);
}

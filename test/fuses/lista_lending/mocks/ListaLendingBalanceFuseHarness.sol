// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";

import {IMarketBalanceFuse} from "../../../../contracts/fuses/IMarketBalanceFuse.sol";
import {PlasmaVaultConfigLib} from "../../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "../../../../contracts/libraries/PlasmaVaultLib.sol";

/// @title ListaLendingBalanceFuseHarness
/// @notice Stands in for the Plasma Vault: keeps the market substrates and the price oracle middleware in its own
///         ERC-7201 storage and calls the balance fuse by delegatecall, so inside the fuse `address(this)` is this
///         harness and every substrate and middleware read hits this contract's storage.
contract ListaLendingBalanceFuseHarness {
    address public immutable FUSE;

    constructor(address fuse_) {
        FUSE = fuse_;
    }

    function grantMarketSubstrates(uint256 marketId_, bytes32[] memory substrates_) external {
        PlasmaVaultConfigLib.grantMarketSubstrates(marketId_, substrates_);
    }

    function setPriceOracleMiddleware(address priceOracleMiddleware_) external {
        PlasmaVaultLib.setPriceOracleMiddleware(priceOracleMiddleware_);
    }

    /// @notice Runs `IMarketBalanceFuse.balanceOf()` of the fuse in this contract's context; reverts bubble up
    function balanceOf() external returns (uint256) {
        bytes memory result = Address.functionDelegateCall(
            FUSE,
            abi.encodeWithSelector(IMarketBalanceFuse.balanceOf.selector)
        );
        return abi.decode(result, (uint256));
    }
}

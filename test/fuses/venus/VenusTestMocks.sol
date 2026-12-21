// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {TransientStorageLib} from "../../../contracts/transient_storage/TransientStorageLib.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";

/// @notice Test-only Chainlink-style feed with a constant answer and a fresh timestamp
contract VenusFixedPriceFeed {
    int256 public immutable PRICE;

    constructor(int256 price_) {
        PRICE = price_;
    }

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, PRICE, block.timestamp, block.timestamp, 1);
    }
}

/// @notice Test-only fuse that copies the transient outputs of a fuse into an event. Transient storage belongs to the
///         vault, so the test reads what `enterTransient` / `exitTransient` wrote from the vault's logs.
contract VenusTransientOutputsProbeFuse {
    address public immutable VERSION;
    uint256 public immutable MARKET_ID;

    event TransientOutputs(bytes32[] outputs);

    constructor(uint256 marketId_) {
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    function probe(address fuse_) external {
        emit TransientOutputs(TransientStorageLib.getOutputs(fuse_));
    }
}

/// @notice Test-only balance fuse of the Venus market without the health check marker. It values the vault through the
///         real balance fuse (its two-argument overload, delegatecalled so that the vault storage, oracle and balances
///         are the ones of the calling vault) and does not run the deferred check. The marker function does not
///         exist, so the Moonwell fuses fall back to the immediate check.
contract BalanceFuseWithoutHealthCheck {
    address public immutable VERSION;
    uint256 public immutable MARKET_ID;
    address public immutable REAL_FUSE;

    constructor(uint256 marketId_, address realFuse_) {
        VERSION = address(this);
        MARKET_ID = marketId_;
        REAL_FUSE = realFuse_;
    }

    /// @dev Runs in the vault context (delegatecall by the vault)
    function balanceOf() external returns (uint256) {
        bytes32[] memory substrates = PlasmaVaultConfigLib.getMarketSubstrates(MARKET_ID);
        (bool success, bytes memory result) = REAL_FUSE.delegatecall(
            abi.encodeWithSignature("balanceOf(bytes32[],address)", substrates, address(this))
        );
        if (!success) {
            assembly {
                revert(add(result, 0x20), mload(result))
            }
        }
        return abi.decode(result, (uint256));
    }
}

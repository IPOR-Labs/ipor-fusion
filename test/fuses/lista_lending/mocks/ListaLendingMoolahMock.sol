// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Id, MarketParams, Market, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

/// @title ListaLendingMoolahMock
/// @notice Minimal Moolah stand-in for the balance fuse unit tests: settable `position`, `market` and
///         `idToMarketParams` (the only Moolah views the balance fuse reads) and a revert switch on `market()`.
/// @dev The getters return the same ABI as the Moolah public mappings (a tuple of static fields).
contract ListaLendingMoolahMock {
    /// @notice Raised by `market()` while the revert switch is on
    error ListaLendingMoolahMockMarketReverted();

    mapping(Id => mapping(address => Position)) private _positions;
    mapping(Id => Market) private _markets;
    mapping(Id => MarketParams) private _marketParams;

    /// @notice When true, `market()` reverts
    bool public marketReverts;

    function setPosition(
        Id id_,
        address user_,
        uint256 supplyShares_,
        uint128 borrowShares_,
        uint128 collateral_
    ) external {
        _positions[id_][user_] = Position({
            supplyShares: supplyShares_,
            borrowShares: borrowShares_,
            collateral: collateral_
        });
    }

    function setMarket(Id id_, Market memory market_) external {
        _markets[id_] = market_;
    }

    function setMarketParams(Id id_, MarketParams memory marketParams_) external {
        _marketParams[id_] = marketParams_;
    }

    function setMarketReverts(bool reverts_) external {
        marketReverts = reverts_;
    }

    function position(Id id_, address user_) external view returns (Position memory) {
        return _positions[id_][user_];
    }

    function market(Id id_) external view returns (Market memory) {
        if (marketReverts) {
            revert ListaLendingMoolahMockMarketReverted();
        }
        return _markets[id_];
    }

    function idToMarketParams(Id id_) external view returns (MarketParams memory) {
        return _marketParams[id_];
    }
}

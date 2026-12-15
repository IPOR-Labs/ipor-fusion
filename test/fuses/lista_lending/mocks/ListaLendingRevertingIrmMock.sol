// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {MarketParams, Market} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

/// @title ListaLendingRevertingIrmMock
/// @notice Interest rate model whose rate views always revert; proves which valuation paths read the IRM.
contract ListaLendingRevertingIrmMock {
    /// @notice Raised by every rate view
    error ListaLendingRevertingIrmMockReverted();

    function borrowRateView(MarketParams memory, Market memory) external pure returns (uint256) {
        revert ListaLendingRevertingIrmMockReverted();
    }

    function borrowRate(MarketParams memory, Market memory) external pure returns (uint256) {
        revert ListaLendingRevertingIrmMockReverted();
    }
}

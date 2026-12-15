// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

/// @title ListaLendingDecimalsTokenMock
/// @notice Token stand-in with settable decimals; the balance fuse reads only `decimals()` from a token.
contract ListaLendingDecimalsTokenMock {
    uint8 public decimals;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }

    function setDecimals(uint8 decimals_) external {
        decimals = decimals_;
    }
}

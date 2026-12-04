// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title HyperlendTokenMock
/// @notice ERC20 with configurable decimals for Hyperlend unit tests.
contract HyperlendTokenMock is ERC20 {
    uint8 private immutable TOKEN_DECIMALS;

    constructor(string memory name_, string memory symbol_, uint8 decimals_) ERC20(name_, symbol_) {
        TOKEN_DECIMALS = decimals_;
    }

    /// @notice Mints `amount_` tokens to `to_`.
    function mint(address to_, uint256 amount_) external {
        _mint(to_, amount_);
    }

    /// @inheritdoc ERC20
    function decimals() public view override returns (uint8) {
        return TOKEN_DECIMALS;
    }
}

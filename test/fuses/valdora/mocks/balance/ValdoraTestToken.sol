// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title ValdoraTestToken
/// @notice ERC20 with configurable decimals and a public mint, used as the asset of the Valdora vault mocks
contract ValdoraTestToken is ERC20 {
    uint8 private immutable _DECIMALS;

    constructor(string memory name_, uint8 decimals_) ERC20(name_, name_) {
        _DECIMALS = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _DECIMALS;
    }

    function mint(address to_, uint256 amount_) external {
        _mint(to_, amount_);
    }
}

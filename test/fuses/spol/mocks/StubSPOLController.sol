// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/interfaces/IERC20.sol";

/// @dev Stub controller for the positive claim path — vm.mockCall cannot move tokens, and the real
///      sPOLController's ~80 checkpoint cooldown cannot be warped on a fork
contract StubSPOLController {
    address public immutable POL_TOKEN;
    uint256 public payout;

    constructor(address polToken_) {
        POL_TOKEN = polToken_;
    }

    function setPayout(uint256 payout_) external {
        payout = payout_;
    }

    function polToken() external view returns (address) {
        return POL_TOKEN;
    }

    function withdrawPOL() external {
        IERC20(POL_TOKEN).transfer(msg.sender, payout);
    }
}

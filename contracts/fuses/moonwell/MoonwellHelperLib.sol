// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {MErc20} from "./ext/MErc20.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";

library MoonwellHelperLib {
    error MoonwellSupplyFuseUnsupportedAsset(address asset);

    /// @dev Finds the mToken of an asset among the market substrates without reverting when none matches
    /// @param assetsRaw_ Raw bytes32 array of market substrates
    /// @param asset_ Underlying asset address
    /// @return mToken Address of the matching mToken, or the zero address when no substrate matches
    function findMToken(bytes32[] memory assetsRaw_, address asset_) internal view returns (address mToken) {
        uint256 len = assetsRaw_.length;
        address candidate;
        for (uint256 i; i < len; ++i) {
            candidate = PlasmaVaultConfigLib.bytes32ToAddress(assetsRaw_[i]);
            if (MErc20(candidate).underlying() == asset_) {
                return candidate;
            }
        }
        return address(0);
    }

    /// @dev Gets the mToken address for a given asset
    /// @param assetsRaw_ Raw bytes32 array of market substrates
    /// @param asset_ Underlying asset address
    /// @return Address of the corresponding mToken
    function getMToken(bytes32[] memory assetsRaw_, address asset_) internal view returns (address) {
        address mToken = findMToken(assetsRaw_, asset_);
        if (mToken == address(0)) {
            revert MoonwellSupplyFuseUnsupportedAsset(asset_);
        }
        return mToken;
    }
}

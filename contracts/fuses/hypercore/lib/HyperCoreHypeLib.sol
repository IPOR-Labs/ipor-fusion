// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {HyperCoreLib} from "./HyperCoreLib.sol";

/// @title HyperCoreHypeLib
/// @notice Constants and unit conversions of the native HYPE token for the HYPE bridge between HyperEVM and HyperCore.
/// @dev HYPE is the native gas token of HyperEVM and is bridged through a dedicated system address, not through the
///      token system address derived by `HyperCoreLib.systemAddress(token)`. For the HYPE token index (150) that
///      formula yields `0x2000...0096`, an address that is dead for HYPE: native value sent there is not credited
///      on HyperCore. Likewise the number of extra EVM decimals must not be read from the token info precompile for
///      HYPE: the native token has 18 decimals on HyperEVM and 8 on HyperCore, so the difference is the fixed value
///      below, independent of any precompile answer.
library HyperCoreHypeLib {
    /// @notice System address that credits native HYPE to the HyperCore account of the sender and that delivers
    ///         HYPE from HyperCore back to HyperEVM as a native transfer.
    address internal constant HYPE_SYSTEM_ADDRESS = 0x2222222222222222222222222222222222222222;

    /// @notice Decimals of HYPE on HyperCore (Core wei).
    uint8 internal constant CORE_DECIMALS = 8;

    /// @notice Decimals of native HYPE on HyperEVM (wei).
    /// @dev A fixed value. The bridge never reads `decimals()` of `WHYPE`: a `WHYPE` token with `d` decimals would
    ///      move `10^(18 - d)` times more than the recorded amount, so the deployer must use the canonical wrapped
    ///      HYPE with 18 decimals.
    uint8 internal constant EVM_DECIMALS = 18;

    /// @notice Difference between the EVM and the Core decimals of HYPE: one Core unit equals 1e10 wei.
    int8 internal constant EVM_EXTRA_WEI_DECIMALS = 10;

    /// @notice Number of wei in one HyperCore unit of HYPE.
    uint256 internal constant WEI_PER_CORE_UNIT = 1e10;

    /// @notice Smallest transfer amount of the HYPE bridge in HyperCore units: 1_000_000 units, i.e. 0.01 HYPE.
    /// @dev The value is in HyperCore units (8 decimals), not in wei, despite the name; one unit is 1e10 wei.
    ///      Applies in both directions and to the sweep of the adapter on HyperCore. It keeps every admitted transfer
    ///      far above any sender-side fee of an action, so a resubmission always fits next to that fee.
    uint64 internal constant MIN_TRANSFER_CORE_UNITS = 1_000_000;

    /// @notice Converts an amount in wei to HyperCore units, rounding down.
    /// @param amountEvm_ Amount in wei (18 decimals)
    /// @return amountCore_ Amount in HyperCore units (8 decimals)
    /// @return evmAmountRounded_ The wei amount that the returned Core amount stands for (`amountCore_ * 1e10`)
    function evmToCore(uint256 amountEvm_) internal pure returns (uint64 amountCore_, uint256 evmAmountRounded_) {
        return HyperCoreLib.evmToCoreWei(amountEvm_, EVM_EXTRA_WEI_DECIMALS);
    }

    /// @notice Converts an amount in HyperCore units to wei.
    /// @param amountCore_ Amount in HyperCore units (8 decimals)
    /// @return amountEvm_ Amount in wei (18 decimals)
    function coreToEvm(uint64 amountCore_) internal pure returns (uint256 amountEvm_) {
        return HyperCoreLib.coreWeiToEvm(amountCore_, EVM_EXTRA_WEI_DECIMALS);
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IFuseCommon} from "../IFuseCommon.sol";
import {HyperCoreHypeBridgeAdapter} from "./HyperCoreHypeBridgeAdapter.sol";
import {HyperCoreHypeBridgeStorageLib} from "./lib/HyperCoreHypeBridgeStorageLib.sol";
import {HyperCoreSubstrateLib} from "./lib/HyperCoreSubstrateLib.sol";

/// @title HyperCoreHypeBridgeCreateFuse
/// @author IPOR Labs
/// @notice Creates the vault's HYPE bridge adapter once and stores its address in the vault storage (IL-9781).
/// @dev A separate fuse, so that `HyperCoreHypeBridgeFuse` does not embed the creation code of the adapter and stays
///      within the contract size limit. Executes in PlasmaVault storage context via delegatecall and has no storage
///      of its own, so `address(this)` is the vault; the adapter is bound to that vault, `WHYPE` and
///      `HYPE_TOKEN_INDEX` for good.
///
///      The address goes to the ERC-7201 slot of `HyperCoreHypeBridgeStorageLib`, which `HyperCoreHypeBridgeFuse` only
///      reads. The slot is written once and is never replaced or cleared, so there is nothing to exit; a repeated call
///      changes nothing, also when it comes from another instance of this fuse with other values. The adapter address
///      never comes from calldata.
///
///      Creation requires HYPE to be granted as `SpotToken(HYPE_TOKEN_INDEX)` with `WHYPE` as its EVM asset. The step
///      cannot be undone, so it is tied to the configuration the Atomist controls and that the bridge fuse checks on
///      every transfer; a direct call on the fuse address reverts for the same reason.
///
///      Both fuses must be deployed with the same `WHYPE` and `HYPE_TOKEN_INDEX`, otherwise the bridge fuse refuses
///      every transfer with `HyperCoreHypeBridgeFuseAdapterMismatch`. Before the first transfer an operator must
///      activate the adapter's HyperCore account and fund it with a small HYPE reserve (kept below the smallest
///      transfer, see the adapter).
///
///      Deployment duties: `HYPE_TOKEN_INDEX` must be the native HYPE token index of the target network (150 on
///      mainnet; on testnet 150 is not HYPE). The adapter rejects only index 0 (USDC); any other wrong index is
///      not detected and would leave the adapter reading and sending another token than the HYPE it bridges.
///      `WHYPE` must be the canonical wrapped HYPE with 18 decimals: the bridge never reads its `decimals()`.
///      Check both values with `HYPE_TOKEN_INDEX()` and `WHYPE()` of both fuses before `addFuses`.
///
///      The fuse carries no pending-safe marker (IL-9778): the entry moves no value and is not needed while a pending
///      record is open.
contract HyperCoreHypeBridgeCreateFuse is IFuseCommon {
    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;
    /// @notice The wrapped HYPE token the adapter is bound to
    address public immutable WHYPE;
    /// @notice The HyperCore token index of HYPE the adapter is bound to (150 on mainnet)
    uint64 public immutable HYPE_TOKEN_INDEX;

    /// @notice Emitted when the vault's adapter is created
    /// @param version The address of the fuse version
    /// @param adapter The new adapter
    /// @param whype The wrapped HYPE token bound to the adapter
    /// @param hypeTokenIndex The HyperCore token index of HYPE bound to the adapter
    event HyperCoreHypeBridgeCreateFuseAdapterCreated(
        address version,
        address adapter,
        address whype,
        uint64 hypeTokenIndex
    );

    /// @notice Thrown when the market id is zero
    error HyperCoreHypeBridgeCreateFuseInvalidMarketId();

    /// @notice Thrown when `WHYPE` is the zero address
    error HyperCoreHypeBridgeCreateFuseZeroAddress();

    /// @notice Thrown when HYPE is not granted as `SpotToken` on the market
    /// @param tokenIndex The HyperCore token index of HYPE
    error HyperCoreHypeBridgeCreateFuseUnsupportedToken(uint64 tokenIndex);

    /// @notice Thrown when the `SpotToken` grant of HYPE names another EVM asset than `WHYPE`
    /// @param tokenIndex The HyperCore token index of HYPE
    /// @param grantedEvmAsset The EVM asset of the grant
    error HyperCoreHypeBridgeCreateFuseTokenMismatch(uint64 tokenIndex, address grantedEvmAsset);

    /// @notice Binds the fuse to its market, the wrapped HYPE token and the HyperCore token index of HYPE
    /// @param marketId_ The Market ID associated with the Fuse
    /// @dev The constructor does not validate `hypeTokenIndex_`; only the adapter created by `enter` rejects index 0.
    /// @param whype_ The wrapped HYPE token the adapter is bound to; must have 18 decimals (never read by the bridge)
    /// @param hypeTokenIndex_ The HyperCore token index of HYPE; must be the native HYPE index of the target network,
    ///        index 0 (USDC) makes `enter` revert in the adapter and any other wrong index goes undetected
    constructor(uint256 marketId_, address whype_, uint64 hypeTokenIndex_) {
        if (marketId_ == 0) {
            revert HyperCoreHypeBridgeCreateFuseInvalidMarketId();
        }
        if (whype_ == address(0)) {
            revert HyperCoreHypeBridgeCreateFuseZeroAddress();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        WHYPE = whype_;
        HYPE_TOKEN_INDEX = hypeTokenIndex_;
    }

    /// @notice Creates the vault's adapter and stores its address; does nothing when the vault already has one
    /// @dev Emits `HyperCoreHypeBridgeCreateFuseAdapterCreated` only when an adapter is created.
    /// @custom:revert HyperCoreHypeBridgeCreateFuseUnsupportedToken HYPE is not granted as `SpotToken`
    /// @custom:revert HyperCoreHypeBridgeCreateFuseTokenMismatch The grant names another EVM asset than `WHYPE`
    /// @custom:revert HyperCoreInvalidSubstrate A `SpotToken` substrate of the market is malformed
    function enter() external {
        if (HyperCoreHypeBridgeStorageLib.getHypeBridgeAdapter() != address(0)) {
            return;
        }
        (bool granted, address evmAsset) = HyperCoreSubstrateLib.getSpotToken(MARKET_ID, HYPE_TOKEN_INDEX);
        if (!granted) {
            revert HyperCoreHypeBridgeCreateFuseUnsupportedToken(HYPE_TOKEN_INDEX);
        }
        if (evmAsset != WHYPE) {
            revert HyperCoreHypeBridgeCreateFuseTokenMismatch(HYPE_TOKEN_INDEX, evmAsset);
        }
        address adapter = address(new HyperCoreHypeBridgeAdapter(address(this), WHYPE, HYPE_TOKEN_INDEX));
        HyperCoreHypeBridgeStorageLib.setHypeBridgeAdapter(adapter);
        emit HyperCoreHypeBridgeCreateFuseAdapterCreated(VERSION, adapter, WHYPE, HYPE_TOKEN_INDEX);
    }
}

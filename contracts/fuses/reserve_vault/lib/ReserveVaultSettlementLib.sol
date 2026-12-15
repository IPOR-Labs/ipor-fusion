// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {IPlasmaVaultBase} from "../../../interfaces/IPlasmaVaultBase.sol";
import {PlasmaVaultConfigLib} from "../../../libraries/PlasmaVaultConfigLib.sol";
import {PlasmaVaultLib} from "../../../libraries/PlasmaVaultLib.sol";
import {PlasmaVaultStorageLib} from "../../../libraries/PlasmaVaultStorageLib.sol";
import {UniversalReader} from "../../../universal_reader/UniversalReader.sol";
import {IReserveVaultMemberVault} from "../ext/IReserveVaultMemberVault.sol";
import {IReserveVaultSettlementPreHook} from "../ext/IReserveVaultSettlementPreHook.sol";
import {ReserveVaultSettlementMathLib} from "./ReserveVaultSettlementMathLib.sol";

/// @title ReserveVaultSettlementLib
/// @notice Settlement of the reserve vaults' shares in a member vault: reads the state of the member vault and the
///         principal of every reserve vault, computes the target share counts with `ReserveVaultSettlementMathLib`,
///         then burns and mints the difference and emits one event per reserve vault whose share count changed
/// @dev Execution context. Every function runs in the member vault: the settlement pre-hook is delegatecalled by the
///      member vault (`settle`) or by the member vault's UniversalReader (`preview`), so `address(this)` is the member
///      vault, `msg.sender` is the direct caller of the member vault and storage reads and writes hit the member vault.
///      The library has no storage of its own.
/// @dev Reserve vaults. The substrates of the settlement market are decoded with `PlasmaVaultConfigLib.bytes32ToAddress`.
///      A substrate that decodes to an address already listed is skipped without a revert: grants reject only identical
///      `bytes32` words, while two different words can give the same address (the upper bits are dropped), and without
///      the de-duplication the principal and the shares of that reserve vault would be counted twice. The list keeps
///      the order of the first occurrence of each address.
/// @dev Reads, in this order: the substrates; for each listed reserve vault its principal, read by running
///      `readPrincipal(memberVault)` of the settlement pre-hook in the reserve vault through
///      `UniversalReader(reserveVault).read`, and its share balance; the member vault's `totalAssets()` and
///      `totalSupply()`; the share scale from `PlasmaVaultStorageLib`. The total assets are taken as they are (the
///      cached market balances plus the idle balance): nothing is refreshed here.
/// @dev Fail-closed. Nothing is caught: a reverting principal read, a reverting member vault read, a math library
///      error or a reverting burn or mint reverts the whole call of the member vault.
/// @dev Mutations. The complete result is computed before the first write. When the arithmetic limit is reached nothing
///      is written. Otherwise all burns go first and all mints after them, through `PlasmaVaultBase.updateInternal`
///      called by delegatecall exactly like the member vault's own `_update`. With burns first, every intermediate
///      supply lies between the current supply and the final supply, and the math library has checked that the final
///      supply plus the share scale fits in 256 bits, so no intermediate supply can overflow. The total supply cap is
///      not checked for the settlement mints (the same bypass as the fee mint); the check is switched off only around
///      the mints and switched back on right after them.
/// @author IPOR Labs
library ReserveVaultSettlementLib {
    using Address for address;

    /// @dev State of one settlement, read once before anything is computed or written
    /// @param reserveVaults Listed reserve vaults, each address once, in the order of the substrates
    /// @param principals Principal of each reserve vault, in the member vault's asset
    /// @param shares Current share balance of each reserve vault in the member vault
    /// @param totalAssets Total assets of the member vault
    /// @param totalPrincipal Sum of the principals; 2^256 - 1 when the sum does not fit in 256 bits
    /// @param otherShares Shares of every holder that is not a listed reserve vault
    /// @param shareScale Share scale multiplier of the member vault
    /// @param callerIsReserveVault True when `msg.sender` is one of the listed reserve vaults
    struct SettlementState {
        address[] reserveVaults;
        uint256[] principals;
        uint256[] shares;
        uint256 totalAssets;
        uint256 totalPrincipal;
        uint256 otherShares;
        uint256 shareScale;
        bool callerIsReserveVault;
    }

    /// @notice Settles the shares of the reserve vaults of `marketId_` in the member vault (the calling context)
    /// @dev Order: substrates (none: returns at once, without any other read and without any write); reserve vault list
    ///      with de-duplication; principal and share balance of each reserve vault; total assets, total supply and share
    ///      scale; target share counts; then, only when the limit is not reached, burns, mints and events.
    ///      The function only reports the state through its return values. It does not apply the rules that depend on
    ///      the called selector (what is allowed at the arithmetic limit or while insolvent): the calling hook does.
    ///      Running it again on unchanged state writes nothing and emits nothing.
    /// @param marketId_ Market whose substrates list the reserve vaults
    /// @param principalReader_ Settlement pre-hook implementation: its `readPrincipal` is run in every reserve vault, and
    ///        it is the `version` of the settlement event
    /// @return insolvent True when the total principal is not below the total assets plus one (also when the sum of
    ///         the principals does not fit in 256 bits); false when the market has no substrates
    /// @return limitReached True when the result does not fit the share count bound; the shares are left unchanged
    ///         and no event is emitted then; false when the market has no substrates
    /// @return callerIsReserveVault True when `msg.sender` is one of the listed reserve vaults
    /// @return totalAssets Total assets the settlement was computed on; zero when the market has no substrates (not read)
    /// @return totalPrincipal Sum of the principals; 2^256 - 1 when it does not fit in 256 bits; zero when the market has
    ///         no substrates
    function settle(
        uint256 marketId_,
        address principalReader_
    )
        internal
        returns (
            bool insolvent,
            bool limitReached,
            bool callerIsReserveVault,
            uint256 totalAssets,
            uint256 totalPrincipal
        )
    {
        bytes32[] memory substrates = PlasmaVaultConfigLib.getMarketSubstrates(marketId_);

        /// @dev No reserve vault: nothing to read and nothing to settle
        if (substrates.length == 0) {
            return (false, false, false, 0, 0);
        }

        SettlementState memory state = _readState(substrates, principalReader_);

        uint256[] memory targets;
        (targets, insolvent, limitReached) = ReserveVaultSettlementMathLib.computeTargets(
            state.principals,
            state.shares,
            state.totalAssets,
            state.otherShares,
            state.shareScale
        );

        callerIsReserveVault = state.callerIsReserveVault;
        totalAssets = state.totalAssets;
        totalPrincipal = state.totalPrincipal;

        /// @dev At the arithmetic limit the shares stay as they are: no burn, no mint, no event
        if (limitReached) {
            return (insolvent, limitReached, callerIsReserveVault, totalAssets, totalPrincipal);
        }

        _burnExcess(state, targets);
        _mintShortfall(state, targets);
        _emitSettled(state, targets, principalReader_, insolvent);
    }

    /// @notice Previews the settlement of the reserve vaults of `marketId_` without writing anything
    /// @dev Same reads and the same computation as `settle`, on the same cached total assets (no refresh). Meant to run
    ///      in the member vault, through the member vault's UniversalReader. With no substrates the arrays are empty and
    ///      both flags are false, as in `settle`; the total assets, other shares and share scale are still read.
    ///      When the limit is reached, the target shares equal the current shares.
    /// @param marketId_ Market whose substrates list the reserve vaults
    /// @param principalReader_ Settlement pre-hook implementation whose `readPrincipal` is run in every reserve vault
    /// @return result The state, the flags and, for each listed reserve vault, its principal, current and target shares
    function preview(
        uint256 marketId_,
        address principalReader_
    ) internal view returns (IReserveVaultSettlementPreHook.SettlementPreview memory result) {
        SettlementState memory state = _readState(
            PlasmaVaultConfigLib.getMarketSubstrates(marketId_),
            principalReader_
        );

        result.totalAssets = state.totalAssets;
        result.totalPrincipal = state.totalPrincipal;
        result.otherShares = state.otherShares;
        result.shareScale = state.shareScale;
        result.reserveVaults = state.reserveVaults;
        result.principals = state.principals;
        result.currentShares = state.shares;

        /// @dev No reserve vault: nothing would be settled, both flags stay false
        if (state.reserveVaults.length == 0) {
            result.targetShares = new uint256[](0);
            return result;
        }

        (result.targetShares, result.insolvent, result.limitReached) = ReserveVaultSettlementMathLib.computeTargets(
            state.principals,
            state.shares,
            state.totalAssets,
            state.otherShares,
            state.shareScale
        );
    }

    /// @notice Reads everything the settlement needs, in the documented order, before anything is computed
    /// @dev Reverts propagate: a reserve vault whose principal read reverts (no code, no UniversalReader, a reverting
    ///      hook) makes the whole settlement revert. The listed reserve vaults are distinct, so their share balances add
    ///      up to at most the total supply and the other shares cannot underflow.
    /// @param substrates_ Substrates of the settlement market
    /// @param principalReader_ Settlement pre-hook implementation whose `readPrincipal` is run in every reserve vault
    /// @return state The state of the settlement
    function _readState(
        bytes32[] memory substrates_,
        address principalReader_
    ) private view returns (SettlementState memory state) {
        state.reserveVaults = _distinctReserveVaults(substrates_);

        uint256 count = state.reserveVaults.length;
        state.principals = new uint256[](count);
        state.shares = new uint256[](count);

        bytes memory readPrincipalCall = abi.encodeCall(IReserveVaultSettlementPreHook.readPrincipal, (address(this)));
        uint256 reserveShares;
        address reserveVault;

        for (uint256 i; i < count; ++i) {
            reserveVault = state.reserveVaults[i];
            state.principals[i] = abi.decode(
                UniversalReader(reserveVault).read(principalReader_, readPrincipalCall).data,
                (uint256)
            );
            state.shares[i] = IERC20(address(this)).balanceOf(reserveVault);

            /// @dev Cannot overflow: distinct holders' balances add up to at most the total supply
            reserveShares += state.shares[i];

            /// @dev Saturating sum: an overflowing total is reported as 2^256 - 1 (the math library then reports the
            ///      member vault as insolvent and the arithmetic limit as reached)
            if (state.totalPrincipal != type(uint256).max) {
                if (state.principals[i] > type(uint256).max - state.totalPrincipal) {
                    state.totalPrincipal = type(uint256).max;
                } else {
                    state.totalPrincipal += state.principals[i];
                }
            }

            if (reserveVault == msg.sender) {
                state.callerIsReserveVault = true;
            }
        }

        state.totalAssets = IERC4626(address(this)).totalAssets();
        state.otherShares = IERC20(address(this)).totalSupply() - reserveShares;
        state.shareScale = PlasmaVaultStorageLib.getShareScaleMultiplier();
    }

    /// @notice Decodes the substrates to reserve vault addresses, each address once
    /// @dev A substrate that decodes to an address already in the list is skipped, without a revert (the library does
    ///      not police grants). The list keeps the order of the first occurrence. Quadratic in the number of
    ///      substrates, which is small (one reserve vault per member vault in the usual configuration).
    /// @param substrates_ Substrates of the settlement market
    /// @return reserveVaults The distinct reserve vault addresses
    function _distinctReserveVaults(
        bytes32[] memory substrates_
    ) private pure returns (address[] memory reserveVaults) {
        uint256 length = substrates_.length;
        reserveVaults = new address[](length);

        uint256 count;
        address reserveVault;
        bool listed;

        for (uint256 i; i < length; ++i) {
            reserveVault = PlasmaVaultConfigLib.bytes32ToAddress(substrates_[i]);
            listed = false;
            for (uint256 j; j < count; ++j) {
                if (reserveVaults[j] == reserveVault) {
                    listed = true;
                    break;
                }
            }
            if (!listed) {
                reserveVaults[count] = reserveVault;
                ++count;
            }
        }

        /// @dev Duplicates found: shorten the array to the distinct addresses (the length only goes down, inside the
        ///      memory already allocated for the array)
        if (count < length) {
            assembly ("memory-safe") {
                mstore(reserveVaults, count)
            }
        }
    }

    /// @notice First write phase: burns the shares each reserve vault holds above its target
    /// @dev Runs before any mint, so the supply only goes down in this phase.
    /// @param state_ State of the settlement
    /// @param targets_ Target share count of each reserve vault
    function _burnExcess(SettlementState memory state_, uint256[] memory targets_) private {
        uint256 length = targets_.length;
        address plasmaVaultBase;

        for (uint256 i; i < length; ++i) {
            /// @dev Burn only where the target is below the current balance; equal or higher targets are left to the
            ///      mint phase
            if (targets_[i] < state_.shares[i]) {
                if (plasmaVaultBase == address(0)) {
                    plasmaVaultBase = _plasmaVaultBase();
                }
                _updateShares(plasmaVaultBase, state_.reserveVaults[i], address(0), state_.shares[i] - targets_[i]);
            }
        }
    }

    /// @notice Second write phase: mints the shares each reserve vault lacks to reach its target
    /// @dev Runs after every burn, so the supply only goes up in this phase and never above the final supply checked by
    ///      the math library. The total supply cap check is switched off only around the mints, like for the fee mint,
    ///      and switched back on right after them; when it was already off it is left as it was.
    /// @param state_ State of the settlement
    /// @param targets_ Target share count of each reserve vault
    function _mintShortfall(SettlementState memory state_, uint256[] memory targets_) private {
        uint256 length = targets_.length;
        address plasmaVaultBase;
        bool capValidationEnabled;

        for (uint256 i; i < length; ++i) {
            /// @dev Mint only where the target is above the current balance
            if (targets_[i] > state_.shares[i]) {
                /// @dev First mint: resolve the base and switch the supply cap check off
                if (plasmaVaultBase == address(0)) {
                    plasmaVaultBase = _plasmaVaultBase();
                    capValidationEnabled = PlasmaVaultLib.isTotalSupplyCapValidationEnabled();
                    if (capValidationEnabled) {
                        PlasmaVaultLib.setTotalSupplyCapValidation(1);
                    }
                }
                _updateShares(plasmaVaultBase, address(0), state_.reserveVaults[i], targets_[i] - state_.shares[i]);
            }
        }

        /// @dev Switch the supply cap check back on only when this function switched it off
        if (capValidationEnabled) {
            PlasmaVaultLib.setTotalSupplyCapValidation(0);
        }
    }

    /// @notice Emits the settlement event for each reserve vault whose share count changed, in the list order
    /// @param state_ State of the settlement
    /// @param targets_ Share count of each reserve vault after the settlement
    /// @param version_ Settlement pre-hook implementation, emitted as the version
    /// @param insolvent_ True when the settlement ran in the insolvent branch
    function _emitSettled(
        SettlementState memory state_,
        uint256[] memory targets_,
        address version_,
        bool insolvent_
    ) private {
        uint256 length = targets_.length;
        for (uint256 i; i < length; ++i) {
            /// @dev An unchanged share count emits nothing
            if (targets_[i] != state_.shares[i]) {
                emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
                    version_,
                    state_.reserveVaults[i],
                    state_.principals[i],
                    state_.shares[i],
                    targets_[i],
                    state_.totalAssets,
                    insolvent_
                );
            }
        }
    }

    /// @notice Address of the PlasmaVaultBase the member vault delegates its token logic to
    /// @dev Read through the member vault's own getter, the same source the member vault uses in its `_update`.
    /// @return The PlasmaVaultBase address
    function _plasmaVaultBase() private view returns (address) {
        return IReserveVaultMemberVault(address(this)).PLASMA_VAULT_BASE();
    }

    /// @notice Moves member vault shares through `PlasmaVaultBase.updateInternal`, by delegatecall in the member vault
    /// @dev `from_` zero mints, `to_` zero burns. The base applies the ERC-20 update, the supply cap check (when it is
    ///      on), the voting units and the request caps, as for any other mint or burn of the member vault.
    /// @param plasmaVaultBase_ PlasmaVaultBase of the member vault
    /// @param from_ Account the shares leave, zero for a mint
    /// @param to_ Account the shares reach, zero for a burn
    /// @param value_ Number of shares
    function _updateShares(address plasmaVaultBase_, address from_, address to_, uint256 value_) private {
        plasmaVaultBase_.functionDelegateCall(abi.encodeCall(IPlasmaVaultBase.updateInternal, (from_, to_, value_)));
    }
}

// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {PlasmaVault} from "../../../vaults/PlasmaVault.sol";
import {IReserveVaultMemberVault} from "../ext/IReserveVaultMemberVault.sol";
import {IporFusionMarkets} from "../../../libraries/IporFusionMarkets.sol";
import {IReserveVaultSettlementPreHook} from "../ext/IReserveVaultSettlementPreHook.sol";

/// @title ReserveVaultHookWiringLib
/// @notice Positive check that a member vault has the reserve vault settlement pre-hook on its six share-priced
///         selectors, plus the marker that identifies that hook and the market it is built for.
/// @dev Unlike `HyperCoreHookWiringLib`, which runs in the context of the vault it checks, this library runs in the
///      context of the reserve vault (fuses are delegatecalled) and checks another vault, the member vault. It
///      therefore reads the hooks through the member vault's external getter `getPreHookImplementation(bytes4)`.
///      A getter that is missing, reverts or answers with anything but one address word (for example a plain
///      ERC-4626 vault) counts as an unwired selector. This is a misconfiguration guard, not an access control:
///      governance of the member vault can install any code anyway. It does not check that the reserve vault is a
///      substrate of the settlement market. The getter belongs to the legacy hook system, so a member vault that
///      keeps its hooks elsewhere does not pass. The hook must also report `MARKET_ID()` equal to
///      `IporFusionMarkets.RESERVE_VAULT_BOOST`; a failed or malformed read of it counts as not wired.
library ReserveVaultHookWiringLib {
    /// @dev Returned by `IReserveVaultSettlementPreHook.RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID()`.
    bytes32 internal constant SETTLEMENT_PRE_HOOK_ID = keccak256("ipor.fusion.reserveVault.SettlementPreHook");

    /// @notice A share-priced selector of the member vault is not wired to the reserve vault settlement pre-hook.
    /// @param memberVault Member vault that was checked.
    /// @param selector First selector found unwired.
    /// @param implementation Pre-hook found on that selector, zero when the getter failed or none is set.
    error ReserveVaultSettlementPreHookNotWired(address memberVault, bytes4 selector, address implementation);

    /// @notice Reverts unless all six share-priced selectors of the member vault point to one hook that carries the
    ///         settlement marker and is built for the reserve vault settlement market.
    /// @dev 6 external getter calls + 1 marker staticcall + 1 market id staticcall. A hook built for another market is
    ///      reported on `deposit`, the first selector, because the same hook is on all six.
    /// @param memberVault_ Member vault to check.
    function requireSettlementWired(address memberVault_) internal view {
        address hook = _readHook(memberVault_, PlasmaVault.deposit.selector);
        if (!_isSettlementPreHook(hook)) {
            revert ReserveVaultSettlementPreHookNotWired(memberVault_, PlasmaVault.deposit.selector, hook);
        }
        _requireWired(memberVault_, PlasmaVault.depositWithPermit.selector, hook);
        _requireWired(memberVault_, PlasmaVault.mint.selector, hook);
        _requireWired(memberVault_, PlasmaVault.withdraw.selector, hook);
        _requireWired(memberVault_, PlasmaVault.redeem.selector, hook);
        _requireWired(memberVault_, PlasmaVault.redeemFromRequest.selector, hook);
    }

    function _requireWired(address memberVault_, bytes4 selector_, address hook_) private view {
        address implementation = _readHook(memberVault_, selector_);
        if (implementation != hook_) {
            revert ReserveVaultSettlementPreHookNotWired(memberVault_, selector_, implementation);
        }
    }

    /// @dev Returns zero when the call fails, the answer is not exactly one word or the word is not an address.
    function _readHook(address memberVault_, bytes4 selector_) private view returns (address) {
        if (memberVault_.code.length == 0) {
            return address(0);
        }
        (bool ok, bytes memory ret) = memberVault_.staticcall(
            abi.encodeCall(IReserveVaultMemberVault.getPreHookImplementation, (selector_))
        );
        if (!ok || ret.length != 32) {
            return address(0);
        }
        uint256 word = abi.decode(ret, (uint256));
        if (word > type(uint160).max) {
            return address(0);
        }
        return address(uint160(word));
    }

    function _isSettlementPreHook(address hook_) private view returns (bool) {
        if (hook_ == address(0) || hook_.code.length == 0) {
            return false;
        }
        (bool ok, bytes memory ret) = hook_.staticcall(
            abi.encodeCall(IReserveVaultSettlementPreHook.RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID, ())
        );
        if (!ok || ret.length != 32 || abi.decode(ret, (bytes32)) != SETTLEMENT_PRE_HOOK_ID) {
            return false;
        }
        (ok, ret) = hook_.staticcall(abi.encodeCall(IReserveVaultSettlementPreHook.MARKET_ID, ()));
        return ok && ret.length == 32 && abi.decode(ret, (uint256)) == IporFusionMarkets.RESERVE_VAULT_BOOST;
    }
}

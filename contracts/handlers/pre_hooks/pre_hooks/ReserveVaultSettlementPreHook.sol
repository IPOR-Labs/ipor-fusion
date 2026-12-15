// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {IPreHook} from "../IPreHook.sol";
import {PlasmaVault} from "../../../vaults/PlasmaVault.sol";
import {IHyperCoreCapitalFlowMarker} from "../../../fuses/reserve_vault/ext/IHyperCoreCapitalFlowMarker.sol";
import {IReserveVaultSettlementPreHook} from "../../../fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";
import {ReserveVaultHookWiringLib} from "../../../fuses/reserve_vault/lib/ReserveVaultHookWiringLib.sol";
import {ReserveVaultSettlementLib} from "../../../fuses/reserve_vault/lib/ReserveVaultSettlementLib.sol";
import {ReserveVaultStorageLib} from "../../../fuses/reserve_vault/lib/ReserveVaultStorageLib.sol";

/// @title ReserveVaultSettlementPreHook
/// @notice Pre-hook of a member vault that settles the share balances of its reserve vaults before every share-priced
///         call, so that a reserve vault is priced by the principal it has lent and not by the shares it happens to hold.
///         It optionally wraps one inner pre-hook (for example a HyperCore capital-flow hook) that runs first.
/// @dev Install it on the six share-priced selectors of the member vault: `deposit`, `depositWithPermit`, `mint`,
///      `withdraw`, `redeem` and `redeemFromRequest`. The reserve vaults are the substrates of the settlement market
///      given to the constructor. Under any other selector the hook reverts `ReserveVaultSettlementPreHookWrongSelector`.
///
///      Inner hook. When `INNER_PRE_HOOK` is not zero it is delegatecalled first and a revert of it passes through
///      unchanged; the settlement then runs on the balances that hook has refreshed. Supported inner hooks are those
///      that need no substrates of their own in this wrapper, such as the HyperCore capital-flow hooks; the gated and
///      full-refresh variants only with an empty exclusion list. A pre-hook reads its substrates under the key of its own
///      address, the wrapper has none, so the exclusion list of such a hook is lost behind the wrapper and
///      `CrosschainNavValidationPreHook` (watched vaults) and `EIP7702DelegateValidationPreHook` (whitelist) are not
///      supported. Read the current substrates of a hook before wrapping it. The hook does not call
///      `updateMarketsBalances` itself. The wrapper forwards the HyperCore capital-flow marker of the inner
///      hook, so a wrapper around a HyperCore hook is accepted wherever that marker is required; a wrapper without
///      such an inner hook has no usable marker and reverts when it is read.
///
///      Settlement. The settlement is computed from the principal of each reserve vault, the total assets of the member
///      vault (cached market balances) and the shares of all other holders. It prices on the same total assets as the call
///      only when the member vault has no instant-withdraw market (or refreshed ones): a pull from such a market books an
///      unrefreshed loss after the settlement. It assumes that the member vault charges
///      no performance or management fee that mints shares during these calls. It trusts the reserve vault to report
///      its principal honestly: the principal is read from the reserve vault itself, through its universal reader, by
///      running `readPrincipal` of this hook implementation in the reserve vault.
///
///      Insolvency. The insolvent split follows the current balances of the reserve vaults, so shares moved between
///      reserve vaults by a transfer count. A revert of a blocked withdrawal undoes the settlement of that call: only a
///      deposit, a mint or a withdrawal of a reserve vault keeps it. While the total assets do not cover the total principal, `withdraw`, `redeem` and
///      `redeemFromRequest` called by any account that is not a reserve vault revert
///      `ReserveVaultSettlementPreHookMemberInsolvent`. Deposits and mints are allowed. The caller is the direct
///      caller of the member vault; calls relayed by a context manager are therefore treated as non-reserve-vault calls.
///
///      Share count limit. When the settled share counts would not fit the arithmetic bound, nothing is settled. Only
///      `withdraw` and `redeem` called by a reserve vault pass then, without settlement and on the shares of the last
///      settlement; every other call reverts `ReserveVaultSettlementPreHookShareCountLimit`. The hook does not see the
///      amount, so the limit of the principal is enforced by the supply fuse of the reserve vault. Keep the supply cap at
///      most `2^256 - 1 - k` (`k` = share scale multiplier): with a cap of `2^256 - 1` a mint of the remaining room leaves
///      the supply at the maximum and the exit of the reserve vault panics at the limit.
///
///      Fail-closed. A reserve vault whose principal cannot be read (no code, no universal reader, a reverting read, or
///      a zero-address substrate) makes the whole call revert. A listed address that answers the read with an empty
///      ledger (for example a vault listed by mistake) has principal zero and loses all its member vault shares. With no substrates in the settlement market the hook
///      settles nothing and applies no rule of its own.
contract ReserveVaultSettlementPreHook is IPreHook, IReserveVaultSettlementPreHook {
    using Address for address;

    /// @inheritdoc IReserveVaultSettlementPreHook
    address public immutable override VERSION;
    /// @inheritdoc IReserveVaultSettlementPreHook
    uint256 public immutable override MARKET_ID;
    /// @inheritdoc IReserveVaultSettlementPreHook
    address public immutable override INNER_PRE_HOOK;

    /// @notice The HyperCore capital-flow marker of the inner hook is not available.
    /// @dev Raised when there is no inner hook, or when the inner hook reverts or answers with other than one word.
    error ReserveVaultSettlementPreHookNoCapitalFlowMarker();

    /// @param marketId_ Market whose substrates list the reserve vaults, must not be zero.
    /// @param innerPreHook_ Pre-hook delegatecalled first, zero for none; when set it must have code.
    constructor(uint256 marketId_, address innerPreHook_) {
        if (marketId_ == 0) {
            revert ReserveVaultSettlementPreHookZeroMarketId();
        }
        if (innerPreHook_ != address(0) && innerPreHook_.code.length == 0) {
            revert ReserveVaultSettlementPreHookInnerNotContract(innerPreHook_);
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        INNER_PRE_HOOK = innerPreHook_;
    }

    /// @notice Pre-hook entry point called by the member vault for the selector being executed.
    /// @dev Order: (1) selector check; (2) inner hook by delegatecall, if set; (3) settlement; (4) at the share count
    ///      limit, `withdraw` and `redeem` of a reserve vault end the hook, anything else reverts; (5) insolvency block.
    /// @param selector_ Selector of the vault function that triggered the pre-hook.
    function run(bytes4 selector_) external {
        bool isWithdraw = selector_ == PlasmaVault.withdraw.selector;
        bool isRedeem = selector_ == PlasmaVault.redeem.selector;
        bool isRedeemFromRequest = selector_ == PlasmaVault.redeemFromRequest.selector;

        if (
            !(isWithdraw ||
                isRedeem ||
                isRedeemFromRequest ||
                selector_ == PlasmaVault.deposit.selector ||
                selector_ == PlasmaVault.depositWithPermit.selector ||
                selector_ == PlasmaVault.mint.selector)
        ) {
            revert ReserveVaultSettlementPreHookWrongSelector(selector_);
        }

        if (INNER_PRE_HOOK != address(0)) {
            INNER_PRE_HOOK.functionDelegateCall(abi.encodeCall(IPreHook.run, (selector_)));
        }

        (
            bool insolvent,
            bool limitReached,
            bool callerIsReserveVault,
            uint256 totalAssets,
            uint256 totalPrincipal
        ) = ReserveVaultSettlementLib.settle(MARKET_ID, VERSION);

        if (limitReached) {
            if ((isWithdraw || isRedeem) && callerIsReserveVault) {
                return;
            }
            revert ReserveVaultSettlementPreHookShareCountLimit();
        }

        if (insolvent && (isWithdraw || isRedeem || isRedeemFromRequest) && !callerIsReserveVault) {
            revert ReserveVaultSettlementPreHookMemberInsolvent(totalAssets, totalPrincipal);
        }
    }

    /// @notice Marker identifying the reserve vault settlement hook; read by the wiring check of the supply fuse.
    /// @return Constant marker value.
    function RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID() external pure returns (bytes32) {
        return ReserveVaultHookWiringLib.SETTLEMENT_PRE_HOOK_ID;
    }

    /// @notice HyperCore capital-flow marker forwarded from the inner hook.
    /// @dev Reverts `ReserveVaultSettlementPreHookNoCapitalFlowMarker` when there is no inner hook, when the inner hook
    ///      reverts or when it does not answer with exactly one word.
    /// @return Marker of the inner hook.
    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external view returns (bytes32) {
        if (INNER_PRE_HOOK == address(0)) {
            revert ReserveVaultSettlementPreHookNoCapitalFlowMarker();
        }
        (bool ok, bytes memory ret) = INNER_PRE_HOOK.staticcall(
            abi.encodeCall(IHyperCoreCapitalFlowMarker.HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID, ())
        );
        if (!ok || ret.length != 32) {
            revert ReserveVaultSettlementPreHookNoCapitalFlowMarker();
        }
        return abi.decode(ret, (bytes32));
    }

    /// @notice Principal that a reserve vault has lent to a member vault, read in the reserve vault's own context.
    /// @dev The settlement runs this function in each reserve vault through its universal reader, so the storage read
    ///      is the reserve vault's.
    /// @param memberVault_ Member vault the principal is recorded for.
    /// @return Principal in the member vault's asset.
    function readPrincipal(address memberVault_) external view returns (uint256) {
        return ReserveVaultStorageLib.getPrincipal(memberVault_);
    }

    /// @notice Previews the settlement on the cached market balances, without refreshing them.
    /// @dev Meaningful only through `PlasmaVault.read(hook, abi.encodeCall(previewSettlement, ()))`, which runs it in the
    ///      member vault. Called directly on the hook it reads the hook's own empty storage and reverts on
    ///      `totalAssets()`.
    /// @return Preview of the settlement.
    function previewSettlement() external view returns (SettlementPreview memory) {
        return ReserveVaultSettlementLib.preview(MARKET_ID, VERSION);
    }
}

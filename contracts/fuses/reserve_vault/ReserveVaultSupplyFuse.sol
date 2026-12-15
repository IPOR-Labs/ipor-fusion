// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {IFuseCommon} from "../IFuseCommon.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {ReserveVaultStorageLib} from "./lib/ReserveVaultStorageLib.sol";
import {ReserveVaultHookWiringLib} from "./lib/ReserveVaultHookWiringLib.sol";

/// @notice Data structure for entering - depositing into - a member vault
struct ReserveVaultSupplyFuseEnterData {
    /// @dev Member vault (a Plasma Vault granted as a substrate of `MARKET_ID`)
    address vault;
    /// @dev Amount of the member vault's asset to deposit
    uint256 amount;
}

/// @notice Data structure for exiting - withdrawing principal from - a member vault
struct ReserveVaultSupplyFuseExitData {
    /// @dev Member vault (a Plasma Vault granted as a substrate of `MARKET_ID`)
    address vault;
    /// @dev Amount of the member vault's asset to withdraw; at most the principal recorded for the member vault
    uint256 amount;
}

/// @title ReserveVaultSupplyFuse
/// @notice Lends the reserve vault's assets to member vaults and takes back exactly the principal, as long as the member
///         vault holds the funds idle
/// @dev Runs by delegatecall in the reserve vault (C), managed by C's Alpha through `C.execute`. A member vault (A) is a
///      substrate of `MARKET_ID`. `enter` deposits into A and records the deposited amount as principal in C's storage
///      (`ReserveVaultStorageLib`). `exit` is one plain `withdraw` on A of at most that principal. The fuse does not
///      price the position: the settlement pre-hook of A (`ReserveVaultSettlementPreHook`) runs before every deposit and
///      withdrawal of A and sets the number of A shares that C holds so that they are worth C's principal. The exit
///      therefore needs no valuation boost, no market refresh and no clean-up step.
/// @dev Enter gate. `enter` refuses a member vault whose six share-priced selectors (`deposit`, `depositWithPermit`,
///      `mint`, `withdraw`, `redeem`, `redeemFromRequest`) do not all point to one hook that carries the settlement
///      marker, see `ReserveVaultHookWiringLib`. Without that hook C would be priced as an ordinary holder. `exit` is
///      never gated, so C can leave a member vault from which the hook was removed. The gate does not check that C is
///      a substrate of the settlement market of A.
/// @dev Liquidity rule. A must not pull liquidity from its markets (in particular not from C) during C's exit. Before
///      `withdraw` the fuse mirrors A's own threshold for a market pull (see `MEMBER_VAULT_WITHDRAW_OFFSET`) and
///      reverts with `ReserveVaultSupplyFuseInsufficientIdleLiquidity` when A would pull. This check reads A's state
///      before A's own pre-hooks run. The hard guarantee is the final check: A's asset balance after the exit must equal
///      its balance before the exit minus `amount`, otherwise `ReserveVaultSupplyFuseIdleBalanceMismatch`. A pull that
///      moved funds therefore reverts the exit; a pull attempt that brought no funds is not visible to this check.
/// @dev Assumptions, not checks. The fuse reads neither A's fees, WithdrawManager, dependency graph nor the substrates of
///      other markets. The configuration must ensure:
///      - zero fees on member vaults: performance, management (including the DAO part), withdraw and deposit fees;
///      - C holds the whitelist role on A and does not need `UPDATE_MARKETS_BALANCES_ROLE` there;
///      - C is exempt from A's redemption delay;
///      - A has no withdrawal request flow (instant withdrawals only, no released request shares);
///      - A is a Plasma Vault that runs a generation of the code in which `withdraw` pulls from its markets with the same
///        threshold as `MEMBER_VAULT_WITHDRAW_OFFSET`;
///      - the asset of A transfers exact amounts: no fee-on-transfer, no rebasing and no stETH-style rounding of a
///        transfer by a wei or two;
///      - C is granted as a substrate of the settlement market of A, otherwise A prices C as an ordinary holder.
/// @dev Not an instant-withdraw fuse: it does not implement `IFuseInstantWithdraw` and must never be put on C's
///      instant-withdraw list.
/// @author IPOR Labs
contract ReserveVaultSupplyFuse is IFuseCommon {
    using SafeERC20 for IERC20;

    /// @notice Emitted when the reserve vault deposits into a member vault
    /// @param version The address of this fuse contract version
    /// @param vault The member vault
    /// @param asset The member vault's asset
    /// @param amount The amount of the asset deposited, measured as the decrease of the reserve vault's balance
    /// @param shares The member vault shares received
    /// @param principal The principal recorded for the member vault after the deposit
    event ReserveVaultSupplyFuseEnter(
        address version,
        address vault,
        address asset,
        uint256 amount,
        uint256 shares,
        uint256 principal
    );

    /// @notice Emitted when the reserve vault withdraws principal from a member vault
    /// @param version The address of this fuse contract version
    /// @param vault The member vault
    /// @param asset The member vault's asset
    /// @param amount The amount of the asset withdrawn, exactly the requested amount
    /// @param sharesBurned The member vault shares burned by the withdrawal
    /// @param principal The principal recorded for the member vault after the exit
    event ReserveVaultSupplyFuseExit(
        address version,
        address vault,
        address asset,
        uint256 amount,
        uint256 sharesBurned,
        uint256 principal
    );

    /// @notice Thrown when the vault is not granted as a substrate of `MARKET_ID`
    /// @param action The action, "enter" or "exit"
    /// @param vault The vault
    error ReserveVaultSupplyFuseUnsupportedVault(string action, address vault);

    /// @notice Thrown when an exit asks for more than the principal recorded for the member vault
    /// @param vault The member vault
    /// @param amount The requested amount
    /// @param principal The principal recorded for the member vault
    error ReserveVaultSupplyFuseAmountExceedsPrincipal(address vault, uint256 amount, uint256 principal);

    /// @notice Thrown when the reserve vault holds no member vault shares while principal is recorded: at the start of
    ///         an exit, or when an exit would leave principal without shares
    /// @param vault The member vault
    /// @param principal The principal recorded for the member vault
    error ReserveVaultSupplyFuseNoShares(address vault, uint256 principal);

    /// @notice Thrown when the member vault's idle assets are not above the threshold at which it would pull from its
    ///         markets
    /// @param vault The member vault
    /// @param idle The member vault's balance of its asset
    /// @param required The threshold; the exit needs `idle > required`
    error ReserveVaultSupplyFuseInsufficientIdleLiquidity(address vault, uint256 idle, uint256 required);

    /// @notice Thrown when the member vault's asset balance after the exit is not its balance before minus the amount
    /// @param vault The member vault
    /// @param expected The expected balance: balance before the exit minus the amount
    /// @param actual The member vault's balance of its asset after the exit
    error ReserveVaultSupplyFuseIdleBalanceMismatch(address vault, uint256 expected, uint256 actual);

    /// @dev Mirror of `PlasmaVault.WITHDRAW_FROM_MARKETS_OFFSET`. Without released request shares,
    ///      `PlasmaVault.withdraw(assets)` pulls from its markets with `assets + WITHDRAW_FROM_MARKETS_OFFSET`, and
    ///      `_withdrawFromMarkets` pulls when that value is greater than or equal to the vault's idle balance.
    ///      The withdrawal stays on idle assets only when `idle > amount + 10`.
    uint256 private constant MEMBER_VAULT_WITHDRAW_OFFSET = 10;

    /// @notice The address of this fuse contract version
    address public immutable VERSION;

    /// @notice The reserve vault market of this fuse; its substrates are the member vaults
    uint256 public immutable MARKET_ID;

    /// @notice Sets the fuse version and the market id
    /// @param marketId_ The reserve vault market of this fuse
    constructor(uint256 marketId_) {
        VERSION = address(this);
        MARKET_ID = marketId_;
    }

    /// @notice Deposits the reserve vault's assets into a member vault and records them as principal
    /// @dev `amount == 0` is a no-op. The vault must be a granted substrate and must have the settlement pre-hook on its
    ///      six share-priced selectors (`ReserveVaultHookWiringLib.requireSettlementWired`, which reverts with
    ///      `ReserveVaultSettlementPreHookNotWired`). The amount is not clamped to the reserve vault's balance (the
    ///      deposit reverts when the balance is too low) and there is no minimum of shares: the settlement keeps the
    ///      shares worth the principal as long as they are non-zero, and a Plasma Vault reverts a deposit that mints
    ///      zero shares (`NoSharesToDeposit`). The principal grows by the measured decrease of the reserve vault's
    ///      balance, which the allowance caps at `amount`; any allowance left after the deposit is reset to zero.
    /// @param data_ The member vault and the amount of its asset to deposit
    function enter(ReserveVaultSupplyFuseEnterData calldata data_) external {
        address vault = data_.vault;
        uint256 amount = data_.amount;

        if (amount == 0) {
            return;
        }

        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, vault)) {
            revert ReserveVaultSupplyFuseUnsupportedVault("enter", vault);
        }

        ReserveVaultHookWiringLib.requireSettlementWired(vault);

        address asset = IERC4626(vault).asset();
        uint256 balanceBefore = IERC20(asset).balanceOf(address(this));

        IERC20(asset).forceApprove(vault, amount);

        uint256 shares = IERC4626(vault).deposit(amount, address(this));

        uint256 deposited = balanceBefore - IERC20(asset).balanceOf(address(this));
        uint256 principal = ReserveVaultStorageLib.increasePrincipal(vault, deposited);

        if (IERC20(asset).allowance(address(this), vault) != 0) {
            IERC20(asset).forceApprove(vault, 0);
        }

        emit ReserveVaultSupplyFuseEnter(VERSION, vault, asset, deposited, shares, principal);
    }

    /// @notice Withdraws exactly `amount` of principal from a member vault with one `withdraw`
    /// @dev Sequence:
    ///      1. `amount == 0` is a no-op; the vault must be a granted substrate; `amount > principal` reverts (no clamp,
    ///         no "max" value); zero shares with principal recorded revert with `ReserveVaultSupplyFuseNoShares`.
    ///      2. Liquidity precondition: revert when the member vault's idle balance is not above `amount + 10` (see
    ///         `MEMBER_VAULT_WITHDRAW_OFFSET`). Nothing has changed up to here.
    ///      3. `withdraw(amount)` to the reserve vault. The settlement pre-hook of the member vault runs inside it, before
    ///         the vault prices the call.
    ///      4. The principal decreases by `amount`.
    ///      5. Post-conditions: principal > 0 with zero shares left reverts with `ReserveVaultSupplyFuseNoShares`; the
    ///         member vault's asset balance must equal its balance before the exit minus `amount`, otherwise
    ///         `ReserveVaultSupplyFuseIdleBalanceMismatch`.
    ///      6. `ReserveVaultSupplyFuseExit` is emitted.
    /// @dev The exit is not gated on the hook wiring. After a full exit shares worth nothing can remain; the next
    ///      settlement burns them.
    /// @param data_ The member vault and the amount of its asset to withdraw
    function exit(ReserveVaultSupplyFuseExitData calldata data_) external {
        address vault = data_.vault;
        uint256 amount = data_.amount;

        if (amount == 0) {
            return;
        }

        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, vault)) {
            revert ReserveVaultSupplyFuseUnsupportedVault("exit", vault);
        }

        uint256 principal = ReserveVaultStorageLib.getPrincipal(vault);

        if (amount > principal) {
            revert ReserveVaultSupplyFuseAmountExceedsPrincipal(vault, amount, principal);
        }

        if (IERC4626(vault).balanceOf(address(this)) == 0) {
            revert ReserveVaultSupplyFuseNoShares(vault, principal);
        }

        address asset = IERC4626(vault).asset();
        uint256 idleBefore = IERC20(asset).balanceOf(vault);

        _checkIdleLiquidity(vault, idleBefore, amount + MEMBER_VAULT_WITHDRAW_OFFSET);

        uint256 sharesBurned = IERC4626(vault).withdraw(amount, address(this), address(this));

        principal = ReserveVaultStorageLib.decreasePrincipal(vault, amount);

        _checkPostConditions(vault, asset, principal, idleBefore - amount);

        emit ReserveVaultSupplyFuseExit(VERSION, vault, asset, amount, sharesBurned, principal);
    }

    /// @notice Returns the principal that a reserve vault recorded for a member vault
    /// @dev Meant to run in the reserve vault's context, through its UniversalReader:
    ///      `UniversalReader(reserveVault).read(address(fuse), abi.encodeCall(ReserveVaultSupplyFuse.getPrincipal,
    ///      (memberVault)))`. Called directly on the fuse it reads the fuse's own storage and returns 0.
    /// @param vault_ The member vault
    /// @return The principal, in the member vault's asset
    function getPrincipal(address vault_) external view returns (uint256) {
        return ReserveVaultStorageLib.getPrincipal(vault_);
    }

    /// @notice Post-conditions of the exit: principal never left without shares, and the member vault paid only `amount`
    /// @param vault_ The member vault
    /// @param asset_ The member vault's asset
    /// @param principal_ The principal after the exit
    /// @param expectedIdle_ The member vault's asset balance before the exit minus the amount
    function _checkPostConditions(
        address vault_,
        address asset_,
        uint256 principal_,
        uint256 expectedIdle_
    ) private view {
        if (principal_ > 0 && IERC4626(vault_).balanceOf(address(this)) == 0) {
            revert ReserveVaultSupplyFuseNoShares(vault_, principal_);
        }

        uint256 idleAfter = IERC20(asset_).balanceOf(vault_);

        if (idleAfter != expectedIdle_) {
            revert ReserveVaultSupplyFuseIdleBalanceMismatch(vault_, expectedIdle_, idleAfter);
        }
    }

    /// @notice Liquidity precondition: reverts when the member vault would pull from its markets
    /// @dev Mirrors `PlasmaVault._withdrawFromMarkets`: it returns on a zero target and pulls when the target is greater
    ///      than or equal to the idle balance. A non-zero target therefore needs `idle > required`; the target of
    ///      `withdraw` is never zero.
    /// @param vault_ The member vault
    /// @param idle_ The member vault's balance of its asset
    /// @param required_ The member vault's pull target for the call that follows
    function _checkIdleLiquidity(address vault_, uint256 idle_, uint256 required_) private pure {
        if (required_ != 0 && idle_ <= required_) {
            revert ReserveVaultSupplyFuseInsufficientIdleLiquidity(vault_, idle_, required_);
        }
    }
}

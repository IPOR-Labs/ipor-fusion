// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IMorpho} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {IFuseCommon} from "../IFuseCommon.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {CallbackData} from "../../libraries/CallbackHandlerLib.sol";

/// @notice Data for entering the Lista Lending flash loan fuse
struct ListaLendingFlashLoanFuseEnterData {
    /// @notice The address of the token to be borrowed in the flash loan
    address token;
    /// @notice The amount of tokens to borrow in the flash loan
    uint256 amount;
    /// @notice Encoded FuseAction[] array executed in the flash loan callback
    bytes callbackFuseActionsData;
}

/**
 * @title Fuse for executing Lista Lending flash loans
 * @notice Borrows tokens from the Lista Lending core (Moolah, BNB Chain) via its Morpho-compatible flash loan and
 *         repays them in the same transaction
 * @dev Moolah's `flashLoan(address,uint256,bytes)` has the Morpho Blue ABI, but its callback is renamed to
 *      `onMoolahFlashLoan(uint256,bytes)` (selector 0x13a1a562), so the vault needs its own handler: register
 *      CallbackHandlerMoolah with `updateCallbackHandler(handler, Moolah, 0x13a1a562)`. The callback sender is Moolah.
 *      Without that registration the callback reverts the whole `execute` with `HandlerNotFound`.
 * @dev Lista rules that apply to every flash loan and are passed through unchanged:
 *      - `flashLoan` is `whenNotPaused`: while Lista's PAUSER role has Moolah paused, the call reverts with
 *        `EnforcedPause()` and no flash loan is possible;
 *      - Lista's MANAGER role keeps a per-token flash-loan blacklist (`flashLoanTokenBlacklist`); a blacklisted token
 *        reverts with "token blacklisted", even when it is granted in this market;
 *      - Moolah rejects a zero amount ("zero assets"), which is why this fuse returns early without a call.
 * @dev The flash loan is fee-free: Moolah's `flashLoan` (implementation 0x9321587EA0DC8247f8F03E8696C047b2713bB79A,
 *      read 2026-12-02) transfers `assets`, runs the callback and pulls back exactly `assets`, which is why exactly
 *      `amount` is approved. Moolah's per-market fee is the interest fee, unrelated to flash loans. A flash-loan fee
 *      would need an upgrade of Moolah by Lista's TimeLock (24 h); the repayment pull would then exceed the allowance
 *      and the whole `execute` would revert (fail closed, no value moved), and a new fuse version would be needed.
 * @dev Substrates of the market are token addresses (substrate-as-asset). No transient variants are provided.
 */
contract ListaLendingFlashLoanFuse is IFuseCommon {
    using SafeERC20 for ERC20;

    /// @notice Address of this fuse contract version
    /// @dev Immutable value set in constructor, used for tracking and versioning
    address public immutable VERSION;

    /// @notice Market ID this fuse operates on
    /// @dev Immutable value set in constructor, used to retrieve market substrates (token addresses)
    uint256 public immutable MARKET_ID;

    /// @notice Lista Lending core contract (Moolah, Morpho-compatible ABI)
    /// @dev Immutable value set in constructor
    IMorpho public immutable MOOLAH;

    /// @notice Thrown when an unsupported token is used for flash loan
    /// @param token The address of the token that is not granted as a substrate
    error ListaLendingFlashLoanFuseUnsupportedToken(address token);

    /// @notice Emitted when a flash loan is executed
    /// @param version The address of this fuse contract version
    /// @param asset The address of the token borrowed
    /// @param amount The amount of tokens borrowed
    event ListaLendingFlashLoanFuseEnter(address version, address asset, uint256 amount);

    /**
     * @notice Initializes the fuse with a market ID and the Moolah address
     * @param marketId_ The market ID used to identify the token substrates
     * @param moolah_ The address of the Lista Lending core contract (Moolah)
     * @dev Reverts with `Errors.WrongValue` when `marketId_` is zero and with `Errors.WrongAddress` when `moolah_`
     *      is the zero address
     */
    constructor(uint256 marketId_, address moolah_) {
        if (marketId_ == 0) {
            revert Errors.WrongValue();
        }
        if (moolah_ == address(0)) {
            revert Errors.WrongAddress();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        MOOLAH = IMorpho(moolah_);
    }

    /**
     * @notice Executes a flash loan from Moolah
     * @param data_ Token, amount and callback actions
     * @return asset The address of the token borrowed
     * @return amount The amount of tokens borrowed
     * @dev Returns early without any call when the amount is zero. Otherwise checks the token substrate,
     *      calls flashLoan with CallbackData (the handler approves Moolah for exactly the borrowed amount, which
     *      Moolah pulls back as the repayment) and resets the allowance to zero afterwards.
     */
    function enter(ListaLendingFlashLoanFuseEnterData memory data_) public returns (address asset, uint256 amount) {
        if (data_.amount == 0) {
            asset = data_.token;
            amount = 0;
            emit ListaLendingFlashLoanFuseEnter(VERSION, asset, amount);
            return (asset, amount);
        }

        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, data_.token)) {
            revert ListaLendingFlashLoanFuseUnsupportedToken(data_.token);
        }

        MOOLAH.flashLoan(
            data_.token,
            data_.amount,
            abi.encode(
                CallbackData({
                    asset: data_.token,
                    addressToApprove: address(MOOLAH),
                    amountToApprove: data_.amount,
                    actionData: data_.callbackFuseActionsData
                })
            )
        );

        ERC20(data_.token).forceApprove(address(MOOLAH), 0);

        asset = data_.token;
        amount = data_.amount;

        emit ListaLendingFlashLoanFuseEnter(VERSION, asset, amount);
    }
}

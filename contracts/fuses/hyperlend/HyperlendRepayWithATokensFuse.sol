// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import {IporMath} from "../../libraries/math/IporMath.sol";
import {PlasmaVaultConfigLib} from "../../libraries/PlasmaVaultConfigLib.sol";
import {IFuseCommon} from "../IFuseCommon.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {IHyperlendPoolDataProvider} from "./ext/IHyperlendPoolDataProvider.sol";
import {IHyperlendPool} from "./ext/IHyperlendPool.sol";
import {IHyperlendPoolAddressesProvider} from "./ext/IHyperlendPoolAddressesProvider.sol";
import {IHyperCorePendingSafeFuse} from "../../interfaces/IHyperCorePendingSafeFuse.sol";

/// @notice Structure for entering (repay with aTokens) to the Hyperlend protocol
struct HyperlendRepayWithATokensFuseEnterData {
    /// @notice asset address whose variable debt will be repaid with the caller's aTokens
    address asset;
    /// @notice requested repay amount. The fuse caps it to the caller's current aToken balance
    /// (type(uint256).max is forwarded to Hyperlend unchanged, so the pool decides the result; the outcome with a zero
    /// aToken balance or a zero debt is pinned by a fork test).
    uint256 amount;
    /// @notice minimum amount that MUST actually be repaid, otherwise the call reverts.
    /// Protects strategies from prior swap slippage leaving too few aTokens on the vault.
    uint256 minAmount;
}

/// @title Fuse Hyperlend Repay With aTokens protocol responsible for repaying variable debt using the caller's aTokens on the Hyperlend protocol based on preconfigured market substrates
/// @notice Fuse for Hyperlend protocol responsible for calling `IHyperlendPool.repayWithATokens` so that an existing variable debt position is settled directly against the PlasmaVault's aToken balance, without withdrawing the underlying asset
/// @dev Substrates in this fuse are the assets that are used in the Hyperlend protocol for a given MARKET_ID
/// @dev The operation is terminal; this fuse exposes only `enter()`. Repaying debt has no symmetric inverse — to open a new borrow afterwards, strategies must explicitly call `HyperlendBorrowFuse.enter()`
/// @author IPOR Labs
contract HyperlendRepayWithATokensFuse is IFuseCommon, IHyperCorePendingSafeFuse {
    /// @notice interest rate mode = 2 in Hyperlend means variable interest rate.
    uint256 public constant INTEREST_RATE_MODE = 2;

    /// @notice The address of the version of the Fuse
    address public immutable VERSION;
    /// @notice The Market ID associated with the Fuse
    uint256 public immutable MARKET_ID;

    /// @notice The address of the Hyperlend Pool Addresses Provider
    address public immutable HYPERLEND_POOL_ADDRESSES_PROVIDER;

    /// @notice Emitted when entering the Hyperlend repay-with-aTokens fuse
    /// @param version The address of the fuse version
    /// @param asset The address of the asset whose debt was repaid
    /// @param amountRequested The amount passed to the fuse as the repay request (may be type(uint256).max)
    /// @param minAmount The minimum amount required to be repaid (slippage guard)
    /// @param amountRepaid The amount actually repaid by Hyperlend (may be smaller than amountRequested when it is capped to the aToken balance or to the outstanding debt)
    event HyperlendRepayWithATokensFuseEnter(
        address version,
        address asset,
        uint256 amountRequested,
        uint256 minAmount,
        uint256 amountRepaid
    );

    /// @notice Error thrown when an unsupported asset is used in enter operation
    /// @param action The action being performed ("enter")
    /// @param asset The address of the unsupported asset
    error HyperlendRepayWithATokensFuseUnsupportedAsset(string action, address asset);

    /// @notice Error thrown when the actually-repaid amount is strictly below the requested minimum
    /// @param asset The address of the asset whose debt was repaid
    /// @param minAmount The minimum amount that had to be repaid for the call to succeed
    /// @param amountRepaid The amount actually repaid by Hyperlend
    error HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum(address asset, uint256 minAmount, uint256 amountRepaid);

    /// @notice Constructor for HyperlendRepayWithATokensFuse
    /// @param marketId_ The Market ID associated with the Fuse
    /// @param poolAddressesProvider_ The address of the Hyperlend Pool Addresses Provider
    constructor(uint256 marketId_, address poolAddressesProvider_) {
        if (marketId_ == 0) {
            revert Errors.WrongValue();
        }
        if (poolAddressesProvider_ == address(0)) {
            revert Errors.WrongAddress();
        }
        VERSION = address(this);
        MARKET_ID = marketId_;
        HYPERLEND_POOL_ADDRESSES_PROVIDER = poolAddressesProvider_;
    }

    /// @inheritdoc IHyperCorePendingSafeFuse
    /// @dev Answers `true` only for `enter`, the single entry function of this fuse. It repays debt by burning the
    ///      aTokens of the vault, so it lowers debt and collateral together without pulling any underlying into or out
    ///      of the vault and cannot open or increase exposure, which also makes it safe in a Core->EVM bridge window.
    ///      Every other selector answers `false`: the fuse exposes no other entry function.
    function isHyperCorePendingSafe(bytes4 selector_) external pure override returns (bool) {
        return selector_ == this.enter.selector;
    }

    /// @notice Repays variable debt on Hyperlend by burning the caller's aTokens
    /// @dev The effective repay amount is `min(data_.amount, aTokenBalance)`; `type(uint256).max`
    /// is forwarded to Hyperlend unchanged, so the pool decides what is repaid (the full outstanding debt, limited by
    /// the aToken balance). What the pool does with `max` when the aToken balance or the debt is zero is not decided
    /// here; a fork test pins the observed result.
    /// @dev `data_.minAmount` is a slippage guard against prior swaps leaving too few aTokens on
    /// the vault: if Hyperlend reports a repaid amount strictly below `minAmount`, the call reverts.
    /// @dev A zero `data_.amount` is a silent no-op (no substrate check, no event) only when `data_.minAmount` is also zero;
    /// with `data_.minAmount > 0` it reverts with `HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum(asset, minAmount, 0)`,
    /// consistent with a zero outcome produced by the aToken balance clip.
    /// @dev No token approval is needed: `repayWithATokens` burns aTokens directly from the caller
    /// (the PlasmaVault under delegatecall) through the aToken's Pool-only burn path.
    /// @param data_ Enter data containing the asset address, the requested repay amount and the minimum repay amount
    function enter(HyperlendRepayWithATokensFuseEnterData memory data_) external {
        if (data_.amount == 0) {
            if (data_.minAmount > 0) {
                revert HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum(data_.asset, data_.minAmount, 0);
            }
            return;
        }

        if (!PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, data_.asset)) {
            revert HyperlendRepayWithATokensFuseUnsupportedAsset("enter", data_.asset);
        }

        IHyperlendPoolAddressesProvider addressesProvider = IHyperlendPoolAddressesProvider(
            HYPERLEND_POOL_ADDRESSES_PROVIDER
        );

        (address aTokenAddress, , ) = IHyperlendPoolDataProvider(addressesProvider.getPoolDataProvider())
            .getReserveTokensAddresses(data_.asset);

        uint256 aTokenBalance = ERC20(aTokenAddress).balanceOf(address(this));

        /// @dev for type(uint256).max forward unchanged and let the pool decide; otherwise cap to balance
        uint256 finalAmount = data_.amount == type(uint256).max
            ? type(uint256).max
            : IporMath.min(data_.amount, aTokenBalance);

        if (finalAmount == 0) {
            if (data_.minAmount > 0) {
                revert HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum(data_.asset, data_.minAmount, 0);
            }
            return;
        }

        uint256 repaidAmount = IHyperlendPool(addressesProvider.getPool()).repayWithATokens(
            data_.asset,
            finalAmount,
            INTEREST_RATE_MODE
        );

        if (repaidAmount < data_.minAmount) {
            revert HyperlendRepayWithATokensFuseRepaidAmountBelowMinimum(data_.asset, data_.minAmount, repaidAmount);
        }

        emit HyperlendRepayWithATokensFuseEnter(VERSION, data_.asset, data_.amount, data_.minAmount, repaidAmount);
    }
}

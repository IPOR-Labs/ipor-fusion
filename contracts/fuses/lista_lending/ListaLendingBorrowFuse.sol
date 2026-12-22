// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.30;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IMorpho, MarketParams, Id, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";
import {MorphoBalancesLib} from "@morpho-org/morpho-blue/src/libraries/periphery/MorphoBalancesLib.sol";
import {SharesMathLib} from "@morpho-org/morpho-blue/src/libraries/SharesMathLib.sol";

import {IFuseCommon} from "../IFuseCommon.sol";
import {Errors} from "../../libraries/errors/Errors.sol";
import {ListaLendingSubstrateLib} from "./lib/ListaLendingSubstrateLib.sol";

/// @notice Data for entering (borrow) the Lista Lending core
struct ListaLendingBorrowFuseEnterData {
    /// @notice The Lista Lending market id (bytes32)
    bytes32 marketId;
    /// @notice The amount to borrow, in loan token units (decimals of the loan token); 0 when borrowing by shares
    uint256 assets;
    /// @notice The borrow shares to mint, in core share units (not token units); 0 when borrowing by assets
    uint256 shares;
}

/// @notice Data for exiting (repay) the Lista Lending core
struct ListaLendingBorrowFuseExitData {
    /// @notice The Lista Lending market id (bytes32)
    bytes32 marketId;
    /// @notice The amount to repay, in loan token units; a value at or above the current debt repays the whole debt by shares
    uint256 assets;
    /// @notice The borrow shares to repay, in core share units (not token units); trimmed to the position borrow shares and takes precedence over assets
    uint256 shares;
}

/**
 * @title Fuse for borrowing from and repaying to Lista Lending markets
 * @notice Enter borrows only against approved collateral; exit repays with the market word only
 * @dev Enter requires the market word AND the collateral word of the market's collateralToken, so debt always has
 *      priced collateral. Exit requires only the market word, because repaying only lowers risk.
 *      Core errors (insufficient collateral, minimum loan, pause, whitelist and broker rules, ...) are passed
 *      through untouched. Enter passes assets and shares to the core as given; the core rejects an
 *      input that sets both or neither. A full repay goes by shares so that no dust remains. No transient variants
 *      are provided.
 */
contract ListaLendingBorrowFuse is IFuseCommon {
    using SafeERC20 for ERC20;
    using SharesMathLib for uint256;

    /// @notice Address of this fuse contract version
    /// @dev Immutable value set in constructor, used for tracking and versioning
    address public immutable VERSION;

    /// @notice Market ID this fuse operates on
    /// @dev Immutable value set in constructor, used to retrieve market and collateral substrates
    uint256 public immutable MARKET_ID;

    /// @notice Lista Lending core contract (Morpho-compatible)
    /// @dev Immutable value set in constructor
    IMorpho public immutable MOOLAH;

    /// @notice Emitted when assets are borrowed from the Lista Lending core
    /// @param version The address of this fuse contract version
    /// @param market The Lista Lending market id
    /// @param assets The amount of loan tokens borrowed
    /// @param shares The amount of borrow shares minted
    event ListaLendingBorrowFuseEnter(address version, bytes32 market, uint256 assets, uint256 shares);

    /// @notice Emitted when debt is repaid to the Lista Lending core
    /// @param version The address of this fuse contract version
    /// @param market The Lista Lending market id
    /// @param assets The amount of loan tokens repaid
    /// @param shares The amount of borrow shares repaid
    event ListaLendingBorrowFuseExit(address version, bytes32 market, uint256 assets, uint256 shares);

    /// @notice Thrown when the market word is not granted as a substrate
    /// @param action The action being performed ("enter" or "exit")
    /// @param marketId The market id that is not granted
    error ListaLendingBorrowFuseUnsupportedMarket(string action, bytes32 marketId);

    /// @notice Thrown when the collateral token of the market is not granted as a collateral substrate
    /// @param token The collateral token that is not granted
    error ListaLendingBorrowFuseUnsupportedCollateral(address token);

    /**
     * @notice Initializes the fuse with a market ID and the Lista Lending core address
     * @param marketId_ The market ID used to identify the substrates
     * @param moolah_ The address of the Lista Lending core contract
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
     * @notice Borrows loan tokens from a Lista Lending market to the vault
     * @param data_ Market id and either assets or shares to borrow
     * @return market The market id
     * @return assets The amount of loan tokens borrowed
     * @return shares The amount of borrow shares minted
     * @dev Returns without any call when both assets and shares are zero. Requires the market word and the
     *      collateral word of the market's collateralToken.
     */
    function enter(
        ListaLendingBorrowFuseEnterData memory data_
    ) public returns (bytes32 market, uint256 assets, uint256 shares) {
        if (data_.assets == 0 && data_.shares == 0) {
            return (bytes32(0), 0, 0);
        }

        if (!ListaLendingSubstrateLib.isMarketGranted(MARKET_ID, data_.marketId)) {
            revert ListaLendingBorrowFuseUnsupportedMarket("enter", data_.marketId);
        }

        MarketParams memory marketParams = MOOLAH.idToMarketParams(Id.wrap(data_.marketId));

        if (!ListaLendingSubstrateLib.isCollateralGranted(MARKET_ID, marketParams.collateralToken)) {
            revert ListaLendingBorrowFuseUnsupportedCollateral(marketParams.collateralToken);
        }

        (assets, shares) = MOOLAH.borrow(marketParams, data_.assets, data_.shares, address(this), address(this));

        market = data_.marketId;

        emit ListaLendingBorrowFuseEnter(VERSION, market, assets, shares);
    }

    /**
     * @notice Repays debt of the vault in a Lista Lending market
     * @param data_ Market id and either assets or shares to repay
     * @return market The market id
     * @return assets The amount of loan tokens repaid
     * @return shares The amount of borrow shares repaid
     * @dev Requires only the market word. Returns without any call when both inputs are zero or the vault has
     *      no debt. When shares > 0 it repays min(shares, position borrow shares) by shares. Otherwise, when
     *      assets is at or above the current expected debt it repays the whole debt by shares; else it repays
     *      the given assets. The loan token allowance for the core is raised to the maximum for the repay and
     *      reset to zero right after.
     */
    function exit(
        ListaLendingBorrowFuseExitData memory data_
    ) public returns (bytes32 market, uint256 assets, uint256 shares) {
        if (data_.assets == 0 && data_.shares == 0) {
            return (bytes32(0), 0, 0);
        }

        if (!ListaLendingSubstrateLib.isMarketGranted(MARKET_ID, data_.marketId)) {
            revert ListaLendingBorrowFuseUnsupportedMarket("exit", data_.marketId);
        }

        Id id = Id.wrap(data_.marketId);
        MarketParams memory marketParams = MOOLAH.idToMarketParams(id);
        Position memory position = MOOLAH.position(id, address(this));

        uint256 borrowShares = uint256(position.borrowShares);
        if (borrowShares == 0) {
            return (bytes32(0), 0, 0);
        }

        uint256 repayAssets;
        uint256 repayShares;

        if (data_.shares > 0) {
            repayShares = data_.shares < borrowShares ? data_.shares : borrowShares;
        } else if (data_.assets >= _currentDebtAssets(marketParams, borrowShares)) {
            repayShares = borrowShares;
        } else {
            repayAssets = data_.assets;
        }

        /// @dev Maximum allowance because the exact assets of a by-shares repay are known only to the core
        ERC20(marketParams.loanToken).forceApprove(address(MOOLAH), type(uint256).max);

        (assets, shares) = MOOLAH.repay(marketParams, repayAssets, repayShares, address(this), bytes(""));

        ERC20(marketParams.loanToken).forceApprove(address(MOOLAH), 0);

        market = data_.marketId;

        emit ListaLendingBorrowFuseExit(VERSION, market, assets, shares);
    }

    /**
     * @notice Current debt of the vault in a market in loan token units, with interest accrued up to this block
     * @param marketParams_ Parameters of the market
     * @param borrowShares_ Borrow shares of the vault in the market
     * @return The debt in loan token units, rounded up
     * @dev Uses only the core `market()` view and the interest rate model view (through the market balances helper).
     *      It does not read the core storage slots directly, because Moolah has a different storage layout.
     */
    function _currentDebtAssets(
        MarketParams memory marketParams_,
        uint256 borrowShares_
    ) private view returns (uint256) {
        (, , uint256 totalBorrowAssets, uint256 totalBorrowShares) = MorphoBalancesLib.expectedMarketBalances(
            MOOLAH,
            marketParams_
        );
        return borrowShares_.toAssetsUp(totalBorrowAssets, totalBorrowShares);
    }
}

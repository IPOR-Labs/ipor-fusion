// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ValdoraRedemptionRequest} from "../../../contracts/fuses/valdora/ext/IValdoraVault.sol";
import {IValdoraVaultTest, IChainlinkFeedTest} from "./ValdoraTestInterfaces.sol";

/// @title ValdoraNavCalculator
/// @notice Independent NAV calculator for the Valdora fork tests. It reads the raw state of the Valdora vault
///         (`latestAum`, `totalSupply`, share and token balances, all requests the executor made according to Valdora
///         itself) and a Chainlink feed, and does its own arithmetic. It calls no Valdora fuse, no balance fuse and no
///         `assetForShares` of the vault, and it never reads the pending list stored in the Plasma Vault.
/// @dev Conventions: the value of the shares is `shares * latestAum / totalSupply` rounded down (the same rounding the
///      Valdora vault applies); a request counts with its recorded `assetAmount` only while its status is Pending (0).
///      The calculator assumes the request-queue vault type (1) where the AUM available for pricing equals
///      `latestAum` (no locked reward). Amounts are converted to USD (WAD) with the feed answer, rounded down.
library ValdoraNavCalculator {
    /// @dev Page size of `userRequests` (the vault clamps a limit above this value).
    uint256 private constant PAGE = 100;

    /// @notice The feed answered zero or a negative value.
    /// @param feed Feed address.
    /// @param answer The answer.
    error InvalidFeedAnswer(address feed, int256 answer);

    /// @notice Value of `shares_` of a Valdora vault in the asset of the vault, from the raw AUM and supply.
    /// @param valdoraVault_ Valdora vault.
    /// @param shares_ Share amount.
    /// @return Asset amount, rounded down; zero when the supply is zero.
    function sharesValue(address valdoraVault_, uint256 shares_) internal view returns (uint256) {
        uint256 supply = IERC20(valdoraVault_).totalSupply();
        if (supply == 0 || shares_ == 0) {
            return 0;
        }
        return Math.mulDiv(shares_, IValdoraVaultTest(valdoraVault_).latestAum(), supply);
    }

    /// @notice Sum of the recorded asset amounts of the requests of `account_` that Valdora still shows as pending.
    /// @dev Reads every request of the account (all statuses, in pages) from the Valdora vault, not from any list kept
    ///      by the Plasma Vault. Requests with status 1, 2 and 3 (fulfilled, rejected, cancelled) do not count.
    /// @param valdoraVault_ Valdora vault.
    /// @param account_ The requester (the executor).
    /// @return pending_ Sum of `assetAmount` of the pending requests.
    function pendingAmount(address valdoraVault_, address account_) internal view returns (uint256 pending_) {
        uint256 total = IValdoraVaultTest(valdoraVault_).userRequestCount(account_);
        for (uint256 offset; offset < total; offset += PAGE) {
            ValdoraRedemptionRequest[] memory page = IValdoraVaultTest(valdoraVault_).userRequests(
                account_,
                offset,
                PAGE
            );
            for (uint256 i; i < page.length; ++i) {
                if (page[i].status == 0) {
                    pending_ += page[i].assetAmount;
                }
            }
        }
    }

    /// @notice Number of requests of `account_` that Valdora still shows as pending.
    /// @param valdoraVault_ Valdora vault.
    /// @param account_ The requester (the executor).
    /// @return count_ Number of pending requests.
    function pendingCount(address valdoraVault_, address account_) internal view returns (uint256 count_) {
        uint256 total = IValdoraVaultTest(valdoraVault_).userRequestCount(account_);
        for (uint256 offset; offset < total; offset += PAGE) {
            ValdoraRedemptionRequest[] memory page = IValdoraVaultTest(valdoraVault_).userRequests(
                account_,
                offset,
                PAGE
            );
            for (uint256 i; i < page.length; ++i) {
                if (page[i].status == 0) {
                    ++count_;
                }
            }
        }
    }

    /// @notice Total position of `account_` in `asset_`, over the given Valdora vaults: the share value and the
    ///         pending requests of every vault whose asset is `asset_`, plus the balance of `asset_` held by the
    ///         account, counted once however many vaults share the asset.
    /// @param valdoraVaults_ Valdora vaults granted to the Plasma Vault.
    /// @param account_ The executor.
    /// @param asset_ Asset to total.
    /// @return amount_ Amount in `asset_` units.
    function positionInAsset(
        address[] memory valdoraVaults_,
        address account_,
        address asset_
    ) internal view returns (uint256 amount_) {
        for (uint256 i; i < valdoraVaults_.length; ++i) {
            address v = valdoraVaults_[i];
            if (IValdoraVaultTest(v).asset() != asset_) {
                continue;
            }
            amount_ += sharesValue(v, IERC20(v).balanceOf(account_));
            amount_ += pendingAmount(v, account_);
        }
        amount_ += IERC20(asset_).balanceOf(account_);
    }

    /// @notice Distinct assets of the given Valdora vaults, in order of first appearance.
    /// @param valdoraVaults_ Valdora vaults.
    /// @return assets_ Distinct assets.
    function distinctAssets(address[] memory valdoraVaults_) internal view returns (address[] memory assets_) {
        address[] memory buffer = new address[](valdoraVaults_.length);
        uint256 count;
        for (uint256 i; i < valdoraVaults_.length; ++i) {
            address a = IValdoraVaultTest(valdoraVaults_[i]).asset();
            bool seen;
            for (uint256 j; j < count; ++j) {
                if (buffer[j] == a) {
                    seen = true;
                    break;
                }
            }
            if (!seen) {
                buffer[count++] = a;
            }
        }
        assets_ = new address[](count);
        for (uint256 k; k < count; ++k) {
            assets_[k] = buffer[k];
        }
    }

    /// @notice Latest answer and decimals of a Chainlink feed.
    /// @param feed_ Feed address.
    /// @return price_ Positive answer.
    /// @return decimals_ Feed decimals.
    function feedPrice(address feed_) internal view returns (uint256 price_, uint8 decimals_) {
        (, int256 answer, , , ) = IChainlinkFeedTest(feed_).latestRoundData();
        if (answer <= 0) {
            revert InvalidFeedAnswer(feed_, answer);
        }
        price_ = uint256(answer);
        decimals_ = IChainlinkFeedTest(feed_).decimals();
    }

    /// @notice USD value (WAD) of an amount of a token.
    /// @param amount_ Amount in token units.
    /// @param tokenDecimals_ Decimals of the token.
    /// @param feed_ Chainlink USD feed of the token.
    /// @return USD value with 18 decimals, rounded down.
    function amountToUsd(uint256 amount_, uint256 tokenDecimals_, address feed_) internal view returns (uint256) {
        if (amount_ == 0) {
            return 0;
        }
        (uint256 price, uint8 feedDecimals) = feedPrice(feed_);
        return Math.mulDiv(amount_ * price, 1e18, 10 ** (tokenDecimals_ + feedDecimals));
    }

    /// @notice Amount of a token worth `usd_` (WAD).
    /// @param usd_ USD value with 18 decimals.
    /// @param tokenDecimals_ Decimals of the token.
    /// @param feed_ Chainlink USD feed of the token.
    /// @return Amount in token units, rounded down.
    function usdToAmount(uint256 usd_, uint256 tokenDecimals_, address feed_) internal view returns (uint256) {
        if (usd_ == 0) {
            return 0;
        }
        (uint256 price, uint8 feedDecimals) = feedPrice(feed_);
        return Math.mulDiv(usd_, 10 ** (tokenDecimals_ + feedDecimals), price * 1e18);
    }

    /// @notice Decimals of a token.
    function decimalsOf(address token_) internal view returns (uint256) {
        return IERC20Metadata(token_).decimals();
    }
}

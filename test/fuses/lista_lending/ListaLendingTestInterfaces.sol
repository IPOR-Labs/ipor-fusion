// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {MarketParams, Market, Id} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

/// @title IMoolahTest
/// @notice Administrative and read-only functions of Moolah (Lista Lending core) that only the tests use.
/// @dev Morpho Blue functions are used through `IMorpho`; `providers` and `brokers` through `IMoolah` (contracts).
interface IMoolahTest {
    function paused() external view returns (bool);

    function pause() external;

    function unpause() external;

    function setWhiteList(Id id, address account, bool isAddition) external;

    function setVaultBlacklist(address account, bool isBlacklisted) external;

    function setFlashLoanTokenBlacklist(address token, bool isBlacklisted) external;

    function setProvider(Id id, address provider, bool isAddition) external;

    function setMarketBroker(Id id, address broker, bool isAddition) external;

    function minLoan(MarketParams memory marketParams) external view returns (uint256);

    function isHealthy(MarketParams memory marketParams, Id id, address borrower) external view returns (bool);

    function hasRole(bytes32 role, address account) external view returns (bool);

    function getLiquidationWhitelist(Id id) external view returns (address[] memory);
}

/// @title IListaOracleTest
/// @notice Oracle interface of Lista (ResilientOracle): `peek(asset)` returns the USD price with 8 decimals.
interface IListaOracleTest {
    function peek(address asset) external view returns (uint256);
}

/// @title IListaResilientOracleConfigTest
/// @notice Token configuration of the Lista ResilientOracle: `timeDeltaTolerance` is the freshness tolerance in
///         seconds of the price sources of one token.
interface IListaResilientOracleConfigTest {
    struct TokenConfig {
        address asset;
        address[3] oracles;
        bool[3] enableFlagsForOracles;
        uint256 timeDeltaTolerance;
    }

    function getTokenConfig(address asset) external view returns (TokenConfig memory);
}

/// @title IListaProviderTest
/// @notice Getters of the Lista collateral providers (SlisBNBProvider, BNBProvider).
interface IListaProviderTest {
    function TOKEN() external view returns (address);

    function MOOLAH() external view returns (address);
}

/// @title IChainlinkFeedTest
/// @notice Chainlink aggregator getters used to verify the price feeds.
interface IChainlinkFeedTest {
    function description() external view returns (string memory);

    function decimals() external view returns (uint8);

    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

/// @title IMoolahFlashLoanReceiverTest
/// @notice Callback Moolah calls on the flash loan receiver, selector 0x13a1a562.
interface IMoolahFlashLoanReceiverTest {
    function onMoolahFlashLoan(uint256 assets, bytes calldata data) external;
}

/// @title IListaProviderRawTest
/// @notice Real collateral provider surface used by the tests (the fuse interface has no native payable overload).
interface IListaProviderRawTest {
    function supplyCollateral(
        MarketParams memory marketParams,
        uint256 assets,
        address onBehalf,
        bytes calldata data
    ) external;

    function withdrawCollateral(
        MarketParams memory marketParams,
        uint256 assets,
        address onBehalf,
        address receiver
    ) external;
}

/// @title IListaBnbProviderNativeTest
/// @notice `BNBProvider` native overload: the collateral is the native value of the call.
interface IListaBnbProviderNativeTest {
    function supplyCollateral(MarketParams memory marketParams, address onBehalf, bytes calldata data) external payable;
}

/// @title IERC20DecimalsTest
/// @notice `decimals()` of an ERC-20 token.
interface IERC20DecimalsTest {
    function decimals() external view returns (uint8);
}

/// @title IMoolahBrokerWriteOffTest
/// @notice Write-off entry point of Moolah (`liquidateBrokerPosition`), callable only by the market's broker.
/// @dev Selector 0xab953674 (present in the Moolah implementation at the pinned block).
interface IMoolahBrokerWriteOffTest {
    function liquidateBrokerPosition(
        MarketParams memory marketParams,
        address borrower,
        uint256 badDebtShares
    ) external;
}

/// @title IListaBrokerTest
/// @notice Debt view of a Lista broker; with a broker attached, Moolah `_isHealthy` uses it in place of the Moolah
///         debt of a borrower.
interface IListaBrokerTest {
    function getUserTotalDebt(address user) external view returns (uint256);
}

/// @title IListaInterestRateModelTest
/// @notice Market interest rate model of Lista (`InterestRateModel`): per-market rate cap and floor set by the BOT
///         role, plus the AccessControl enumeration used to read the BOT holder on chain.
/// @dev `updateRateCap` and `updateRateFloor` selectors 0x2329790a and 0x7f22b176 (checked by a read-only call from
///      the BOT holder and a non-BOT caller at the pinned block).
interface IListaInterestRateModelTest {
    function BOT() external view returns (bytes32);

    function MANAGER() external view returns (bytes32);

    function minCap() external view returns (uint256);

    function rateCap(Id id) external view returns (uint256);

    function rateFloor(Id id) external view returns (uint256);

    function updateRateCap(Id id, uint256 newRateCap) external;

    function updateRateFloor(Id id, uint256 newRateFloor) external;

    function borrowRateView(MarketParams memory marketParams, Market memory market) external view returns (uint256);

    function getRoleMember(bytes32 role, uint256 index) external view returns (address);
}

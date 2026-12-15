// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {HyperCoreCapitalFlowGatedPreHook} from "../../handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowGatedPreHook.sol";
import {HyperCoreCapitalFlowFullRefreshGatedPreHook} from "../../handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowFullRefreshGatedPreHook.sol";

/// @title HyperCoreCapitalFlowPreHookFactory
/// @notice UUPS-upgradeable factory for the HyperCore capital-flow pre-hooks with the reference price gate
/// (`HyperCoreCapitalFlowGatedPreHook` and `HyperCoreCapitalFlowFullRefreshGatedPreHook`).
/// @dev Creation is permissionless: anyone can create a hook and the registry records it under the creator.
/// Presence in the registry does not prove that the reference feed is trustworthy or independent; the hook
/// installer decides where (and whether) to wire a hook and must check the instance constants first.
/// A hook is immutable, so new parameters mean a new hook. Parameter bounds are enforced by the hook
/// constructors (via `HyperCoreReferencePriceGateLib.validateConfig`) and the factory owner cannot loosen them.
/// The owner can only upgrade the factory implementation; deployed hooks have no owner and are not affected.
/// The factory reads no HyperCore precompile.
contract HyperCoreCapitalFlowPreHookFactory is UUPSUpgradeable, Ownable2StepUpgradeable {
    /// @notice Variant value for a hook that was not created by this factory.
    uint8 public constant VARIANT_NONE = 0;
    /// @notice Variant value for `HyperCoreCapitalFlowGatedPreHook` (refreshes market 55 only).
    uint8 public constant VARIANT_GATED = 1;
    /// @notice Variant value for `HyperCoreCapitalFlowFullRefreshGatedPreHook` (full refresh).
    uint8 public constant VARIANT_FULL_REFRESH_GATED = 2;

    /// @custom:storage-location erc7201:io.ipor.factory.HyperCoreCapitalFlowPreHookFactory
    struct FactoryStorage {
        mapping(address creator => address[] preHooks) preHooksByCreator;
        mapping(address preHook => uint8 variant) variantByPreHook;
    }

    /// @dev keccak256(abi.encode(uint256(keccak256("io.ipor.factory.HyperCoreCapitalFlowPreHookFactory")) - 1)) & ~bytes32(uint256(0xff))
    /// Do not change this value.
    bytes32 private constant FACTORY_STORAGE_SLOT = 0x74a9e5954fecd8eb557758afccb2ed696eb71cc077b850f0e7cb769c89888300;

    /// @notice Emitted for every hook deployed by this factory.
    /// @param preHook Address of the newly deployed hook.
    /// @param variant 1 for the market-55 refresh hook, 2 for the full-refresh hook.
    /// @param perpIndex HyperCore perp index the hook reads the mark price for.
    /// @param szDecimals Size decimals of the perp asset.
    /// @param referenceFeed Reference price feed (Chainlink-style, `IPriceFeed`).
    /// @param maxDeviationBps Maximum allowed mark vs. reference deviation, in basis points.
    /// @param maxAge Maximum allowed age of the reference answer, in seconds.
    /// @param creator Caller of the create function.
    event HyperCoreCapitalFlowGatedPreHookCreated(
        address preHook,
        uint8 variant,
        uint32 perpIndex,
        uint8 szDecimals,
        address referenceFeed,
        uint256 maxDeviationBps,
        uint256 maxAge,
        address creator
    );

    /// @notice Thrown when `initialize` receives the zero address as the factory admin.
    error InvalidAddress();

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initializes the factory and its UUPS / Ownable2Step state.
    /// @param initialFactoryAdmin_ Address that becomes the factory owner.
    function initialize(address initialFactoryAdmin_) external initializer {
        if (initialFactoryAdmin_ == address(0)) revert InvalidAddress();
        __Ownable_init(initialFactoryAdmin_);
        __Ownable2Step_init();
        __UUPSUpgradeable_init();
    }

    /// @notice Deploys a new `HyperCoreCapitalFlowGatedPreHook` (variant 1).
    /// @dev Permissionless. All parameter validation happens in the hook constructor and surfaces unchanged.
    /// @param perpIndex_ HyperCore perp index.
    /// @param szDecimals_ Size decimals of the perp asset.
    /// @param referenceFeed_ Reference price feed.
    /// @param maxDeviationBps_ Maximum mark vs. reference deviation, in basis points.
    /// @param maxAge_ Maximum age of the reference answer, in seconds.
    /// @return preHook Address of the newly deployed hook.
    function createGatedPreHook(
        uint32 perpIndex_,
        uint8 szDecimals_,
        address referenceFeed_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) external returns (address preHook) {
        preHook = address(
            new HyperCoreCapitalFlowGatedPreHook(perpIndex_, szDecimals_, referenceFeed_, maxDeviationBps_, maxAge_)
        );
        _register(preHook, VARIANT_GATED, perpIndex_, szDecimals_, referenceFeed_, maxDeviationBps_, maxAge_);
    }

    /// @notice Deploys a new `HyperCoreCapitalFlowFullRefreshGatedPreHook` (variant 2).
    /// @dev Permissionless. All parameter validation happens in the hook constructor and surfaces unchanged.
    /// @param perpIndex_ HyperCore perp index.
    /// @param szDecimals_ Size decimals of the perp asset.
    /// @param referenceFeed_ Reference price feed.
    /// @param maxDeviationBps_ Maximum mark vs. reference deviation, in basis points.
    /// @param maxAge_ Maximum age of the reference answer, in seconds.
    /// @return preHook Address of the newly deployed hook.
    function createFullRefreshGatedPreHook(
        uint32 perpIndex_,
        uint8 szDecimals_,
        address referenceFeed_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) external returns (address preHook) {
        preHook = address(
            new HyperCoreCapitalFlowFullRefreshGatedPreHook(
                perpIndex_,
                szDecimals_,
                referenceFeed_,
                maxDeviationBps_,
                maxAge_
            )
        );
        _register(
            preHook,
            VARIANT_FULL_REFRESH_GATED,
            perpIndex_,
            szDecimals_,
            referenceFeed_,
            maxDeviationBps_,
            maxAge_
        );
    }

    /// @notice Returns true if `preHook_` was created by this factory.
    /// @param preHook_ Hook address.
    /// @return True if the hook is in the registry.
    function isCreatedPreHook(address preHook_) external view returns (bool) {
        return _getFactoryStorage().variantByPreHook[preHook_] != VARIANT_NONE;
    }

    /// @notice Returns the variant of a hook created by this factory.
    /// @param preHook_ Hook address.
    /// @return 0 if not created by this factory, 1 for the market-55 refresh hook, 2 for the full-refresh hook.
    function getPreHookVariant(address preHook_) external view returns (uint8) {
        return _getFactoryStorage().variantByPreHook[preHook_];
    }

    /// @notice Returns all hooks created by `creator_`.
    /// @param creator_ Address that called a create function.
    /// @return Hook addresses in creation order.
    function getPreHooksByCreator(address creator_) external view returns (address[] memory) {
        return _getFactoryStorage().preHooksByCreator[creator_];
    }

    /// @notice Returns the number of hooks created by `creator_`.
    /// @param creator_ Address that called a create function.
    /// @return Number of hooks created by `creator_`.
    function getPreHooksByCreatorCount(address creator_) external view returns (uint256) {
        return _getFactoryStorage().preHooksByCreator[creator_].length;
    }

    function _register(
        address preHook_,
        uint8 variant_,
        uint32 perpIndex_,
        uint8 szDecimals_,
        address referenceFeed_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) private {
        FactoryStorage storage $ = _getFactoryStorage();
        $.variantByPreHook[preHook_] = variant_;
        $.preHooksByCreator[msg.sender].push(preHook_);

        emit HyperCoreCapitalFlowGatedPreHookCreated(
            preHook_,
            variant_,
            perpIndex_,
            szDecimals_,
            referenceFeed_,
            maxDeviationBps_,
            maxAge_,
            msg.sender
        );
    }

    /// @dev Required by the OZ UUPS module, can only be called by the owner.
    // solhint-disable-next-line no-empty-blocks
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}

    function _getFactoryStorage() private pure returns (FactoryStorage storage $) {
        assembly {
            $.slot := FACTORY_STORAGE_SLOT
        }
    }
}

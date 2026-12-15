// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {HyperCoreCapitalFlowPreHookFactory} from "../../../contracts/factory/pre_hooks/HyperCoreCapitalFlowPreHookFactory.sol";
import {HyperCoreCapitalFlowGatedPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowGatedPreHook.sol";
import {HyperCoreCapitalFlowFullRefreshGatedPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowFullRefreshGatedPreHook.sol";
import {HyperCoreCapitalFlowPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowPreHook.sol";
import {HyperCoreCapitalFlowFullRefreshPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowFullRefreshPreHook.sol";
import {HyperCoreReferencePriceGateLib} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreReferencePriceGateLib.sol";
import {HyperCoreMarkPriceLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreMarkPriceLib.sol";
import {HyperCoreHookWiringLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreHookWiringLib.sol";

/// @dev Local reference feed double: settable answer, decimals, timestamp and revert switches.
contract FactoryTestReferenceFeed {
    uint8 public feedDecimals;
    int256 public answer;
    uint256 public updatedAtValue;
    bool public revertOnDecimals;

    constructor(uint8 feedDecimals_, int256 answer_, uint256 updatedAt_) {
        feedDecimals = feedDecimals_;
        answer = answer_;
        updatedAtValue = updatedAt_;
    }

    function setAnswer(int256 answer_) external {
        answer = answer_;
    }

    function setRevertOnDecimals(bool value_) external {
        revertOnDecimals = value_;
    }

    function decimals() external view returns (uint8) {
        require(!revertOnDecimals, "decimals reverted");
        return feedDecimals;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (0, answer, 0, updatedAtValue, 0);
    }
}

/// @dev Minimal new implementation used to prove that upgrades keep the registry.
contract FactoryTestUpgradedImplementation is HyperCoreCapitalFlowPreHookFactory {
    function version() external pure returns (uint256) {
        return 2;
    }
}

/// @notice Tests of HyperCoreCapitalFlowPreHookFactory (IL-9777). No HyperCore precompile is etched anywhere in this
///         suite: a successful creation therefore also proves that creation reads no precompile.
contract HyperCoreCapitalFlowPreHookFactoryTest is Test {
    /// @dev Emitted by the factory, redeclared for `vm.expectEmit`.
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

    bytes32 private constant FACTORY_STORAGE_SLOT = 0x74a9e5954fecd8eb557758afccb2ed696eb71cc077b850f0e7cb769c89888300;
    address private constant MARK_PRECOMPILE = address(0x806);
    address private constant ORACLE_PRECOMPILE = address(0x807);

    uint32 private constant PERP_INDEX = 159;
    uint8 private constant SZ_DECIMALS = 2;
    uint256 private constant MAX_DEVIATION_BPS = 200;
    uint256 private constant MAX_AGE = 25 hours;

    address private constant ADMIN = address(0xA11CE);
    address private constant CREATOR_A = address(0xCA01);
    address private constant CREATOR_B = address(0xCA02);
    address private constant STRANGER = address(0x5712);

    HyperCoreCapitalFlowPreHookFactory private factoryImplementation;
    HyperCoreCapitalFlowPreHookFactory private factory;
    FactoryTestReferenceFeed private feed;

    function setUp() public {
        vm.warp(1_800_000_000);
        factoryImplementation = new HyperCoreCapitalFlowPreHookFactory();
        factory = HyperCoreCapitalFlowPreHookFactory(
            address(new ERC1967Proxy(address(factoryImplementation), abi.encodeCall(factory.initialize, (ADMIN))))
        );
        feed = new FactoryTestReferenceFeed(8, 6_871_500_000, block.timestamp - 100);
    }

    // ---------------------------------------------------------------------------------------------------------
    // initialize / implementation
    // ---------------------------------------------------------------------------------------------------------

    function testInitializeSetsOwner() external view {
        assertEq(factory.owner(), ADMIN, "owner");
        assertEq(factory.pendingOwner(), address(0), "no pending owner");
    }

    function testInitializeZeroAdminReverts() external {
        // given
        address implementation = address(new HyperCoreCapitalFlowPreHookFactory());

        // when / then
        vm.expectRevert(abi.encodeWithSelector(HyperCoreCapitalFlowPreHookFactory.InvalidAddress.selector));
        new ERC1967Proxy(implementation, abi.encodeCall(factory.initialize, (address(0))));
    }

    function testInitializeTwiceReverts() external {
        vm.expectRevert(abi.encodeWithSelector(Initializable.InvalidInitialization.selector));
        factory.initialize(STRANGER);
    }

    function testImplementationInitializerIsDisabled() external {
        vm.expectRevert(abi.encodeWithSelector(Initializable.InvalidInitialization.selector));
        factoryImplementation.initialize(STRANGER);
    }

    function testStorageSlotConstantMatchesErc7201Formula() external pure {
        bytes32 expected = keccak256(
            abi.encode(uint256(keccak256("io.ipor.factory.HyperCoreCapitalFlowPreHookFactory")) - 1)
        ) & ~bytes32(uint256(0xff));
        assertEq(expected, FACTORY_STORAGE_SLOT, "ERC-7201 slot");
    }

    // ---------------------------------------------------------------------------------------------------------
    // creation, both variants
    // ---------------------------------------------------------------------------------------------------------

    function testCreateGatedPreHookSetsImmutablesAndMarker() external {
        // when
        vm.prank(CREATOR_A);
        address hookAddress = factory.createGatedPreHook(
            PERP_INDEX,
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );

        // then
        assertGt(hookAddress.code.length, 0, "hook has code");
        HyperCoreCapitalFlowGatedPreHook hook = HyperCoreCapitalFlowGatedPreHook(hookAddress);
        assertEq(hook.PERP_INDEX(), PERP_INDEX, "perp index");
        assertEq(hook.SZ_DECIMALS(), SZ_DECIMALS, "szDecimals");
        assertEq(hook.REFERENCE_FEED(), address(feed), "reference feed");
        assertEq(hook.REFERENCE_FEED_DECIMALS(), feed.decimals(), "feed decimals");
        assertEq(hook.MAX_DEVIATION_BPS(), MAX_DEVIATION_BPS, "bps");
        assertEq(hook.MAX_AGE(), MAX_AGE, "age");
        assertEq(
            hook.HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            HyperCoreHookWiringLib.CAPITAL_FLOW_PRE_HOOK_ID,
            "marker of the wiring check"
        );
        assertEq(
            hook.HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            new HyperCoreCapitalFlowPreHook().HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            "marker equals the ungated hook marker"
        );
    }

    function testCreateFullRefreshGatedPreHookSetsImmutablesAndMarker() external {
        // when
        vm.prank(CREATOR_A);
        address hookAddress = factory.createFullRefreshGatedPreHook(
            PERP_INDEX,
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );

        // then
        assertGt(hookAddress.code.length, 0, "hook has code");
        HyperCoreCapitalFlowFullRefreshGatedPreHook hook = HyperCoreCapitalFlowFullRefreshGatedPreHook(hookAddress);
        assertEq(hook.PERP_INDEX(), PERP_INDEX, "perp index");
        assertEq(hook.SZ_DECIMALS(), SZ_DECIMALS, "szDecimals");
        assertEq(hook.REFERENCE_FEED(), address(feed), "reference feed");
        assertEq(hook.REFERENCE_FEED_DECIMALS(), feed.decimals(), "feed decimals");
        assertEq(hook.MAX_DEVIATION_BPS(), MAX_DEVIATION_BPS, "bps");
        assertEq(hook.MAX_AGE(), MAX_AGE, "age");
        assertEq(hook.VERSION(), hookAddress, "VERSION is the instance address");
        assertEq(
            hook.HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            new HyperCoreCapitalFlowFullRefreshPreHook().HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            "marker equals the ungated full-refresh hook marker"
        );
    }

    function testReferenceFeedDecimalsFollowTheFeed() external {
        // given
        FactoryTestReferenceFeed feed18 = new FactoryTestReferenceFeed(18, 68.715e18, block.timestamp);
        FactoryTestReferenceFeed feed0 = new FactoryTestReferenceFeed(0, 68, block.timestamp);

        // when
        address hook18 = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed18), 100, 3600);
        address hook0 = factory.createFullRefreshGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed0), 100, 3600);

        // then
        assertEq(HyperCoreCapitalFlowGatedPreHook(hook18).REFERENCE_FEED_DECIMALS(), 18, "18 decimals");
        assertEq(HyperCoreCapitalFlowFullRefreshGatedPreHook(hook0).REFERENCE_FEED_DECIMALS(), 0, "0 decimals");
    }

    function testCreationIsPermissionlessForArbitraryCallers() external {
        // when
        vm.prank(STRANGER);
        address gated = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        vm.prank(address(0xDEAD));
        address full = factory.createFullRefreshGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);

        // then
        assertTrue(factory.isCreatedPreHook(gated), "gated registered");
        assertTrue(factory.isCreatedPreHook(full), "full refresh registered");
    }

    function testSameParametersTwiceGiveTwoDistinctHooks() external {
        // when
        address first = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        address second = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);

        // then
        assertTrue(first != second, "distinct addresses");
        assertEq(factory.getPreHooksByCreatorCount(address(this)), 2, "both registered");
    }

    // ---------------------------------------------------------------------------------------------------------
    // event
    // ---------------------------------------------------------------------------------------------------------

    function testCreateGatedPreHookEmitsEventWithFullData() external {
        // given: the factory proxy is a contract, so its next CREATE address is derivable from its nonce
        address expectedHook = vm.computeCreateAddress(address(factory), vm.getNonce(address(factory)));

        // then: no indexed parameters, so only the data section is compared
        vm.expectEmit(false, false, false, true, address(factory));
        emit HyperCoreCapitalFlowGatedPreHookCreated(
            expectedHook,
            1,
            PERP_INDEX,
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            MAX_AGE,
            CREATOR_A
        );

        // when
        vm.prank(CREATOR_A);
        address hook = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), MAX_DEVIATION_BPS, MAX_AGE);
        assertEq(hook, expectedHook, "returned address equals the emitted one");
    }

    function testCreateFullRefreshGatedPreHookEmitsEventWithFullData() external {
        // given
        address expectedHook = vm.computeCreateAddress(address(factory), vm.getNonce(address(factory)));

        // then
        vm.expectEmit(false, false, false, true, address(factory));
        emit HyperCoreCapitalFlowGatedPreHookCreated(expectedHook, 2, 7, 5, address(feed), 1999, 3601, CREATOR_B);

        // when
        vm.prank(CREATOR_B);
        address hook = factory.createFullRefreshGatedPreHook(7, 5, address(feed), 1999, 3601);
        assertEq(hook, expectedHook, "returned address equals the emitted one");
    }

    function testEventHasOnlyTopicZero() external {
        // when
        vm.recordLogs();
        factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        VmSafe.Log[] memory logs = vm.getRecordedLogs();

        // then
        assertEq(logs.length, 1, "one log");
        assertEq(logs[0].emitter, address(factory), "emitter");
        assertEq(logs[0].topics.length, 1, "no indexed parameter");
        assertEq(
            logs[0].topics[0],
            keccak256(
                "HyperCoreCapitalFlowGatedPreHookCreated(address,uint8,uint32,uint8,address,uint256,uint256,address)"
            ),
            "topic0"
        );
    }

    // ---------------------------------------------------------------------------------------------------------
    // registry
    // ---------------------------------------------------------------------------------------------------------

    function testRegistryVariantsAndUnknownAddress() external {
        // when
        address gated = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        address full = factory.createFullRefreshGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);

        // then
        assertTrue(factory.isCreatedPreHook(gated), "gated known");
        assertTrue(factory.isCreatedPreHook(full), "full known");
        assertEq(factory.getPreHookVariant(gated), 1, "variant 1");
        assertEq(factory.getPreHookVariant(full), 2, "variant 2");
        assertEq(factory.VARIANT_GATED(), 1, "constant 1");
        assertEq(factory.VARIANT_FULL_REFRESH_GATED(), 2, "constant 2");
        assertEq(factory.VARIANT_NONE(), 0, "constant 0");

        address unknown = address(new HyperCoreCapitalFlowPreHook());
        assertFalse(factory.isCreatedPreHook(unknown), "ungated hook is not in the registry");
        assertEq(factory.getPreHookVariant(unknown), 0, "unknown variant 0");
        assertFalse(factory.isCreatedPreHook(address(0)), "zero address unknown");
        assertEq(factory.getPreHookVariant(address(feed)), 0, "feed variant 0");
    }

    function testRegistryListsPerCreatorInOrderWithSeparateCreators() external {
        // when
        vm.startPrank(CREATOR_A);
        address a1 = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        address a2 = factory.createFullRefreshGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        address a3 = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 150, 7200);
        vm.stopPrank();
        vm.prank(CREATOR_B);
        address b1 = factory.createFullRefreshGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);

        // then
        address[] memory listA = factory.getPreHooksByCreator(CREATOR_A);
        assertEq(listA.length, 3, "creator A length");
        assertEq(listA[0], a1, "A[0]");
        assertEq(listA[1], a2, "A[1]");
        assertEq(listA[2], a3, "A[2]");
        assertEq(factory.getPreHooksByCreatorCount(CREATOR_A), 3, "creator A count");

        address[] memory listB = factory.getPreHooksByCreator(CREATOR_B);
        assertEq(listB.length, 1, "creator B length");
        assertEq(listB[0], b1, "B[0]");
        assertEq(factory.getPreHooksByCreatorCount(CREATOR_B), 1, "creator B count");

        assertEq(factory.getPreHooksByCreator(STRANGER).length, 0, "stranger has none");
        assertEq(factory.getPreHooksByCreatorCount(STRANGER), 0, "stranger count 0");
    }

    function testRegistryUsesTheErc7201Slot() external {
        // when
        vm.prank(CREATOR_A);
        address hook = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);

        // then: struct field 0 = preHooksByCreator, field 1 = variantByPreHook
        bytes32 listLengthSlot = keccak256(abi.encode(CREATOR_A, uint256(FACTORY_STORAGE_SLOT)));
        assertEq(uint256(vm.load(address(factory), listLengthSlot)), 1, "list length at the namespaced slot");
        bytes32 variantSlot = keccak256(abi.encode(hook, uint256(FACTORY_STORAGE_SLOT) + 1));
        assertEq(uint256(vm.load(address(factory), variantSlot)), 1, "variant at the namespaced slot");
    }

    // ---------------------------------------------------------------------------------------------------------
    // parameter validation: reverts through both create functions with the hook constructor error and data
    // ---------------------------------------------------------------------------------------------------------

    function testCreateRevertsOnZeroDeviation() external {
        _expectBothVariantsRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxDeviationBps.selector,
                uint256(0)
            ),
            SZ_DECIMALS,
            address(feed),
            0,
            MAX_AGE
        );
    }

    function testCreateRevertsOnDeviationAboveLimit() external {
        _expectBothVariantsRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxDeviationBps.selector,
                uint256(2001)
            ),
            SZ_DECIMALS,
            address(feed),
            2001,
            MAX_AGE
        );
    }

    function testCreateRevertsOnAgeBelowMinimum() external {
        _expectBothVariantsRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxAge.selector,
                uint256(59)
            ),
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            59
        );
    }

    function testCreateRevertsOnAgeAboveMaximum() external {
        _expectBothVariantsRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxAge.selector,
                uint256(7 days + 1)
            ),
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            7 days + 1
        );
    }

    function testCreateRevertsOnSzDecimalsAboveEight() external {
        _expectBothVariantsRevert(
            abi.encodeWithSelector(HyperCoreMarkPriceLib.HyperCoreMarkPriceInvalidSzDecimals.selector, uint8(9)),
            9,
            address(feed),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );
    }

    function testCreateRevertsOnZeroFeed() external {
        _expectBothVariantsRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferenceGateZeroFeed.selector),
            SZ_DECIMALS,
            address(0),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );
    }

    function testCreateRevertsOnFeedWithoutCode() external {
        address noCode = address(0xBEEF);
        _expectBothVariantsRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateFeedWithoutCode.selector,
                noCode
            ),
            SZ_DECIMALS,
            noCode,
            MAX_DEVIATION_BPS,
            MAX_AGE
        );
    }

    function testCreateRevertsOnFeedDecimalsAboveEighteen() external {
        FactoryTestReferenceFeed feed19 = new FactoryTestReferenceFeed(19, 1e19, block.timestamp);
        _expectBothVariantsRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidFeedDecimals.selector,
                uint256(19)
            ),
            SZ_DECIMALS,
            address(feed19),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );
    }

    function testCreateRevertsWhenFeedDecimalsCallFails() external {
        feed.setRevertOnDecimals(true);
        _expectBothVariantsRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceFeedCallFailed.selector,
                address(feed)
            ),
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );
    }

    function testCreateRevertsOnZeroAnswer() external {
        feed.setAnswer(0);
        _expectBothVariantsRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(0)),
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );
    }

    function testCreateRevertsOnNegativeAnswer() external {
        feed.setAnswer(-1);
        _expectBothVariantsRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, int256(-1)),
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );
    }

    function testCreateRevertsOnAnswerAboveUint128() external {
        int256 tooBig = int256(uint256(type(uint128).max)) + 1;
        feed.setAnswer(tooBig);
        _expectBothVariantsRevert(
            abi.encodeWithSelector(HyperCoreReferencePriceGateLib.HyperCoreReferencePriceInvalid.selector, tooBig),
            SZ_DECIMALS,
            address(feed),
            MAX_DEVIATION_BPS,
            MAX_AGE
        );
    }

    function testRevertedCreationLeavesRegistryUntouched() external {
        // when
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreReferencePriceGateLib.HyperCoreReferenceGateInvalidMaxDeviationBps.selector,
                uint256(0)
            )
        );
        factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 0, MAX_AGE);

        // then
        assertEq(factory.getPreHooksByCreatorCount(address(this)), 0, "nothing registered");
    }

    function testBoundaryValuesAreAccepted() external {
        // szDecimals 0 and 8, bps 1 and 2000, age 60 and 7 days: both variants
        address a = factory.createGatedPreHook(PERP_INDEX, 0, address(feed), 1, 60);
        address b = factory.createGatedPreHook(PERP_INDEX, 8, address(feed), 2000, 7 days);
        address c = factory.createFullRefreshGatedPreHook(PERP_INDEX, 0, address(feed), 2000, 60);
        address d = factory.createFullRefreshGatedPreHook(PERP_INDEX, 8, address(feed), 1, 7 days);

        assertEq(HyperCoreCapitalFlowGatedPreHook(a).MAX_DEVIATION_BPS(), 1, "bps 1");
        assertEq(HyperCoreCapitalFlowGatedPreHook(a).MAX_AGE(), 60, "age 60");
        assertEq(HyperCoreCapitalFlowGatedPreHook(a).SZ_DECIMALS(), 0, "sz 0");
        assertEq(HyperCoreCapitalFlowGatedPreHook(b).MAX_DEVIATION_BPS(), 2000, "bps 2000");
        assertEq(HyperCoreCapitalFlowGatedPreHook(b).MAX_AGE(), 7 days, "age 7d");
        assertEq(HyperCoreCapitalFlowGatedPreHook(b).SZ_DECIMALS(), 8, "sz 8");
        assertEq(HyperCoreCapitalFlowFullRefreshGatedPreHook(c).MAX_DEVIATION_BPS(), 2000, "full bps 2000");
        assertEq(HyperCoreCapitalFlowFullRefreshGatedPreHook(c).MAX_AGE(), 60, "full age 60");
        assertEq(HyperCoreCapitalFlowFullRefreshGatedPreHook(d).MAX_DEVIATION_BPS(), 1, "full bps 1");
        assertEq(HyperCoreCapitalFlowFullRefreshGatedPreHook(d).MAX_AGE(), 7 days, "full age 7d");
        assertEq(factory.getPreHooksByCreatorCount(address(this)), 4, "all four registered");
    }

    function testCreationAcceptsAnOldReferenceAnswer() external {
        // the answer age is not checked at creation (it would make creation depend on the last feed update)
        FactoryTestReferenceFeed oldFeed = new FactoryTestReferenceFeed(8, 6_871_500_000, 1);
        address hook = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(oldFeed), 100, 3600);
        assertTrue(factory.isCreatedPreHook(hook), "created");
    }

    // ---------------------------------------------------------------------------------------------------------
    // no precompile read at creation
    // ---------------------------------------------------------------------------------------------------------

    function testCreationSucceedsWithoutCodeUnderPrecompiles() external {
        // given: this suite never etches the precompiles
        assertEq(MARK_PRECOMPILE.code.length, 0, "no code under 0x806");
        assertEq(ORACLE_PRECOMPILE.code.length, 0, "no code under 0x807");

        // when
        address gated = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        address full = factory.createFullRefreshGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);

        // then
        assertTrue(factory.isCreatedPreHook(gated) && factory.isCreatedPreHook(full), "both created");
    }

    function testCreationSucceedsWhenPrecompilesAlwaysFail() external {
        // given: every call to 0x806 and 0x807 reverts, whatever the calldata
        vm.etch(MARK_PRECOMPILE, hex"fe");
        vm.etch(ORACLE_PRECOMPILE, hex"fe");

        // when
        address gated = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        address full = factory.createFullRefreshGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);

        // then
        assertTrue(factory.isCreatedPreHook(gated) && factory.isCreatedPreHook(full), "both created");
    }

    // ---------------------------------------------------------------------------------------------------------
    // upgrade
    // ---------------------------------------------------------------------------------------------------------

    function testUpgradeByNonOwnerReverts() external {
        address newImplementation = address(new FactoryTestUpgradedImplementation());

        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", STRANGER));
        factory.upgradeToAndCall(newImplementation, "");
    }

    function testUpgradeByOwnerKeepsRegistryAndOwner() external {
        // given
        vm.prank(CREATOR_A);
        address gated = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        vm.prank(CREATOR_B);
        address full = factory.createFullRefreshGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        address newImplementation = address(new FactoryTestUpgradedImplementation());

        // when
        vm.prank(ADMIN);
        factory.upgradeToAndCall(newImplementation, "");

        // then: new code is live, the registry and the owner survived
        assertEq(FactoryTestUpgradedImplementation(address(factory)).version(), 2, "new implementation live");
        assertEq(factory.owner(), ADMIN, "owner kept");
        assertTrue(factory.isCreatedPreHook(gated), "gated kept");
        assertTrue(factory.isCreatedPreHook(full), "full kept");
        assertEq(factory.getPreHookVariant(gated), 1, "variant 1 kept");
        assertEq(factory.getPreHookVariant(full), 2, "variant 2 kept");
        address[] memory listA = factory.getPreHooksByCreator(CREATOR_A);
        assertEq(listA.length, 1, "creator list kept");
        assertEq(listA[0], gated, "creator entry kept");

        // and creation keeps appending to the same registry
        vm.prank(CREATOR_A);
        address later = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        assertEq(factory.getPreHooksByCreatorCount(CREATOR_A), 2, "appended after upgrade");
        assertEq(factory.getPreHooksByCreator(CREATOR_A)[1], later, "order kept after upgrade");
    }

    function testUpgradeDoesNotAffectDeployedHooks() external {
        // given
        address gated = factory.createGatedPreHook(PERP_INDEX, SZ_DECIMALS, address(feed), 100, 3600);
        address newImplementation = address(new FactoryTestUpgradedImplementation());

        // when
        vm.prank(ADMIN);
        factory.upgradeToAndCall(newImplementation, "");

        // then
        assertEq(HyperCoreCapitalFlowGatedPreHook(gated).MAX_DEVIATION_BPS(), 100, "hook constants unchanged");
        assertEq(HyperCoreCapitalFlowGatedPreHook(gated).REFERENCE_FEED(), address(feed), "hook feed unchanged");
    }

    function testOwnableTwoStepTransferFlowControlsUpgrade() external {
        // given
        address newOwner = address(0x0123);
        address newImplementation = address(new FactoryTestUpgradedImplementation());

        // a stranger cannot start a transfer
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", STRANGER));
        factory.transferOwnership(newOwner);

        // when: the owner proposes
        vm.prank(ADMIN);
        factory.transferOwnership(newOwner);

        // then: nothing changes until the acceptance
        assertEq(factory.owner(), ADMIN, "owner unchanged before accept");
        assertEq(factory.pendingOwner(), newOwner, "pending owner set");
        vm.prank(newOwner);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", newOwner));
        factory.upgradeToAndCall(newImplementation, "");

        // only the pending owner accepts
        vm.prank(STRANGER);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", STRANGER));
        factory.acceptOwnership();

        vm.prank(newOwner);
        factory.acceptOwnership();
        assertEq(factory.owner(), newOwner, "new owner");

        // the old owner lost the upgrade right, the new owner has it
        vm.prank(ADMIN);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", ADMIN));
        factory.upgradeToAndCall(newImplementation, "");

        vm.prank(newOwner);
        factory.upgradeToAndCall(newImplementation, "");
        assertEq(FactoryTestUpgradedImplementation(address(factory)).version(), 2, "upgraded by the new owner");
    }

    // ---------------------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------------------

    /// @dev Both create functions must surface the hook constructor error unchanged, from an arbitrary caller.
    function _expectBothVariantsRevert(
        bytes memory expectedRevert_,
        uint8 szDecimals_,
        address referenceFeed_,
        uint256 maxDeviationBps_,
        uint256 maxAge_
    ) private {
        vm.prank(STRANGER);
        vm.expectRevert(expectedRevert_);
        factory.createGatedPreHook(PERP_INDEX, szDecimals_, referenceFeed_, maxDeviationBps_, maxAge_);

        vm.prank(STRANGER);
        vm.expectRevert(expectedRevert_);
        factory.createFullRefreshGatedPreHook(PERP_INDEX, szDecimals_, referenceFeed_, maxDeviationBps_, maxAge_);
    }
}

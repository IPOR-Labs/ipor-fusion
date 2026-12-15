// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {AccessManager} from "@openzeppelin/contracts/access/manager/AccessManager.sol";
import {HyperCoreEffectSettlementBase} from "./HyperCoreEffectSettlementBase.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction, IPlasmaVault} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {
    HyperCoreCancelFuse,
    HyperCoreCancelFuseCancelByOidData,
    HyperCoreCancelFuseCancelByCloidData
} from "../../../contracts/fuses/hypercore/HyperCoreCancelFuse.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperlendSupplyFuse} from "../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {HyperlendBorrowFuse} from "../../../contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
import {HyperCorePendingSafeActionPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";

/// @dev Stands in for a PlasmaVault: reports an authority and records what `execute` receives.
contract RecordingVault {
    address public authority;
    uint256 public executeCount;
    address public lastSender;
    bytes32 public lastCallsHash;

    constructor(address authority_) {
        authority = authority_;
    }

    function execute(FuseAction[] calldata calls_) external {
        ++executeCount;
        lastSender = msg.sender;
        lastCallsHash = keccak256(abi.encode(calls_));
    }
}

/// @dev Stands in for a fuse: answers the marker staticcall in a configurable shape.
contract MarkerProbeFuse {
    enum Mode {
        Revert,
        True,
        Zero,
        Two,
        Empty,
        Short31,
        Long64
    }

    Mode public mode;

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    fallback() external {
        Mode m = mode;
        assembly {
            switch m
            case 0 {
                revert(0, 0)
            }
            case 1 {
                mstore(0, 1)
                return(0, 32)
            }
            case 2 {
                mstore(0, 0)
                return(0, 32)
            }
            case 3 {
                mstore(0, 2)
                return(0, 32)
            }
            case 4 {
                return(0, 0)
            }
            case 5 {
                mstore(0, 1)
                return(1, 31)
            }
            default {
                mstore(0, 1)
                mstore(32, 1)
                return(0, 64)
            }
        }
    }
}

/// @notice IL-9778 (a): unit tests of `HyperCorePendingSafeExecutor` against a recording vault, a real OpenZeppelin
///         AccessManager and the real fuses as marker sources.
contract HyperCorePendingSafeExecutorTest is Test {
    uint64 internal constant EXECUTE_ROLE = 7;
    bytes4 internal constant SUPPLY_ENTER = 0xd5ee7916;
    bytes4 internal constant BORROW_EXIT = 0x92876ac8;

    HyperCorePendingSafeExecutor internal _executor;
    AccessManager internal _authority;
    RecordingVault internal _vault;
    address internal _admin = makeAddr("ADMIN");
    address internal _caller = makeAddr("CALLER");

    HyperCoreCancelFuse internal _cancelFuse;
    HyperlendSupplyFuse internal _supplyFuse;
    HyperlendBorrowFuse internal _borrowFuse;
    HyperCoreMarginFuse internal _marginFuse;
    MarkerProbeFuse internal _probe;

    function setUp() public {
        _executor = new HyperCorePendingSafeExecutor();
        _authority = new AccessManager(_admin);
        _vault = new RecordingVault(address(_authority));

        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = IPlasmaVault.execute.selector;
        vm.startPrank(_admin);
        _authority.setTargetFunctionRole(address(_vault), selectors, EXECUTE_ROLE);
        _authority.grantRole(EXECUTE_ROLE, _caller, 0);
        vm.stopPrank();

        _cancelFuse = new HyperCoreCancelFuse(55);
        _supplyFuse = new HyperlendSupplyFuse(63, makeAddr("PROVIDER"), 0.8e18);
        _borrowFuse = new HyperlendBorrowFuse(63, makeAddr("PROVIDER"), 0.8e18);
        _marginFuse = new HyperCoreMarginFuse(55);
        _probe = new MarkerProbeFuse();
    }

    // ------------------------------------------------------------------
    // authority
    // ------------------------------------------------------------------
    function testCallerWithoutRoleIsRejected() public {
        address stranger = makeAddr("STRANGER");
        vm.prank(stranger);
        vm.expectRevert(_notAuthorized(stranger));
        _executor.execute(address(_vault), _cancelBatch());
        assertEq(_vault.executeCount(), 0, "vault not reached");
    }

    function testCallerWithExecutionDelayRoleIsRejected() public {
        address delayed = makeAddr("DELAYED");
        vm.prank(_admin);
        _authority.grantRole(EXECUTE_ROLE, delayed, 1 hours);
        vm.prank(delayed);
        vm.expectRevert(_notAuthorized(delayed));
        _executor.execute(address(_vault), _cancelBatch());
        assertEq(_vault.executeCount(), 0, "vault not reached");
    }

    function testRevokedRoleIsRejectedOnTheNextCall() public {
        vm.prank(_caller);
        _executor.execute(address(_vault), _cancelBatch());
        assertEq(_vault.executeCount(), 1, "first call passes");

        vm.prank(_admin);
        _authority.revokeRole(EXECUTE_ROLE, _caller);

        vm.prank(_caller);
        vm.expectRevert(_notAuthorized(_caller));
        _executor.execute(address(_vault), _cancelBatch());
        assertEq(_vault.executeCount(), 1, "second call did not reach the vault");
    }

    function testClosedVaultTargetIsRejected() public {
        vm.prank(_admin);
        _authority.setTargetClosed(address(_vault), true);
        vm.prank(_caller);
        vm.expectRevert(_notAuthorized(_caller));
        _executor.execute(address(_vault), _cancelBatch());
        assertEq(_vault.executeCount(), 0, "vault not reached");
    }

    function testAuthorityIsCheckedBeforeMarkers() public {
        address stranger = makeAddr("STRANGER");
        FuseAction[] memory calls = _single(address(_borrowFuse), abi.encodePacked(SUPPLY_ENTER));
        vm.prank(stranger);
        vm.expectRevert(_notAuthorized(stranger));
        _executor.execute(address(_vault), calls);
    }

    function testVaultWithoutCodeRevertsWithEmptyData() public {
        vm.prank(_caller);
        vm.expectRevert(bytes(""));
        _executor.execute(makeAddr("NO_CODE_VAULT"), _cancelBatch());
    }

    // ------------------------------------------------------------------
    // batch shape
    // ------------------------------------------------------------------
    function testEmptyBatchIsRejectedForAuthorizedCaller() public {
        vm.prank(_caller);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorEmptyCalls.selector)
        );
        _executor.execute(address(_vault), new FuseAction[](0));
    }

    function testEmptyBatchIsCheckedFirstEvenForUnauthorizedCaller() public {
        vm.prank(makeAddr("STRANGER"));
        vm.expectRevert(
            abi.encodeWithSelector(HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorEmptyCalls.selector)
        );
        _executor.execute(address(_vault), new FuseAction[](0));
    }

    function testActionDataShorterThanSelectorIsRejectedWithIndex() public {
        FuseAction[] memory calls = new FuseAction[](2);
        calls[0] = _cancelOid(1);
        calls[1] = FuseAction(address(_cancelFuse), hex"e27ed6");
        vm.prank(_caller);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorCallDataTooShort.selector,
                uint256(1)
            )
        );
        _executor.execute(address(_vault), calls);
        assertEq(_vault.executeCount(), 0, "vault not reached");
    }

    function testActionWithEmptyDataIsRejectedWithIndex() public {
        FuseAction[] memory calls = _single(address(_cancelFuse), "");
        vm.prank(_caller);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorCallDataTooShort.selector,
                uint256(0)
            )
        );
        _executor.execute(address(_vault), calls);
    }

    // ------------------------------------------------------------------
    // markers of the real fuses
    // ------------------------------------------------------------------
    function testActionWithoutMarkerIsRejectedWithIndexFuseAndSelector() public {
        FuseAction[] memory calls = _single(
            address(_marginFuse),
            abi.encodeWithSelector(
                HyperCoreMarginFuse.enter.selector,
                HyperCoreMarginFuseEnterData({usd6: 1e6, toPerp: true})
            )
        );
        vm.prank(_caller);
        vm.expectRevert(_notAllowed(0, address(_marginFuse), HyperCoreMarginFuse.enter.selector));
        _executor.execute(address(_vault), calls);
        assertEq(_vault.executeCount(), 0, "vault not reached");
    }

    function testSelectorWithoutMarkerOnMarkedFuseIsRejected() public {
        bytes4 selector = bytes4(keccak256("enterTransient()"));
        FuseAction[] memory calls = _single(address(_cancelFuse), abi.encodePacked(selector));
        vm.prank(_caller);
        vm.expectRevert(_notAllowed(0, address(_cancelFuse), selector));
        _executor.execute(address(_vault), calls);
    }

    function testMixedBatchIsRejectedWholeAndNothingReachesTheVault() public {
        FuseAction[] memory calls = new FuseAction[](3);
        calls[0] = _cancelOid(1);
        calls[1] = FuseAction(address(_supplyFuse), abi.encodePacked(SUPPLY_ENTER));
        calls[2] = FuseAction(address(_borrowFuse), abi.encodePacked(SUPPLY_ENTER));
        vm.prank(_caller);
        vm.expectRevert(_notAllowed(2, address(_borrowFuse), SUPPLY_ENTER));
        _executor.execute(address(_vault), calls);
        assertEq(_vault.executeCount(), 0, "no part of the batch reached the vault");
    }

    function testSameSelectorPassesOnSupplyFuseAndIsRefusedOnBorrowFuse() public {
        vm.prank(_caller);
        _executor.execute(address(_vault), _single(address(_supplyFuse), abi.encodePacked(SUPPLY_ENTER)));
        assertEq(_vault.executeCount(), 1, "supply enter passes");

        vm.prank(_caller);
        vm.expectRevert(_notAllowed(0, address(_borrowFuse), SUPPLY_ENTER));
        _executor.execute(address(_vault), _single(address(_borrowFuse), abi.encodePacked(SUPPLY_ENTER)));
        assertEq(_vault.executeCount(), 1, "borrow enter did not reach the vault");
    }

    function testExitSelectorPassesOnBorrowFuseAndIsRefusedOnSupplyFuse() public {
        vm.prank(_caller);
        _executor.execute(address(_vault), _single(address(_borrowFuse), abi.encodePacked(BORROW_EXIT)));
        assertEq(_vault.executeCount(), 1, "borrow exit passes");

        vm.prank(_caller);
        vm.expectRevert(_notAllowed(0, address(_supplyFuse), BORROW_EXIT));
        _executor.execute(address(_vault), _single(address(_supplyFuse), abi.encodePacked(BORROW_EXIT)));
        assertEq(_vault.executeCount(), 1, "supply exit did not reach the vault");
    }

    // ------------------------------------------------------------------
    // marker probe on stand-in fuses
    // ------------------------------------------------------------------
    function testMarkerOnAddressWithoutCodeIsRejected() public {
        address noCode = makeAddr("NO_CODE_FUSE");
        _expectProbeRefused(noCode);
    }

    function testMarkerRevertingIsRejected() public {
        _probe.setMode(MarkerProbeFuse.Mode.Revert);
        _expectProbeRefused(address(_probe));
    }

    function testMarkerEmptyReturnIsRejected() public {
        _probe.setMode(MarkerProbeFuse.Mode.Empty);
        _expectProbeRefused(address(_probe));
    }

    function testMarkerShortReturnIsRejected() public {
        _probe.setMode(MarkerProbeFuse.Mode.Short31);
        _expectProbeRefused(address(_probe));
    }

    function testMarkerLongReturnIsRejected() public {
        _probe.setMode(MarkerProbeFuse.Mode.Long64);
        _expectProbeRefused(address(_probe));
    }

    function testMarkerZeroIsRejected() public {
        _probe.setMode(MarkerProbeFuse.Mode.Zero);
        _expectProbeRefused(address(_probe));
    }

    function testMarkerValueTwoIsRejected() public {
        _probe.setMode(MarkerProbeFuse.Mode.Two);
        _expectProbeRefused(address(_probe));
    }

    function testMarkerExactlyOnePasses() public {
        _probe.setMode(MarkerProbeFuse.Mode.True);
        FuseAction[] memory calls = _single(address(_probe), abi.encodePacked(bytes4(0x11223344)));
        vm.prank(_caller);
        _executor.execute(address(_vault), calls);
        assertEq(_vault.executeCount(), 1, "vault reached");
    }

    // ------------------------------------------------------------------
    // forwarding and event
    // ------------------------------------------------------------------
    function testBatchIsForwardedUnchangedAndTheEventCarriesTheOriginalCaller() public {
        FuseAction[] memory calls = new FuseAction[](3);
        calls[0] = _cancelOid(5);
        calls[1] = FuseAction(
            address(_cancelFuse),
            abi.encodeWithSelector(
                HyperCoreCancelFuse.enterCancelByCloid.selector,
                HyperCoreCancelFuseCancelByCloidData({asset: 150, cloid: 9})
            )
        );
        calls[2] = FuseAction(address(_supplyFuse), abi.encodePacked(SUPPLY_ENTER, hex"aabbcc"));

        vm.expectEmit(false, false, false, true, address(_executor));
        emit HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorExecuted(_caller, address(_vault), 3);
        vm.prank(_caller);
        _executor.execute(address(_vault), calls);

        assertEq(_vault.executeCount(), 1, "one execute");
        assertEq(_vault.lastSender(), address(_executor), "the vault sees the entry contract");
        assertEq(_vault.lastCallsHash(), keccak256(abi.encode(calls)), "batch unchanged");
    }

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------
    function _expectProbeRefused(address fuse_) internal {
        bytes4 selector = 0x11223344;
        FuseAction[] memory calls = new FuseAction[](2);
        calls[0] = _cancelOid(1);
        calls[1] = FuseAction(fuse_, abi.encodePacked(selector));
        vm.prank(_caller);
        vm.expectRevert(_notAllowed(1, fuse_, selector));
        _executor.execute(address(_vault), calls);
        assertEq(_vault.executeCount(), 0, "vault not reached");
    }

    function _cancelOid(uint64 oid_) internal view returns (FuseAction memory) {
        return
            FuseAction(
                address(_cancelFuse),
                abi.encodeWithSelector(
                    HyperCoreCancelFuse.enterCancelByOid.selector,
                    HyperCoreCancelFuseCancelByOidData({asset: 150, oid: oid_})
                )
            );
    }

    function _cancelBatch() internal view returns (FuseAction[] memory calls) {
        calls = new FuseAction[](1);
        calls[0] = _cancelOid(1);
    }

    function _single(address fuse_, bytes memory data_) internal pure returns (FuseAction[] memory calls) {
        calls = new FuseAction[](1);
        calls[0] = FuseAction(fuse_, data_);
    }

    function _notAuthorized(address caller_) internal view returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorCallerNotAuthorized.selector,
                caller_,
                address(_vault)
            );
    }

    function _notAllowed(uint256 index_, address fuse_, bytes4 selector_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                index_,
                fuse_,
                selector_
            );
    }
}

/// @notice IL-9778 (b): the entry contract on a real factory vault (offline Core simulator) with the pending-safe
///         pre-hook wired on `execute` and `updateMarketsBalances`. The test contract holds ALPHA_ROLE and plays Alpha.
contract HyperCorePendingSafeExecutorVaultTest is HyperCoreEffectSettlementBase {
    address internal _stranger = makeAddr("STRANGER");
    HyperCorePendingSafeExecutor internal _entry;

    function setUp() public override {
        super.setUp();
        _entry = new HyperCorePendingSafeExecutor();
        HyperCorePendingSafeActionPreHook hook = new HyperCorePendingSafeActionPreHook(address(_entry));

        vm.prank(_atomist);
        _accessManager.grantRole(Roles.ALPHA_ROLE, address(_entry), 0);

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = PlasmaVault.execute.selector;
        selectors[1] = PlasmaVault.updateMarketsBalances.selector;
        address[] memory implementations = new address[](2);
        implementations[0] = address(hook);
        implementations[1] = address(hook);
        bytes32[][] memory substrates = new bytes32[][](2);
        substrates[0] = new bytes32[](0);
        substrates[1] = new bytes32[](0);
        vm.prank(_atomist);
        PlasmaVaultGovernance(address(_vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    function testWindowCancelByOidThroughEntryPasses() public {
        _enqueueWindowRecord();
        assertTrue(_isPending(), "window open");

        vm.expectEmit(true, true, true, true, address(_vault));
        emit HyperCoreCancelFuse.HyperCoreCancelFuseCancelByOid(address(_cancelFuse), HYPE_PERP, 42);
        vm.expectEmit(false, false, false, true, address(_entry));
        emit HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorExecuted(address(this), address(_vault), 1);
        _entry.execute(address(_vault), _cancelOid(42));

        assertTrue(_isPending(), "the cancel did not touch the pending record");
    }

    function testWindowCancelByCloidThroughEntryPasses() public {
        _enqueueWindowRecord();
        FuseAction[] memory calls = new FuseAction[](1);
        calls[0] = FuseAction(
            address(_cancelFuse),
            abi.encodeWithSelector(
                HyperCoreCancelFuse.enterCancelByCloid.selector,
                HyperCoreCancelFuseCancelByCloidData({asset: HYPE_PERP, cloid: 7})
            )
        );
        vm.expectEmit(true, true, true, true, address(_vault));
        emit HyperCoreCancelFuse.HyperCoreCancelFuseCancelByCloid(address(_cancelFuse), HYPE_PERP, 7);
        _entry.execute(address(_vault), calls);
    }

    function testWindowSameCancelDirectlyFromAlphaRevertsOnTheHook() public {
        uint64 pendingUntil = _enqueueWindowRecord();
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.execute(_cancelOid(42));
    }

    function testEntryWithoutAlphaRoleRevertsAccessManagedUnauthorized() public {
        _enqueueWindowRecord();
        vm.prank(_atomist);
        _accessManager.revokeRole(Roles.ALPHA_ROLE, address(_entry));
        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", address(_entry)));
        _entry.execute(address(_vault), _cancelOid(42));
    }

    function testStrangerIsRejectedByTheEntryOnTheRealVault() public {
        _enqueueWindowRecord();
        vm.prank(_stranger);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorCallerNotAuthorized.selector,
                _stranger,
                address(_vault)
            )
        );
        _entry.execute(address(_vault), _cancelOid(42));
    }

    function testRevokedAlphaIsRejectedByTheEntryOnTheNextCall() public {
        _enqueueWindowRecord();
        _entry.execute(address(_vault), _cancelOid(42));

        vm.prank(_atomist);
        _accessManager.revokeRole(Roles.ALPHA_ROLE, address(this));
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorCallerNotAuthorized.selector,
                address(this),
                address(_vault)
            )
        );
        _entry.execute(address(_vault), _cancelOid(42));
    }

    function testMarkedFuseUnknownToTheVaultRevertsUnsupportedFuse() public {
        _enqueueWindowRecord();
        HyperCoreCancelFuse foreign = new HyperCoreCancelFuse(MARKET_ID);
        FuseAction[] memory calls = new FuseAction[](1);
        calls[0] = FuseAction(
            address(foreign),
            abi.encodeWithSelector(
                HyperCoreCancelFuse.enterCancelByOid.selector,
                HyperCoreCancelFuseCancelByOidData({asset: HYPE_PERP, oid: 42})
            )
        );
        vm.expectRevert(abi.encodeWithSelector(PlasmaVault.UnsupportedFuse.selector));
        _entry.execute(address(_vault), calls);
    }

    function testWindowTransferThroughEntryIsRefused() public {
        _enqueueWindowRecord();
        bytes memory data = _marginEnterData();
        FuseAction[] memory calls = new FuseAction[](1);
        calls[0] = FuseAction(address(_marginFuse), data);
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                address(_marginFuse),
                HyperCoreMarginFuse.enter.selector
            )
        );
        _entry.execute(address(_vault), calls);
    }

    function testWindowMixedBatchIsRefusedWholeAndThePendingRecordStays() public {
        _enqueueWindowRecord();
        uint64 pendingUntil = uint64(uint256(vm.load(address(_vault), PENDING_SLOT)));
        FuseAction[] memory calls = new FuseAction[](2);
        calls[0] = _cancelOid(42)[0];
        calls[1] = FuseAction(address(_marginFuse), _marginEnterData());
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(1),
                address(_marginFuse),
                HyperCoreMarginFuse.enter.selector
            )
        );
        _entry.execute(address(_vault), calls);
        assertEq(uint64(uint256(vm.load(address(_vault), PENDING_SLOT))), pendingUntil, "record unchanged");
    }

    function testOutsideWindowSubsetPassesAndTransferIsStillRefusedByTheEntry() public {
        _enqueueWindowRecord();
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
        // latch the settled record through an Alpha call, so that no record is left
        _vault.execute(new FuseAction[](0));
        assertFalse(_isPending(), "no window");

        _entry.execute(address(_vault), _cancelOid(42));

        FuseAction[] memory calls = new FuseAction[](1);
        calls[0] = FuseAction(address(_marginFuse), _marginEnterData());
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                address(_marginFuse),
                HyperCoreMarginFuse.enter.selector
            )
        );
        _entry.execute(address(_vault), calls);
    }

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------
    function _marginEnterData() internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                HyperCoreMarginFuse.enter.selector,
                HyperCoreMarginFuseEnterData({usd6: 1_000e6, toPerp: true})
            );
    }

    function _cancelOid(uint64 oid_) internal view returns (FuseAction[] memory calls) {
        calls = new FuseAction[](1);
        calls[0] = FuseAction(
            address(_cancelFuse),
            abi.encodeWithSelector(
                HyperCoreCancelFuse.enterCancelByOid.selector,
                HyperCoreCancelFuseCancelByOidData({asset: HYPE_PERP, oid: oid_})
            )
        );
    }

    /// @dev Deposits to Core, lets it settle, clears the record and enqueues a margin move; returns its `pendingUntil`.
    function _enqueueWindowRecord() internal returns (uint64 pendingUntil) {
        FuseAction[] memory deposit = new FuseAction[](1);
        deposit[0] = FuseAction(
            address(_depositFuse),
            abi.encodeWithSelector(
                HyperCoreDepositFuse.enter.selector,
                HyperCoreDepositFuseEnterData({tokenIndex: USDC_TOKEN, amount: 100_000e6})
            )
        );
        _vault.execute(deposit);
        _settle(2);
        _vault.execute(new FuseAction[](0));

        FuseAction[] memory margin = new FuseAction[](1);
        margin[0] = FuseAction(address(_marginFuse), _marginEnterData());
        _vault.execute(margin);
        pendingUntil = uint64(uint256(vm.load(address(_vault), PENDING_SLOT)));
        assertTrue(pendingUntil > block.timestamp, "inside the window");
    }
}

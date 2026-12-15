// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC4626Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol";

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {IPreHook} from "../../../contracts/handlers/pre_hooks/IPreHook.sol";
import {HyperCoreCapitalFlowPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCoreCapitalFlowPreHook.sol";
import {ReserveVaultSettlementPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/ReserveVaultSettlementPreHook.sol";
import {IReserveVaultSettlementPreHook} from "../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";
import {ReserveVaultHookWiringLib} from "../../../contracts/fuses/reserve_vault/lib/ReserveVaultHookWiringLib.sol";
import {ReadResult, UniversalReader} from "../../../contracts/universal_reader/UniversalReader.sol";

import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev A granted substrate that stands in for a reserve vault: it answers the universal reader with a principal that
///      the test sets, or reverts when it is switched to broken
contract SettlementMockReserveVault {
    error SettlementMockReserveVaultReadFailed();

    mapping(address member => uint256 principal) public principals;
    bool public broken;

    function setPrincipal(address member_, uint256 principal_) external {
        principals[member_] = principal_;
    }

    function setBroken(bool broken_) external {
        broken = broken_;
    }

    /// @dev Same signature as `UniversalReader.read`; the data is `readPrincipal(member)` of the settlement hook
    function read(address, bytes calldata data_) external view returns (ReadResult memory result) {
        if (broken) {
            revert SettlementMockReserveVaultReadFailed();
        }
        address member = abi.decode(data_[4:], (address));
        result.data = abi.encode(principals[member]);
    }
}

/// @dev Records the member vault's view of the settlement from outside the vault; called from inside a hook, so the
///      member vault is the caller
contract SettlementRecorder {
    struct Snapshot {
        bytes4 selector;
        uint256 reserveShares;
        uint256 reservePosition;
        uint256 totalAssets;
        uint256 totalSupply;
    }

    address public immutable RESERVE;
    Snapshot[] internal snapshots;

    constructor(address reserve_) {
        RESERVE = reserve_;
    }

    function record(bytes4 selector_) external {
        PlasmaVault member = PlasmaVault(msg.sender);
        uint256 reserveShares = member.balanceOf(RESERVE);
        snapshots.push(
            Snapshot({
                selector: selector_,
                reserveShares: reserveShares,
                reservePosition: member.convertToAssets(reserveShares),
                totalAssets: member.totalAssets(),
                totalSupply: member.totalSupply()
            })
        );
    }

    function count() external view returns (uint256) {
        return snapshots.length;
    }

    function at(uint256 index_) external view returns (Snapshot memory) {
        return snapshots[index_];
    }
}

/// @dev Inner hook that only records what the member vault looks like when it runs
contract SettlementProbeInnerHook is IPreHook {
    SettlementRecorder public immutable RECORDER;

    constructor(SettlementRecorder recorder_) {
        RECORDER = recorder_;
    }

    function run(bytes4 selector_) external override {
        RECORDER.record(selector_);
    }
}

/// @dev Inner hook that moves assets out of the member vault (it runs by delegatecall in the member vault)
contract SettlementShiftingInnerHook is IPreHook {
    address public immutable ASSET;
    address public immutable SINK;
    uint256 public immutable AMOUNT;

    constructor(address asset_, address sink_, uint256 amount_) {
        ASSET = asset_;
        SINK = sink_;
        AMOUNT = amount_;
    }

    function run(bytes4) external override {
        IERC20(ASSET).transfer(SINK, AMOUNT);
    }
}

/// @dev Inner hook that always reverts with a custom error
contract SettlementRevertingInnerHook is IPreHook {
    error SettlementInnerHookReverted(bytes4 selector);

    function run(bytes4 selector_) external pure override {
        revert SettlementInnerHookReverted(selector_);
    }
}

/// @dev Inner hook that answers the HyperCore capital-flow marker with a fixed word
contract SettlementMarkedInnerHook is IPreHook {
    bytes32 public immutable MARKER;

    constructor(bytes32 marker_) {
        MARKER = marker_;
    }

    function run(bytes4) external pure override {}

    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external view returns (bytes32) {
        return MARKER;
    }
}

/// @dev Inner hook whose marker answer is two words long
contract SettlementLongMarkerInnerHook is IPreHook {
    function run(bytes4) external pure override {}

    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external pure returns (bytes32, bytes32) {
        return (bytes32(uint256(1)), bytes32(uint256(2)));
    }
}

/// @dev Inner hook whose marker getter reverts
contract SettlementRevertingMarkerInnerHook is IPreHook {
    error SettlementMarkerReverted();

    function run(bytes4) external pure override {}

    function HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID() external pure returns (bytes32) {
        revert SettlementMarkerReverted();
    }
}

/// @dev Registered on a selector, it runs the real settlement hook twice in one call (delegatecall in the member vault)
///      and records the member vault after each step through an external recorder: before, after the first run, after
///      the second run
contract SettlementDoubleRunHook is IPreHook {
    using Address for address;

    address public immutable REAL;
    SettlementRecorder public immutable RECORDER;

    constructor(address real_, SettlementRecorder recorder_) {
        REAL = real_;
        RECORDER = recorder_;
    }

    function run(bytes4 selector_) external override {
        RECORDER.record(selector_);
        REAL.functionDelegateCall(abi.encodeCall(IPreHook.run, (selector_)));
        RECORDER.record(selector_);
        REAL.functionDelegateCall(abi.encodeCall(IPreHook.run, (selector_)));
        RECORDER.record(selector_);
    }
}

/// @dev Behaviour of the settlement pre-hook on real clones: A is the member vault, C the reserve vault, the hook is
///      wired on the six share-priced selectors of A. The member vault runs the scenario: users 1 011.111111 USDC in A,
///      C enters 100 USDC (share scale 100, so one USDC unit is 100 shares at the start).
contract ReserveVaultSettlementPreHookTest is ReserveVaultTestBase {
    enum Flow {
        Deposit,
        DepositWithPermit,
        Mint,
        Withdraw,
        Redeem,
        RedeemFromRequest
    }

    /// @dev Share scale of the clones
    uint256 internal constant SCALE = 100;
    uint256 internal constant GAIN_FOR_BURN = 50_000_000;
    bytes32 internal constant CAP_VALIDATION_FLAG_SLOT =
        0xaef487a7a52e82ae7bbc470b42be72a1d3c066fb83773bf99cce7e6a7df2f900;
    bytes32 internal constant SETTLED_TOPIC =
        keccak256("ReserveVaultSettlementPreHookSettled(address,address,uint256,uint256,uint256,uint256,bool)");

    uint256 internal requestedShares;

    function setUp() public override {
        super.setUp();
        _setUpPrincipalInA();
        vm.warp(block.timestamp + DELAY + 1);

        usdc.mint(TRIGGERER, 1_000_000_000);
        vm.prank(TRIGGERER);
        usdc.approve(address(vaultA), type(uint256).max);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Independent model of the solvent branch with other holders: T = ceil((O + k + N) * A1 / E),
    ///      t_i = ceil(P_i * T / A1) with A1 = G + 1 and E = A1 - P
    function _modelTargets(
        uint256[] memory principals_,
        uint256 totalAssets_,
        uint256 otherShares_
    ) internal pure returns (uint256[] memory targets) {
        uint256 totalPrincipal;
        for (uint256 i; i < principals_.length; ++i) {
            totalPrincipal += principals_[i];
        }
        uint256 assetsPlusOne = totalAssets_ + 1;
        uint256 equity = assetsPlusOne - totalPrincipal;
        uint256 total = Math.ceilDiv((otherShares_ + SCALE + principals_.length) * assetsPlusOne, equity);
        targets = new uint256[](principals_.length);
        for (uint256 i; i < principals_.length; ++i) {
            targets[i] = Math.ceilDiv(principals_[i] * total, assetsPlusOne);
        }
    }

    function _modelTarget(
        uint256 principal_,
        uint256 totalAssets_,
        uint256 otherShares_
    ) internal pure returns (uint256) {
        uint256[] memory principals = new uint256[](1);
        principals[0] = principal_;
        return _modelTargets(principals, totalAssets_, otherShares_)[0];
    }

    function _otherShares() internal view returns (uint256) {
        return vaultA.totalSupply() - vaultA.balanceOf(address(vaultC));
    }

    /// @dev Gain on A: the shares of C are worth more than its principal, so the settlement burns some of them
    function _makePendingBurn() internal returns (IReserveVaultSettlementPreHook.SettlementPreview memory preview) {
        _gain(vaultA, GAIN_FOR_BURN);
        preview = _previewSettlement(vaultA);
        assertLt(preview.targetShares[0], preview.currentShares[0], "pending state: shares to burn");
    }

    function _expectSettled(
        address version_,
        address reserveVault_,
        uint256 principal_,
        uint256 sharesBefore_,
        uint256 sharesAfter_,
        uint256 totalAssets_,
        bool insolvent_
    ) internal {
        vm.expectEmit(false, false, false, true, address(vaultA));
        emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
            version_,
            reserveVault_,
            principal_,
            sharesBefore_,
            sharesAfter_,
            totalAssets_,
            insolvent_
        );
    }

    function _countSettled(Vm.Log[] memory logs_) internal view returns (uint256 count) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vaultA) && logs_[i].topics[0] == SETTLED_TOPIC) {
                ++count;
            }
        }
    }

    /// @dev USER_2 files a request for all its shares in A and the request is released, so that `redeemFromRequest`
    ///      works for USER_2
    function _prepareRequest() internal {
        uint256 shares = _deposit(vaultA, USER_2, 100_000_000);
        vm.warp(block.timestamp + DELAY + 1);
        vm.prank(ATOMIST);
        withdrawManagerA.updateWithdrawWindow(1 days);
        vm.prank(USER_2);
        withdrawManagerA.requestShares(shares);
        vm.warp(block.timestamp + 2);
        vm.prank(ALPHA);
        withdrawManagerA.releaseFunds(block.timestamp - 1, shares);
        requestedShares = shares;
    }

    /// @dev One call to A through the given selector (TRIGGERER pays in, USER and USER_2 take out). The caller sets the
    ///      expectations first.
    function _callFlow(Flow flow_) internal {
        if (flow_ == Flow.Deposit) {
            vm.prank(TRIGGERER);
            vaultA.deposit(10_000_000, TRIGGERER);
        } else if (flow_ == Flow.DepositWithPermit) {
            vm.prank(TRIGGERER);
            vaultA.depositWithPermit(10_000_000, TRIGGERER, block.timestamp + 1, 0, bytes32(0), bytes32(0));
        } else if (flow_ == Flow.Mint) {
            vm.prank(TRIGGERER);
            vaultA.mint(1_000_000_000, TRIGGERER);
        } else if (flow_ == Flow.Withdraw) {
            vm.prank(USER);
            vaultA.withdraw(10_000_000, USER, USER);
        } else if (flow_ == Flow.Redeem) {
            vm.prank(USER);
            vaultA.redeem(1_000_000_000, USER, USER);
        } else {
            vm.prank(USER_2);
            vaultA.redeemFromRequest(requestedShares, USER_2, USER_2);
        }
    }

    /// @dev Pending burn state, then one call through `flow_`: the call settles to the independent model
    function _assertFlowSettles(Flow flow_) internal {
        if (flow_ == Flow.RedeemFromRequest) {
            _prepareRequest();
        }
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _makePendingBurn();

        uint256 expected = _modelTarget(PRINCIPAL, vaultA.totalAssets(), _otherShares());
        assertEq(preview.targetShares[0], expected, "preview equals the model");

        _expectSettled(
            settlementHook,
            address(vaultC),
            PRINCIPAL,
            preview.currentShares[0],
            expected,
            vaultA.totalAssets(),
            false
        );
        _callFlow(flow_);

        assertEq(vaultA.balanceOf(address(vaultC)), expected, "C holds the settled shares");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Selectors
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldSettleOnDeposit() public {
        _assertFlowSettles(Flow.Deposit);
    }

    function testShouldSettleOnDepositWithPermit() public {
        _assertFlowSettles(Flow.DepositWithPermit);
    }

    function testShouldSettleOnMint() public {
        _assertFlowSettles(Flow.Mint);
    }

    function testShouldSettleOnWithdraw() public {
        _assertFlowSettles(Flow.Withdraw);
    }

    function testShouldSettleOnRedeem() public {
        _assertFlowSettles(Flow.Redeem);
    }

    function testShouldSettleOnRedeemFromRequest() public {
        _assertFlowSettles(Flow.RedeemFromRequest);
    }

    function testShouldWireTheSettlementHookOnExactlySixSelectors() public view {
        bytes4[] memory selectors = _flowSelectors();
        assertEq(selectors.length, 6, "six selectors");
        for (uint256 i; i < selectors.length; ++i) {
            assertEq(
                PlasmaVaultGovernance(address(vaultA)).getPreHookImplementation(selectors[i]),
                settlementHook,
                "hook on selector"
            );
        }
    }

    function testShouldRevertWhenWiredOnUpdateMarketsBalances() public {
        _setPreHook(vaultA, PlasmaVault.updateMarketsBalances.selector, settlementHook);

        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = RESERVE_MARKET;
        vm.expectRevert(
            abi.encodeWithSelector(
                IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookWrongSelector.selector,
                PlasmaVault.updateMarketsBalances.selector
            )
        );
        vm.prank(ATOMIST);
        vaultA.updateMarketsBalances(marketIds);
    }

    function testShouldRevertWhenWiredOnExecute() public {
        _setPreHook(vaultA, PlasmaVault.execute.selector, settlementHook);

        vm.expectRevert(
            abi.encodeWithSelector(
                IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookWrongSelector.selector,
                PlasmaVault.execute.selector
            )
        );
        _execute(vaultA, address(erc4626SupplyFuse), "");
    }

    function testFuzzShouldRevertOnDirectRunWithSelectorOutsideTheSix(bytes4 selector_) public {
        bytes4[] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            vm.assume(selector_ != selectors[i]);
        }
        vm.expectRevert(
            abi.encodeWithSelector(
                IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookWrongSelector.selector,
                selector_
            )
        );
        IPreHook(settlementHook).run(selector_);
    }

    function testShouldKeepConstructorArguments() public {
        ReserveVaultSettlementPreHook hook = ReserveVaultSettlementPreHook(settlementHook);
        assertEq(hook.VERSION(), settlementHook, "version is the implementation");
        assertEq(hook.MARKET_ID(), SETTLEMENT_MARKET, "market id");
        assertEq(hook.INNER_PRE_HOOK(), address(0), "no inner hook");

        address inner = address(new SettlementRevertingInnerHook());
        ReserveVaultSettlementPreHook wrapper = ReserveVaultSettlementPreHook(_newSettlementHook(inner));
        assertEq(wrapper.INNER_PRE_HOOK(), inner, "inner hook");

        vm.expectRevert(IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookZeroMarketId.selector);
        new ReserveVaultSettlementPreHook(0, address(0));

        vm.expectRevert(
            abi.encodeWithSelector(
                IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookInnerNotContract.selector,
                OUTSIDER
            )
        );
        new ReserveVaultSettlementPreHook(SETTLEMENT_MARKET, OUTSIDER);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Inner hook
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRunInnerHookFirstAndSeeStateBeforeSettlement() public {
        SettlementRecorder recorder = new SettlementRecorder(address(vaultC));
        address wrapper = _newSettlementHook(address(new SettlementProbeInnerHook(recorder)));
        _wireSettlementHook(vaultA, wrapper);

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _makePendingBurn();
        uint256 expected = _modelTarget(PRINCIPAL, vaultA.totalAssets(), _otherShares());
        assertEq(preview.targetShares[0], expected, "preview equals the model");

        _expectSettled(
            wrapper,
            address(vaultC),
            PRINCIPAL,
            preview.currentShares[0],
            expected,
            vaultA.totalAssets(),
            false
        );
        _callFlow(Flow.Deposit);

        assertEq(recorder.count(), 1, "inner hook ran once");
        SettlementRecorder.Snapshot memory seen = recorder.at(0);
        assertEq(seen.selector, PlasmaVault.deposit.selector, "inner hook got the selector");
        assertEq(seen.reserveShares, preview.currentShares[0], "inner hook saw the shares before the settlement");
        assertEq(seen.totalAssets, preview.totalAssets, "inner hook saw the total assets");
        assertEq(vaultA.balanceOf(address(vaultC)), expected, "settled after the inner hook");
        assertTrue(expected != seen.reserveShares, "the settlement changed the shares");
    }

    function testShouldSettleOnTheBalancesTheInnerHookLeaves() public {
        uint256 moved = 200_000_000;
        address wrapper = _newSettlementHook(address(new SettlementShiftingInnerHook(address(usdc), SINK, moved)));
        _wireSettlementHook(vaultA, wrapper);

        uint256 assetsBefore = vaultA.totalAssets();
        uint256 others = _otherShares();
        uint256 sharesBefore = vaultA.balanceOf(address(vaultC));
        uint256 expected = _modelTarget(PRINCIPAL, assetsBefore - moved, others);
        uint256 expectedOnOldAssets = _modelTarget(PRINCIPAL, assetsBefore, others);
        assertTrue(expected > expectedOnOldAssets, "the moved assets change the target");

        _expectSettled(wrapper, address(vaultC), PRINCIPAL, sharesBefore, expected, assetsBefore - moved, false);
        _callFlow(Flow.Deposit);

        assertEq(usdc.balanceOf(SINK), moved, "the inner hook moved the assets");
        assertEq(vaultA.balanceOf(address(vaultC)), expected, "settled on the assets left by the inner hook");
    }

    function testShouldBubbleInnerHookRevertAndLeaveBalancesUnchanged() public {
        address wrapper = _newSettlementHook(address(new SettlementRevertingInnerHook()));
        _wireSettlementHook(vaultA, wrapper);

        _makePendingBurn();
        uint256 sharesBefore = vaultA.balanceOf(address(vaultC));
        uint256 supplyBefore = vaultA.totalSupply();

        vm.expectRevert(
            abi.encodeWithSelector(
                SettlementRevertingInnerHook.SettlementInnerHookReverted.selector,
                PlasmaVault.deposit.selector
            )
        );
        _callFlow(Flow.Deposit);

        assertEq(vaultA.balanceOf(address(vaultC)), sharesBefore, "C shares unchanged");
        assertEq(vaultA.totalSupply(), supplyBefore, "supply unchanged");
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertLt(preview.targetShares[0], preview.currentShares[0], "the settlement is still pending");
    }

    function testShouldSettleWithoutInnerHook() public {
        assertEq(ReserveVaultSettlementPreHook(settlementHook).INNER_PRE_HOOK(), address(0), "zero inner hook");
        _assertFlowSettles(Flow.Deposit);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Markers
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldExposeTheSettlementMarker() public {
        bytes32 expected = keccak256("ipor.fusion.reserveVault.SettlementPreHook");
        assertEq(
            IReserveVaultSettlementPreHook(settlementHook).RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID(),
            expected,
            "marker without inner hook"
        );
        assertEq(ReserveVaultHookWiringLib.SETTLEMENT_PRE_HOOK_ID, expected, "constant of the wiring library");

        address wrapper = _newSettlementHook(address(new SettlementProbeInnerHook(new SettlementRecorder(address(0)))));
        assertEq(
            IReserveVaultSettlementPreHook(wrapper).RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID(),
            expected,
            "marker with inner hook"
        );
    }

    function testShouldForwardTheHyperCoreMarkerOfTheInnerHook() public {
        HyperCoreCapitalFlowPreHook hyperCoreHook = new HyperCoreCapitalFlowPreHook();
        bytes32 expected = hyperCoreHook.HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID();
        assertTrue(expected != bytes32(0), "the real marker is not zero");

        address wrapper = _newSettlementHook(address(hyperCoreHook));
        assertEq(
            ReserveVaultSettlementPreHook(wrapper).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            expected,
            "marker forwarded from a real HyperCore hook"
        );

        bytes32 fixedMarker = keccak256("fixed marker");
        address wrapperFixed = _newSettlementHook(address(new SettlementMarkedInnerHook(fixedMarker)));
        assertEq(
            ReserveVaultSettlementPreHook(wrapperFixed).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            fixedMarker,
            "marker forwarded unchanged"
        );
    }

    function testShouldRevertHyperCoreMarkerWithoutInnerHook() public {
        vm.expectRevert(ReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookNoCapitalFlowMarker.selector);
        ReserveVaultSettlementPreHook(settlementHook).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID();
    }

    function testShouldRevertHyperCoreMarkerWhenInnerHookHasNone() public {
        address wrapper = _newSettlementHook(address(new SettlementRevertingInnerHook()));
        vm.expectRevert(ReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookNoCapitalFlowMarker.selector);
        ReserveVaultSettlementPreHook(wrapper).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID();
    }

    function testShouldRevertHyperCoreMarkerWhenInnerHookMarkerReverts() public {
        address wrapper = _newSettlementHook(address(new SettlementRevertingMarkerInnerHook()));
        vm.expectRevert(ReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookNoCapitalFlowMarker.selector);
        ReserveVaultSettlementPreHook(wrapper).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID();
    }

    function testShouldRevertHyperCoreMarkerWhenInnerHookAnswersWithTwoWords() public {
        address wrapper = _newSettlementHook(address(new SettlementLongMarkerInnerHook()));
        vm.expectRevert(ReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookNoCapitalFlowMarker.selector);
        ReserveVaultSettlementPreHook(wrapper).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID();
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Principal read
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldReadPrincipalThroughTheReserveVaultAndNotOnTheHook() public {
        bytes memory call = abi.encodeCall(ReserveVaultSettlementPreHook.readPrincipal, (address(vaultA)));

        uint256 throughC = abi.decode(UniversalReader(address(vaultC)).read(settlementHook, call).data, (uint256));
        assertEq(throughC, PRINCIPAL, "principal read in C");
        assertEq(throughC, _principal(vaultA), "same as the fuse getter");

        uint256 forB = abi.decode(
            UniversalReader(address(vaultC))
                .read(settlementHook, abi.encodeCall(ReserveVaultSettlementPreHook.readPrincipal, (address(vaultB))))
                .data,
            (uint256)
        );
        assertEq(forB, 0, "no principal for B");

        assertEq(
            ReserveVaultSettlementPreHook(settlementHook).readPrincipal(address(vaultA)),
            0,
            "called directly, the hook reads its own empty storage"
        );
    }

    function testShouldRevertPreviewCalledDirectlyOnTheHook() public {
        // the hook holds no substrates and is no vault: the first call on it as a vault has no function behind it, so
        // the revert carries no data
        vm.expectRevert(bytes(""));
        ReserveVaultSettlementPreHook(settlementHook).previewSettlement();
    }

    function testShouldRevertForZeroAddressSubstrate() public {
        _makePendingBurn();

        bytes32[] memory substrates = new bytes32[](2);
        substrates[0] = PlasmaVaultConfigLib.addressToBytes32(address(vaultC));
        substrates[1] = bytes32(0);
        _grantRaw(vaultA, substrates);

        // the read of the zero address has no code to run, so the hook reverts without data
        vm.expectRevert(Address.FailedInnerCall.selector);
        _callFlow(Flow.Deposit);

        // control: with the reserve vault alone the same call works
        address[] memory onlyC = new address[](1);
        onlyC[0] = address(vaultC);
        _grantReserveVaults(vaultA, onlyC);
        _callFlow(Flow.Deposit);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Fail-closed read, no substrates, duplicates
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldStopAllSixSelectorsWhenAReserveVaultCannotBeRead() public {
        _prepareRequest();
        SettlementMockReserveVault broken = new SettlementMockReserveVault();
        broken.setBroken(true);

        address[] memory both = new address[](2);
        both[0] = address(vaultC);
        both[1] = address(broken);
        _grantReserveVaults(vaultA, both);

        Flow[6] memory flows = [
            Flow.Deposit,
            Flow.DepositWithPermit,
            Flow.Mint,
            Flow.Withdraw,
            Flow.Redeem,
            Flow.RedeemFromRequest
        ];
        for (uint256 i; i < flows.length; ++i) {
            vm.expectRevert(SettlementMockReserveVault.SettlementMockReserveVaultReadFailed.selector);
            _callFlow(flows[i]);
        }

        // removing the substrate unblocks every selector
        address[] memory onlyC = new address[](1);
        onlyC[0] = address(vaultC);
        _grantReserveVaults(vaultA, onlyC);
        for (uint256 i; i < flows.length; ++i) {
            _callFlow(flows[i]);
        }
    }

    function testShouldSettleNothingWithoutSubstrates() public {
        _grantRaw(vaultA, new bytes32[](0));

        IReserveVaultSettlementPreHook.SettlementPreview memory pendingBefore = _makePendingBurnIgnoringSubstrates();
        assertEq(pendingBefore.reserveVaults.length, 0, "no reserve vaults listed");
        assertEq(pendingBefore.targetShares.length, 0, "no targets");
        assertFalse(pendingBefore.insolvent, "not insolvent without substrates");
        assertFalse(pendingBefore.limitReached, "no limit without substrates");

        uint256 sharesBefore = vaultA.balanceOf(address(vaultC));
        vm.recordLogs();
        _callFlow(Flow.Deposit);
        assertEq(_countSettled(vm.getRecordedLogs()), 0, "no settlement event");
        assertEq(vaultA.balanceOf(address(vaultC)), sharesBefore, "C shares untouched");

        // control: with C listed again the same state is settled
        address[] memory onlyC = new address[](1);
        onlyC[0] = address(vaultC);
        _grantReserveVaults(vaultA, onlyC);
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertLt(preview.targetShares[0], preview.currentShares[0], "C listed: shares to burn");
        _callFlow(Flow.Deposit);
        assertLt(vaultA.balanceOf(address(vaultC)), sharesBefore, "C listed: shares burned");
    }

    function _makePendingBurnIgnoringSubstrates()
        internal
        returns (IReserveVaultSettlementPreHook.SettlementPreview memory)
    {
        _gain(vaultA, GAIN_FOR_BURN);
        return _previewSettlement(vaultA);
    }

    function testShouldCountReserveVaultOnceForTwoSubstratesWithTheSameAddress() public {
        IReserveVaultSettlementPreHook.SettlementPreview memory single = _makePendingBurn();

        // same address, upper bits differ: the grant accepts both words, the decoded address is one
        bytes32 duplicate = bytes32(uint256(uint160(address(vaultC))) | (uint256(0xABCD) << 200));
        bytes32[] memory substrates = new bytes32[](2);
        substrates[0] = PlasmaVaultConfigLib.addressToBytes32(address(vaultC));
        substrates[1] = duplicate;
        _grantRaw(vaultA, substrates);

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.reserveVaults.length, 1, "one reserve vault listed");
        assertEq(preview.reserveVaults[0], address(vaultC), "listed once");
        assertEq(preview.totalPrincipal, PRINCIPAL, "principal counted once");
        assertEq(preview.targetShares[0], single.targetShares[0], "same target as with one substrate");

        uint256 expected = _modelTarget(PRINCIPAL, vaultA.totalAssets(), _otherShares());
        uint256 doubleCounted = _modelTarget(2 * PRINCIPAL, vaultA.totalAssets(), _otherShares()) / 2;
        assertTrue(expected != doubleCounted, "the regression would be visible");

        // the duplicate word first: the first occurrence keeps the order
        substrates[0] = duplicate;
        substrates[1] = PlasmaVaultConfigLib.addressToBytes32(address(vaultC));
        _grantRaw(vaultA, substrates);

        vm.recordLogs();
        _callFlow(Flow.Deposit);
        assertEq(_countSettled(vm.getRecordedLogs()), 1, "one event for C");
        assertEq(vaultA.balanceOf(address(vaultC)), expected, "settled on the principal counted once");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Shares of reserve vaults that do not match their principal
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldBurnSharesDonatedToReserveVaultWithPrincipal() public {
        // TRIGGERER pays assets in and the shares go to C, which already holds what its principal needs
        vm.prank(TRIGGERER);
        vaultA.deposit(50_000_000, address(vaultC));

        uint256 sharesBefore = vaultA.balanceOf(address(vaultC));
        uint256 expected = _modelTarget(PRINCIPAL, vaultA.totalAssets(), _otherShares());
        assertLt(expected, sharesBefore, "donated shares are above the target");

        _expectSettled(settlementHook, address(vaultC), PRINCIPAL, sharesBefore, expected, vaultA.totalAssets(), false);
        _callFlow(Flow.Deposit);

        assertEq(vaultA.balanceOf(address(vaultC)), expected, "C is back at the target");
        assertGe(vaultA.convertToAssets(expected), PRINCIPAL, "C keeps the coverage of its principal");
    }

    function testShouldMintSharesTakenOutOfReserveVault() public {
        // C redeems a part of its shares directly, so its principal is no longer covered
        uint256 taken = 3_000_000_000;
        vm.prank(address(vaultC));
        vaultA.redeem(taken, address(vaultC), address(vaultC));

        uint256 sharesBefore = vaultA.balanceOf(address(vaultC));
        assertLt(vaultA.convertToAssets(sharesBefore), PRINCIPAL, "C is under-covered before the settlement");

        uint256 expected = _modelTarget(PRINCIPAL, vaultA.totalAssets(), _otherShares());
        assertGt(expected, sharesBefore, "the target needs more shares");

        _expectSettled(settlementHook, address(vaultC), PRINCIPAL, sharesBefore, expected, vaultA.totalAssets(), false);
        _callFlow(Flow.Deposit);

        assertEq(vaultA.balanceOf(address(vaultC)), expected, "C is topped up to the target");
        assertGe(vaultA.convertToAssets(expected), PRINCIPAL, "C is covered again");
    }

    function testShouldBurnSharesOfReserveVaultWithoutPrincipal() public {
        SettlementMockReserveVault empty = new SettlementMockReserveVault();
        address[] memory both = new address[](2);
        both[0] = address(vaultC);
        both[1] = address(empty);
        _grantReserveVaults(vaultA, both);

        // the shares of the mock reserve vault have no principal behind them
        vm.prank(TRIGGERER);
        vaultA.deposit(30_000_000, address(empty));
        uint256 donated = vaultA.balanceOf(address(empty));
        assertGt(donated, 0, "the mock reserve vault holds shares");

        uint256 cBefore = vaultA.balanceOf(address(vaultC));
        uint256[] memory principals = new uint256[](2);
        principals[0] = PRINCIPAL;
        uint256 others = _otherShares() - donated;
        uint256[] memory targets = _modelTargets(principals, vaultA.totalAssets(), others);
        assertEq(targets[1], 0, "no principal, no shares");
        assertTrue(targets[0] != cBefore, "C is retargeted as well");

        _expectSettled(settlementHook, address(vaultC), PRINCIPAL, cBefore, targets[0], vaultA.totalAssets(), false);
        _expectSettled(settlementHook, address(empty), 0, donated, 0, vaultA.totalAssets(), false);
        _callFlow(Flow.Deposit);

        assertEq(vaultA.balanceOf(address(vaultC)), targets[0], "C at the target");
        assertEq(vaultA.balanceOf(address(empty)), 0, "shares without principal are burned");
    }

    /// @dev A PlasmaVault that holds shares of A and is listed by mistake in the settlement market answers the principal
    ///      read (every PlasmaVault has a universal reader) with its own empty ledger: principal zero
    function testShouldBurnTheSharesOfAListedPlasmaVaultHolderWithZeroPrincipal() public {
        address[] memory both = new address[](2);
        both[0] = address(vaultC);
        both[1] = address(vaultB);
        _grantReserveVaults(vaultA, both);

        vm.prank(TRIGGERER);
        vaultA.deposit(30_000_000, address(vaultB));
        uint256 held = vaultA.balanceOf(address(vaultB));
        assertGt(held, 0, "the listed vault holds member shares");
        assertEq(_principal(vaultB, vaultA), 0, "its ledger has no principal for A");

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.reserveVaults.length, 2, "both are listed");
        assertEq(preview.principals[1], 0, "the listed holder reads principal zero");
        assertEq(preview.currentShares[1], held, "the preview sees its shares");
        assertEq(preview.targetShares[1], 0, "target zero");

        _expectSettled(settlementHook, address(vaultB), 0, held, 0, vaultA.totalAssets(), false);
        _callFlow(Flow.Deposit);

        assertEq(vaultA.balanceOf(address(vaultB)), 0, "the next deposit takes all its member shares");
        assertGt(vaultA.balanceOf(address(vaultC)), 0, "the real reserve vault keeps its position");
    }

    /// @dev Two reserve vaults report max / 2 + 1 each: the saturating sum is 2^256 - 1, the preview reports the
    ///      arithmetic limit and insolvency, and the hook refuses every flow of a non-reserve caller
    function _listTwoVaultsWithHugePrincipal() internal returns (SettlementMockReserveVault first) {
        first = new SettlementMockReserveVault();
        SettlementMockReserveVault second = new SettlementMockReserveVault();
        uint256 huge = type(uint256).max / 2 + 1;
        first.setPrincipal(address(vaultA), huge);
        second.setPrincipal(address(vaultA), huge);

        address[] memory both = new address[](2);
        both[0] = address(first);
        both[1] = address(second);
        _grantReserveVaults(vaultA, both);
    }

    function testShouldSaturateThePrincipalSumAtTheHookAndReportTheLimit() public {
        _listTwoVaultsWithHugePrincipal();

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.reserveVaults.length, 2, "two reserve vaults");
        assertEq(preview.principals[0], type(uint256).max / 2 + 1, "first principal");
        assertEq(preview.principals[1], type(uint256).max / 2 + 1, "second principal");
        assertEq(preview.totalPrincipal, type(uint256).max, "the sum saturates");
        assertTrue(preview.insolvent, "insolvent");
        assertTrue(preview.limitReached, "limit reached");
    }

    function testFuzzShouldRevertShareCountLimitOnNonReserveSelectorsWhenThePrincipalSumSaturates(uint8 flow_) public {
        Flow flow = Flow(bound(flow_, 0, 5));
        if (flow == Flow.RedeemFromRequest) {
            _prepareRequest();
        }
        _listTwoVaultsWithHugePrincipal();

        uint256 supply = vaultA.totalSupply();
        vm.expectRevert(
            abi.encodeWithSelector(IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookShareCountLimit.selector)
        );
        _callFlow(flow);
        assertEq(vaultA.totalSupply(), supply, "nothing changed");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Idempotence
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Wires the double-run hook on `deposit` of A, calls `deposit` once and returns the three snapshots
    function _runTwiceInOneCall() internal returns (SettlementRecorder recorder, Vm.Log[] memory logs) {
        recorder = new SettlementRecorder(address(vaultC));
        _setPreHook(
            vaultA,
            PlasmaVault.deposit.selector,
            address(new SettlementDoubleRunHook(settlementHook, recorder))
        );
        vm.recordLogs();
        _callFlow(Flow.Deposit);
        logs = vm.getRecordedLogs();
        assertEq(recorder.count(), 3, "before, after the first run, after the second run");
    }

    function _assertSecondRunChangesNothing(SettlementRecorder recorder_, Vm.Log[] memory logs_) internal view {
        SettlementRecorder.Snapshot memory first = recorder_.at(1);
        SettlementRecorder.Snapshot memory second = recorder_.at(2);
        assertEq(second.reserveShares, first.reserveShares, "C shares unchanged by the second run");
        assertEq(second.reservePosition, first.reservePosition, "C position unchanged by the second run");
        assertEq(second.totalAssets, first.totalAssets, "total assets unchanged by the second run");
        assertEq(second.totalSupply, first.totalSupply, "supply unchanged by the second run");
        assertEq(_countSettled(logs_), 1, "only the first run emits");
    }

    function testShouldNotChangeAnythingWhenTheHookRunsTwiceInOneCallSolvent() public {
        _makePendingBurn();
        (SettlementRecorder recorder, Vm.Log[] memory logs) = _runTwiceInOneCall();

        assertTrue(recorder.at(1).reserveShares != recorder.at(0).reserveShares, "the first run settles");
        assertGe(recorder.at(1).reservePosition, PRINCIPAL, "C is covered after the first run");
        _assertSecondRunChangesNothing(recorder, logs);
    }

    function testShouldNotChangeAnythingWhenTheHookRunsTwiceInOneCallInsolvent() public {
        _loss(vaultA, 1_050_000_000);
        uint256 assets = vaultA.totalAssets();
        assertLt(assets, PRINCIPAL, "A is insolvent towards C");
        uint256 others = _otherShares();

        (SettlementRecorder recorder, Vm.Log[] memory logs) = _runTwiceInOneCall();

        assertTrue(recorder.at(1).reserveShares != recorder.at(0).reserveShares, "the first run settles");
        assertEq(recorder.at(1).reserveShares, others * (assets + 1), "C holds O * (G + 1) shares");
        _assertSecondRunChangesNothing(recorder, logs);
    }

    function testFuzzShouldCoverPrincipalAfterSettlementAndStayStable(
        uint256 extraDeposit_,
        uint256 extraPrincipal_,
        uint256 gain_,
        uint256 loss_
    ) public {
        extraDeposit_ = bound(extraDeposit_, 1_000_000, 1_000_000_000_000);
        extraPrincipal_ = bound(extraPrincipal_, 1_000_000, 200_000_000);
        gain_ = bound(gain_, 0, 1_000_000_000_000);

        _deposit(vaultA, USER_2, extraDeposit_);
        _fundC(extraPrincipal_);
        _reserveEnter(vaultA, extraPrincipal_);
        _gain(vaultA, gain_);

        uint256 principal = PRINCIPAL + extraPrincipal_;
        assertEq(_principal(vaultA), principal, "principal recorded");
        loss_ = bound(loss_, 0, vaultA.totalAssets() - principal - 1);
        _loss(vaultA, loss_);
        uint256 assets = vaultA.totalAssets();
        assertGt(assets, principal, "solvent");

        (SettlementRecorder recorder, Vm.Log[] memory logs) = _runTwiceInOneCall();

        SettlementRecorder.Snapshot memory settled = recorder.at(1);
        assertGe(settled.reservePosition, principal, "C shares are worth at least the principal");
        uint256 others = settled.totalSupply - settled.reserveShares;
        uint256 equity = assets + 1 - principal;
        assertLe(settled.reservePosition, principal + (3 * equity) / (others + SCALE) + 2, "and not much more");
        _assertSecondRunChangesNothingAllowingNoEvent(recorder, logs);
    }

    /// @dev The first run may find the state already settled (no event then), the second run never changes anything
    function _assertSecondRunChangesNothingAllowingNoEvent(
        SettlementRecorder recorder_,
        Vm.Log[] memory logs_
    ) internal view {
        SettlementRecorder.Snapshot memory first = recorder_.at(1);
        SettlementRecorder.Snapshot memory second = recorder_.at(2);
        assertEq(second.reserveShares, first.reserveShares, "C shares unchanged by the second run");
        assertEq(second.totalSupply, first.totalSupply, "supply unchanged by the second run");
        assertLe(_countSettled(logs_), 1, "the second run does not emit");
        if (first.reserveShares == recorder_.at(0).reserveShares) {
            assertEq(_countSettled(logs_), 0, "no change, no event");
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Events and preview
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldEmitEventOnlyForTheReserveVaultThatChanged() public {
        SettlementMockReserveVault idle = new SettlementMockReserveVault();
        address[] memory both = new address[](2);
        both[0] = address(vaultC);
        both[1] = address(idle);
        _grantReserveVaults(vaultA, both);

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _makePendingBurn();
        assertEq(preview.reserveVaults.length, 2, "two reserve vaults listed");
        assertEq(preview.targetShares[1], preview.currentShares[1], "the idle reserve vault does not change");

        vm.recordLogs();
        _callFlow(Flow.Deposit);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(_countSettled(logs), 1, "one event");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vaultA) && logs[i].topics[0] == SETTLED_TOPIC) {
                (, address reserveVault, , , , , ) = abi.decode(
                    logs[i].data,
                    (address, address, uint256, uint256, uint256, uint256, bool)
                );
                assertEq(reserveVault, address(vaultC), "the event is for C");
            }
        }
    }

    function testShouldEmitEventsInSubstrateOrderAfterBothWritePhases() public {
        SettlementMockReserveVault second = new SettlementMockReserveVault();
        address[] memory both = new address[](2);
        both[0] = address(second);
        both[1] = address(vaultC);
        _grantReserveVaults(vaultA, both);

        // the mock reserve vault (first in the order) is under its target and gets a mint; C (second) is over its
        // target and gets a burn
        second.setPrincipal(address(vaultA), 20_000_000);
        _gain(vaultA, GAIN_FOR_BURN);

        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertEq(preview.reserveVaults[0], address(second), "substrate order");
        assertEq(preview.reserveVaults[1], address(vaultC), "substrate order");
        assertGt(preview.targetShares[0], preview.currentShares[0], "first reserve vault is minted");
        assertLt(preview.targetShares[1], preview.currentShares[1], "second reserve vault is burned");

        vm.recordLogs();
        _callFlow(Flow.Deposit);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 index;
        address[2] memory emittedFor;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vaultA) && logs[i].topics[0] == SETTLED_TOPIC) {
                (, address reserveVault, , uint256 before, uint256 afterShares, , ) = abi.decode(
                    logs[i].data,
                    (address, address, uint256, uint256, uint256, uint256, bool)
                );
                emittedFor[index] = reserveVault;
                uint256 position = reserveVault == address(second) ? 0 : 1;
                assertEq(before, preview.currentShares[position], "shares before");
                assertEq(afterShares, preview.targetShares[position], "shares after");
                ++index;
            }
        }
        assertEq(index, 2, "one event per changed reserve vault");
        assertEq(emittedFor[0], address(second), "events follow the substrate order, not burns first");
        assertEq(emittedFor[1], address(vaultC), "events follow the substrate order, not burns first");
        assertEq(vaultA.balanceOf(address(second)), preview.targetShares[0], "mint applied");
        assertEq(vaultA.balanceOf(address(vaultC)), preview.targetShares[1], "burn applied");
    }

    function testShouldPreviewTheNextSettlement() public {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _makePendingBurn();

        assertEq(preview.totalAssets, vaultA.totalAssets(), "total assets");
        assertEq(preview.totalPrincipal, PRINCIPAL, "total principal");
        assertEq(preview.otherShares, _otherShares(), "other shares");
        assertEq(preview.shareScale, SCALE, "share scale");
        assertFalse(preview.insolvent, "solvent");
        assertFalse(preview.limitReached, "no limit");
        assertEq(preview.reserveVaults.length, 1, "one reserve vault");
        assertEq(preview.reserveVaults[0], address(vaultC), "reserve vault");
        assertEq(preview.principals[0], PRINCIPAL, "principal");
        assertEq(preview.currentShares[0], vaultA.balanceOf(address(vaultC)), "current shares");

        _expectSettled(
            settlementHook,
            address(vaultC),
            preview.principals[0],
            preview.currentShares[0],
            preview.targetShares[0],
            preview.totalAssets,
            preview.insolvent
        );
        _callFlow(Flow.Deposit);
        assertEq(vaultA.balanceOf(address(vaultC)), preview.targetShares[0], "the next settlement equals the preview");

        // the preview reads the cached balances and writes nothing
        uint256 supply = vaultA.totalSupply();
        _previewSettlement(vaultA);
        assertEq(vaultA.totalSupply(), supply, "the preview changed nothing");
    }

    function testShouldPreviewInsolvency() public {
        _loss(vaultA, 1_050_000_000);
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertTrue(preview.insolvent, "insolvent");
        assertFalse(preview.limitReached, "no limit");
        assertEq(preview.targetShares[0], preview.otherShares * (preview.totalAssets + 1), "C gets O * (G + 1)");
    }

    function testShouldRollBackTheSettlementWhenTheCallFails() public {
        _makePendingBurn();
        uint256 sharesBefore = vaultA.balanceOf(address(vaultC));
        uint256 supplyBefore = vaultA.totalSupply();

        // the hook settles first (burn), then the withdrawal above the owner's maximum fails and takes it all back
        vm.expectPartialRevert(ERC4626Upgradeable.ERC4626ExceededMaxWithdraw.selector);
        vm.prank(USER);
        vaultA.withdraw(2_000_000_000, USER, USER);

        assertEq(vaultA.balanceOf(address(vaultC)), sharesBefore, "C shares as before the failed call");
        assertEq(vaultA.totalSupply(), supplyBefore, "supply as before the failed call");
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _previewSettlement(vaultA);
        assertLt(preview.targetShares[0], preview.currentShares[0], "the settlement is still pending");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Supply cap
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev A loses assets: C is under-covered, so the settlement mints; the cap equals the current supply
    function _lossWithCapAtSupply() internal returns (IReserveVaultSettlementPreHook.SettlementPreview memory preview) {
        _loss(vaultA, 200_000_000);
        preview = _previewSettlement(vaultA);
        assertGt(preview.targetShares[0], preview.currentShares[0], "pending state: shares to mint");
        uint256 supply = vaultA.totalSupply();
        vm.prank(ATOMIST);
        PlasmaVaultGovernance(address(vaultA)).setTotalSupplyCap(supply);
    }

    function testShouldMintAboveTheSupplyCapAndEnableTheCheckAgain() public {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _lossWithCapAtSupply();
        uint256 cap = PlasmaVaultGovernance(address(vaultA)).getTotalSupplyCap();
        assertEq(uint256(vm.load(address(vaultA), CAP_VALIDATION_FLAG_SLOT)), 0, "the check is on before");

        // control: an ordinary deposit above the cap is refused
        vm.expectRevert(
            abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, TRIGGERER, 10_000_000, 0)
        );
        _callFlow(Flow.Deposit);

        // a withdrawal settles with a mint that takes the supply above the cap
        _expectSettled(
            settlementHook,
            address(vaultC),
            PRINCIPAL,
            preview.currentShares[0],
            preview.targetShares[0],
            preview.totalAssets,
            false
        );
        _callFlow(Flow.Withdraw);

        assertEq(vaultA.balanceOf(address(vaultC)), preview.targetShares[0], "the mint passed the cap");
        assertGt(vaultA.totalSupply(), cap, "the supply is above the cap");
        assertEq(uint256(vm.load(address(vaultA), CAP_VALIDATION_FLAG_SLOT)), 0, "the check is on again");

        // and the ordinary deposit is still refused
        vm.expectRevert(
            abi.encodeWithSelector(ERC4626Upgradeable.ERC4626ExceededMaxDeposit.selector, TRIGGERER, 10_000_000, 0)
        );
        _callFlow(Flow.Deposit);
    }

    function testShouldLeaveTheSupplyCapCheckOffWhenItWasOff() public {
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _lossWithCapAtSupply();
        vm.store(address(vaultA), CAP_VALIDATION_FLAG_SLOT, bytes32(uint256(1)));

        _callFlow(Flow.Withdraw);

        assertEq(vaultA.balanceOf(address(vaultC)), preview.targetShares[0], "the mint passed");
        assertEq(uint256(vm.load(address(vaultA), CAP_VALIDATION_FLAG_SLOT)), 1, "the check stays off");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Raw grant
    // ---------------------------------------------------------------------------------------------------------------

    /// @dev Replaces the substrates of the settlement market with the given raw words
    function _grantRaw(PlasmaVault vault_, bytes32[] memory substrates_) internal {
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault_)).grantMarketSubstrates(SETTLEMENT_MARKET, substrates_);
    }
}

/// @dev The member vault has no other holders: only reserve vaults hold its shares. C holds the principal, the mock
///      reserve vault D holds shares and has no principal.
contract ReserveVaultSettlementPreHookNoOtherHoldersTest is ReserveVaultTestBase {
    uint256 internal constant SCALE = 100;
    bytes32 internal constant SETTLED_TOPIC =
        keccak256("ReserveVaultSettlementPreHookSettled(address,address,uint256,uint256,uint256,uint256,bool)");

    SettlementMockReserveVault internal reserveD;

    function setUp() public override {
        super.setUp();
        reserveD = new SettlementMockReserveVault();
        address[] memory both = new address[](2);
        both[0] = address(vaultC);
        both[1] = address(reserveD);
        _grantReserveVaults(vaultA, both);
    }

    /// @dev C enters `PRINCIPAL`, then USER buys shares for D with a deposit of `PRINCIPAL`; no other holder
    function _buildTwoReserveVaultState() internal returns (uint256 cShares, uint256 dShares) {
        _fundC(PRINCIPAL);
        _reserveEnter(vaultA, PRINCIPAL);
        _depositFor(address(reserveD), PRINCIPAL);
        cShares = vaultA.balanceOf(address(vaultC));
        dShares = vaultA.balanceOf(address(reserveD));
        assertEq(vaultA.totalSupply(), cShares + dShares, "no other holder");
        assertGt(dShares, 0, "D holds shares");
        assertEq(vaultA.totalAssets(), 2 * PRINCIPAL, "assets of both deposits");
    }

    /// @dev USER pays `assets_` into A and the shares go to `receiver_`
    function _depositFor(address receiver_, uint256 assets_) internal {
        usdc.mint(USER, assets_);
        vm.startPrank(USER);
        usdc.approve(address(vaultA), assets_);
        vaultA.deposit(assets_, receiver_);
        vm.stopPrank();
    }

    function _trigger() internal {
        vm.prank(address(vaultC));
        vaultA.withdraw(1, address(vaultC), address(vaultC));
    }

    function testShouldMoveSharesFromReserveVaultWithoutPrincipalToTheOneWithPrincipalWhenInsolvent() public {
        (uint256 cShares, uint256 dShares) = _buildTwoReserveVaultState();
        _loss(vaultA, 150_000_000);
        uint256 assets = vaultA.totalAssets();
        assertEq(assets, 50_000_000, "A holds half of the principal");
        uint256 priceBefore = _sharePrice(vaultA);

        vm.expectEmit(false, false, false, true, address(vaultA));
        emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
            settlementHook,
            address(vaultC),
            PRINCIPAL,
            cShares,
            cShares + dShares,
            assets,
            true
        );
        vm.expectEmit(false, false, false, true, address(vaultA));
        emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
            settlementHook,
            address(reserveD),
            0,
            dShares,
            0,
            assets,
            true
        );
        _trigger();

        assertEq(vaultA.balanceOf(address(reserveD)), 0, "D holds nothing");
        assertEq(vaultA.totalSupply(), vaultA.balanceOf(address(vaultC)), "the supply is C's alone");
        assertLe(_sharePrice(vaultA), priceBefore, "the share price did not rise");
    }

    function testShouldNotChangeAnythingTheSecondTimeWithoutOtherHoldersWhenInsolvent() public {
        _buildTwoReserveVaultState();
        _loss(vaultA, 150_000_000);

        SettlementRecorder recorder = new SettlementRecorder(address(vaultC));
        address doubleRun = address(new SettlementDoubleRunHook(settlementHook, recorder));
        _setPreHook(vaultA, PlasmaVault.withdraw.selector, doubleRun);
        vm.recordLogs();
        _trigger();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(recorder.count(), 3, "three snapshots");
        assertTrue(recorder.at(1).reserveShares != recorder.at(0).reserveShares, "the first run settles");
        assertEq(recorder.at(2).reserveShares, recorder.at(1).reserveShares, "the second run changes nothing");
        assertEq(recorder.at(2).totalSupply, recorder.at(1).totalSupply, "supply unchanged");
        uint256 events;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vaultA) && logs[i].topics[0] == SETTLED_TOPIC) {
                ++events;
            }
        }
        assertEq(events, 2, "two events from the first run, none from the second");
    }

    function testShouldRemoveSharesWithoutPrincipalAndKeepTheSupplyWhenSolvent() public {
        (uint256 cShares, uint256 dShares) = _buildTwoReserveVaultState();
        _loss(vaultA, 50_000_000);
        uint256 assets = vaultA.totalAssets();
        assertEq(assets, 150_000_000, "A is solvent");
        uint256 priceBefore = _sharePrice(vaultA);

        // independent model of the state with no other holders and a reserve vault without principal
        uint256 assetsPlusOne = assets + 1;
        uint256 equity = assetsPlusOne - PRINCIPAL;
        uint256 total = Math.max(
            Math.ceilDiv((SCALE + 2) * assetsPlusOne, equity),
            Math.ceilDiv((cShares + dShares) * assetsPlusOne, PRINCIPAL)
        );
        uint256 target = Math.ceilDiv(PRINCIPAL * total, assetsPlusOne);
        assertGe(target, cShares + dShares, "the share count does not shrink");

        vm.expectEmit(false, false, false, true, address(vaultA));
        emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
            settlementHook,
            address(vaultC),
            PRINCIPAL,
            cShares,
            target,
            assets,
            false
        );
        vm.expectEmit(false, false, false, true, address(vaultA));
        emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
            settlementHook,
            address(reserveD),
            0,
            dShares,
            0,
            assets,
            false
        );
        _trigger();

        assertEq(vaultA.balanceOf(address(reserveD)), 0, "D holds nothing");
        assertLe(_sharePrice(vaultA), priceBefore, "the share price did not rise");
    }

    function testShouldLeaveSharesAloneWhenNoReserveVaultHasPrincipalAndNobodyElseHoldsShares() public {
        // D holds shares through a deposit; C has no principal and no shares
        _depositFor(address(reserveD), PRINCIPAL);
        uint256 userShares = vaultA.balanceOf(address(reserveD));
        assertEq(vaultA.totalSupply(), userShares, "only D holds shares");

        vm.recordLogs();
        _depositFor(address(reserveD), 1_000_000);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        for (uint256 i; i < logs.length; ++i) {
            assertFalse(
                logs[i].emitter == address(vaultA) && logs[i].topics[0] == SETTLED_TOPIC,
                "no settlement event"
            );
        }
        assertGt(vaultA.balanceOf(address(reserveD)), userShares, "D keeps its shares and gets the new ones");
        assertEq(vaultA.totalSupply(), vaultA.balanceOf(address(reserveD)), "D is the only holder");
    }
}

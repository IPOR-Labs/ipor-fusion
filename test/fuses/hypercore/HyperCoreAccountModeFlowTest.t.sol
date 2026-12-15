// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import {HyperCoreEffectSettlementBase} from "./HyperCoreEffectSettlementBase.sol";
import {NavJumpFloorFixture} from "./HyperCoreNavJumpFloorFixture.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {ReadResult} from "../../../contracts/universal_reader/UniversalReader.sol";
import {
    HyperCoreDepositFuse,
    HyperCoreDepositFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreDepositFuse.sol";
import {
    HyperCoreMarginFuse,
    HyperCoreMarginFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreMarginFuse.sol";
import {
    HyperCoreOrderFuse,
    HyperCoreOrderFuseEnterData
} from "../../../contracts/fuses/hypercore/HyperCoreOrderFuse.sol";
import {HyperCoreAccountModeFuse} from "../../../contracts/fuses/hypercore/HyperCoreAccountModeFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCorePendingReader} from "../../../contracts/fuses/hypercore/HyperCorePendingReader.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCorePendingSafeActionPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/HyperCorePendingSafeActionPreHook.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";
import {PrecompileLib} from "./simulation/src/PrecompileLib.sol";
import {HLConstants} from "./simulation/src/common/HLConstants.sol";
import {ICoreWriter} from "./simulation/src/interfaces/ICoreWriter.sol";
import {HyperCore} from "./simulation/HyperCore.sol";

/// @dev Local copy of the lagging CoreDepositWallet test double: `depositFor` pulls the USDC on the EVM side at once,
///      but Core credits the recipient only when the test calls `land()`.
contract AccountModeLaggingCoreDepositWallet {
    HyperCore private constant HYPER_CORE = HyperCore(payable(0x9999999999999999999999999999999999999999));

    address public immutable token;
    uint64 public immutable tokenIndex;
    address public pendingRecipient;
    uint256 public pendingAmount;

    constructor(address token_, uint64 tokenIndex_) {
        token = token_;
        tokenIndex = tokenIndex_;
    }

    function paused() external pure returns (bool) {
        return false;
    }

    function depositFor(address recipient_, uint256 amount_, uint32) external {
        IERC20(token).transferFrom(msg.sender, address(this), amount_);
        pendingRecipient = recipient_;
        pendingAmount += amount_;
    }

    function land() external {
        uint256 amount = pendingAmount;
        pendingAmount = 0;
        HYPER_CORE.executeTokenTransfer(address(0), tokenIndex, pendingRecipient, amount);
    }
}

/// @notice Account mode flow on the offline HyperCore simulator. A pair of tests on one scene: a vault in the unified
///         account mode closes a profitable short while a deposit is in transit, the profit lands on spot USDC and the
///         pending record closes before the real credit (control); the same scene after `HyperCoreAccountModeFuse`
///         leaves spot and the record untouched and only the real credit ends the window (real). Further tests show the
///         window the account mode action opens itself and what an open deposit window refuses.
/// @dev The unified account mode is a model of the simulator (a positive realized perp result lands on spot USDC, the
///      switch moves the whole perp balance of the default dex to spot, margin of the open short included), see
///      `simulation/VENDORED.md`. The mode is set before the perp balance is restored, because the switch empties it;
///      the restore takes the same amount out of spot so that the Core value is not counted twice. The simulator
///      values an open short wrongly after a mark move, so the assertions read spot balances and the pending record,
///      never the vault value.
contract HyperCoreAccountModeFlowTest is HyperCoreEffectSettlementBase {
    uint64 internal constant HYPE_MARK_PX = 400_000;
    uint16 internal constant MAKER_FEE = 2_000;
    uint64 internal constant LIMIT_PX_BUY = 45e8;
    uint64 internal constant LIMIT_PX_SELL = 35e8;
    uint64 internal constant SZ_OPEN = 1_000e8;
    uint256 internal constant ACTIVATION_DEPOSIT = 100_000e6;
    uint256 internal constant WINDOW_DEPOSIT = 10_000e6;
    uint64 internal constant FREE_PERP_USD6 = 50_000e6;
    uint64 internal constant CLOSE_PX = 280_000;

    HyperCorePendingSafeExecutor internal _entry;
    HyperCorePendingSafeActionPreHook internal _hook;
    HyperCorePendingReader internal _pendingReader;
    AccountModeLaggingCoreDepositWallet internal _laggingWallet;
    HyperCoreAccountModeFuse internal _modeFuse;

    function setUp() public override {
        super.setUp();
        _pendingReader = new HyperCorePendingReader();
        _entry = new HyperCorePendingSafeExecutor();
        _hook = new HyperCorePendingSafeActionPreHook(address(_entry));
        _modeFuse = new HyperCoreAccountModeFuse(MARKET_ID);

        address[] memory fuses = new address[](1);
        fuses[0] = address(_modeFuse);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).addFuses(fuses);

        // Alpha (this test) reaches Core's USDC through a wallet whose credit lags until `land()`.
        _laggingWallet = new AccountModeLaggingCoreDepositWallet(address(_usdc), USDC_TOKEN);
        PrecompileLib.TokenInfo memory usdcInfo = PrecompileLib.TokenInfo({
            name: "USDC",
            spots: new uint64[](0),
            deployerTradingFeeShare: 0,
            deployer: address(0),
            evmContract: address(_laggingWallet),
            szDecimals: 8,
            weiDecimals: 8,
            evmExtraWeiDecimals: -2
        });
        _hyperCore.registerTokenInfo(USDC_TOKEN, usdcInfo);

        _grantMarket55();

        vm.prank(_atomist);
        _accessManager.grantRole(Roles.ALPHA_ROLE, address(_entry), 0);
        _rewireExecuteHooks();

        // Activate the vault's Core account with a deposit that lands at once, then move margin to perp.
        _coreDeposit(ACTIVATION_DEPOSIT);
        _laggingWallet.land();
        _passWindow();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "activation settled");

        _vault.execute(_margin(uint256(FREE_PERP_USD6)));
        _settle(2);
        _passWindow();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "margin settled");

        // Fixed mark price, explicit fee, short 1000 HYPE.
        CoreSimulatorLib.forcePerpLeverage(address(_vault), HYPE_PERP, 10);
        CoreSimulatorLib.setMarkPx(HYPE_PERP, HYPE_MARK_PX);
        CoreSimulatorLib.setOraclePx(HYPE_PERP, HYPE_MARK_PX);
        CoreSimulatorLib.setPerpMakerFee(MAKER_FEE);
        _vault.execute(_order(false, LIMIT_PX_SELL, SZ_OPEN, false, CLOID_1));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), -100_000, "setup: short 1000 HYPE");
        vm.roll(block.number + 1);
    }

    // ------------------------------------------------------------------
    // 1. control: the unified mode shows the hazard
    // ------------------------------------------------------------------

    /// @notice Control. The vault is in the unified account mode (set by a raw action from the vault address, a state
    ///         the repository's fuses cannot produce). A reduce-only close with a profit of at least the in-transit
    ///         deposit raises the spot USDC balance, so the pending record is observed as settled before the real
    ///         credit lands: the window closes too early.
    function testControlUnifiedModeProfitableCloseSettlesWindowBeforeCredit() public {
        _setUnifiedModeAndRestoreFreePerp();

        _coreDeposit(WINDOW_DEPOSIT);
        assertTrue(_isPendingLive(), "the deposit window is open");
        uint256 expectedBalance = _expectedBalance();
        uint64 spotBefore = _spotTotal();
        assertEq(
            expectedBalance - uint256(spotBefore),
            WINDOW_DEPOSIT * 100,
            "the record waits for exactly the deposit"
        );

        uint256 grossProfit = _closeShortWithProfit();

        assertEq(
            uint256(_spotTotal()),
            uint256(spotBefore) + grossProfit * 100,
            "unified mode: the realized profit landed on spot USDC"
        );
        assertGe(uint256(_spotTotal()), expectedBalance, "spot reached the record threshold without the credit");

        _passWindow();
        assertEq(_laggingWallet.pendingAmount(), WINDOW_DEPOSIT, "the deposit credit has not landed");
        assertFalse(_isPendingLive(), "the window is settled before the real credit: closed too early");

        // the first user call latches the settled record although the deposit is still in transit
        _usdc.mint(_secondUser, 1_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectEmit(false, false, false, false, address(_vault));
        emit HyperCorePendingLib.HyperCoreActionSettled(0);
        uint256 minted = _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();
        assertGt(minted, 0, "the user deposit went through");
        assertFalse(_isPending(), "the record was cleared");
        assertEq(_laggingWallet.pendingAmount(), WINDOW_DEPOSIT, "the credit is still in transit");
    }

    // ------------------------------------------------------------------
    // 2. real: the same scene after the account mode fuse
    // ------------------------------------------------------------------

    /// @notice Real. The same scene, but the vault runs `HyperCoreAccountModeFuse` through `execute` first: the mode
    ///         reads disabled, another account stays at default, the profitable close leaves spot and the record
    ///         untouched and only the real credit ends the window.
    function testRealAccountModeFuseKeepsSpotAndRecordUntouchedByProfitableClose() public {
        _setUnifiedModeAndRestoreFreePerp();
        assertEq(
            _hyperCore.readAccountMode(address(_vault)),
            HLConstants.ABSTRACTION_UNIFIED_ACCOUNT,
            "unified before"
        );

        _vault.execute(_modeFuseActions());
        assertEq(
            _hyperCore.readAccountMode(address(_vault)),
            HLConstants.ABSTRACTION_UNIFIED_ACCOUNT,
            "not applied before the block advances"
        );
        CoreSimulatorLib.nextBlock();
        assertEq(_hyperCore.readAccountMode(address(_vault)), HLConstants.ABSTRACTION_DISABLED, "vault reads disabled");
        assertEq(_hyperCore.readAccountMode(_user), 0, "another account stays at default");
        assertEq(_hyperCore.readAccountMode(_secondUser), 0, "another account stays at default");
        assertEq(
            uint256(_perpBalance()),
            uint256(FREE_PERP_USD6),
            "the switch to disabled does not move the perp USDC"
        );

        _passWindow();
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the mode window settled");

        _coreDeposit(WINDOW_DEPOSIT);
        uint64 pendingUntil = _pendingUntil();
        assertTrue(_isPendingLive(), "the deposit window is open");
        uint256 expectedBalance = _expectedBalance();
        uint64 spotBefore = _spotTotal();
        assertEq(
            expectedBalance - uint256(spotBefore),
            WINDOW_DEPOSIT * 100,
            "the record waits for exactly the deposit"
        );
        uint64 perpBefore = _perpBalance();

        uint256 grossProfit = _closeShortWithProfit();

        assertEq(uint256(_perpBalance()), uint256(perpBefore) + grossProfit - _closeFeeUsd6(), "profit on perp");
        assertEq(_spotTotal(), spotBefore, "the profit did not reach spot USDC");
        assertLt(uint256(_spotTotal()), expectedBalance, "spot is below the record threshold");

        _passWindow();
        assertTrue(_isPendingLive(), "the record still waits for the credit after the window");
        assertEq(_pendingUntil(), pendingUntil, "the record was not replaced");

        _usdc.mint(_secondUser, 1_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();

        _laggingWallet.land();
        assertFalse(_isPendingLive(), "the real credit settles the record");
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "record latched and cleared");
    }

    // ------------------------------------------------------------------
    // 3. the window after the account mode action
    // ------------------------------------------------------------------

    function testWindowAfterAccountModeActionHoldsUserDepositUntilSettlement() public {
        assertEq(_hyperCore.readAccountMode(address(_vault)), 0, "the vault starts at default");

        vm.recordLogs();
        _vault.execute(_modeFuseActions());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 nonce = _enqueuedNonce(logs);
        uint64 pendingUntil = _pendingUntil();
        assertTrue(_isPendingLive(), "the account mode action opened a window");
        assertEq(pendingUntil, uint64(block.timestamp + 2), "the default window of 2 seconds");

        bytes memory pendingErr = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            pendingUntil
        );

        // a user deposit waits
        _usdc.mint(_secondUser, 1_000e6);
        vm.startPrank(_secondUser);
        _usdc.approve(address(_vault), 1_000e6);
        vm.expectRevert(pendingErr);
        _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();

        // an external refresh waits
        vm.prank(_atomist);
        vm.expectRevert(pendingErr);
        _vault.updateMarketsBalances(_marketIdsOf(MARKET_ID));

        // a second execute with a transfer fuse (and with the mode fuse itself) is refused
        vm.expectRevert(pendingErr);
        _vault.execute(_deposit(1_000e6));
        vm.expectRevert(pendingErr);
        _vault.execute(_margin(1_000e6));
        vm.expectRevert(pendingErr);
        _vault.execute(_modeFuseActions());

        // the window passes and Core applies the action
        _passWindow();
        CoreSimulatorLib.nextBlock();
        assertEq(_hyperCore.readAccountMode(address(_vault)), HLConstants.ABSTRACTION_DISABLED, "mode applied");

        // the first hook closes the record and the deposit goes through
        vm.startPrank(_secondUser);
        vm.expectEmit(false, false, false, true, address(_vault));
        emit HyperCorePendingLib.HyperCoreActionSettled(nonce);
        uint256 minted = _vault.deposit(1_000e6, _secondUser);
        vm.stopPrank();
        assertGt(minted, 0, "the user deposit went through after the settlement");
        assertEq(_vault.balanceOf(_secondUser), minted, "shares minted to the depositor");
        assertFalse(_isPending(), "record cleared");
    }

    // ------------------------------------------------------------------
    // 4. an open deposit window refuses the account mode fuse
    // ------------------------------------------------------------------

    function testOpenDepositWindowRefusesAccountModeFuseDirectAndThroughEntry() public {
        _coreDeposit(WINDOW_DEPOSIT);
        uint64 pendingUntil = _pendingUntil();
        assertTrue(_isPendingLive(), "the deposit window is open");

        // Alpha straight to the vault: the hook refuses
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.execute(_modeFuseActions());

        // An empty batch runs no fuse, so only the pending-action hook of the vault can refuse it
        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.execute(new FuseAction[](0));

        // through the entry contract: the fuse is not pending-safe, the entry contract refuses the batch
        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                address(_modeFuse),
                HyperCoreAccountModeFuse.enter.selector
            )
        );
        _entry.execute(address(_vault), _modeFuseActions());

        CoreSimulatorLib.nextBlock();
        assertEq(_hyperCore.readAccountMode(address(_vault)), 0, "no account mode action reached Core");
        assertEq(_pendingUntil(), pendingUntil, "the deposit record was not replaced");
    }

    // ------------------------------------------------------------------
    // 5. a batch cannot carry a second transfer behind the first
    // ------------------------------------------------------------------

    /// @notice `[margin, enter]` in one `execute`: the margin fuse opens a window, so the account mode fuse behind it
    ///         refuses with the window of the first action and the whole batch reverts.
    function testBatchMarginThenAccountModeRevertsWithWindowOfFirstAction() public {
        uint64 pendingUntil = uint64(block.timestamp + 2);
        uint64 perpBefore = _perpBalance();
        FuseAction[] memory batch = new FuseAction[](2);
        batch[0] = _margin(1_000e6)[0];
        batch[1] = _modeFuseActions()[0];

        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.execute(batch);

        _assertBatchLeftNothing(perpBefore);
    }

    /// @notice `[enter, deposit]` in one `execute`: the account mode fuse opens a window, so the deposit fuse behind it
    ///         refuses with the window of the first action and the whole batch reverts.
    function testBatchAccountModeThenDepositRevertsWithWindowOfFirstAction() public {
        uint64 pendingUntil = uint64(block.timestamp + 2);
        uint64 perpBefore = _perpBalance();
        FuseAction[] memory batch = new FuseAction[](2);
        batch[0] = _modeFuseActions()[0];
        batch[1] = _deposit(1_000e6)[0];

        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _vault.execute(batch);

        _assertBatchLeftNothing(perpBefore);
    }

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------

    /// @dev The reverted batch left no record, sent no deposit, and Core still reads the default mode and the same
    ///      perp balance.
    function _assertBatchLeftNothing(uint64 perpBefore_) internal {
        assertFalse(_isPending(), "no pending record was left");
        assertEq(_pendingUntil(), 0, "the record slot is empty");
        assertEq(_laggingWallet.pendingAmount(), 0, "no deposit reached the wallet");
        CoreSimulatorLib.nextBlock();
        assertEq(_hyperCore.readAccountMode(address(_vault)), 0, "the account mode is unchanged");
        assertEq(_perpBalance(), perpBefore_, "no margin moved");
    }

    /// @dev Sets the vault's account mode to unified with a raw CoreWriter action sent from the vault address, applies
    ///      it, and restores the perp balance the switch moved to spot (the whole perp balance of the default dex,
    ///      margin of the open short included), so the closing fee can be paid. The same amount is taken out of spot,
    ///      so the Core value is conserved and not counted twice.
    function _setUnifiedModeAndRestoreFreePerp() internal {
        vm.prank(address(_vault));
        ICoreWriter(HyperCoreLib.CORE_WRITER).sendRawAction(
            abi.encodePacked(
                uint8(1),
                uint24(HLConstants.SET_ABSTRACTION_ACTION),
                abi.encode(address(_vault), HLConstants.ABSTRACTION_UNIFIED_ACCOUNT)
            )
        );
        CoreSimulatorLib.nextBlock();
        assertEq(
            _hyperCore.readAccountMode(address(_vault)),
            HLConstants.ABSTRACTION_UNIFIED_ACCOUNT,
            "setup: unified mode applied"
        );
        assertEq(_perpBalance(), 0, "setup: the switch moved the whole perp balance to spot");
        uint64 spotAfterSwitch = _spotTotal();
        uint64 moved = FREE_PERP_USD6 * 100;
        assertGe(spotAfterSwitch, moved, "setup: spot holds the moved perp balance");
        CoreSimulatorLib.forceSpotBalance(address(_vault), USDC_TOKEN, spotAfterSwitch - moved);
        CoreSimulatorLib.forcePerpBalance(address(_vault), FREE_PERP_USD6);
        assertEq(_perpBalance(), FREE_PERP_USD6, "setup: perp balance restored for the closing fee");
        assertEq(_spotTotal(), spotAfterSwitch - moved, "setup: restored from spot, not minted on top");
    }

    /// @dev Falls the mark to `CLOSE_PX` and closes the whole short reduce-only through the entry contract. Returns the
    ///      gross realized profit in USDC (6 decimals), asserted to cover the in-transit deposit after the fee.
    function _closeShortWithProfit() internal returns (uint256 grossProfit) {
        uint256 lots = uint256(SZ_OPEN) / 1e6;
        grossProfit = lots * (uint256(HYPE_MARK_PX) - uint256(CLOSE_PX));
        assertGe(
            grossProfit - _closeFeeUsd6(),
            WINDOW_DEPOSIT,
            "the profit after the fee covers the in-transit deposit"
        );
        CoreSimulatorLib.setMarkPx(HYPE_PERP, CLOSE_PX);
        CoreSimulatorLib.setOraclePx(HYPE_PERP, CLOSE_PX);

        _entry.execute(address(_vault), _order(true, LIMIT_PX_BUY, SZ_OPEN, true, CLOID_2));
        CoreSimulatorLib.nextBlock();
        assertEq(_szi(), 0, "the whole short is closed inside the window");
    }

    function _closeFeeUsd6() internal pure returns (uint256) {
        return ((uint256(SZ_OPEN) / 1e6) * uint256(CLOSE_PX) * uint256(MAKER_FEE)) / 1e6;
    }

    function _perpBalance() internal returns (uint64) {
        return _hyperCore.readPerpBalance(address(_vault));
    }

    function _modeFuseActions() internal view returns (FuseAction[] memory) {
        return _one(address(_modeFuse), abi.encodeWithSelector(HyperCoreAccountModeFuse.enter.selector));
    }

    /// @dev Reads the nonce of the `HyperCoreActionEnqueued` event the vault emitted and checks that it describes the
    ///      account mode action (class 1, action 16, payload hash of the disabled-mode payload for the vault).
    function _enqueuedNonce(Vm.Log[] memory logs_) internal view returns (uint256 nonce) {
        bool found;
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(_vault) &&
                logs_[i].topics[0] == HyperCorePendingLib.HyperCoreActionEnqueued.selector
            ) {
                (uint256 nonce_, uint8 actionClass, , , , , , uint24 actionId, bytes32 payloadHash) = abi.decode(
                    logs_[i].data,
                    (uint256, uint8, uint8, uint64, uint256, uint64, uint64, uint24, bytes32)
                );
                assertEq(actionClass, 1, "transfer class record");
                assertEq(actionId, HyperCoreLib.ACTION_SET_ABSTRACTION, "action 16");
                assertEq(
                    payloadHash,
                    keccak256(abi.encodePacked(uint8(1), uint24(16), abi.encode(address(_vault), uint8(1)))),
                    "payload hash of the disabled-mode payload for the vault"
                );
                nonce = nonce_;
                found = true;
            }
        }
        assertTrue(found, "the enqueued event was emitted");
    }

    function _rewireExecuteHooks() internal {
        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = PlasmaVault.execute.selector;
        selectors[1] = PlasmaVault.updateMarketsBalances.selector;
        address[] memory implementations = new address[](2);
        implementations[0] = address(_hook);
        implementations[1] = address(_hook);
        bytes32[][] memory substrates = new bytes32[][](2);
        substrates[0] = new bytes32[](0);
        substrates[1] = new bytes32[](0);
        vm.prank(_atomist);
        PlasmaVaultGovernance(address(_vault)).setPreHookImplementations(selectors, implementations, substrates);
    }

    function _grantMarket55() internal {
        bytes32[] memory substrates = new bytes32[](9);
        substrates[0] = HyperCoreSubstrateLib.encodeSpotToken(USDC_TOKEN, address(_usdc));
        substrates[1] = HyperCoreSubstrateLib.encodePerpMarket(HYPE_PERP, 1_000_000e6, false);
        substrates[2] = HyperCoreSubstrateLib.encodeDestination(HyperCoreLib.systemAddress(USDC_TOKEN));
        substrates[3] = HyperCoreSubstrateLib.encodeDestination(address(_vault));
        substrates[4] = HyperCoreSubstrateLib.encodeBuilder(_builder, 100);
        substrates[5] = HyperCoreSubstrateLib.encodeSendCap(USDC_TOKEN, type(uint128).max);
        substrates[6] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, 2);
        substrates[7] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxUsdClassTransferUsd6,
            1_000_000e6
        );
        substrates[8] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxNavJumpBps,
            type(uint64).max
        );
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(
            MARKET_ID,
            NavJumpFloorFixture.withFloor(substrates)
        );
    }

    function _coreDeposit(uint256 amount_) internal {
        _vault.execute(_deposit(amount_));
    }

    function _deposit(uint256 amount_) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_depositFuse),
                abi.encodeWithSelector(
                    HyperCoreDepositFuse.enter.selector,
                    HyperCoreDepositFuseEnterData({tokenIndex: USDC_TOKEN, amount: amount_})
                )
            );
    }

    function _margin(uint256 usd6_) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_marginFuse),
                abi.encodeWithSelector(
                    HyperCoreMarginFuse.enter.selector,
                    HyperCoreMarginFuseEnterData({usd6: uint64(usd6_), toPerp: true})
                )
            );
    }

    function _order(
        bool isBuy_,
        uint64 limitPx_,
        uint64 sz_,
        bool reduceOnly_,
        uint128 cloid_
    ) internal view returns (FuseAction[] memory) {
        return
            _one(
                address(_orderFuse),
                abi.encodeWithSelector(
                    HyperCoreOrderFuse.enter.selector,
                    HyperCoreOrderFuseEnterData({
                        asset: HYPE_PERP,
                        isBuy: isBuy_,
                        limitPx: limitPx_,
                        sz: sz_,
                        reduceOnly: reduceOnly_,
                        tif: HyperCoreLib.TIF_IOC,
                        cloid: cloid_
                    })
                )
            );
    }

    function _one(address fuse_, bytes memory data_) internal pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(fuse_, data_);
    }

    function _szi() internal view returns (int64) {
        return HyperCoreLib.position(address(_vault), HYPE_PERP).szi;
    }

    function _spotTotal() internal view returns (uint64) {
        return HyperCoreLib.spotBalance(address(_vault), USDC_TOKEN).total;
    }

    function _expectedBalance() internal view returns (uint256) {
        ReadResult memory r = _vault.read(
            address(_pendingReader),
            abi.encodeCall(HyperCorePendingReader.pendingState, ())
        );
        return abi.decode(r.data, (HyperCorePendingReader.PendingStateResult)).state.expectedBalance;
    }

    function _passWindow() internal {
        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
    }

    function _pendingUntil() internal view returns (uint64) {
        return uint64(uint256(vm.load(address(_vault), PENDING_SLOT)));
    }

    function _isPendingLive() internal view returns (bool) {
        ReadResult memory r = _vault.read(
            address(_pendingReader),
            abi.encodeCall(HyperCorePendingReader.isActionPending, ())
        );
        return abi.decode(r.data, (bool));
    }
}

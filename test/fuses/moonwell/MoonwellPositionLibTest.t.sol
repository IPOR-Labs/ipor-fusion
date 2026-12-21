// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";
import {PlasmaVaultLib} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {PlasmaVaultStorageLib} from "../../../contracts/libraries/PlasmaVaultStorageLib.sol";
import {TransientStorageLib} from "../../../contracts/transient_storage/TransientStorageLib.sol";

/// @dev Comptroller of a Compound V2 style venue with a settable account liquidity
contract MockComptroller {
    address public oracle;
    address[] private _assetsIn;
    uint256 private _errorCode;
    uint256 private _liquidity;
    uint256 private _shortfall;

    constructor(address oracle_) {
        oracle = oracle_;
    }

    function setOracle(address oracle_) external {
        oracle = oracle_;
    }

    function setAssetsIn(address[] memory assetsIn_) external {
        _assetsIn = assetsIn_;
    }

    function setLiquidity(uint256 errorCode_, uint256 liquidity_, uint256 shortfall_) external {
        _errorCode = errorCode_;
        _liquidity = liquidity_;
        _shortfall = shortfall_;
    }

    function getAssetsIn(address) external view returns (address[] memory) {
        return _assetsIn;
    }

    function getAccountLiquidity(address) external view returns (uint256, uint256, uint256) {
        return (_errorCode, _liquidity, _shortfall);
    }
}

/// @dev mToken with a settable debt of every account
contract MockMToken {
    address public comptroller;
    uint256 private _borrow;
    uint256 public accrualCount;
    bool private _accrualReverts;

    constructor(address comptroller_) {
        comptroller = comptroller_;
    }

    function setBorrow(uint256 borrow_) external {
        _borrow = borrow_;
    }

    function setAccrualReverts(bool reverts_) external {
        _accrualReverts = reverts_;
    }

    function exchangeRateCurrent() external returns (uint256) {
        require(!_accrualReverts, "accrual failed");
        ++accrualCount;
        return 1e18;
    }

    function borrowBalanceStored(address) external view returns (uint256) {
        return _borrow;
    }

    function borrowBalanceCurrent(address) external view returns (uint256) {
        return _borrow;
    }
}

/// @dev Venue oracle with a settable price per mToken
contract MockVenueOracle {
    mapping(address => uint256) private _prices;

    function setPrice(address mToken_, uint256 price_) external {
        _prices[mToken_] = price_;
    }

    function getUnderlyingPrice(address mToken_) external view returns (uint256) {
        return _prices[mToken_];
    }
}

/// @dev Balance fuse that answers the marker call
contract MockMarkerBalanceFuse {
    bool private immutable _answer;

    constructor(bool answer_) {
        _answer = answer_;
    }

    function supportsHealthFactorCheckAfterExecute() external view returns (bool) {
        return _answer;
    }
}

/// @dev Balance fuse without the marker (an older Moonwell balance fuse)
contract MockLegacyBalanceFuse {
    function balanceOf() external pure returns (uint256) {
        return 0;
    }
}

/// @dev Runs the library in its own context, like a fuse in the vault: it holds the execution flag and the balance
///      fuse registry of the vault in its storage and the deferred record in its transient storage
contract MoonwellPositionLibHarness {
    function setExecutionStarted(bool started_) external {
        if (started_) {
            PlasmaVaultLib.executeStarted();
        } else {
            PlasmaVaultLib.executeFinished();
        }
    }

    function setBalanceFuse(uint256 marketId_, address balanceFuse_) external {
        PlasmaVaultStorageLib.getBalanceFuses().fuseAddresses[marketId_] = balanceFuse_;
    }

    /// @dev before hook, the action (the new debt and liquidity of the account), after hook
    function action(
        uint256 marketId_,
        address comptroller_,
        uint256 minHealthFactor_,
        bool immediate_,
        address debtMToken_,
        uint256 debtAfter_,
        uint256 liquidityAfter_,
        uint256 shortfallAfter_
    ) external returns (bool deferred) {
        MoonwellPositionLib.Position memory before;
        (before, deferred) = MoonwellPositionLib.beforeHealthLoweringAction(
            marketId_,
            comptroller_,
            minHealthFactor_,
            immediate_
        );
        MockMToken(debtMToken_).setBorrow(debtAfter_);
        MockComptroller(comptroller_).setLiquidity(0, liquidityAfter_, shortfallAfter_);
        MoonwellPositionLib.afterHealthLoweringAction(before, deferred, comptroller_, minHealthFactor_);
    }

    /// @dev The same action called by the harness on itself, as the vault runs the actions of a callback through
    ///      `executeInternal` (msg.sender == address(this) in the library)
    function actionInCallback(
        uint256 marketId_,
        address comptroller_,
        uint256 minHealthFactor_,
        address debtMToken_,
        uint256 debtAfter_,
        uint256 liquidityAfter_
    ) external returns (bool deferred) {
        return
            this.action(marketId_, comptroller_, minHealthFactor_, false, debtMToken_, debtAfter_, liquidityAfter_, 0);
    }

    function finishDeferredCheck(uint256 marketId_) external {
        MoonwellPositionLib.finishDeferredCheck(marketId_);
    }

    function readPosition(address comptroller_) external returns (uint256 debtUsd, uint256 weightedCollateralUsd) {
        MoonwellPositionLib.Position memory position = MoonwellPositionLib.readPosition(comptroller_);
        return (position.debtUsd, position.weightedCollateralUsd);
    }

    function requireNotWorse(
        uint256 debtBefore_,
        uint256 collateralBefore_,
        uint256 debtAfter_,
        uint256 collateralAfter_,
        uint256 minHealthFactor_
    ) external pure {
        MoonwellPositionLib.requireNotWorse(
            MoonwellPositionLib.Position(debtBefore_, collateralBefore_),
            MoonwellPositionLib.Position(debtAfter_, collateralAfter_),
            minHealthFactor_
        );
    }

    function maxWithdrawKeepingMinimum(
        uint256 debtUsd_,
        uint256 weightedCollateralUsd_,
        address comptroller_,
        address mToken_,
        uint256 minHealthFactor_
    ) external view returns (uint256) {
        return
            MoonwellPositionLib.maxWithdrawKeepingMinimum(
                MoonwellPositionLib.Position(debtUsd_, weightedCollateralUsd_),
                comptroller_,
                mToken_,
                minHealthFactor_
            );
    }

    function checkHealthFactor(address comptroller_, uint256 minHealthFactor_) external {
        MoonwellPositionLib.checkHealthFactor(comptroller_, minHealthFactor_);
    }

    function validateMinHealthFactor(uint256 minHealthFactor_) external pure {
        MoonwellPositionLib.validateMinHealthFactor(minHealthFactor_);
    }

    function validateComptroller(address comptroller_) external view {
        MoonwellPositionLib.validateComptroller(comptroller_);
    }

    function validateMarketId(uint256 marketId_) external pure {
        MoonwellPositionLib.validateMarketId(marketId_);
    }

    function record(uint256 marketId_) external view returns (uint256[4] memory words) {
        uint256 slot = uint256(
            keccak256(abi.encode(marketId_, MoonwellPositionLib.MOONWELL_HEALTH_CHECK_TRANSIENT_SLOT))
        );
        for (uint256 i; i < 4; ++i) {
            words[i] = uint256(TransientStorageLib.tload(bytes32(slot + i)));
        }
    }
}

/// @title MoonwellPositionLibTest
/// @notice IL-9860: the before/after health factor rule of the Moonwell fuses, its deferral to the end of an execute,
///         the instant-path clamp and the constructor validators, on mocks (no fork)
/// @dev Relies on `isolate = false` (foundry.toml): the deferred record written by one harness call is read by the
///      next call of the same test, as within one vault transaction.
contract MoonwellPositionLibTest is Test {
    uint256 private constant MARKET_ID = 64;
    uint256 private constant MIN_HF = 1.15e18;
    uint256 private constant DEBT = 100e18;

    MoonwellPositionLibHarness private harness;
    MockComptroller private comptroller;
    MockVenueOracle private oracle;
    MockMToken private debtMToken;
    MockMToken private collateralMToken;
    MockMarkerBalanceFuse private markerFuse;

    function setUp() public {
        harness = new MoonwellPositionLibHarness();
        oracle = new MockVenueOracle();
        comptroller = new MockComptroller(address(oracle));
        debtMToken = new MockMToken(address(comptroller));
        collateralMToken = new MockMToken(address(comptroller));
        markerFuse = new MockMarkerBalanceFuse(true);

        address[] memory assetsIn = new address[](2);
        assetsIn[0] = address(collateralMToken);
        assetsIn[1] = address(debtMToken);
        comptroller.setAssetsIn(assetsIn);

        oracle.setPrice(address(debtMToken), 1e18);
        oracle.setPrice(address(collateralMToken), 2e18);

        harness.setBalanceFuse(MARKET_ID, address(markerFuse));
    }

    // ---------------------------------------------------------------- rule

    function testShouldRevertWhenEndsBelowMinimumAndLower() public {
        _setPosition(DEBT, 20e18, 0); // health factor 1.2

        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        _act(true, DEBT, 10e18, 0); // 1.1
    }

    function testShouldRevertWhenActionCausesShortfall() public {
        _setPosition(DEBT, 20e18, 0);

        vm.expectRevert(_tooLow(DEBT, 0, MIN_HF));
        _act(true, DEBT, 0, 5e18);
    }

    function testShouldPassWhenEndsAtMinimum() public {
        _setPosition(DEBT, 50e18, 0);

        _act(true, DEBT, 15e18, 0); // exactly 1.15
    }

    function testShouldPassWhenBelowMinimumButNotLower() public {
        _setPosition(DEBT, 5e18, 0); // 1.05, below the minimum

        _act(true, DEBT, 8e18, 0); // 1.08, still below but higher
        _act(true, 50e18, 5e18, 0); // 1.1 (55 / 50), higher than 1.08 with less debt
    }

    function testShouldPassWhenBelowMinimumAndUnchanged() public {
        _setPosition(DEBT, 5e18, 0);

        _act(true, DEBT, 5e18, 0); // a disable of an empty market: nothing changes

        _setPosition(DEBT, 0, 10e18); // in shortfall: 0.9
        _act(true, DEBT, 0, 10e18);
    }

    function testShouldRevertWhenDebtOpenedBelowMinimum() public {
        _setPosition(0, 0, 0);

        vm.expectRevert(_tooLow(DEBT, 5e18, MIN_HF));
        _act(true, DEBT, 5e18, 0);
    }

    function testShouldPassWhenDebtOpenedAtOrAboveMinimum() public {
        _setPosition(0, 0, 0);

        _act(true, DEBT, 15e18, 0);
    }

    function testShouldRevertWhenBelowMinimumAndLowerOrLargerUnderRequireNotWorse() public {
        /// @dev W1 * D0 < W0 * D1 with W1 / D1 = 1.1 < W0 / D0 = 1.12, both below 1.15
        vm.expectRevert(_tooLow(200e18, 20e18, MIN_HF));
        harness.requireNotWorse(DEBT, 112e18, 200e18, 220e18, MIN_HF);

        /// @dev same health factor 1.12 with twice the debt: a position below the minimum may not grow
        vm.expectRevert(_tooLow(200e18, 24e18, MIN_HF));
        harness.requireNotWorse(DEBT, 112e18, 200e18, 224e18, MIN_HF);

        /// @dev higher health factor (1.13) but 1 wei more debt, still below the minimum
        vm.expectRevert(_tooLow(DEBT + 1, 13e18 - 1, MIN_HF));
        harness.requireNotWorse(DEBT, 112e18, DEBT + 1, 113e18, MIN_HF);

        harness.requireNotWorse(DEBT, 112e18, 0, 0, MIN_HF); // no debt after
    }

    function testShouldPassWhenBelowMinimumAndDebtGoesDown() public {
        /// @dev deleverage at the same health factor 1.12: half the debt and half the weighted collateral
        harness.requireNotWorse(DEBT, 112e18, 50e18, 56e18, MIN_HF);
        /// @dev deleverage (withdraw, sell, repay) that raises the health factor to 1.1333, still below the minimum
        harness.requireNotWorse(DEBT, 112e18, 60e18, 68e18, MIN_HF);
        /// @dev repay only: lower debt, same weighted collateral, 1.1313
        harness.requireNotWorse(DEBT, 112e18, 99e18, 112e18, MIN_HF);
        /// @dev equal debt, higher health factor
        harness.requireNotWorse(DEBT, 112e18, DEBT, 113e18, MIN_HF);
        /// @dev equal debt, equal health factor (a disable of an empty market)
        harness.requireNotWorse(DEBT, 112e18, DEBT, 112e18, MIN_HF);
    }

    function testShouldPassWithoutDebt() public {
        /// @dev Without debt nothing else is read: a liquidity error code and a zero oracle would revert otherwise
        debtMToken.setBorrow(0);
        comptroller.setLiquidity(9, 0, 0);
        comptroller.setOracle(address(0));

        (uint256 debtUsd, uint256 weightedCollateralUsd) = harness.readPosition(address(comptroller));
        assertEq(debtUsd, 0, "debt");
        assertEq(weightedCollateralUsd, 0, "weighted collateral");

        harness.checkHealthFactor(address(comptroller), MIN_HF);
    }

    function testShouldReadWeightedCollateralFromVenueLiquidity() public {
        _setPosition(DEBT, 20e18, 0);
        (uint256 debtUsd, uint256 weightedCollateralUsd) = harness.readPosition(address(comptroller));
        assertEq(debtUsd, DEBT, "debt");
        assertEq(weightedCollateralUsd, 120e18, "debt plus liquidity");

        comptroller.setLiquidity(0, 0, 30e18);
        (, weightedCollateralUsd) = harness.readPosition(address(comptroller));
        assertEq(weightedCollateralUsd, 70e18, "debt minus shortfall");

        comptroller.setLiquidity(0, 0, 150e18);
        (, weightedCollateralUsd) = harness.readPosition(address(comptroller));
        assertEq(weightedCollateralUsd, 0, "saturates at zero");
    }

    function testShouldAccrueEveryEnteredMarketOnlyWithStoredBorrow() public {
        // the collateral market has no debt: it must still accrue, or the venue would price it at a stale rate
        _setPosition(DEBT, 20e18, 0);
        harness.readPosition(address(comptroller));
        assertEq(collateralMToken.accrualCount(), 1, "collateral-only market accrued");
        assertEq(debtMToken.accrualCount(), 1, "debt market accrued");

        // without a stored borrow in any entered market nothing accrues
        debtMToken.setBorrow(0);
        (uint256 debtUsd, uint256 weightedCollateralUsd) = harness.readPosition(address(comptroller));
        assertEq(debtUsd, 0, "no debt");
        assertEq(weightedCollateralUsd, 0, "nothing else read");
        assertEq(collateralMToken.accrualCount(), 1, "collateral market not accrued without debt");
        assertEq(debtMToken.accrualCount(), 1, "debt market not accrued without debt");
    }

    function testShouldNotAccrueWithoutStoredBorrow() public {
        /// @dev an entered market whose accrual reverts does not block the read of an account without debt
        collateralMToken.setAccrualReverts(true);
        debtMToken.setBorrow(0);
        (uint256 debtUsd, ) = harness.readPosition(address(comptroller));
        assertEq(debtUsd, 0, "no debt");
        harness.checkHealthFactor(address(comptroller), MIN_HF);

        /// @dev with debt every entered market accrues, and the failing one reverts the read
        _setPosition(DEBT, 20e18, 0);
        vm.expectRevert(bytes("accrual failed"));
        harness.readPosition(address(comptroller));
    }

    function testShouldRoundDebtUpAtVenuePrice() public {
        /// @dev 6-decimal underlying: price scaled by 1e30; 1 unit at 1e30 + 1 is 1e12 USD-wei and a remainder
        oracle.setPrice(address(debtMToken), 1e30 + 1);
        debtMToken.setBorrow(1);
        comptroller.setLiquidity(0, 0, 0);

        (uint256 debtUsd, ) = harness.readPosition(address(comptroller));
        assertEq(debtUsd, 1e12 + 1, "rounded up");
    }

    function testShouldRevertWhenVenuePriceIsZero() public {
        _setPosition(DEBT, 20e18, 0);
        oracle.setPrice(address(debtMToken), 0);

        vm.expectRevert(
            abi.encodeWithSelector(MoonwellPositionLib.MoonwellPositionLibInvalidPrice.selector, address(debtMToken))
        );
        harness.readPosition(address(comptroller));

        oracle.setPrice(address(collateralMToken), 0);
        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellPositionLib.MoonwellPositionLibInvalidPrice.selector,
                address(collateralMToken)
            )
        );
        harness.maxWithdrawKeepingMinimum(DEBT, 150e18, address(comptroller), address(collateralMToken), MIN_HF);
    }

    function testShouldRevertWhenLiquidityReturnsErrorCode() public {
        debtMToken.setBorrow(DEBT);
        comptroller.setLiquidity(3, 20e18, 0);

        vm.expectRevert(abi.encodeWithSelector(MoonwellPositionLib.MoonwellPositionLibLiquidityFailed.selector, 3));
        harness.readPosition(address(comptroller));
    }

    function testShouldKeepAbsoluteCheckOfLegacyFuses() public {
        _setPosition(DEBT, 14e18, 0);
        vm.expectRevert(_tooLow(DEBT, 14e18, MIN_HF));
        harness.checkHealthFactor(address(comptroller), MIN_HF);

        comptroller.setLiquidity(0, 0, 1);
        vm.expectRevert(_tooLow(DEBT, 0, 1e18));
        harness.checkHealthFactor(address(comptroller), 1e18);

        comptroller.setLiquidity(0, 15e18, 0);
        harness.checkHealthFactor(address(comptroller), MIN_HF);
    }

    // ---------------------------------------------------------------- deferral

    function testShouldDeferOnlyWhenExecutionStartedAndBalanceFuseHasMarker() public {
        _setPosition(DEBT, 20e18, 0);

        /// @dev not started: immediate, a worse position below the minimum reverts in the action
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        _act(false, DEBT, 10e18, 0);

        /// @dev started and immediate by force (instant path): immediate
        harness.setExecutionStarted(true);
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        _act(true, DEBT, 10e18, 0);

        /// @dev started, marker false: immediate
        harness.setBalanceFuse(MARKET_ID, address(new MockMarkerBalanceFuse(false)));
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        _act(false, DEBT, 10e18, 0);

        /// @dev started, marker true: deferred, the action passes and the starting position is recorded
        harness.setBalanceFuse(MARKET_ID, address(markerFuse));
        assertTrue(_act(false, DEBT, 10e18, 0), "deferred");
        uint256[4] memory words = harness.record(MARKET_ID);
        assertEq(words[0], uint256(uint160(address(comptroller))), "comptroller");
        assertEq(words[1], DEBT, "starting debt");
        assertEq(words[2], 120e18, "starting weighted collateral");
        assertEq(words[3], MIN_HF, "minimum");

        /// @dev the final check refuses the worse end position
        harness.setExecutionStarted(false);
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldCheckImmediatelyInsideCallback() public {
        _setPosition(DEBT, 20e18, 0);
        harness.setExecutionStarted(true);

        /// @dev execute running and marker true, but the action runs in a call of the vault to itself (a callback):
        ///      immediate, a worse position below the minimum reverts in the action
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        harness.actionInCallback(MARKET_ID, address(comptroller), MIN_HF, address(debtMToken), DEBT, 10e18);

        /// @dev a passing action in the callback is checked right away and records nothing
        assertFalse(
            harness.actionInCallback(MARKET_ID, address(comptroller), MIN_HF, address(debtMToken), DEBT, 16e18),
            "immediate inside the callback"
        );
        assertEq(harness.record(MARKET_ID)[0], 0, "nothing recorded");

        /// @dev the same action at the top level is deferred
        assertTrue(_act(false, DEBT, 10e18, 0), "deferred at the top level");
        harness.setExecutionStarted(false);
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldAllowUnwindBelowMinimumWhenExecuteEndsAboveIt() public {
        _setPosition(DEBT, 5e18, 0); // 1.05
        harness.setExecutionStarted(true);

        assertTrue(_act(false, DEBT, 0, 10e18), "withdraw collateral: deferred"); // 0.9 mid-execute
        assertTrue(_act(false, 40e18, 20e18, 0), "repay with the proceeds"); // 1.5 at the end

        harness.setExecutionStarted(false);
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldCheckImmediatelyWhenBalanceFuseHasNoMarker() public {
        _setPosition(DEBT, 20e18, 0);
        harness.setExecutionStarted(true);

        harness.setBalanceFuse(MARKET_ID, address(new MockLegacyBalanceFuse()));
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        _act(false, DEBT, 10e18, 0);

        harness.setBalanceFuse(MARKET_ID, address(0));
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        _act(false, DEBT, 10e18, 0);

        harness.setBalanceFuse(MARKET_ID, address(0xBEEF)); // no code
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        _act(false, DEBT, 10e18, 0);

        assertFalse(_act(false, DEBT, 30e18, 0), "immediate when it passes");
        assertEq(harness.record(MARKET_ID)[0], 0, "nothing recorded");
    }

    function testShouldSkipFinalCheckWhileExecutionIsStarted() public {
        _setPosition(DEBT, 20e18, 0);
        harness.setExecutionStarted(true);
        _act(false, DEBT, 10e18, 0);

        /// @dev a refresh in the middle of the execute (or in a callback) does not check and keeps the record
        harness.finishDeferredCheck(MARKET_ID);
        assertEq(harness.record(MARKET_ID)[0], uint256(uint160(address(comptroller))), "record kept");

        harness.setExecutionStarted(false);
        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldClearSnapshotAfterFinalCheck() public {
        _setPosition(DEBT, 20e18, 0);
        harness.setExecutionStarted(true);
        _act(false, DEBT, 16e18, 0); // 1.16, above the minimum

        harness.setExecutionStarted(false);
        harness.finishDeferredCheck(MARKET_ID);

        uint256[4] memory words = harness.record(MARKET_ID);
        for (uint256 i; i < 4; ++i) {
            assertEq(words[i], 0, "cleared");
        }

        /// @dev a later refresh outside an execute checks nothing, even with a bad position
        comptroller.setLiquidity(0, 0, 50e18);
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldKeepStartingPositionOfFirstAction() public {
        _setPosition(DEBT, 50e18, 0); // 1.5
        harness.setExecutionStarted(true);

        _act(false, DEBT, 10e18, 0); // 1.1
        _act(false, DEBT, 8e18, 0); // 1.08: compared with 1.5, not with 1.1

        uint256[4] memory words = harness.record(MARKET_ID);
        assertEq(words[1], DEBT, "first debt");
        assertEq(words[2], 150e18, "first weighted collateral");

        harness.setExecutionStarted(false);
        vm.expectRevert(_tooLow(DEBT, 8e18, MIN_HF));
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldUseHighestMinimumOfTheExecute() public {
        _setPosition(DEBT, 50e18, 0); // 1.5
        harness.setExecutionStarted(true);

        _actWithMin(1.1e18, DEBT, 40e18);
        _actWithMin(1.3e18, DEBT, 30e18);
        _actWithMin(1.2e18, DEBT, 25e18); // ends at 1.25

        assertEq(harness.record(MARKET_ID)[3], 1.3e18, "highest minimum");

        harness.setExecutionStarted(false);
        vm.expectRevert(_tooLow(DEBT, 25e18, 1.3e18));
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldPassWithLowerMinimumsOfTheExecute() public {
        _setPosition(DEBT, 50e18, 0);
        harness.setExecutionStarted(true);

        _actWithMin(1.2e18, DEBT, 40e18);
        _actWithMin(1.1e18, DEBT, 25e18); // ends at 1.25, above 1.2

        harness.setExecutionStarted(false);
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldRevertWhenComptrollerDiffersWithinOneExecute() public {
        _setPosition(DEBT, 50e18, 0);
        harness.setExecutionStarted(true);
        _act(false, DEBT, 40e18, 0);

        MockComptroller other = new MockComptroller(address(oracle));
        other.setAssetsIn(new address[](0));

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellPositionLib.MoonwellHealthCheckComptrollerMismatch.selector,
                MARKET_ID,
                address(comptroller),
                address(other)
            )
        );
        harness.action(MARKET_ID, address(other), MIN_HF, false, address(debtMToken), DEBT, 40e18, 0);
    }

    function testShouldKeepRecordsOfMarketsApart() public {
        _setPosition(DEBT, 50e18, 0);
        harness.setExecutionStarted(true);
        _act(false, DEBT, 10e18, 0);

        assertEq(harness.record(MARKET_ID + 1)[0], 0, "other market untouched");

        harness.setExecutionStarted(false);
        harness.finishDeferredCheck(MARKET_ID + 1);

        vm.expectRevert(_tooLow(DEBT, 10e18, MIN_HF));
        harness.finishDeferredCheck(MARKET_ID);
    }

    function testShouldDeriveTransientSlotFromNamespace() public pure {
        bytes32 expected = keccak256(
            abi.encode(uint256(keccak256("io.ipor.fusion.transient.MoonwellHealthCheck")) - 1)
        ) & ~bytes32(uint256(0xff));
        assertEq(MoonwellPositionLib.MOONWELL_HEALTH_CHECK_TRANSIENT_SLOT, expected, "ERC-7201 slot");
    }

    // ---------------------------------------------------------------- clamp

    function testShouldClampToHeadroomAtFullWeight() public {
        /// @dev W = 150, required = 1.2 * 100 = 120, headroom 30 USD, collateral at 2 USD: 15 units
        uint256 amount = harness.maxWithdrawKeepingMinimum(
            DEBT,
            150e18,
            address(comptroller),
            address(collateralMToken),
            1.2e18
        );
        assertEq(amount, 15e18, "headroom over price");

        /// @dev withdrawing it at full weight leaves the account exactly at the minimum, which passes
        harness.requireNotWorse(DEBT, 150e18, DEBT, 150e18 - (amount * 2e18) / 1e18, 1.2e18);
        /// @dev one unit more would not
        vm.expectRevert(_tooLow(DEBT, 18e18, 1.2e18));
        harness.requireNotWorse(DEBT, 150e18, DEBT, 150e18 - ((amount + 1e18) * 2e18) / 1e18, 1.2e18);

        /// @dev 6-decimal underlying at 1 USD (price 1e30): 30 USD is 30e6 units
        oracle.setPrice(address(collateralMToken), 1e30);
        assertEq(
            harness.maxWithdrawKeepingMinimum(DEBT, 150e18, address(comptroller), address(collateralMToken), 1.2e18),
            30e6,
            "scaled by decimals"
        );
    }

    function testShouldReturnZeroHeadroomAtOrBelowMinimum() public view {
        assertEq(
            harness.maxWithdrawKeepingMinimum(DEBT, 120e18, address(comptroller), address(collateralMToken), 1.2e18),
            0,
            "at the minimum"
        );
        assertEq(
            harness.maxWithdrawKeepingMinimum(DEBT, 80e18, address(comptroller), address(collateralMToken), 1.2e18),
            0,
            "in shortfall"
        );
        /// @dev the debt side is rounded up: 1.15 * 1 wei needs 2 wei of weighted collateral
        assertEq(
            harness.maxWithdrawKeepingMinimum(1, 2, address(comptroller), address(collateralMToken), MIN_HF),
            0,
            "rounded up requirement"
        );
        assertEq(
            harness.maxWithdrawKeepingMinimum(0, 0, address(comptroller), address(collateralMToken), MIN_HF),
            type(uint256).max,
            "no debt: no limit"
        );
    }

    // ---------------------------------------------------------------- validators

    function testShouldRevertWhenMinimumAboveUpperBound() public {
        harness.validateMinHealthFactor(1e18);
        harness.validateMinHealthFactor(10e18);

        _expectInvalidMinimum(10e18 + 1);
        _expectInvalidMinimum(115e18);
        _expectInvalidMinimum(1e27);
        _expectInvalidMinimum(1e18 - 1);
        _expectInvalidMinimum(0);
    }

    function testShouldRevertWhenComptrollerHasNoCode() public {
        _expectInvalidComptroller(address(0xC0));
        _expectInvalidComptroller(address(0));

        MockComptroller withoutOracle = new MockComptroller(address(0));
        _expectInvalidComptroller(address(withoutOracle));

        harness.validateComptroller(address(comptroller));
    }

    function testShouldRevertWhenMarketIdIsZero() public {
        vm.expectRevert(abi.encodeWithSelector(MoonwellPositionLib.MoonwellInvalidMarketId.selector, 0));
        harness.validateMarketId(0);

        harness.validateMarketId(MARKET_ID);
    }

    // ---------------------------------------------------------------- helpers

    function _setPosition(uint256 debt_, uint256 liquidity_, uint256 shortfall_) private {
        debtMToken.setBorrow(debt_);
        comptroller.setLiquidity(0, liquidity_, shortfall_);
    }

    function _act(
        bool immediate_,
        uint256 debtAfter_,
        uint256 liquidityAfter_,
        uint256 shortfallAfter_
    ) private returns (bool) {
        return
            harness.action(
                MARKET_ID,
                address(comptroller),
                MIN_HF,
                immediate_,
                address(debtMToken),
                debtAfter_,
                liquidityAfter_,
                shortfallAfter_
            );
    }

    function _actWithMin(uint256 minHealthFactor_, uint256 debtAfter_, uint256 liquidityAfter_) private {
        assertTrue(
            harness.action(
                MARKET_ID,
                address(comptroller),
                minHealthFactor_,
                false,
                address(debtMToken),
                debtAfter_,
                liquidityAfter_,
                0
            ),
            "deferred"
        );
    }

    function _tooLow(uint256 debtUsd_, uint256 liquidityUsd_, uint256 min_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                MoonwellPositionLib.MoonwellHealthFactorTooLow.selector,
                debtUsd_,
                liquidityUsd_,
                min_
            );
    }

    function _expectInvalidMinimum(uint256 minHealthFactor_) private {
        vm.expectRevert(
            abi.encodeWithSelector(MoonwellPositionLib.MoonwellInvalidMinHealthFactor.selector, minHealthFactor_)
        );
        harness.validateMinHealthFactor(minHealthFactor_);
    }

    function _expectInvalidComptroller(address comptroller_) private {
        vm.expectRevert(abi.encodeWithSelector(MoonwellPositionLib.MoonwellInvalidComptroller.selector, comptroller_));
        harness.validateComptroller(comptroller_);
    }
}

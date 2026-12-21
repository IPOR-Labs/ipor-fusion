// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";
import {MErc20} from "../../../contracts/fuses/moonwell/ext/MErc20.sol";
import {MComptroller} from "../../../contracts/fuses/moonwell/ext/MComptroller.sol";
import {IMoonwellHealthCheckBalanceFuse} from "../../../contracts/fuses/moonwell/ext/IMoonwellHealthCheckBalanceFuse.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";
import {BalanceFuseWithoutHealthCheck} from "./VenusTestMocks.sol";
import {VenusInstantWithdrawFunder, VenusSecondInstantWithdrawFuse} from "./VenusInstantWithdrawForkTest.t.sol";

/// @title VenusHealthFactorForkSetup
/// @notice Shared setup and helpers of the health factor suites below: a vault with 100 000 USDT supplied to the Venus
///         core pool and enabled as collateral, the minimum health factor 1.15 of the test base, and a test-only
///         second instant withdraw entry.
/// @dev Expected revert data is computed by replaying the Venus calls of the fuse actions directly as the vault inside
///      a state snapshot (`_simulate`), then reading the position the way the venue reports it: the debt of every
///      entered market with debt after `borrowBalanceCurrent`, priced by the Venus oracle and rounded up, and the
///      liquidity and shortfall of `getAccountLiquidity`. The granted markets are accrued first, as the balance fuse
///      does before it runs the check at the end of `execute`. The snapshot is reverted before the vault runs.
abstract contract VenusHealthFactorForkSetup is VenusForkTestBase {
    bytes32 internal constant EXIT_TOPIC = keccak256("MoonwellSupplyExitFuse(address,address,address,uint256)");
    bytes32 internal constant EXIT_FAILED_TOPIC =
        keccak256("MoonwellSupplyExitFailed(address,address,address,uint256)");
    bytes32 internal constant SECOND_TOPIC = keccak256("VenusSecondInstantWithdrawPaid(address,uint256)");
    bytes32 internal constant FUSE_FAILED_TOPIC = keccak256("InstantWithdrawalFuseFailed(address,uint256,bytes4)");

    uint256 internal constant MIN_HF = 1.15e18;
    /// @dev Liquidation threshold (and collateral factor) of vUSDT and vBTC at the fork block
    uint256 internal constant THRESHOLD = 0.8e18;
    /// @dev Relative tolerance (WAD) of the values computed from Venus reads against the replayed revert fields
    uint256 internal constant REL_TOLERANCE = 1e12;
    /// @dev Extra amount the vault pulls from the markets on a withdrawal (`PlasmaVault.WITHDRAW_FROM_MARKETS_OFFSET`)
    uint256 internal constant WITHDRAW_OFFSET = 10;

    uint8 internal constant OP_BORROW = 0;
    uint8 internal constant OP_REPAY = 1;
    uint8 internal constant OP_REDEEM = 2;
    uint8 internal constant OP_EXIT_MARKET = 3;

    /// @notice A Venus call that a fuse action makes, replayed by `_simulate`
    struct VenusOp {
        uint8 kind;
        address vToken;
        uint256 amount;
    }

    VenusInstantWithdrawFunder internal _funder;
    VenusSecondInstantWithdrawFuse internal _secondFuse;

    function setUp() public virtual override {
        super.setUp();
        assertEq(_minHealthFactor(), MIN_HF, "minimum of the test base");
        assertEq(supplyFuse.MIN_HEALTH_FACTOR(), MIN_HF, "supply fuse minimum");
        assertEq(borrowFuse.MIN_HEALTH_FACTOR(), MIN_HF, "borrow fuse minimum");
        assertEq(enableFuse.MIN_HEALTH_FACTOR(), MIN_HF, "enable fuse minimum");
        assertTrue(balanceFuse.supportsHealthFactorCheckAfterExecute(), "balance fuse runs the final check");

        _funder = new VenusInstantWithdrawFunder();
        _secondFuse = new VenusSecondInstantWithdrawFuse(_funder);
        deal(C.USDT, address(_funder), 100_000e18);
        address[] memory fuses = new address[](1);
        fuses[0] = address(_secondFuse);
        vm.prank(TestAddresses.FUSE_MANAGER);
        IPlasmaVaultGovernance(address(vault)).addFuses(fuses);

        _supply(C.USDT, USER_DEPOSIT);
        _enable(C.V_USDT);
    }

    // ------------------------------------------------------------------ expected revert data

    /// @dev Executes `actions_` as the alpha and expects exactly the revert data of `MoonwellHealthFactorTooLow` that
    ///      the Venus calls `ops_` produce. Also checks that the account stays above the Venus limit (liquidity above
    ///      zero: Venus itself accepted the actions, only the minimum refuses them), that it ends below the minimum,
    ///      and that debt and liquidity match the values the test expects from Venus reads taken before.
    function _expectTooLow(
        FuseAction[] memory actions_,
        VenusOp[] memory ops_,
        uint256 expectedDebtUsd_,
        uint256 expectedLiquidityUsd_
    ) internal {
        (uint256 debtUsd, uint256 liquidityUsd) = _simulate(ops_);
        assertGt(liquidityUsd, 0, "above the Venus limit: only the health factor refuses it");
        assertLt(liquidityUsd * 1e18, (MIN_HF - 1e18) * debtUsd, "health factor below the minimum");
        assertApproxEqRel(debtUsd, expectedDebtUsd_, REL_TOLERANCE, "debt matches the expected value");
        assertApproxEqRel(liquidityUsd, expectedLiquidityUsd_, REL_TOLERANCE, "liquidity matches the expected value");
        _execExpectRevertData(actions_, _tooLowData(debtUsd, liquidityUsd));
    }

    function _expectTooLow(
        FuseAction memory action_,
        VenusOp memory op_,
        uint256 expectedDebtUsd_,
        uint256 expectedLiquidityUsd_
    ) internal {
        _expectTooLow(_actions(action_), _ops(op_), expectedDebtUsd_, expectedLiquidityUsd_);
    }

    function _tooLowData(uint256 debtUsd_, uint256 liquidityUsd_) internal pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                MoonwellPositionLib.MoonwellHealthFactorTooLow.selector,
                debtUsd_,
                liquidityUsd_,
                MIN_HF
            );
    }

    /// @dev Replays `ops_` as the vault inside a snapshot and returns the error fields the check would report: the
    ///      debt and the liquidity (zero in a shortfall)
    function _simulate(VenusOp[] memory ops_) internal returns (uint256 debtUsd_, uint256 liquidityUsd_) {
        uint256 snapshot = vm.snapshotState();
        vm.startPrank(address(vault));
        for (uint256 i; i < ops_.length; ++i) {
            VenusOp memory op = ops_[i];
            if (op.kind == OP_BORROW) {
                assertEq(MErc20(op.vToken).borrow(op.amount), 0, "replayed borrow");
            } else if (op.kind == OP_REPAY) {
                IERC20(IVenusVToken(op.vToken).underlying()).approve(op.vToken, op.amount);
                assertEq(MErc20(op.vToken).repayBorrow(op.amount), 0, "replayed repay");
            } else if (op.kind == OP_REDEEM) {
                assertEq(MErc20(op.vToken).redeemUnderlying(op.amount), 0, "replayed redeem");
            } else {
                assertEq(MComptroller(C.COMPTROLLER).exitMarket(op.vToken), 0, "replayed exit market");
            }
        }
        vm.stopPrank();

        bytes32[] memory granted = IPlasmaVaultGovernance(address(vault)).getMarketSubstrates(MARKET);
        for (uint256 i; i < granted.length; ++i) {
            IVenusVToken(address(uint160(uint256(granted[i])))).accrueInterest();
        }

        uint256 shortfallUsd;
        (debtUsd_, liquidityUsd_, shortfallUsd) = _venuePosition();
        if (shortfallUsd > 0) {
            liquidityUsd_ = 0;
        }
        assertTrue(vm.revertToState(snapshot), "snapshot reverted");
    }

    /// @dev Debt of the account as the check reads it (entered markets with stored debt, accrued, at the Venus oracle
    ///      price, rounded up) and the liquidity and shortfall of `getAccountLiquidity`
    function _venuePosition() internal returns (uint256 debtUsd_, uint256 liquidityUsd_, uint256 shortfallUsd_) {
        address[] memory entered = COMPTROLLER.getAssetsIn(address(vault));
        for (uint256 i; i < entered.length; ++i) {
            if (IVenusVToken(entered[i]).borrowBalanceStored(address(vault)) == 0) {
                continue;
            }
            debtUsd_ += Math.mulDiv(
                IVenusVToken(entered[i]).borrowBalanceCurrent(address(vault)),
                _venusPrice(entered[i]),
                1e18,
                Math.Rounding.Ceil
            );
        }
        (liquidityUsd_, shortfallUsd_) = _accountLiquidity();
    }

    function _actions(FuseAction memory a_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](1);
        r_[0] = a_;
    }

    function _actions(FuseAction memory a_, FuseAction memory b_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](2);
        r_[0] = a_;
        r_[1] = b_;
    }

    function _ops(VenusOp memory a_) internal pure returns (VenusOp[] memory r_) {
        r_ = new VenusOp[](1);
        r_[0] = a_;
    }

    function _ops(VenusOp memory a_, VenusOp memory b_) internal pure returns (VenusOp[] memory r_) {
        r_ = new VenusOp[](2);
        r_[0] = a_;
        r_[1] = b_;
    }

    function _op(uint8 kind_, address vToken_, uint256 amount_) internal pure returns (VenusOp memory) {
        return VenusOp({kind: kind_, vToken: vToken_, amount: amount_});
    }

    // ------------------------------------------------------------------ Venus reads

    /// @dev USD (WAD) of `amount_` of the underlying of `vToken_` at the Venus price
    function _usd(uint256 amount_, address vToken_) internal view returns (uint256) {
        return (amount_ * _venusPrice(vToken_)) / 1e18;
    }

    /// @dev USDC amount whose debt is `ltv_` of the entered USDT and BTCB collateral at Venus prices
    function _usdcForLtv(uint256 ltv_) internal returns (uint256) {
        uint256 collateralUsd;
        if (COMPTROLLER.checkMembership(address(vault), C.V_USDT)) {
            collateralUsd += _usd(_supplied(C.V_USDT), C.V_USDT);
        }
        if (COMPTROLLER.checkMembership(address(vault), C.V_BTC)) {
            collateralUsd += _usd(_supplied(C.V_BTC), C.V_BTC);
        }
        return (collateralUsd * ltv_) / _venusPrice(C.V_USDC);
    }

    /// @dev (debt + liquidity) / debt >= `minimum_` with the debt accrued and both values read from Venus
    function _healthFactorAtLeast(uint256 minimum_) internal returns (bool) {
        (uint256 debtUsd, uint256 liquidity, uint256 shortfall) = _venuePosition();
        return shortfall == 0 && liquidity * 1e18 >= (minimum_ - 1e18) * debtUsd;
    }

    function _assertHealthFactorAtLeast(uint256 minimum_) internal {
        assertTrue(_healthFactorAtLeast(minimum_), "health factor at or above the minimum");
    }

    /// @dev Health factor (WAD) as the check computes it, from `_venuePosition`
    function _venueHealthFactor() internal returns (uint256) {
        (uint256 debtUsd, uint256 liquidity, uint256 shortfall) = _venuePosition();
        assertGt(debtUsd, 0, "account has debt");
        uint256 weighted = debtUsd + liquidity > shortfall ? debtUsd + liquidity - shortfall : 0;
        return (weighted * 1e18) / debtUsd;
    }

    function _liquidity() internal view returns (uint256 liquidity_) {
        uint256 shortfall;
        (liquidity_, shortfall) = _accountLiquidity();
        assertEq(shortfall, 0, "no shortfall");
    }

    function _addBtcbCollateralWorth(uint256 usd_) internal {
        uint256 amount = (usd_ * 1e18) / _venusPrice(C.V_BTC);
        deal(C.BTCB, address(vault), amount);
        _supply(C.BTCB, amount);
        _enable(C.V_BTC);
    }

    function _configure(bool withSecond_) internal {
        InstantWithdrawalFusesParamsStruct[] memory entries = new InstantWithdrawalFusesParamsStruct[](
            withSecond_ ? 2 : 1
        );
        entries[0] = _instantEntry(address(supplyFuse), C.USDT);
        if (withSecond_) {
            entries[1] = _instantEntry(address(_secondFuse), C.USDT);
        }
        _configInstantWithdraw(entries);
    }

    function _count(Vm.Log[] memory logs_, bytes32 topic_) internal view returns (uint256 count_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic_) {
                ++count_;
            }
        }
    }

    /// @dev Data of the only vault log with `topic_`
    function _onlyLogData(Vm.Log[] memory logs_, bytes32 topic_) internal view returns (bytes memory data_) {
        assertEq(_count(logs_, topic_), 1, "exactly one log");
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic_) {
                return logs_[i].data;
            }
        }
    }

    function _venusOracle() internal view returns (address oracle_) {
        (bool ok, bytes memory data) = C.COMPTROLLER.staticcall(abi.encodeWithSignature("oracle()"));
        assertTrue(ok, "oracle() call");
        oracle_ = abi.decode(data, (address));
    }

    function _venusPrice(address vToken_) internal view returns (uint256 price_) {
        (bool ok, bytes memory data) = _venusOracle().staticcall(
            abi.encodeWithSignature("getUnderlyingPrice(address)", vToken_)
        );
        assertTrue(ok, "getUnderlyingPrice() call");
        price_ = abi.decode(data, (uint256));
    }

    /// @dev Replaces the price Venus reads for `vToken_`; the vault middleware keeps its own price
    function _mockVenusPrice(address vToken_, uint256 price_) internal {
        vm.mockCall(
            _venusOracle(),
            abi.encodeWithSignature("getUnderlyingPrice(address)", vToken_),
            abi.encode(price_)
        );
    }

    function _accountLiquidity() internal view returns (uint256 liquidity_, uint256 shortfall_) {
        (bool ok, bytes memory data) = C.COMPTROLLER.staticcall(
            abi.encodeWithSignature("getAccountLiquidity(address)", address(vault))
        );
        assertTrue(ok, "getAccountLiquidity() call");
        uint256 error;
        (error, liquidity_, shortfall_) = abi.decode(data, (uint256, uint256, uint256));
        assertEq(error, 0, "getAccountLiquidity error");
    }
}

/// @title VenusHealthFactorForkTest
/// @notice IL-9860: the minimum health factor of the Moonwell fuses on the Venus core pool (1.15 from the test base).
///         The health factor is (debt + liquidity) / debt with debt and liquidity as Venus computes them. Inside
///         `execute` the first action that lowers the health of the vault account (a borrow, an ALPHA exit of entered
///         collateral, a disable of collateral) records the starting position, and the balance fuse of the market
///         checks the account once, when the vault refreshes the market at the end of `execute`: it reverts only
///         when the account ends below the minimum AND lower than at that first lowering action. An account may
///         therefore dip below the minimum inside one `execute`, and an action that does not change the health of
///         an account that is already below the minimum passes. Without the marker of the balance fuse, and on the
///         instant withdraw path, the same rule is checked right after the action. A repay is never blocked. The
///         instant withdraw of entered collateral is capped at the headroom above the minimum.
/// @dev Without the check Venus accepts these actions up to its own limit. The IL-9833 review measured the loss of a
///      liquidation that follows at 2,446 and 3,995 USDT on a 100k vault; those figures are review results obtained
///      outside this repository, and no liquidation is run here. With USDT collateral (liquidation threshold 0.80)
///      the minimum 1.15 means a debt of at most 0.80 / 1.15 = 0.6957 of the collateral. The scenarios are sized by
///      that ratio ("LTV") at Venus prices. Reverts are asserted on the full revert data.
contract VenusHealthFactorForkTest is VenusHealthFactorForkSetup {
    address private constant CAKE = 0x0E09FaBB73Bd3Ade0a17ECC321fD13a19e81cE82;
    /// @dev Venus core pool market with collateral factor 0.50 and liquidation threshold 0.55 at the fork block
    address private constant V_CAKE = 0x86aC3974e2BD0d60825230fa6F355fF11409df5c;
    address private constant DOT = 0x7083609fCE4d1d8Dc0C979AAb8c869Ea2C873402;
    /// @dev Venus core pool market listed with collateral factor 0 and liquidation threshold 0 at the fork block; its
    ///      mint is paused and its supply cap is 0, so the test opens them as Venus governance
    address private constant V_DOT = 0x1610bc33319e9398de5f57B33a5b184c806aD217;
    /// @dev vUSDC: collateral factor and liquidation threshold 0.825 at the fork block
    uint256 private constant USDC_THRESHOLD = 0.825e18;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 54;
    }

    // ------------------------------------------------------------------ borrow

    function testBorrowBelowTheMinimumRevertsAndAboveItPasses() public {
        uint256 tooMuch = _usdcForLtv(0.75e18);
        _expectTooLow(
            _borrowAction(C.USDC, tooMuch),
            _op(OP_BORROW, C.V_USDC, tooMuch),
            _usd(tooMuch, C.V_USDC),
            _liquidity() - _usd(tooMuch, C.V_USDC)
        );
        assertEq(_debt(C.V_USDC), 0, "no debt after the refused borrow");

        uint256 fine = _usdcForLtv(0.65e18);
        _borrow(C.USDC, fine);
        assertEq(_debt(C.V_USDC), fine, "borrow above the minimum health factor");
        _assertHealthFactorAtLeast(MIN_HF);
    }

    /// @notice Regression of the IL-9833 review PoC (ALPHA borrow to the Venus limit, then a liquidation by accrual
    ///         alone): a borrow of 99.9999% of the Venus liquidity is refused at the end of execute, Venus would
    ///         accept it
    function testBorrowToTheVenusLimitIsRefused() public {
        uint256 liquidity = _liquidity();
        uint256 atVenusLimit = (liquidity * 999_999 * 1e18) / (1_000_000 * _venusPrice(C.V_USDC));
        _expectTooLow(
            _borrowAction(C.USDC, atVenusLimit),
            _op(OP_BORROW, C.V_USDC, atVenusLimit),
            _usd(atVenusLimit, C.V_USDC),
            liquidity - _usd(atVenusLimit, C.V_USDC)
        );
        assertEq(_liquidity(), liquidity, "account unchanged");
    }

    // ------------------------------------------------------------------ mixed collateral

    /// @notice Collateral with a low collateral factor (vCAKE 0.50, threshold 0.55) next to USDT (0.80). A check that
    ///         counts collateral at full value lets a borrow of 99.99% of the Venus borrow limit through (measured on
    ///         the first version of this check: LTV 0.65 under a 0.70 cap, buffer 3.9% of debt). The health factor
    ///         uses the weights of Venus, so the same borrow is refused and the buffer is kept.
    function testLowCollateralFactorCollateralKeepsTheBuffer() public {
        _withdraw(C.USDT, 50_000e18);
        address[] memory granted = new address[](5);
        granted[0] = C.V_USDT;
        granted[1] = C.V_USDC;
        granted[2] = C.V_BTC;
        granted[3] = C.V_WBNB;
        granted[4] = V_CAKE;
        _grantSubstrates(granted);
        _setVaultPrice(CAKE, _venusPrice(V_CAKE) / 1e10);
        uint256 cakeAmount = (50_000e18 * 1e18) / _venusPrice(V_CAKE);
        deal(CAKE, address(vault), cakeAmount);
        _supply(CAKE, cakeAmount);
        _enable(V_CAKE);

        // Venus weighs a borrow by collateral factors (0.80 and 0.50) and a liquidation by thresholds (0.80, 0.55)
        uint256 borrowLimitUsd = (_usd(_supplied(C.V_USDT), C.V_USDT) * 80 + _usd(_supplied(V_CAKE), V_CAKE) * 50) /
            100;
        uint256 liquidity = _liquidity();
        assertApproxEqRel(liquidity - borrowLimitUsd, (_usd(_supplied(V_CAKE), V_CAKE) * 5) / 100, 1e15, "0.05 CAKE");

        uint256 atVenusBorrowLimit = (borrowLimitUsd * 9_999 * 1e18) / (10_000 * _venusPrice(C.V_USDC));
        _expectTooLow(
            _borrowAction(C.USDC, atVenusBorrowLimit),
            _op(OP_BORROW, C.V_USDC, atVenusBorrowLimit),
            _usd(atVenusBorrowLimit, C.V_USDC),
            liquidity - _usd(atVenusBorrowLimit, C.V_USDC)
        );

        // health factor 1.20: debt = liquidity / 1.20
        uint256 fine = (liquidity * 1e18 * 1e18) / (1.2e18 * _venusPrice(C.V_USDC));
        _borrow(C.USDC, fine);
        _assertHealthFactorAtLeast(MIN_HF);
    }

    // ------------------------------------------------------------------ debt outside the granted list

    /// @notice The check reads the markets of the account from Venus, not the granted list of the vault, so the debt
    ///         on a vToken that was revoked still counts
    function testDebtOnRevokedVTokenStillCounts() public {
        uint256 borrowed = _usdcForLtv(0.6e18);
        _borrow(C.USDC, borrowed);
        address[] memory granted = new address[](3);
        granted[0] = C.V_USDT;
        granted[1] = C.V_BTC;
        granted[2] = C.V_WBNB;
        _grantSubstrates(granted);

        // 20k out of 100k would leave the debt at 0.75 of the collateral
        _expectTooLow(
            _withdrawAction(C.USDT, 20_000e18),
            _op(OP_REDEEM, C.V_USDT, 20_000e18),
            _usd(borrowed, C.V_USDC),
            _liquidity() - (_usd(20_000e18, C.V_USDT) * THRESHOLD) / 1e18
        );
    }

    // ------------------------------------------------------------------ repay

    function testRepayIsNotBlockedBelowTheMinimumAndBorrowIs() public {
        uint256 borrowed = _usdcForLtv(0.65e18);
        _borrow(C.USDC, borrowed);
        // USDT 10% cheaper for Venus: health factor 0.80 * 0.90 / 0.65 = 1.108, below the minimum, above 1
        _mockVenusPrice(C.V_USDT, (_venusPrice(C.V_USDT) * 90) / 100);
        assertFalse(_healthFactorAtLeast(MIN_HF), "below the minimum after the price move");
        assertTrue(_healthFactorAtLeast(1e18), "not liquidatable");

        _repay(C.USDC, 1_000e18);
        assertEq(_debt(C.V_USDC), borrowed - 1_000e18, "partial repay went through");
        assertFalse(_healthFactorAtLeast(MIN_HF), "still below the minimum: the repay was not required to reach it");

        _expectTooLow(
            _borrowAction(C.USDC, 1e18),
            _op(OP_BORROW, C.V_USDC, 1e18),
            _usd(borrowed - 1_000e18 + 1e18, C.V_USDC),
            _liquidity() - _usd(1e18, C.V_USDC)
        );
    }

    // ------------------------------------------------------------------ ALPHA exit of entered collateral

    /// @notice The exit is refused at the end of execute: the revert data carries the position after the repay that
    ///         follows the exit in the same execute, not the position right after the exit
    function testAlphaExitOfCollateralBelowTheMinimumRevertsAtTheEndOfExecuteAndAboveItPasses() public {
        uint256 borrowed = _usdcForLtv(0.6e18);
        _borrow(C.USDC, borrowed);

        uint256 collateralBefore = _supplied(C.V_USDT);
        uint256 liquidityBefore = _liquidity();
        // 20k out of 100k and 500 USDC repaid: debt at about 0.74 of the collateral, health factor 1.08; Venus allows
        // it (limit 0.80)
        _expectTooLow(
            _actions(_withdrawAction(C.USDT, 20_000e18), _repayAction(C.USDC, 500e18)),
            _ops(_op(OP_REDEEM, C.V_USDT, 20_000e18), _op(OP_REPAY, C.V_USDC, 500e18)),
            _usd(borrowed - 500e18, C.V_USDC),
            liquidityBefore - (_usd(20_000e18, C.V_USDT) * THRESHOLD) / 1e18 + _usd(500e18, C.V_USDC)
        );
        assertEq(_supplied(C.V_USDT), collateralBefore, "collateral unchanged");
        assertEq(_debt(C.V_USDC), borrowed, "debt unchanged");

        // 5k out: debt at about 0.63 of the collateral, health factor 1.27
        _withdraw(C.USDT, 5_000e18);
        assertApproxEqRel(_supplied(C.V_USDT), collateralBefore - 5_000e18, REL_TOLERANCE, "5k withdrawn");
        _assertHealthFactorAtLeast(MIN_HF);
    }

    // ------------------------------------------------------------------ the check at the end of execute

    /// @notice A borrow that alone ends below the minimum is refused, but the same borrow followed by a repay in the
    ///         same execute passes: only the position at the end of execute is checked
    function testAccountMayDipBelowTheMinimumInsideOneExecute() public {
        uint256 dip = _usdcForLtv(0.75e18);
        uint256 end = _usdcForLtv(0.6e18);
        _expectTooLow(
            _borrowAction(C.USDC, dip),
            _op(OP_BORROW, C.V_USDC, dip),
            _usd(dip, C.V_USDC),
            _liquidity() - _usd(dip, C.V_USDC)
        );

        _exec(_actions(_borrowAction(C.USDC, dip), _repayAction(C.USDC, dip - end)));

        assertEq(_debt(C.V_USDC), end, "debt after the dip and the repay");
        assertEq(IERC20(C.USDC).balanceOf(address(vault)), end, "borrowed USDC held by the vault");
        _assertHealthFactorAtLeast(MIN_HF);
        _assertNavMatchesVenus("after the dip");
    }

    /// @notice Two borrows in one execute: the first takes the account down to an LTV of 0.78, a repay brings it back
    ///         to 0.72. The account ends below the minimum and lower than at the first borrow, so the execute reverts
    ///         at its end with the position after the repay
    function testExecuteThatEndsBelowTheMinimumAndLowerReverts() public {
        uint256 borrowed = _usdcForLtv(0.6e18);
        _borrow(C.USDC, borrowed);
        uint256 liquidityBefore = _liquidity();

        uint256 more = _usdcForLtv(0.78e18) - borrowed;
        uint256 repaid = _usdcForLtv(0.78e18) - _usdcForLtv(0.72e18);
        _expectTooLow(
            _actions(_borrowAction(C.USDC, more), _repayAction(C.USDC, repaid)),
            _ops(_op(OP_BORROW, C.V_USDC, more), _op(OP_REPAY, C.V_USDC, repaid)),
            _usd(borrowed + more - repaid, C.V_USDC),
            liquidityBefore - _usd(more, C.V_USDC) + _usd(repaid, C.V_USDC)
        );
        assertEq(_debt(C.V_USDC), borrowed, "debt unchanged");
    }

    /// @notice An account already below the minimum may borrow inside an execute that ends with a higher health
    ///         factor than before the borrow, even when it ends still below the minimum
    function testExecuteThatEndsBelowTheMinimumButHigherPasses() public {
        uint256 borrowed = _usdcForLtv(0.65e18);
        _borrow(C.USDC, borrowed);
        // health factor 0.80 * 0.90 / 0.65 = 1.108
        _mockVenusPrice(C.V_USDT, (_venusPrice(C.V_USDT) * 90) / 100);
        uint256 healthBefore = _venueHealthFactor();
        assertLt(healthBefore, MIN_HF, "below the minimum before");

        _exec(_actions(_borrowAction(C.USDC, 100e18), _repayAction(C.USDC, 1_000e18)));

        uint256 healthAfter = _venueHealthFactor();
        assertEq(_debt(C.V_USDC), borrowed + 100e18 - 1_000e18, "borrow and repay went through");
        assertGt(healthAfter, healthBefore, "higher than before");
        assertLt(healthAfter, MIN_HF, "still below the minimum");
    }

    /// @notice The starting position is taken at the first health-lowering action, not at the start of execute: a
    ///         repay before an exit raises the starting point, so an exit that ends below the minimum and below the
    ///         position after the repay reverts, although the account ends higher than at the start of execute
    function testRepayBeforeWithdrawIsMeasuredFromTheFirstLoweringAction() public {
        uint256 borrowed = _usdcForLtv(0.65e18);
        _borrow(C.USDC, borrowed);
        // health factor 0.80 * 0.90 / 0.65 = 1.108; after a 5k repay 1.20; after a 5k exit 1.14
        _mockVenusPrice(C.V_USDT, (_venusPrice(C.V_USDT) * 90) / 100);
        uint256 healthAtStart = _venueHealthFactor();
        assertLt(healthAtStart, MIN_HF, "below the minimum at the start of execute");
        uint256 liquidityBefore = _liquidity();

        VenusOp[] memory ops = _ops(_op(OP_REPAY, C.V_USDC, 5_000e18), _op(OP_REDEEM, C.V_USDT, 5_000e18));
        (uint256 debtUsd, uint256 liquidityUsd) = _simulate(ops);
        assertGt(((debtUsd + liquidityUsd) * 1e18) / debtUsd, healthAtStart, "ends higher than at execute start");

        _expectTooLow(
            _actions(_repayAction(C.USDC, 5_000e18), _withdrawAction(C.USDT, 5_000e18)),
            ops,
            _usd(borrowed - 5_000e18, C.V_USDC),
            liquidityBefore + _usd(5_000e18, C.V_USDC) - (_usd(5_000e18, C.V_USDT) * THRESHOLD) / 1e18
        );
        assertEq(_debt(C.V_USDC), borrowed, "debt unchanged");
    }

    /// @notice A balance fuse without the marker of the Moonwell balance fuse does not run the final check, so the
    ///         Moonwell fuses check right after the action: the dip that the end-of-execute check allows is refused at
    ///         the borrow, with the position right after the borrow
    function testFallsBackToTheImmediateCheckWithoutTheMoonwellBalanceFuse() public {
        BalanceFuseWithoutHealthCheck plainBalanceFuse = new BalanceFuseWithoutHealthCheck(
            MARKET,
            address(balanceFuse)
        );
        _setBalanceFuse(address(plainBalanceFuse));
        (bool answered, ) = address(plainBalanceFuse).staticcall(
            abi.encodeCall(IMoonwellHealthCheckBalanceFuse.supportsHealthFactorCheckAfterExecute, ())
        );
        assertFalse(answered, "no marker");

        uint256 dip = _usdcForLtv(0.75e18);
        uint256 end = _usdcForLtv(0.6e18);
        _expectTooLow(
            _actions(_borrowAction(C.USDC, dip), _repayAction(C.USDC, dip - end)),
            _ops(_op(OP_BORROW, C.V_USDC, dip)),
            _usd(dip, C.V_USDC),
            _liquidity() - _usd(dip, C.V_USDC)
        );
        assertEq(_debt(C.V_USDC), 0, "no debt");

        _borrow(C.USDC, end);
        assertEq(_debt(C.V_USDC), end, "a borrow above the minimum passes");
        _assertHealthFactorAtLeast(MIN_HF);
        _assertNavMatchesVenus("valued by the plain balance fuse");
    }

    // ------------------------------------------------------------------ disable of collateral

    function testDisableOfCollateralBelowTheMinimumReverts() public {
        _addBtcbCollateralWorth(50_000e18);
        // debt 0.5 of 150k = 75k; without BTCB 80k / 75k = 1.067: below the minimum, above the Venus limit
        uint256 borrowed = _usdcForLtv(0.5e18);
        _borrow(C.USDC, borrowed);

        _expectTooLow(
            FuseAction({fuse: address(enableFuse), data: _disableData(C.V_BTC)}),
            _op(OP_EXIT_MARKET, C.V_BTC, 0),
            _usd(borrowed, C.V_USDC),
            _liquidity() - (_usd(_supplied(C.V_BTC), C.V_BTC) * THRESHOLD) / 1e18
        );
        assertTrue(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "BTCB still collateral");
    }

    function testDisableOfCollateralAboveTheMinimumPasses() public {
        _addBtcbCollateralWorth(50_000e18);
        // debt 0.4 of 150k = 60k; without BTCB 80k / 60k = 1.33
        _borrow(C.USDC, _usdcForLtv(0.4e18));

        _disable(C.V_BTC);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "BTCB disabled");
        _assertHealthFactorAtLeast(MIN_HF);
    }

    // ------------------------------------------------------------------ health-neutral actions below the minimum

    /// @notice A disable of an entered market without supply does not change the health factor, so it passes for an
    ///         account below the minimum
    function testDisableOfEmptyMarketBelowTheMinimumPasses() public {
        _enable(C.V_WBNB);
        assertEq(IVenusVToken(C.V_WBNB).balanceOf(address(vault)), 0, "no WBNB supply");
        _borrow(C.USDC, _usdcForLtv(0.65e18));
        _mockVenusPrice(C.V_USDT, (_venusPrice(C.V_USDT) * 90) / 100);
        uint256 healthBefore = _venueHealthFactor();
        assertLt(healthBefore, MIN_HF, "below the minimum");

        _disable(C.V_WBNB);

        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_WBNB), "WBNB market exited");
        assertEq(_venueHealthFactor(), healthBefore, "health factor unchanged");
    }

    /// @notice A disable of a market the vault never entered is a no-op for Venus and passes below the minimum
    function testDisableOfUnenteredMarketBelowTheMinimumPasses() public {
        _borrow(C.USDC, _usdcForLtv(0.65e18));
        _mockVenusPrice(C.V_USDT, (_venusPrice(C.V_USDT) * 90) / 100);
        uint256 healthBefore = _venueHealthFactor();
        assertLt(healthBefore, MIN_HF, "below the minimum");
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "BTCB market not entered");

        _disable(C.V_BTC);

        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_BTC), "BTCB market still not entered");
        assertEq(_venueHealthFactor(), healthBefore, "health factor unchanged");
    }

    /// @notice An ALPHA exit from entered collateral with zero weight (vDOT: collateral factor and liquidation
    ///         threshold 0) does not change the health factor, so it passes for an account below the minimum
    function testAlphaExitFromZeroWeightCollateralBelowTheMinimumPasses() public {
        (, uint256 collateralFactor, , uint256 liquidationThreshold, , , ) = COMPTROLLER.markets(V_DOT);
        assertEq(collateralFactor, 0, "vDOT collateral factor");
        assertEq(liquidationThreshold, 0, "vDOT liquidation threshold");

        address[] memory granted = new address[](5);
        granted[0] = C.V_USDT;
        granted[1] = C.V_USDC;
        granted[2] = C.V_BTC;
        granted[3] = C.V_WBNB;
        granted[4] = V_DOT;
        _grantSubstrates(granted);
        _setVaultPrice(DOT, _venusPrice(V_DOT) / 1e10);
        _asVenusGovernance();
        uint8[] memory mintAction = new uint8[](1);
        mintAction[0] = ACTION_MINT;
        COMPTROLLER._setActionsPaused(_one(V_DOT), mintAction, false);
        _setSupplyCap(V_DOT, 1_000_000e18);

        uint256 dotAmount = (10_000e18 * 1e18) / _venusPrice(V_DOT);
        deal(DOT, address(vault), dotAmount);
        _supply(DOT, dotAmount);
        _enable(V_DOT);
        assertTrue(COMPTROLLER.checkMembership(address(vault), V_DOT), "vDOT entered");

        _borrow(C.USDC, _usdcForLtv(0.65e18));
        _mockVenusPrice(C.V_USDT, (_venusPrice(C.V_USDT) * 90) / 100);
        uint256 healthBefore = _venueHealthFactor();
        assertLt(healthBefore, MIN_HF, "below the minimum");
        uint256 dotSupplied = _supplied(V_DOT);

        _withdraw(DOT, dotAmount / 2);

        assertApproxEqRel(_supplied(V_DOT), dotSupplied - dotAmount / 2, REL_TOLERANCE, "half of the DOT withdrawn");
        assertEq(IERC20(DOT).balanceOf(address(vault)), dotAmount / 2, "DOT received by the vault");
        assertEq(_venueHealthFactor(), healthBefore, "health factor unchanged");
    }

    // ------------------------------------------------------------------ instant withdraw of entered collateral

    /// @notice A user withdrawal that Venus would serve in full and that would leave the account below the minimum
    ///         is capped at the headroom above the minimum (collateral counted at full weight); the next entry pays
    ///         the rest. Regression of the IL-9833 review PoC of an instant withdraw to the Venus limit.
    function testInstantWithdrawIsClampedToTheHeadroomAndNextEntryPaysTheRest() public {
        _configure(true);
        uint256 borrowed = _usdcForLtv(0.6e18);
        _borrow(C.USDC, borrowed);
        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        uint256 idle = IERC20(C.USDT).balanceOf(address(vault));
        uint256 sharesBefore = vault.balanceOf(TestAddresses.USER);
        (uint256 clamp, uint256 expectedWeightedAfter) = _headroomClamp();
        assertLt(clamp, 20_000e18, "the headroom is below the request");
        assertGt(clamp, 0, "some headroom");
        uint256 expectedShares = _sharesWithDonation(20_000e18, 20_000e18 + WITHDRAW_OFFSET - idle - clamp);

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(20_000e18, TestAddresses.USER, TestAddresses.USER);
        _assertClampedLogs(vm.getRecordedLogs(), clamp, 20_000e18 + WITHDRAW_OFFSET - idle - clamp);

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 20_000e18, "user received 20k");
        assertLt(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "collateral reduced");
        assertEq(_debt(C.V_USDC), borrowed, "debt unchanged");

        (uint256 debtAfter, uint256 liquidityAfter, ) = _venuePosition();
        assertApproxEqRel(
            debtAfter + liquidityAfter,
            expectedWeightedAfter,
            REL_TOLERANCE,
            "weighted collateral after the capped exit"
        );
        _assertHealthFactorAtLeast(MIN_HF);

        assertApproxEqRel(
            sharesBefore - vault.balanceOf(TestAddresses.USER),
            expectedShares,
            REL_TOLERANCE,
            "shares burned"
        );
        _assertNavMatchesVenus("after the capped instant withdraw");
        _assertVaultTotalsMatch("after the capped instant withdraw");
    }

    /// @dev Amount of USDT the capped exit redeems: the headroom above the minimum, W - ceil(min * D), at the Venus
    ///      price, with the collateral counted at full weight. The collateral weighs 0.80, so after the exit the
    ///      account keeps 0.20 of the headroom above the minimum: the expected weighted collateral after the exit.
    function _headroomClamp() private returns (uint256 clamp_, uint256 expectedWeightedAfter_) {
        (uint256 debtUsd, uint256 liquidityUsd, uint256 shortfallUsd) = _venuePosition();
        assertEq(shortfallUsd, 0, "no shortfall");
        uint256 requiredUsd = Math.mulDiv(MIN_HF, debtUsd, 1e18, Math.Rounding.Ceil);
        uint256 headroomUsd = debtUsd + liquidityUsd - requiredUsd;
        clamp_ = (headroomUsd * 1e18) / _venusPrice(C.V_USDT);
        expectedWeightedAfter_ = requiredUsd + (headroomUsd * (1e18 - THRESHOLD)) / 1e18;
    }

    /// @dev Shares `vault.withdraw(assets_)` burns when the test-only second entry adds `donated_` USDT to the vault
    ///      before the shares are priced (the funder is outside the vault, so its payment raises the NAV)
    function _sharesWithDonation(uint256 assets_, uint256 donated_) private returns (uint256 shares_) {
        uint256 snapshot = vm.snapshotState();
        deal(C.USDT, address(vault), IERC20(C.USDT).balanceOf(address(vault)) + donated_);
        shares_ = vault.previewWithdraw(assets_);
        assertTrue(vm.revertToState(snapshot), "snapshot reverted");
    }

    function _assertClampedLogs(Vm.Log[] memory logs_, uint256 clamp_, uint256 secondExpected_) private view {
        (, , address market, uint256 exited) = abi.decode(
            _onlyLogData(logs_, EXIT_TOPIC),
            (address, address, address, uint256)
        );
        assertEq(market, C.V_USDT, "paid by Venus");
        assertEq(exited, clamp_, "Venus paid the headroom");
        (, uint256 secondPaid) = abi.decode(_onlyLogData(logs_, SECOND_TOPIC), (address, uint256));
        assertEq(secondPaid, secondExpected_, "second entry paid the rest");
        assertEq(_count(logs_, FUSE_FAILED_TOPIC), 0, "no entry skipped");
        assertEq(_count(logs_, EXIT_FAILED_TOPIC), 0, "no failed exit");
    }

    /// @notice Without headroom the Venus entry returns without redeeming, so the vault still refreshes market 64:
    ///         the USDC debt price raised in the vault middleware after the last refresh reaches the cache, and the
    ///         shares burned are priced on that fresh value; the next entry pays the withdrawal
    function testInstantWithdrawWithoutHeadroomRefreshesVenusAndNextEntryPays() public {
        _configure(true);
        uint256 borrowed = _usdcForLtv(0.65e18);
        _borrow(C.USDC, borrowed);
        // the borrowed USDC has left the vault (spent), so a move of the USDC price is not offset by the USDC held in
        // market 7; both caches are refreshed before the price move
        deal(C.USDC, address(vault), 0);
        _refresh();
        // the vault values the USDC debt 5% higher; Venus values the USDT collateral 10% lower: health factor 1.108,
        // no headroom
        _setVaultPrice(C.USDC, (_price(C.USDC) * 105) / 100 / 1e10);
        _mockVenusPrice(C.V_USDT, (_venusPrice(C.V_USDT) * 90) / 100);
        assertFalse(_healthFactorAtLeast(MIN_HF), "no headroom");

        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));
        uint256 idle = IERC20(C.USDT).balanceOf(address(vault));
        uint256 paidBySecond = 20_000e18 + WITHDRAW_OFFSET - idle;
        uint256 staleCache = _marketBalance();
        uint256 sharesBefore = vault.balanceOf(TestAddresses.USER);

        // fresh value of market 64 and the shares priced on it (the second entry adds its payment to the vault)
        uint256 snapshot = vm.snapshotState();
        deal(C.USDT, address(vault), idle + paidBySecond);
        uint256 staleShares = vault.previewWithdraw(20_000e18);
        _refresh();
        uint256 freshValue = _marketBalance();
        uint256 expectedShares = vault.previewWithdraw(20_000e18);
        assertTrue(vm.revertToState(snapshot), "snapshot reverted");
        assertLt(freshValue, staleCache, "the cache is stale");
        assertGt(expectedShares, staleShares, "the fresh value burns more shares");

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(20_000e18, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 20_000e18, "user received 20k");
        (, , address market, uint256 attempted) = abi.decode(
            _onlyLogData(logs, EXIT_FAILED_TOPIC),
            (address, address, address, uint256)
        );
        assertEq(market, C.V_USDT, "Venus entry without headroom");
        assertEq(attempted, paidBySecond, "requested amount");
        assertEq(_count(logs, EXIT_TOPIC), 0, "nothing redeemed from Venus");
        assertEq(_count(logs, FUSE_FAILED_TOPIC), 0, "the Venus entry was not skipped");
        (, uint256 secondPaid) = abi.decode(_onlyLogData(logs, SECOND_TOPIC), (address, uint256));
        assertEq(secondPaid, paidBySecond, "second entry paid");
        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "collateral unchanged");
        assertEq(_debt(C.V_USDC), borrowed, "debt unchanged");

        assertEq(_marketBalance(), freshValue, "market 64 refreshed");
        assertEq(
            sharesBefore - vault.balanceOf(TestAddresses.USER),
            expectedShares,
            "shares priced on the fresh value"
        );
        _assertNavMatchesVenus("after the instant withdraw without headroom");
    }

    /// @notice With the Venus entry alone the capped amount does not cover the withdrawal, which reverts instead of
    ///         leaving the account at the edge
    function testInstantWithdrawBelowTheMinimumWithVenusEntryAloneReverts() public {
        _configure(false);
        _borrow(C.USDC, _usdcForLtv(0.6e18));
        uint256 vTokensBefore = IVenusVToken(C.V_USDT).balanceOf(address(vault));

        vm.prank(TestAddresses.USER);
        vm.expectRevert(abi.encodeWithSignature("Error(string)", "BEP20: transfer amount exceeds balance"));
        vault.withdraw(20_000e18, TestAddresses.USER, TestAddresses.USER);

        assertEq(IVenusVToken(C.V_USDT).balanceOf(address(vault)), vTokensBefore, "collateral unchanged");
    }

    function testInstantWithdrawAboveTheMinimumIsPaidByVenus() public {
        _configure(true);
        _borrow(C.USDC, _usdcForLtv(0.5e18));
        uint256 idle = IERC20(C.USDT).balanceOf(address(vault));
        uint256 sharesBefore = vault.balanceOf(TestAddresses.USER);
        uint256 expectedShares = vault.previewWithdraw(10_000e18);
        uint256 navBefore = vault.totalAssets();

        vm.recordLogs();
        vm.prank(TestAddresses.USER);
        vault.withdraw(10_000e18, TestAddresses.USER, TestAddresses.USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(C.USDT).balanceOf(TestAddresses.USER), 10_000e18, "user received 10k");
        (, , , uint256 exited) = abi.decode(_onlyLogData(logs, EXIT_TOPIC), (address, address, address, uint256));
        assertEq(exited, 10_000e18 + WITHDRAW_OFFSET - idle, "paid by Venus in full");
        assertEq(_count(logs, SECOND_TOPIC), 0, "second entry not needed");
        _assertHealthFactorAtLeast(MIN_HF);

        assertApproxEqRel(
            sharesBefore - vault.balanceOf(TestAddresses.USER),
            expectedShares,
            REL_TOLERANCE,
            "shares burned"
        );
        assertApproxEqRel(vault.totalAssets(), navBefore - 10_000e18, REL_TOLERANCE, "NAV down by the withdrawal");
        _assertNavMatchesVenus("after the instant withdraw");
        _assertVaultTotalsMatch("after the instant withdraw");
    }

    // ------------------------------------------------------------------ weights of getAccountLiquidity

    /// @notice The check takes the weights from `getAccountLiquidity`. For the markets these suites use, Venus sets the
    ///         collateral factor equal to the liquidation threshold, and `getAccountLiquidity` weights the collateral by
    ///         the liquidation threshold: the liquidity recomputed here from `markets()` word 3 equals the one Venus
    ///         reports. If Venus splits the two, the README runbook asks for a re-check.
    function testAccountLiquidityWeightsMatchLiquidationThresholdsOfTestedMarkets() public {
        address[4] memory vTokens = [C.V_USDT, C.V_USDC, C.V_BTC, C.V_WBNB];
        uint256[4] memory thresholds = [THRESHOLD, USDC_THRESHOLD, THRESHOLD, THRESHOLD];
        for (uint256 i; i < vTokens.length; ++i) {
            (bool isListed, uint256 collateralFactor, , uint256 liquidationThreshold, , , ) = COMPTROLLER.markets(
                vTokens[i]
            );
            assertTrue(isListed, "listed");
            assertEq(collateralFactor, liquidationThreshold, "collateral factor equals the liquidation threshold");
            assertEq(liquidationThreshold, thresholds[i], "liquidation threshold at the fork block");
        }

        uint256 usdcAmount = 10_000e18;
        deal(C.USDC, address(vault), usdcAmount);
        _supply(C.USDC, usdcAmount);
        _enable(C.V_USDC);
        _addBtcbCollateralWorth(20_000e18);
        uint256 wbnbAmount = (20_000e18 * 1e18) / _venusPrice(C.V_WBNB);
        deal(C.WBNB, address(vault), wbnbAmount);
        _supply(C.WBNB, wbnbAmount);
        _enable(C.V_WBNB);
        _borrow(C.USDC, 50_000e18);

        uint256 collateralUsd;
        uint256 debtUsd;
        for (uint256 i; i < vTokens.length; ++i) {
            IVenusVToken v = IVenusVToken(vTokens[i]);
            assertTrue(COMPTROLLER.checkMembership(address(vault), vTokens[i]), "entered");
            (, , , uint256 liquidationThreshold, , , ) = COMPTROLLER.markets(vTokens[i]);
            uint256 price = _venusPrice(vTokens[i]);
            uint256 weightedPrice = (((liquidationThreshold * v.exchangeRateStored()) / 1e18) * price) / 1e18;
            collateralUsd += (weightedPrice * v.balanceOf(address(vault))) / 1e18;
            debtUsd += (price * v.borrowBalanceStored(address(vault))) / 1e18;
        }
        (uint256 liquidity, uint256 shortfall) = _accountLiquidity();
        assertEq(shortfall, 0, "no shortfall");
        assertEq(liquidity, collateralUsd - debtUsd, "liquidity weighted by the liquidation thresholds");
    }
}

/// @title VenusHealthFactorAccrualForkTest
/// @notice The check reads the debt of every market with debt after accruing its interest. With two debt markets
///         (USDC and WBNB) and BTCB collateral, an account at a health factor of 1.16 drops below the minimum by
///         accrual alone; the stored values Venus keeps until the next accrual would still show it above. A borrow of
///         1 000 USDC is then refused with the accrued debt of both markets in the revert data.
/// @dev Moves the block number (`vm.roll`), so this is the only test of its contract, on its own fork block offset.
contract VenusHealthFactorAccrualForkTest is VenusHealthFactorForkSetup {
    /// @dev Blocks rolled; Venus accrues per block, the time stays, so the Venus oracle does not go stale
    uint256 private constant BLOCKS = 30_000_000;
    /// @dev Borrow after the roll. The BTCB collateral accrues about 33 USD of weighted supply interest when the balance
    ///      fuse refreshes the market at the end of execute, so a borrow must be larger than that to lower the health
    ///      factor against the position read at the borrow
    uint256 private constant BORROW_AFTER = 1_000e18;
    /// @dev A borrow far below the supply interest accrued on the collateral during the gap (1 USDC)
    uint256 private constant SMALL_BORROW = 1e18;

    function _forkBlockOffset() internal pure override returns (uint256) {
        return 58;
    }

    function testHealthFactorWithTwoDebtMarketsAfterTimePasses() public {
        // BTCB is the only collateral: USDT stays supplied but is not entered, so its supply interest does not offset
        // the debt interest
        _addBtcbCollateralWorth(100_000e18);
        _disable(C.V_USDT);
        assertFalse(COMPTROLLER.checkMembership(address(vault), C.V_USDT), "USDT not collateral");

        // debt 80k / 1.16 = 68 966 USD: WBNB worth 10k, the rest in USDC
        uint256 wbnbAmount = (10_000e18 * 1e18) / _venusPrice(C.V_WBNB);
        _borrow(C.WBNB, wbnbAmount);
        uint256 collateralUsd = _usd(_supplied(C.V_BTC), C.V_BTC);
        uint256 usdcUsd = (collateralUsd * THRESHOLD) / 1.16e18 - _usd(wbnbAmount, C.V_WBNB);
        _borrow(C.USDC, (usdcUsd * 1e18) / _venusPrice(C.V_USDC));
        uint256 healthAtBorrow = _venueHealthFactor();
        assertGt(healthAtBorrow, MIN_HF, "above the minimum after the borrows");

        _roll(BLOCKS);

        // stored view: debt and liquidity as Venus keeps them until the next accrual
        uint256 storedUsdc = IVenusVToken(C.V_USDC).borrowBalanceStored(address(vault));
        uint256 storedWbnb = IVenusVToken(C.V_WBNB).borrowBalanceStored(address(vault));
        uint256 storedDebtUsd = _usd(storedUsdc, C.V_USDC) + _usd(storedWbnb, C.V_WBNB);
        (uint256 storedLiquidity, ) = _accountLiquidity();
        assertGe(storedLiquidity * 1e18, (MIN_HF - 1e18) * storedDebtUsd, "stored view above the minimum");

        // accrued view: each debt market grew, and the account is below the minimum
        uint256 snapshot = vm.snapshotState();
        uint256 accruedUsdc = _debt(C.V_USDC);
        uint256 accruedWbnb = _debt(C.V_WBNB);
        assertTrue(vm.revertToState(snapshot), "snapshot reverted");
        assertGt(accruedUsdc, storedUsdc, "USDC debt accrued");
        assertGt(accruedWbnb, storedWbnb, "WBNB debt accrued");

        (uint256 debtUsd, uint256 liquidityUsd) = _simulate(_ops(_op(OP_BORROW, C.V_USDC, BORROW_AFTER)));
        assertEq(
            debtUsd,
            Math.mulDiv(accruedUsdc + BORROW_AFTER, _venusPrice(C.V_USDC), 1e18, Math.Rounding.Ceil) +
                Math.mulDiv(accruedWbnb, _venusPrice(C.V_WBNB), 1e18, Math.Rounding.Ceil),
            "accrued debt of both markets"
        );
        assertLt(liquidityUsd * 1e18, (MIN_HF - 1e18) * debtUsd, "below the minimum after accrual");
        assertGt(liquidityUsd, 0, "above the Venus limit");

        _execExpectRevertData(_actions(_borrowAction(C.USDC, BORROW_AFTER)), _tooLowData(debtUsd, liquidityUsd));

        // a small borrow after the same gap is refused too: the starting position accrues the collateral-only market
        // (BTCB) like the final position does, so the supply interest it earns is not counted as health gained
        (uint256 smallDebtUsd, uint256 smallLiquidityUsd) = _simulate(_ops(_op(OP_BORROW, C.V_USDC, SMALL_BORROW)));
        assertLt(smallLiquidityUsd * 1e18, (MIN_HF - 1e18) * smallDebtUsd, "small borrow ends below the minimum");
        _execExpectRevertData(
            _actions(_borrowAction(C.USDC, SMALL_BORROW)),
            _tooLowData(smallDebtUsd, smallLiquidityUsd)
        );
    }
}

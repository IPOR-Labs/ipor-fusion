// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {InstantWithdrawalFusesParamsStruct} from "../../../contracts/libraries/PlasmaVaultLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";
import {MComptroller} from "../../../contracts/fuses/moonwell/ext/MComptroller.sol";
import {MErc20} from "../../../contracts/fuses/moonwell/ext/MErc20.sol";
import {MPriceOracle} from "../../../contracts/fuses/moonwell/ext/MPriceOracle.sol";
import {
    MoonwellBorrowFuseEnterData,
    MoonwellBorrowFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {MoonwellEnableMarketFuseEnterData} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {
    MoonwellSupplyFuseEnterData,
    MoonwellSupplyFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {MoonwellHelper, MoonWellAddresses} from "../../test_helpers/MoonwellHelper.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusInstantWithdrawFunder, VenusSecondInstantWithdrawFuse} from "../venus/VenusInstantWithdrawForkTest.t.sol";

/// @title MoonwellHealthFactorBaseForkTest
/// @notice IL-9860 on Moonwell Base: the minimum health factor (1.15) of the supply, borrow and enable-market fuses,
///         with real Moonwell markets (wstETH collateral, cbETH debt), a real PlasmaVault and the real execute and
///         instant withdraw paths. Debt and liquidity are read from the venue.
/// @dev Own fork block 22_136_995: suites with the same RPC URL and block share the fork backend, and none of the
///      tests here moves time.
/// @dev With one collateral the health factor is 1 / f, f being the debt as a fraction of the weighted collateral
///      (the venue liquidity before any debt). The minimum 1.15 means f of at most 0.8696.
contract MoonwellHealthFactorBaseForkTest is Test {
    using PriceOracleMiddlewareHelper for PriceOracleMiddleware;
    using PlasmaVaultHelper for PlasmaVault;
    using IporFusionAccessManagerHelper for IporFusionAccessManager;

    uint256 private constant FORK_BLOCK = 22136995;
    uint256 private constant MIN_HF = 1.15e18;
    uint256 private constant WAD = 1e18;
    /// @dev Relative tolerance (WAD) of the values computed in the test against the decoded revert fields
    uint256 private constant REL_TOLERANCE = 1e12;

    address private constant UNDERLYING = TestAddresses.BASE_WSTETH;
    address private constant M_COLLATERAL = TestAddresses.BASE_M_WSTETH;
    address private constant DEBT_ASSET = TestAddresses.BASE_CBETH;
    address private constant M_DEBT = TestAddresses.BASE_M_CBETH;
    address private constant USER = TestAddresses.USER;

    uint256 private constant USER_DEPOSIT = 10e18;
    uint256 private constant SUPPLIED = 9e18;

    bytes32 private constant EXIT_TOPIC = keccak256("MoonwellSupplyExitFuse(address,address,address,uint256)");
    bytes32 private constant EXIT_FAILED_TOPIC = keccak256("MoonwellSupplyExitFailed(address,address,address,uint256)");
    bytes32 private constant SECOND_TOPIC = keccak256("VenusSecondInstantWithdrawPaid(address,uint256)");

    PlasmaVault private _vault;
    MoonWellAddresses private _fuses;
    VenusSecondInstantWithdrawFuse private _secondFuse;
    MComptroller private _comptroller = MComptroller(TestAddresses.BASE_MOONWELL_COMPTROLLER);

    /// @dev Liquidity of the venue for the vault with the collateral entered and no debt, USD (WAD)
    uint256 private _weightedCollateralUsd;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_PROVIDER_URL"), FORK_BLOCK);

        vm.startPrank(TestAddresses.ATOMIST);
        PriceOracleMiddleware middleware = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(
            TestAddresses.ATOMIST,
            address(0)
        );
        address withdrawManager;
        (_vault, withdrawManager) = PlasmaVaultHelper.deployMinimalPlasmaVault(
            DeployMinimalPlasmaVaultParams({
                underlyingToken: UNDERLYING,
                underlyingTokenName: "WSTETH",
                priceOracleMiddleware: middleware.addressOf(),
                atomist: TestAddresses.ATOMIST
            })
        );
        IporFusionAccessManager accessManager = _vault.accessManagerOf();
        accessManager.setupInitRoles(
            _vault,
            withdrawManager,
            address(new RewardsClaimManager(address(accessManager), address(_vault)))
        );
        middleware.addSource(UNDERLYING, PriceOracleMiddlewareHelper.deployWstEthPriceFeedOnBase());
        middleware.addSource(DEBT_ASSET, TestAddresses.BASE_CHAINLINK_CBETH_PRICE);
        vm.stopPrank();

        address[] memory mTokens = new address[](2);
        mTokens[0] = M_COLLATERAL;
        mTokens[1] = M_DEBT;
        _fuses = MoonwellHelper.addFullMarket(_vault, mTokens, address(_comptroller), MIN_HF, vm);

        VenusInstantWithdrawFunder funder = new VenusInstantWithdrawFunder();
        _secondFuse = new VenusSecondInstantWithdrawFuse(funder);
        deal(UNDERLYING, address(funder), 100e18);
        address[] memory secondFuses = new address[](1);
        secondFuses[0] = address(_secondFuse);
        vm.prank(TestAddresses.FUSE_MANAGER);
        IPlasmaVaultGovernance(address(_vault)).addFuses(secondFuses);

        deal(UNDERLYING, USER, USER_DEPOSIT);
        vm.startPrank(USER);
        IERC20(UNDERLYING).approve(address(_vault), USER_DEPOSIT);
        _vault.deposit(USER_DEPOSIT, USER);
        vm.stopPrank();

        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _supplyAction(SUPPLIED);
        actions[1] = _enableAction();
        vm.prank(TestAddresses.ALPHA);
        _vault.execute(actions);

        (, _weightedCollateralUsd, ) = _accountLiquidity();
        assertGt(_weightedCollateralUsd, 0, "collateral entered");
    }

    // ------------------------------------------------------------------ borrow

    function testShouldRevertWhenBorrowEndsBelowMinimum() public {
        // f = 0.95: health factor 1.053, above the venue limit, below the minimum
        uint256 amount = _debtAssetForFraction(0.95e18);
        uint256 debtUsd = _usd(amount, M_DEBT);

        _expectTooLow(_borrowAction(amount), debtUsd, _weightedCollateralUsd - debtUsd);

        assertEq(MErc20(M_DEBT).borrowBalanceStored(address(_vault)), 0, "no debt after the refused borrow");
        assertEq(IERC20(DEBT_ASSET).balanceOf(address(_vault)), 0, "nothing borrowed");
    }

    function testShouldBorrowAboveMinimum() public {
        // f = 0.80: health factor 1.25
        uint256 amount = _debtAssetForFraction(0.8e18);

        _execute(_borrowAction(amount));

        assertApproxEqAbs(MErc20(M_DEBT).borrowBalanceStored(address(_vault)), amount, 1, "debt opened");
        assertEq(IERC20(DEBT_ASSET).balanceOf(address(_vault)), amount, "borrowed asset received");
        _assertHealthFactorAtLeast(MIN_HF);
    }

    // ------------------------------------------------------------------ ALPHA exit of entered collateral

    function testShouldRevertWhenCollateralExitEndsBelowMinimum() public {
        // f = 0.60, then 36% of the collateral out: health factor 0.64 / 0.60 = 1.067
        _execute(_borrowAction(_debtAssetForFraction(0.6e18)));
        uint256 debtUsd = _debtUsd();
        uint256 exitAmount = (_supplyBalance() * 0.36e18) / WAD;
        uint256 weightedLeaving = (_weightedCollateralUsd * 0.36e18) / WAD;
        uint256 suppliedBefore = _supplyBalance();

        _expectTooLow(_withdrawAction(exitAmount), debtUsd, _weightedCollateralUsd - weightedLeaving - debtUsd);

        assertApproxEqAbs(_supplyBalance(), suppliedBefore, 1, "collateral unchanged");
    }

    /// @notice The sequence the deferral exists for: the collateral exit alone ends below the minimum (previous
    ///         test), with the repay in the same execute the account ends above it
    function testShouldPassWhenWithdrawAndRepayInOneExecute() public {
        _execute(_borrowAction(_debtAssetForFraction(0.6e18)));
        uint256 debtBefore = MErc20(M_DEBT).borrowBalanceStored(address(_vault));
        uint256 exitAmount = (_supplyBalance() * 0.36e18) / WAD;
        uint256 repayAmount = debtBefore / 2;

        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _withdrawAction(exitAmount);
        actions[1] = _repayAction(repayAmount);
        vm.prank(TestAddresses.ALPHA);
        _vault.execute(actions);

        assertApproxEqAbs(
            MErc20(M_DEBT).borrowBalanceStored(address(_vault)),
            debtBefore - repayAmount,
            1,
            "half of the debt repaid"
        );
        assertEq(
            IERC20(UNDERLYING).balanceOf(address(_vault)),
            (USER_DEPOSIT - SUPPLIED) + exitAmount,
            "collateral out"
        );
        _assertHealthFactorAtLeast(MIN_HF);
    }

    // ------------------------------------------------------------------ instant withdraw of entered collateral

    /// @notice The user asks for more than the headroom above the minimum: the Moonwell entry pays the clamped
    ///         amount (collateral counted at full weight) and the next entry pays the rest
    function testShouldClampInstantWithdrawAndUseNextEntry() public {
        _configureInstantWithdraw();
        _execute(_borrowAction(_debtAssetForFraction(0.6e18)));

        // headroom in weighted USD = W - ceil(min * D), turned into wstETH at the venue price
        uint256 debtUsd = _debtUsd();
        uint256 headroomUsd = _weightedCollateralUsd - (MIN_HF * debtUsd) / WAD;
        uint256 expectedClamp = (headroomUsd * WAD) / _price(M_COLLATERAL);
        uint256 idle = USER_DEPOSIT - SUPPLIED;
        uint256 request = 4e18;
        assertGt(request - idle, expectedClamp, "the request exceeds the headroom");

        vm.recordLogs();
        vm.prank(USER);
        _vault.withdraw(request, USER, USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(UNDERLYING).balanceOf(USER), request, "user received the whole request");
        assertEq(_count(logs, EXIT_TOPIC), 1, "Moonwell entry paid");
        assertEq(_count(logs, EXIT_FAILED_TOPIC), 0, "no failed exit");
        assertApproxEqRel(_exitAmount(logs), expectedClamp, REL_TOLERANCE, "Moonwell paid the clamp");
        assertEq(_count(logs, SECOND_TOPIC), 1, "next entry paid");
        assertApproxEqRel(
            _secondAmount(logs),
            request - idle - _exitAmount(logs),
            REL_TOLERANCE,
            "next entry paid the rest"
        );
        _assertHealthFactorAtLeast(MIN_HF);
    }

    /// @notice A position already at the minimum has no headroom: the Moonwell entry reports the failed exit, moves
    ///         nothing and the next entry pays everything
    function testShouldSkipInstantWithdrawWithoutHeadroomAndUseNextEntry() public {
        _configureInstantWithdraw();
        _execute(_borrowAction(_debtAssetForFraction(0.75e18)));
        uint256 suppliedBefore = _supplyBalance();
        // the venue prices the debt asset 25% higher: f = 0.9375, health factor 1.067, above the venue limit
        vm.mockCall(
            MComptroller(address(_comptroller)).oracle(),
            abi.encodeWithSelector(MPriceOracle.getUnderlyingPrice.selector, M_DEBT),
            abi.encode((_price(M_DEBT) * 125) / 100)
        );
        (, uint256 liquidity, uint256 shortfall) = _accountLiquidity();
        assertEq(shortfall, 0, "not liquidatable");
        assertGt(liquidity, 0, "above the venue limit");

        uint256 request = 4e18;
        vm.recordLogs();
        vm.prank(USER);
        _vault.withdraw(request, USER, USER);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertEq(IERC20(UNDERLYING).balanceOf(USER), request, "user received the whole request");
        assertEq(_count(logs, EXIT_TOPIC), 0, "Moonwell paid nothing");
        assertEq(_count(logs, EXIT_FAILED_TOPIC), 1, "failed exit reported");
        assertEq(_count(logs, SECOND_TOPIC), 1, "next entry paid");
        assertApproxEqAbs(_supplyBalance(), suppliedBefore, 1, "collateral unchanged");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Executes `action_` as the alpha and asserts the health factor revert: selector, the minimum, the
    ///      inequality, and debt and liquidity against the values the test expects after the action
    function _expectTooLow(FuseAction memory action_, uint256 expectedDebtUsd_, uint256 expectedLiquidityUsd_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;

        vm.prank(TestAddresses.ALPHA);
        try _vault.execute(actions) {
            fail("expected MoonwellHealthFactorTooLow");
        } catch (bytes memory err) {
            assertEq(bytes4(err), MoonwellPositionLib.MoonwellHealthFactorTooLow.selector, "health factor selector");
            (uint256 debtUsd, uint256 liquidityUsd, uint256 minHealthFactor) = abi.decode(
                _stripSelector(err),
                (uint256, uint256, uint256)
            );
            assertEq(minHealthFactor, MIN_HF, "minimum in the error");
            assertLt(liquidityUsd * WAD, (MIN_HF - WAD) * debtUsd, "health factor below the minimum");
            assertGt(liquidityUsd, 0, "above the venue limit: only the health factor refused it");
            assertApproxEqRel(debtUsd, expectedDebtUsd_, REL_TOLERANCE, "debt matches the expected value");
            assertApproxEqRel(
                liquidityUsd,
                expectedLiquidityUsd_,
                REL_TOLERANCE,
                "liquidity matches the expected value"
            );
        }
    }

    function _execute(FuseAction memory action_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        vm.prank(TestAddresses.ALPHA);
        _vault.execute(actions);
    }

    function _supplyAction(uint256 amount_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _fuses.suppluFuse,
                data: abi.encodeWithSignature(
                    "enter((address,uint256,uint256))",
                    MoonwellSupplyFuseEnterData({asset: UNDERLYING, amount: amount_, minMTokenAmountOut: 0})
                )
            });
    }

    function _withdrawAction(uint256 amount_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _fuses.suppluFuse,
                data: abi.encodeWithSignature(
                    "exit((address,uint256))",
                    MoonwellSupplyFuseExitData({asset: UNDERLYING, amount: amount_})
                )
            });
    }

    function _enableAction() private view returns (FuseAction memory) {
        address[] memory mTokens = new address[](1);
        mTokens[0] = M_COLLATERAL;
        return
            FuseAction({
                fuse: _fuses.enableMarketFuse,
                data: abi.encodeWithSignature(
                    "enter((address[]))",
                    MoonwellEnableMarketFuseEnterData({mTokens: mTokens})
                )
            });
    }

    function _borrowAction(uint256 amount_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _fuses.borrowFuse,
                data: abi.encodeWithSignature(
                    "enter((address,uint256))",
                    MoonwellBorrowFuseEnterData({asset: DEBT_ASSET, amount: amount_})
                )
            });
    }

    function _repayAction(uint256 amount_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _fuses.borrowFuse,
                data: abi.encodeWithSignature(
                    "exit((address,uint256))",
                    MoonwellBorrowFuseExitData({asset: DEBT_ASSET, amount: amount_})
                )
            });
    }

    function _configureInstantWithdraw() private {
        InstantWithdrawalFusesParamsStruct[] memory entries = new InstantWithdrawalFusesParamsStruct[](2);
        entries[0] = InstantWithdrawalFusesParamsStruct({fuse: _fuses.suppluFuse, params: _instantParams()});
        entries[1] = InstantWithdrawalFusesParamsStruct({fuse: address(_secondFuse), params: _instantParams()});
        vm.prank(TestAddresses.CONFIG_INSTANT_WITHDRAWAL_FUSES_MANAGER);
        IPlasmaVaultGovernance(address(_vault)).configureInstantWithdrawalFuses(entries);
    }

    function _instantParams() private pure returns (bytes32[] memory params) {
        params = new bytes32[](2);
        params[0] = bytes32(0);
        params[1] = bytes32(uint256(uint160(UNDERLYING)));
    }

    /// @dev Amount of the debt asset whose USD value at the venue price is `fraction_` of the weighted collateral
    function _debtAssetForFraction(uint256 fraction_) private view returns (uint256) {
        return (_weightedCollateralUsd * fraction_) / _price(M_DEBT);
    }

    function _price(address mToken_) private view returns (uint256) {
        return MPriceOracle(_comptroller.oracle()).getUnderlyingPrice(mToken_);
    }

    /// @dev USD (WAD) of `amount_` of the underlying of `mToken_` at the venue price (18 decimals underlying)
    function _usd(uint256 amount_, address mToken_) private view returns (uint256) {
        return (amount_ * _price(mToken_)) / WAD;
    }

    function _debtUsd() private returns (uint256) {
        return _usd(MErc20(M_DEBT).borrowBalanceCurrent(address(_vault)), M_DEBT);
    }

    function _supplyBalance() private returns (uint256) {
        return MErc20(M_COLLATERAL).balanceOfUnderlying(address(_vault));
    }

    function _accountLiquidity() private view returns (uint256 error_, uint256 liquidity_, uint256 shortfall_) {
        (error_, liquidity_, shortfall_) = _comptroller.getAccountLiquidity(address(_vault));
        assertEq(error_, 0, "getAccountLiquidity error");
    }

    /// @dev (debt + liquidity) / debt >= `minimum_`, with the debt accrued and both values read from the venue
    function _assertHealthFactorAtLeast(uint256 minimum_) private {
        uint256 debtUsd = _debtUsd();
        (, uint256 liquidity, uint256 shortfall) = _accountLiquidity();
        assertEq(shortfall, 0, "no shortfall");
        assertGe(liquidity * WAD, (minimum_ - WAD) * debtUsd, "health factor at or above the minimum");
    }

    function _count(Vm.Log[] memory logs_, bytes32 topic_) private view returns (uint256 count_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(_vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic_) {
                ++count_;
            }
        }
    }

    /// @dev Amount of the first `MoonwellSupplyExitFuse` log of the vault
    function _exitAmount(Vm.Log[] memory logs_) private view returns (uint256 amount_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == address(_vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == EXIT_TOPIC) {
                (, , , amount_) = abi.decode(logs_[i].data, (address, address, address, uint256));
                return amount_;
            }
        }
        revert("exit log not found");
    }

    /// @dev Amount of the first log of the second instant withdraw entry
    function _secondAmount(Vm.Log[] memory logs_) private view returns (uint256 amount_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(_vault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == SECOND_TOPIC
            ) {
                (, amount_) = abi.decode(logs_[i].data, (address, uint256));
                return amount_;
            }
        }
        revert("second entry log not found");
    }

    function _stripSelector(bytes memory err_) private pure returns (bytes memory args_) {
        args_ = new bytes(err_.length - 4);
        for (uint256 i; i < args_.length; ++i) {
            args_[i] = err_[i + 4];
        }
    }
}

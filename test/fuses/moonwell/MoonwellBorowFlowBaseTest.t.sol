// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {TypeConversionLib} from "../../../contracts/libraries/TypeConversionLib.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {
    MoonwellBorrowFuseEnterData,
    MoonwellBorrowFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {
    MoonwellEnableMarketFuseEnterData,
    MoonwellEnableMarketFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {MoonwellSupplyFuseEnterData} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {
    TransientStorageSetInputsFuse,
    TransientStorageSetInputsFuseEnterData
} from "../../../contracts/fuses/transient_storage/TransientStorageSetInputsFuse.sol";
import {VenusTransientOutputsProbeFuse} from "../venus/VenusTestMocks.sol";
import {IVenusComptroller} from "../venus/VenusTestInterfaces.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {MoonwellHelper, MoonWellAddresses} from "../../test_helpers/MoonwellHelper.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

contract MoonwellBorowFlowBaseTest is Test {
    using PriceOracleMiddlewareHelper for PriceOracleMiddleware;
    using PlasmaVaultHelper for PlasmaVault;
    using IporFusionAccessManagerHelper for IporFusionAccessManager;

    address private constant _UNDERLYING_TOKEN = TestAddresses.BASE_WSTETH;
    string private constant _UNDERLYING_TOKEN_NAME = "WSTETH";
    address private constant _USER = TestAddresses.USER;
    uint256 private constant ERROR_DELTA = 100;

    PlasmaVault private _plasmaVault;
    PriceOracleMiddleware private _priceOracleMiddleware;
    IporFusionAccessManager private _accessManager;
    MoonWellAddresses private _moonwellAddresses;
    address private _transientStorageSetInputsFuse;
    VenusTransientOutputsProbeFuse private _probeFuse;

    function setUp() public {
        // Fork Base network
        vm.createSelectFork(vm.envString("BASE_PROVIDER_URL"), 22136992);

        // Deploy price oracle middleware
        vm.startPrank(TestAddresses.ATOMIST);
        _priceOracleMiddleware = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(
            TestAddresses.ATOMIST,
            address(0)
        );
        vm.stopPrank();

        // Deploy minimal plasma vault
        DeployMinimalPlasmaVaultParams memory params = DeployMinimalPlasmaVaultParams({
            underlyingToken: _UNDERLYING_TOKEN,
            underlyingTokenName: _UNDERLYING_TOKEN_NAME,
            priceOracleMiddleware: _priceOracleMiddleware.addressOf(),
            atomist: TestAddresses.ATOMIST
        });

        vm.startPrank(TestAddresses.ATOMIST);
        (_plasmaVault, ) = PlasmaVaultHelper.deployMinimalPlasmaVault(params);

        _accessManager = _plasmaVault.accessManagerOf();
        _accessManager.setupInitRoles(
            _plasmaVault,
            address(0x123),
            address(new RewardsClaimManager(address(_accessManager), address(_plasmaVault)))
        );

        address[] memory mTokens = new address[](3);
        mTokens[0] = TestAddresses.BASE_M_WSTETH;
        mTokens[1] = TestAddresses.BASE_M_CBBTC;
        mTokens[2] = TestAddresses.BASE_M_CBETH;

        vm.stopPrank();
        // Use addFullMarket instead of addSupplyToMarket
        _moonwellAddresses = MoonwellHelper.addFullMarket(
            _plasmaVault,
            mTokens,
            TestAddresses.BASE_MOONWELL_COMPTROLLER,
            vm
        );

        // Add TransientStorageSetInputsFuse to vault
        _transientStorageSetInputsFuse = address(new TransientStorageSetInputsFuse());
        _probeFuse = new VenusTransientOutputsProbeFuse(IporFusionMarkets.MOONWELL);
        address[] memory transientFuses = new address[](2);
        transientFuses[0] = _transientStorageSetInputsFuse;
        transientFuses[1] = address(_probeFuse);
        vm.startPrank(TestAddresses.FUSE_MANAGER);
        _plasmaVault.addFusesToVault(transientFuses);
        vm.stopPrank();

        // Deploy and add wstETH price feed
        vm.startPrank(TestAddresses.ATOMIST);
        address wstEthPriceFeed = PriceOracleMiddlewareHelper.deployWstEthPriceFeedOnBase();
        _priceOracleMiddleware.addSource(TestAddresses.BASE_WSTETH, wstEthPriceFeed);
        _priceOracleMiddleware.addSource(TestAddresses.BASE_CBBTC, TestAddresses.BASE_CHAINLINK_CBBTC_PRICE);
        _priceOracleMiddleware.addSource(TestAddresses.BASE_CBETH, TestAddresses.BASE_CHAINLINK_CBETH_PRICE);
        vm.stopPrank();

        deal(_UNDERLYING_TOKEN, _USER, 100e18); // Note: wstETH uses 18 decimals

        vm.startPrank(_USER);
        IERC20(_UNDERLYING_TOKEN).approve(address(_plasmaVault), 100e18);
        _plasmaVault.deposit(100e18, _USER);
        vm.stopPrank();
    }

    function testSupplyWstEthEnableMarketAndBorrowCbEth() public {
        // Setup supply action - 50 wstETH
        uint256 supplyAmount = 50e18;
        MoonwellSupplyFuseEnterData memory supplyData = MoonwellSupplyFuseEnterData({
            asset: TestAddresses.BASE_WSTETH,
            amount: supplyAmount,
            minMTokenAmountOut: 0
        });

        // Setup enable market action
        address[] memory marketsToEnable = new address[](1);
        marketsToEnable[0] = TestAddresses.BASE_M_WSTETH;
        MoonwellEnableMarketFuseEnterData memory enableData = MoonwellEnableMarketFuseEnterData({
            mTokens: marketsToEnable
        });

        // Setup borrow action - 1 cbETH
        uint256 borrowAmount = 1e18;
        MoonwellBorrowFuseEnterData memory borrowData = MoonwellBorrowFuseEnterData({
            asset: TestAddresses.BASE_CBETH,
            amount: borrowAmount
        });

        // Create array of actions
        FuseAction[] memory actions = new FuseAction[](3);

        // Supply action
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.suppluFuse,
            data: abi.encodeWithSignature("enter((address,uint256,uint256))", supplyData)
        });

        // Enable market action
        actions[1] = FuseAction({
            fuse: _moonwellAddresses.enableMarketFuse,
            data: abi.encodeWithSignature("enter((address[]))", enableData)
        });

        // Borrow action
        actions[2] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature("enter((address,uint256))", borrowData)
        });

        // Initial balance checks
        uint256 initialMoonwellBalance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.MOONWELL);
        uint256 initialErc20Balance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.ERC20_VAULT_BALANCE);
        uint256 initialWstEthBalance = IERC20(TestAddresses.BASE_WSTETH).balanceOf(address(_plasmaVault));
        uint256 initialCbEthBalance = IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault));

        // Execute all actions
        vm.startPrank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
        vm.stopPrank();

        // Final balance checks
        uint256 finalMoonwellBalance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.MOONWELL);
        uint256 finalErc20Balance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.ERC20_VAULT_BALANCE);
        uint256 finalWstEthBalance = IERC20(TestAddresses.BASE_WSTETH).balanceOf(address(_plasmaVault));
        uint256 finalCbEthBalance = IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault));

        // Assert initial balances
        assertEq(initialMoonwellBalance, 0, "Initial Moonwell balance should be 0");
        assertEq(initialErc20Balance, 0, "Initial ERC20 balance should be 0");
        assertEq(initialWstEthBalance, 100e18, "Initial wstETH balance should be 100");
        assertEq(initialCbEthBalance, 0, "Initial cbETH balance should be 0");

        // Assert final balances with small error delta for floating point calculations
        assertApproxEqAbs(finalMoonwellBalance, 49087648471794404612, ERROR_DELTA, "Final Moonwell balance incorrect");
        assertApproxEqAbs(finalErc20Balance, 912351528146566905, ERROR_DELTA, "Final ERC20 balance incorrect");
        assertEq(finalWstEthBalance, 50e18, "Final wstETH balance should be 50");
        assertEq(finalCbEthBalance, 1e18, "Final cbETH balance should be 1");
    }

    function testSupplyBorrowRepayAndExit() public {
        // PART 1: Create position
        uint256 supplyAmount = 50e18;
        uint256 borrowAmount = 1e18;

        // Get initial state
        PositionState memory initialState = _getPositionState();

        // Create and execute initial position
        FuseAction[] memory createPositionActions = _createPositionActions(supplyAmount, borrowAmount);

        vm.startPrank(TestAddresses.ALPHA);
        _plasmaVault.execute(createPositionActions);
        vm.stopPrank();

        // Verify position creation
        PositionState memory positionState = _getPositionState();
        _verifyInitialState(initialState);
        _verifyPositionState(positionState);

        // PART 2: Repay and exit
        FuseAction[] memory closePositionActions = _createClosePositionActions(borrowAmount);

        vm.startPrank(TestAddresses.ALPHA);
        _plasmaVault.execute(closePositionActions);
        vm.stopPrank();

        // Verify final state
        PositionState memory finalState = _getPositionState();
        _verifyFinalState(finalState);
        assertFalse(
            IVenusComptroller(TestAddresses.BASE_MOONWELL_COMPTROLLER).checkMembership(
                address(_plasmaVault),
                TestAddresses.BASE_M_WSTETH
            ),
            "mWSTETH membership must be gone after repay and exit"
        );
    }

    // Helper struct to store position state
    struct PositionState {
        uint256 moonwellBalance;
        uint256 erc20Balance;
        uint256 wstEthBalance;
        uint256 cbEthBalance;
    }

    function _getPositionState() private view returns (PositionState memory state) {
        state.moonwellBalance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.MOONWELL);
        state.erc20Balance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.ERC20_VAULT_BALANCE);
        state.wstEthBalance = IERC20(TestAddresses.BASE_WSTETH).balanceOf(address(_plasmaVault));
        state.cbEthBalance = IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault));
        return state;
    }

    function _verifyInitialState(PositionState memory state) private {
        assertEq(state.moonwellBalance, 0, "Initial Moonwell balance should be 0");
        assertEq(state.erc20Balance, 0, "Initial ERC20 balance should be 0");
        assertEq(state.wstEthBalance, 100e18, "Initial wstETH balance should be 100");
        assertEq(state.cbEthBalance, 0, "Initial cbETH balance should be 0");
    }

    function _verifyPositionState(PositionState memory state) private {
        assertApproxEqAbs(
            state.moonwellBalance,
            49087648471794404612,
            ERROR_DELTA,
            "Position Moonwell balance incorrect"
        );
        assertApproxEqAbs(state.erc20Balance, 912351528146566905, ERROR_DELTA, "Position ERC20 balance incorrect");
        assertEq(state.wstEthBalance, 50e18, "Position wstETH balance should be 50");
        assertEq(state.cbEthBalance, 1e18, "Position cbETH balance should be 1");
    }

    function _verifyFinalState(PositionState memory state) private {
        assertApproxEqAbs(
            state.moonwellBalance,
            49999999999940971518,
            ERROR_DELTA,
            "Final Moonwell balance should be 49999999999940971518"
        );
        assertApproxEqAbs(state.erc20Balance, 0, ERROR_DELTA, "Final ERC20 balance should be 0");
        assertEq(state.wstEthBalance, 50e18, "Final wstETH balance should be back to 100");
        assertEq(state.cbEthBalance, 0, "Final cbETH balance should be 0");
    }

    function _createClosePositionActions(uint256 borrowAmount) private view returns (FuseAction[] memory) {
        // Setup repay action
        MoonwellBorrowFuseExitData memory repayData = MoonwellBorrowFuseExitData({
            asset: TestAddresses.BASE_CBETH,
            amount: borrowAmount
        });

        // Setup exit market action
        address[] memory marketsToExit = new address[](1);
        marketsToExit[0] = TestAddresses.BASE_M_WSTETH;
        MoonwellEnableMarketFuseExitData memory exitMarketData = MoonwellEnableMarketFuseExitData({
            mTokens: marketsToExit
        });

        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature("exit((address,uint256))", repayData)
        });
        // not needed only for testing
        actions[1] = FuseAction({
            fuse: _moonwellAddresses.enableMarketFuse,
            data: abi.encodeWithSignature("exit((address[]))", exitMarketData)
        });

        return actions;
    }

    // Helper function to create position actions (extracted from testSupplyWstEthEnableMarketAndBorrowCbEth)
    function _createPositionActions(
        uint256 supplyAmount,
        uint256 borrowAmount
    ) internal view returns (FuseAction[] memory) {
        // Supply data
        MoonwellSupplyFuseEnterData memory supplyData = MoonwellSupplyFuseEnterData({
            asset: TestAddresses.BASE_WSTETH,
            amount: supplyAmount,
            minMTokenAmountOut: 0
        });

        // Enable market data
        address[] memory marketsToEnable = new address[](1);
        marketsToEnable[0] = TestAddresses.BASE_M_WSTETH;
        MoonwellEnableMarketFuseEnterData memory enableData = MoonwellEnableMarketFuseEnterData({
            mTokens: marketsToEnable
        });

        // Borrow data
        MoonwellBorrowFuseEnterData memory borrowData = MoonwellBorrowFuseEnterData({
            asset: TestAddresses.BASE_CBETH,
            amount: borrowAmount
        });

        FuseAction[] memory actions = new FuseAction[](3);
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.suppluFuse,
            data: abi.encodeWithSignature("enter((address,uint256,uint256))", supplyData)
        });
        actions[1] = FuseAction({
            fuse: _moonwellAddresses.enableMarketFuse,
            data: abi.encodeWithSignature("enter((address[]))", enableData)
        });
        actions[2] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature("enter((address,uint256))", borrowData)
        });

        return actions;
    }

    /// @notice Tests enabling Moonwell markets using transient storage
    /// @dev Verifies that enterTransient() reads inputs from transient storage, enters the market (comptroller
    ///      membership flips from false to true), emits exactly one MoonwellMarketEnabled from the vault and writes
    ///      the outputs [1, mWSTETH]
    function testShouldEnableMarketsUsingTransientStorage() public {
        // Setup supply action - 50 wstETH
        uint256 supplyAmount = 50e18;
        MoonwellSupplyFuseEnterData memory supplyData = MoonwellSupplyFuseEnterData({
            asset: TestAddresses.BASE_WSTETH,
            amount: supplyAmount,
            minMTokenAmountOut: 0
        });

        // Prepare transient inputs for enable market
        address[] memory marketsToEnable = new address[](1);
        marketsToEnable[0] = TestAddresses.BASE_M_WSTETH;

        address[] memory fusesToSet = new address[](1);
        fusesToSet[0] = _moonwellAddresses.enableMarketFuse;

        bytes32[][] memory inputsByFuse = new bytes32[][](1);
        inputsByFuse[0] = new bytes32[](1 + marketsToEnable.length); // length + elements
        inputsByFuse[0][0] = TypeConversionLib.toBytes32(marketsToEnable.length);
        inputsByFuse[0][1] = TypeConversionLib.toBytes32(marketsToEnable[0]);

        // supply, set inputs, enterTransient, probe
        FuseAction[] memory actions = new FuseAction[](4);
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.suppluFuse,
            data: abi.encodeWithSignature("enter((address,uint256,uint256))", supplyData)
        });
        actions[1] = FuseAction({
            fuse: _transientStorageSetInputsFuse,
            data: abi.encodeWithSignature(
                "enter((address[],bytes32[][]))",
                TransientStorageSetInputsFuseEnterData({fuse: fusesToSet, inputsByFuse: inputsByFuse})
            )
        });
        actions[2] = FuseAction({
            fuse: _moonwellAddresses.enableMarketFuse,
            data: abi.encodeWithSignature("enterTransient()")
        });
        actions[3] = _probeAction(_moonwellAddresses.enableMarketFuse);

        uint256 initialMoonwellBalance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.MOONWELL);
        assertFalse(
            IVenusComptroller(TestAddresses.BASE_MOONWELL_COMPTROLLER).checkMembership(
                address(_plasmaVault),
                TestAddresses.BASE_M_WSTETH
            ),
            "mWSTETH must not be a collateral market before the action"
        );

        vm.recordLogs();
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 finalMoonwellBalance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.MOONWELL);

        assertTrue(
            IVenusComptroller(TestAddresses.BASE_MOONWELL_COMPTROLLER).checkMembership(
                address(_plasmaVault),
                TestAddresses.BASE_M_WSTETH
            ),
            "mWSTETH must be a collateral market after enterTransient"
        );
        assertEq(
            _countLogs(logs, address(_plasmaVault), keccak256("MoonwellMarketEnabled(address,address[])")),
            1,
            "exactly one MoonwellMarketEnabled"
        );
        bytes32[] memory outputs = _probedOutputs(logs);
        assertEq(outputs.length, 2, "outputs length");
        assertEq(outputs[0], bytes32(uint256(1)), "one market returned");
        assertEq(outputs[1], TypeConversionLib.toBytes32(TestAddresses.BASE_M_WSTETH), "mWSTETH returned");

        assertApproxEqAbs(initialMoonwellBalance, 0, ERROR_DELTA, "Initial Moonwell balance should be 0");
        assertApproxEqAbs(finalMoonwellBalance, 49999999999940971518, ERROR_DELTA, "Final Moonwell balance incorrect");
    }

    /// @notice Tests disabling Moonwell markets using transient storage
    /// @dev Verifies that exitTransient() reads inputs from transient storage, exits the market once the debt is
    ///      repaid (comptroller membership flips from true to false), emits exactly one MoonwellMarketDisabled
    ///      and writes the outputs [1, mWSTETH]
    function testShouldDisableMarketsUsingTransientStorage() public {
        // Setup: First create position with enabled market
        uint256 supplyAmount = 50e18;
        uint256 borrowAmount = 1e18;
        FuseAction[] memory createPositionActions = _createPositionActions(supplyAmount, borrowAmount);

        vm.startPrank(TestAddresses.ALPHA);
        _plasmaVault.execute(createPositionActions);
        vm.stopPrank();

        // Prepare transient inputs for exit market
        address[] memory marketsToExit = new address[](1);
        marketsToExit[0] = TestAddresses.BASE_M_WSTETH;

        address[] memory fusesToSet = new address[](1);
        fusesToSet[0] = _moonwellAddresses.enableMarketFuse;

        bytes32[][] memory inputsByFuse = new bytes32[][](1);
        inputsByFuse[0] = new bytes32[](1 + marketsToExit.length); // length + elements
        inputsByFuse[0][0] = TypeConversionLib.toBytes32(marketsToExit.length);
        inputsByFuse[0][1] = TypeConversionLib.toBytes32(marketsToExit[0]);

        // repay, set inputs, exitTransient, probe
        FuseAction[] memory actions = new FuseAction[](4);
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature(
                "exit((address,uint256))",
                MoonwellBorrowFuseExitData({asset: TestAddresses.BASE_CBETH, amount: borrowAmount})
            )
        });
        actions[1] = FuseAction({
            fuse: _transientStorageSetInputsFuse,
            data: abi.encodeWithSignature(
                "enter((address[],bytes32[][]))",
                TransientStorageSetInputsFuseEnterData({fuse: fusesToSet, inputsByFuse: inputsByFuse})
            )
        });
        actions[2] = FuseAction({
            fuse: _moonwellAddresses.enableMarketFuse,
            data: abi.encodeWithSignature("exitTransient()")
        });
        actions[3] = _probeAction(_moonwellAddresses.enableMarketFuse);

        assertTrue(
            IVenusComptroller(TestAddresses.BASE_MOONWELL_COMPTROLLER).checkMembership(
                address(_plasmaVault),
                TestAddresses.BASE_M_WSTETH
            ),
            "mWSTETH must be a collateral market before the action"
        );

        vm.recordLogs();
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        assertFalse(
            IVenusComptroller(TestAddresses.BASE_MOONWELL_COMPTROLLER).checkMembership(
                address(_plasmaVault),
                TestAddresses.BASE_M_WSTETH
            ),
            "mWSTETH must not be a collateral market after exitTransient"
        );
        assertEq(
            _countLogs(logs, address(_plasmaVault), keccak256("MoonwellMarketDisabled(address,address)")),
            1,
            "exactly one MoonwellMarketDisabled"
        );
        bytes32[] memory outputs = _probedOutputs(logs);
        assertEq(outputs.length, 2, "outputs length");
        assertEq(outputs[0], bytes32(uint256(1)), "one market returned");
        assertEq(outputs[1], TypeConversionLib.toBytes32(TestAddresses.BASE_M_WSTETH), "mWSTETH returned");
    }

    function _probeAction(address fuse_) private view returns (FuseAction memory) {
        return FuseAction(address(_probeFuse), abi.encodeCall(VenusTransientOutputsProbeFuse.probe, (fuse_)));
    }

    function _countLogs(
        Vm.Log[] memory logs_,
        address emitter_,
        bytes32 topic0_
    ) private pure returns (uint256 count_) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter == emitter_ && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic0_) {
                ++count_;
            }
        }
    }

    function _probedOutputs(Vm.Log[] memory logs_) private view returns (bytes32[] memory) {
        bytes32 topic = keccak256("TransientOutputs(bytes32[])");
        uint256 hits;
        bytes32[] memory outputs;
        for (uint256 i; i < logs_.length; ++i) {
            if (
                logs_[i].emitter == address(_plasmaVault) && logs_[i].topics.length > 0 && logs_[i].topics[0] == topic
            ) {
                outputs = abi.decode(logs_[i].data, (bytes32[]));
                ++hits;
            }
        }
        assertEq(hits, 1, "exactly one TransientOutputs event");
        return outputs;
    }

    /// @notice Tests borrowing assets from Moonwell using transient storage
    /// @dev Verifies that enterTransient() correctly reads inputs from transient storage and borrows assets
    function testShouldBorrowUsingTransientStorage() public {
        // Setup: First supply and enable market
        uint256 supplyAmount = 50e18;
        MoonwellSupplyFuseEnterData memory supplyData = MoonwellSupplyFuseEnterData({
            asset: TestAddresses.BASE_WSTETH,
            amount: supplyAmount,
            minMTokenAmountOut: 0
        });

        address[] memory marketsToEnable = new address[](1);
        marketsToEnable[0] = TestAddresses.BASE_M_WSTETH;
        MoonwellEnableMarketFuseEnterData memory enableData = MoonwellEnableMarketFuseEnterData({
            mTokens: marketsToEnable
        });

        // Prepare transient inputs for borrow
        uint256 borrowAmount = 1e18;
        address borrowAsset = TestAddresses.BASE_CBETH;

        address[] memory fusesToSet = new address[](1);
        fusesToSet[0] = _moonwellAddresses.borrowFuse;

        bytes32[][] memory inputsByFuse = new bytes32[][](1);
        inputsByFuse[0] = new bytes32[](2); // asset + amount
        inputsByFuse[0][0] = TypeConversionLib.toBytes32(borrowAsset);
        inputsByFuse[0][1] = TypeConversionLib.toBytes32(borrowAmount);

        // Create FuseAction array with four actions
        FuseAction[] memory actions = new FuseAction[](4);

        // Supply action
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.suppluFuse,
            data: abi.encodeWithSignature("enter((address,uint256,uint256))", supplyData)
        });

        // Enable market action
        actions[1] = FuseAction({
            fuse: _moonwellAddresses.enableMarketFuse,
            data: abi.encodeWithSignature("enter((address[]))", enableData)
        });

        // Action 2: Set inputs to transient storage
        actions[2] = FuseAction({
            fuse: _transientStorageSetInputsFuse,
            data: abi.encodeWithSignature(
                "enter((address[],bytes32[][]))",
                TransientStorageSetInputsFuseEnterData({fuse: fusesToSet, inputsByFuse: inputsByFuse})
            )
        });

        // Action 3: Call enterTransient()
        actions[3] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature("enterTransient()")
        });

        // Initial balance checks
        uint256 initialCbEthBalance = IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault));
        uint256 initialMoonwellBalance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.MOONWELL);

        // Execute all actions
        vm.startPrank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
        vm.stopPrank();

        // Final balance checks
        uint256 finalCbEthBalance = IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault));
        uint256 finalMoonwellBalance = _plasmaVault.totalAssetsInMarket(IporFusionMarkets.MOONWELL);

        // Assert balances
        assertEq(initialCbEthBalance, 0, "Initial cbETH balance should be 0");
        assertEq(finalCbEthBalance, borrowAmount, "Final cbETH balance should equal borrow amount");
        assertApproxEqAbs(initialMoonwellBalance, 0, ERROR_DELTA, "Initial Moonwell balance should be 0");
        assertApproxEqAbs(finalMoonwellBalance, 49087648471794404612, ERROR_DELTA, "Final Moonwell balance incorrect");
    }

    /// @notice Tests repaying borrowed assets to Moonwell using transient storage
    /// @dev Verifies that exitTransient() correctly reads inputs from transient storage and repays borrowed assets
    function testShouldRepayUsingTransientStorage() public {
        // Setup: First create position (supply, enable market, borrow)
        uint256 supplyAmount = 50e18;
        uint256 borrowAmount = 1e18;
        FuseAction[] memory createPositionActions = _createPositionActions(supplyAmount, borrowAmount);

        vm.startPrank(TestAddresses.ALPHA);
        _plasmaVault.execute(createPositionActions);
        vm.stopPrank();

        // Verify position was created
        uint256 initialCbEthBalance = IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault));
        assertEq(initialCbEthBalance, borrowAmount, "Initial cbETH balance should equal borrow amount");

        // Prepare transient inputs for repay
        address repayAsset = TestAddresses.BASE_CBETH;

        address[] memory fusesToSet = new address[](1);
        fusesToSet[0] = _moonwellAddresses.borrowFuse;

        bytes32[][] memory inputsByFuse = new bytes32[][](1);
        inputsByFuse[0] = new bytes32[](2); // asset + amount
        inputsByFuse[0][0] = TypeConversionLib.toBytes32(repayAsset);
        inputsByFuse[0][1] = TypeConversionLib.toBytes32(borrowAmount);

        // Create FuseAction array with two actions
        FuseAction[] memory actions = new FuseAction[](2);

        // Action 1: Set inputs to transient storage
        actions[0] = FuseAction({
            fuse: _transientStorageSetInputsFuse,
            data: abi.encodeWithSignature(
                "enter((address[],bytes32[][]))",
                TransientStorageSetInputsFuseEnterData({fuse: fusesToSet, inputsByFuse: inputsByFuse})
            )
        });

        // Action 2: Call exitTransient()
        actions[1] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature("exitTransient()")
        });

        // Execute actions
        vm.startPrank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
        vm.stopPrank();

        // Final balance checks
        uint256 finalCbEthBalance = IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault));

        // Assert balances
        assertEq(finalCbEthBalance, 0, "Final cbETH balance should be 0 after repay");
    }
}

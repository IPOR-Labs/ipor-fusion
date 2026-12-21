// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {
    MoonwellSupplyFuse,
    MoonwellSupplyFuseEnterData
} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {TypeConversionLib} from "../../../contracts/libraries/TypeConversionLib.sol";
import {
    TransientStorageSetInputsFuse,
    TransientStorageSetInputsFuseEnterData
} from "../../../contracts/fuses/transient_storage/TransientStorageSetInputsFuse.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {MoonwellHelper, MoonWellAddresses} from "../../test_helpers/MoonwellHelper.sol";

/// @title MoonwellSupplyFuseMinOutForkTest
/// @notice IL-9833. The minimum mToken amount of `MoonwellSupplyFuse` on
///         Moonwell Base (USDC / mUSDC): it is judged against the INCREASE of the vault mToken balance, the allowance
///         for the mToken is 0 after a mint, the paths that return before the mint skip the minimum, and a non-zero
///         code returned by `mint` reverts with `MoonwellSupplyFuseMintFailed()`.
/// @dev Own fork block 22_136_993: the three older Base suites fork 22_136_992 and one of them moves time, and suites
///      with the same RPC and block share a fork backend. This suite never calls `vm.warp` or `vm.roll`.
///      Every minimum test starts from a non-empty position, snapshots the state, measures the increase `D` of a
///      second supply with minimum 0 and runs each trial from the same snapshot; `D + 1` lies below the final balance.
contract MoonwellSupplyFuseMinOutForkTest is Test {
    using PriceOracleMiddlewareHelper for PriceOracleMiddleware;
    using PlasmaVaultHelper for PlasmaVault;
    using IporFusionAccessManagerHelper for IporFusionAccessManager;

    address private constant USDC = TestAddresses.BASE_USDC;
    address private constant M_USDC = TestAddresses.BASE_M_USDC;
    bytes32 private constant ENTER_TOPIC = keccak256("MoonwellSupplyEnterFuse(address,address,address,uint256)");

    uint256 private constant DEPOSIT = 1000e6;
    uint256 private constant FIRST_SUPPLY = 300e6;
    uint256 private constant SECOND_SUPPLY = 200e6;

    PlasmaVault private _plasmaVault;
    PriceOracleMiddleware private _priceOracleMiddleware;
    IporFusionAccessManager private _accessManager;
    MoonWellAddresses private _moonwellAddresses;
    address private _transientStorageSetInputsFuse;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_PROVIDER_URL"), 22136993);

        vm.startPrank(TestAddresses.ATOMIST);
        _priceOracleMiddleware = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(
            TestAddresses.ATOMIST,
            address(0)
        );
        vm.stopPrank();

        DeployMinimalPlasmaVaultParams memory params = DeployMinimalPlasmaVaultParams({
            underlyingToken: USDC,
            underlyingTokenName: "USDC",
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

        address[] memory mTokens = new address[](1);
        mTokens[0] = M_USDC;
        _moonwellAddresses = MoonwellHelper.addSupplyToMarket(_plasmaVault, mTokens, vm);

        _transientStorageSetInputsFuse = address(new TransientStorageSetInputsFuse());
        address[] memory transientFuses = new address[](1);
        transientFuses[0] = _transientStorageSetInputsFuse;
        vm.startPrank(TestAddresses.FUSE_MANAGER);
        _plasmaVault.addFusesToVault(transientFuses);
        vm.stopPrank();

        vm.startPrank(TestAddresses.ATOMIST);
        _priceOracleMiddleware.addSource(USDC, TestAddresses.BASE_CHAINLINK_USDC_PRICE);
        vm.stopPrank();

        deal(USDC, TestAddresses.USER, DEPOSIT);
        vm.startPrank(TestAddresses.USER);
        IERC20(USDC).approve(address(_plasmaVault), DEPOSIT);
        _plasmaVault.deposit(DEPOSIT, TestAddresses.USER);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ minimum, direct enter

    function testEnterMinimumEqualToIncreasePasses() public {
        (, uint256 increase, uint256 mBefore) = _startFromNonEmptyPosition();
        assertGt(increase, 0, "measured increase");

        _exec(_enterAction(SECOND_SUPPLY, increase));

        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), mBefore + increase, "mToken balance after");
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), DEPOSIT - FIRST_SUPPLY - SECOND_SUPPLY, "idle USDC");
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance after the mint");
    }

    function testEnterMinimumOneAboveIncreaseRevertsFromSameSnapshot() public {
        (uint256 snapshot, uint256 increase, uint256 mBefore) = _startFromNonEmptyPosition();
        uint256 usdcBefore = IERC20(USDC).balanceOf(address(_plasmaVault));
        assertLt(increase + 1, mBefore + increase, "D + 1 is below the final balance");

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _enterAction(SECOND_SUPPLY, increase + 1);
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(_insufficientError(increase, increase + 1));
        _plasmaVault.execute(actions);

        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), mBefore, "mToken balance unchanged");
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), usdcBefore, "USDC balance unchanged");
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance unchanged");

        vm.revertToState(snapshot);
        _exec(_enterAction(SECOND_SUPPLY, increase));
        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), mBefore + increase, "boundary passes");
    }

    // ------------------------------------------------------------------ minimum, transient

    function testEnterTransientMinimumEqualToIncreasePassesWithThreeInputs() public {
        (, uint256 increase, uint256 mBefore) = _startFromNonEmptyPosition();

        _execMany(_transientActions(SECOND_SUPPLY, increase));

        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), mBefore + increase, "mToken balance after");
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance after the mint");
    }

    function testEnterTransientMinimumOneAboveIncreaseRevertsFromSameSnapshot() public {
        (uint256 snapshot, uint256 increase, uint256 mBefore) = _startFromNonEmptyPosition();
        uint256 usdcBefore = IERC20(USDC).balanceOf(address(_plasmaVault));
        assertLt(increase + 1, mBefore + increase, "D + 1 is below the final balance");

        FuseAction[] memory actions = _transientActions(SECOND_SUPPLY, increase + 1);
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(_insufficientError(increase, increase + 1));
        _plasmaVault.execute(actions);

        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), mBefore, "mToken balance unchanged");
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), usdcBefore, "USDC balance unchanged");
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance unchanged");

        vm.revertToState(snapshot);
        _execMany(_transientActions(SECOND_SUPPLY, increase));
        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), mBefore + increase, "boundary passes");
    }

    /// @dev A chain that still sets two inputs reads index 2 of a two element array
    function testEnterTransientWithTwoInputsPanics() public {
        bytes32[] memory inputs = new bytes32[](2);
        inputs[0] = TypeConversionLib.toBytes32(USDC);
        inputs[1] = TypeConversionLib.toBytes32(SECOND_SUPPLY);

        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _setInputsAction(inputs);
        actions[1] = FuseAction(_moonwellAddresses.suppluFuse, abi.encodeWithSignature("enterTransient()"));

        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(abi.encodeWithSignature("Panic(uint256)", uint256(0x32)));
        _plasmaVault.execute(actions);
    }

    // ------------------------------------------------------------------ allowance after the mint

    /// @dev The mint is mocked to return 0 and to pull nothing, so only the reset after the mint can clear the
    ///      allowance that `forceApprove` left; a fuse without the reset leaves it equal to the amount
    function testEnterResetsAllowanceWhenMintPullsNothing() public {
        vm.mockCall(M_USDC, abi.encodeWithSignature("mint(uint256)", SECOND_SUPPLY), abi.encode(uint256(0)));
        vm.expectCall(USDC, abi.encodeCall(IERC20.approve, (M_USDC, SECOND_SUPPLY)));
        vm.expectCall(USDC, abi.encodeCall(IERC20.approve, (M_USDC, 0)));

        _exec(_enterAction(SECOND_SUPPLY, 0));

        vm.clearMockedCalls();
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), DEPOSIT, "mock pulled nothing");
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance is 0 after the mint");
    }

    function testEnterTransientResetsAllowanceWhenMintPullsNothing() public {
        vm.mockCall(M_USDC, abi.encodeWithSignature("mint(uint256)", SECOND_SUPPLY), abi.encode(uint256(0)));
        vm.expectCall(USDC, abi.encodeCall(IERC20.approve, (M_USDC, 0)));

        _execMany(_transientActions(SECOND_SUPPLY, 0));

        vm.clearMockedCalls();
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), DEPOSIT, "mock pulled nothing");
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance is 0 after the mint");
    }

    function testEnterResetsAllowanceOnRealMint() public {
        vm.expectCall(USDC, abi.encodeCall(IERC20.approve, (M_USDC, 0)));
        _exec(_enterAction(SECOND_SUPPLY, 0));
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance after a real mint");
    }

    // ------------------------------------------------------------------ paths without a mint, clamp

    /// @dev Everything is supplied first, so the next supply returns before the mint and skips the minimum
    function testZeroBalanceSupplyWithMinimumSkipsCheckAndEvent() public {
        _exec(_enterAction(DEPOSIT, 0));
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), 0, "no USDC left");
        uint256 mBefore = IERC20(M_USDC).balanceOf(address(_plasmaVault));

        vm.recordLogs();
        _exec(_enterAction(SECOND_SUPPLY, type(uint256).max));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        for (uint256 i; i < logs.length; ++i) {
            bool isEnter = logs[i].topics.length > 0 && logs[i].topics[0] == ENTER_TOPIC;
            assertFalse(isEnter, "no supply event on a path without a mint");
        }
        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), mBefore, "no mToken minted");
    }

    function testZeroAmountSupplyWithMinimumSkipsCheck() public {
        _exec(_enterAction(0, type(uint256).max));
        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), 0, "no mToken minted");
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), DEPOSIT, "USDC untouched");
    }

    /// @dev The minimum is absolute: a request above the vault balance is clamped, and a minimum computed for the
    ///      requested amount is then not reached
    function testClampedSupplyKeepsMinimumAbsolute() public {
        (uint256 snapshot, , ) = _startFromNonEmptyPosition();
        uint256 idle = IERC20(USDC).balanceOf(address(_plasmaVault));

        uint256 before_ = IERC20(M_USDC).balanceOf(address(_plasmaVault));
        _exec(_enterAction(idle * 2, 0));
        uint256 clampedIncrease = IERC20(M_USDC).balanceOf(address(_plasmaVault)) - before_;
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), 0, "clamped to the whole balance");

        vm.revertToState(snapshot);
        uint256 requestedMin = clampedIncrease * 2;
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _enterAction(idle * 2, requestedMin);
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(_insufficientError(clampedIncrease, requestedMin));
        _plasmaVault.execute(actions);
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), idle, "balance unchanged after the rejection");
    }

    // ------------------------------------------------------------------ error code of the mint

    function testMintErrorCodeRevertsWithMintFailedAndLeavesBalances() public {
        vm.mockCall(M_USDC, abi.encodeWithSignature("mint(uint256)", SECOND_SUPPLY), abi.encode(uint256(3)));

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _enterAction(SECOND_SUPPLY, 0);
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(abi.encodeWithSelector(MoonwellSupplyFuse.MoonwellSupplyFuseMintFailed.selector));
        _plasmaVault.execute(actions);

        vm.clearMockedCalls();
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), DEPOSIT, "USDC balance unchanged");
        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), 0, "mToken balance unchanged");
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance unchanged");
    }

    function testMintErrorCodeRevertsWithMintFailedThroughEnterTransient() public {
        vm.mockCall(M_USDC, abi.encodeWithSignature("mint(uint256)", SECOND_SUPPLY), abi.encode(uint256(3)));

        FuseAction[] memory actions = _transientActions(SECOND_SUPPLY, 0);
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(abi.encodeWithSelector(MoonwellSupplyFuse.MoonwellSupplyFuseMintFailed.selector));
        _plasmaVault.execute(actions);

        vm.clearMockedCalls();
        assertEq(IERC20(USDC).balanceOf(address(_plasmaVault)), DEPOSIT, "USDC balance unchanged");
        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), 0, "mToken balance unchanged");
        assertEq(IERC20(USDC).allowance(address(_plasmaVault), M_USDC), 0, "allowance unchanged");
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Supplies once so the position is non-empty, snapshots the state and measures the mToken increase `D` of a
    ///      second supply with minimum 0; the state is back at the snapshot on return
    function _startFromNonEmptyPosition() private returns (uint256 snapshot_, uint256 increase_, uint256 mBefore_) {
        _exec(_enterAction(FIRST_SUPPLY, 0));
        mBefore_ = IERC20(M_USDC).balanceOf(address(_plasmaVault));
        assertGt(mBefore_, 0, "non-empty position");

        snapshot_ = vm.snapshotState();
        _exec(_enterAction(SECOND_SUPPLY, 0));
        increase_ = IERC20(M_USDC).balanceOf(address(_plasmaVault)) - mBefore_;
        vm.revertToState(snapshot_);
        assertEq(IERC20(M_USDC).balanceOf(address(_plasmaVault)), mBefore_, "reverted to the snapshot");
    }

    function _enterAction(uint256 amount_, uint256 min_) private view returns (FuseAction memory) {
        return
            FuseAction(
                _moonwellAddresses.suppluFuse,
                abi.encodeCall(MoonwellSupplyFuse.enter, (MoonwellSupplyFuseEnterData(USDC, amount_, min_)))
            );
    }

    function _setInputsAction(bytes32[] memory inputs_) private view returns (FuseAction memory) {
        address[] memory fuses = new address[](1);
        fuses[0] = _moonwellAddresses.suppluFuse;
        bytes32[][] memory inputsByFuse = new bytes32[][](1);
        inputsByFuse[0] = inputs_;
        return
            FuseAction(
                _transientStorageSetInputsFuse,
                abi.encodeCall(
                    TransientStorageSetInputsFuse.enter,
                    (TransientStorageSetInputsFuseEnterData({fuse: fuses, inputsByFuse: inputsByFuse}))
                )
            );
    }

    /// @dev [setInputs(asset, amount, minimum), enterTransient]
    function _transientActions(uint256 amount_, uint256 min_) private view returns (FuseAction[] memory actions_) {
        bytes32[] memory inputs = new bytes32[](3);
        inputs[0] = TypeConversionLib.toBytes32(USDC);
        inputs[1] = TypeConversionLib.toBytes32(amount_);
        inputs[2] = TypeConversionLib.toBytes32(min_);
        actions_ = new FuseAction[](2);
        actions_[0] = _setInputsAction(inputs);
        actions_[1] = FuseAction(_moonwellAddresses.suppluFuse, abi.encodeWithSignature("enterTransient()"));
    }

    function _exec(FuseAction memory action_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        _execMany(actions);
    }

    function _execMany(FuseAction[] memory actions_) private {
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions_);
    }

    function _insufficientError(uint256 received_, uint256 min_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                MoonwellSupplyFuse.MoonwellSupplyFuseInsufficientMTokenAmount.selector,
                M_USDC,
                received_,
                min_
            );
    }
}

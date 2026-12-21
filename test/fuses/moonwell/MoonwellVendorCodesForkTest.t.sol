// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {TypeConversionLib} from "../../../contracts/libraries/TypeConversionLib.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {
    MoonwellBorrowFuse,
    MoonwellBorrowFuseEnterData,
    MoonwellBorrowFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {
    MoonwellEnableMarketFuse,
    MoonwellEnableMarketFuseEnterData,
    MoonwellEnableMarketFuseExitData
} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {MComptroller} from "../../../contracts/fuses/moonwell/ext/MComptroller.sol";
import {MoonwellSupplyFuseEnterData} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {
    TransientStorageSetInputsFuse,
    TransientStorageSetInputsFuseEnterData
} from "../../../contracts/fuses/transient_storage/TransientStorageSetInputsFuse.sol";
import {IVenusComptroller, IVenusVToken} from "../venus/VenusTestInterfaces.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {MoonwellHelper, MoonWellAddresses} from "../../test_helpers/MoonwellHelper.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @title MoonwellVendorCodesForkTest
/// @notice Base fork suite proving how the Moonwell fuses react to non-zero vendor error codes.
/// @dev Own pinned block (22136994): suites with the same RPC URL and block share the fork backend, and
///      MoonwellClaimFuseBaseTest warps time on block 22136992. This suite never warps or rolls.
///      Codes that the real Moonwell contracts return are produced for real: the borrow refusal (collateral not
///      entered) and the exitMarket refusal (open debt). Codes that cannot be produced on the pinned block
///      (repayBorrow failure, enterMarkets failure) are injected with vm.mockCall on the real mToken / comptroller.
///      Every revert is asserted by selector and arguments.
contract MoonwellVendorCodesForkTest is Test {
    using PriceOracleMiddlewareHelper for PriceOracleMiddleware;
    using PlasmaVaultHelper for PlasmaVault;
    using IporFusionAccessManagerHelper for IporFusionAccessManager;

    address private constant _UNDERLYING_TOKEN = TestAddresses.BASE_WSTETH;
    address private constant _USER = TestAddresses.USER;
    address private constant _COMPTROLLER = TestAddresses.BASE_MOONWELL_COMPTROLLER;

    /// @dev Code returned by the real Moonwell `borrow` while the collateral market is not entered
    uint256 private constant _MEASURED_BORROW_REFUSAL_CODE = 3;
    /// @dev Code returned by the real Moonwell `exitMarket` for a market backing an open debt
    uint256 private constant _MEASURED_EXIT_MARKET_OPEN_DEBT_CODE = 14;
    /// @dev Arbitrary non-zero code used for the mocked responses
    uint256 private constant _MOCKED_CODE = 9;

    PlasmaVault private _plasmaVault;
    PriceOracleMiddleware private _priceOracleMiddleware;
    IporFusionAccessManager private _accessManager;
    MoonWellAddresses private _moonwellAddresses;
    address private _transientStorageSetInputsFuse;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_PROVIDER_URL"), 22136994);

        vm.startPrank(TestAddresses.ATOMIST);
        _priceOracleMiddleware = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(
            TestAddresses.ATOMIST,
            address(0)
        );
        vm.stopPrank();

        DeployMinimalPlasmaVaultParams memory params = DeployMinimalPlasmaVaultParams({
            underlyingToken: _UNDERLYING_TOKEN,
            underlyingTokenName: "WSTETH",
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

        _moonwellAddresses = MoonwellHelper.addFullMarket(_plasmaVault, mTokens, _COMPTROLLER, vm);

        _transientStorageSetInputsFuse = address(new TransientStorageSetInputsFuse());
        address[] memory transientFuses = new address[](1);
        transientFuses[0] = _transientStorageSetInputsFuse;
        vm.prank(TestAddresses.FUSE_MANAGER);
        _plasmaVault.addFusesToVault(transientFuses);

        vm.startPrank(TestAddresses.ATOMIST);
        address wstEthPriceFeed = PriceOracleMiddlewareHelper.deployWstEthPriceFeedOnBase();
        _priceOracleMiddleware.addSource(TestAddresses.BASE_WSTETH, wstEthPriceFeed);
        _priceOracleMiddleware.addSource(TestAddresses.BASE_CBBTC, TestAddresses.BASE_CHAINLINK_CBBTC_PRICE);
        _priceOracleMiddleware.addSource(TestAddresses.BASE_CBETH, TestAddresses.BASE_CHAINLINK_CBETH_PRICE);
        vm.stopPrank();

        deal(_UNDERLYING_TOKEN, _USER, 100e18);
        vm.startPrank(_USER);
        IERC20(_UNDERLYING_TOKEN).approve(address(_plasmaVault), 100e18);
        _plasmaVault.deposit(100e18, _USER);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------------------
    // borrow
    // ---------------------------------------------------------------------------------------------------------

    /// @notice A borrow refused by the real Moonwell (collateral not entered) reverts with BorrowFailed
    /// @dev The refusal is a real vendor code, not a mock; the debt and the cbETH balance stay at zero
    function testBorrowRefusedWithCodeRevertsWithBorrowFailed() public {
        FuseAction[] memory supplyOnly = new FuseAction[](1);
        supplyOnly[0] = _supplyAction(50e18);
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(supplyOnly);

        // The vendor answers with a code (not with a revert): prove it before asserting the fuse error
        uint256 snapshot = vm.snapshotState();
        vm.prank(address(_plasmaVault));
        (bool ok, bytes memory ret) = TestAddresses.BASE_M_CBETH.call(abi.encodeWithSignature("borrow(uint256)", 1e18));
        assertTrue(ok, "Moonwell must answer the borrow with a code, not a revert");
        assertEq(abi.decode(ret, (uint256)), _MEASURED_BORROW_REFUSAL_CODE, "measured Moonwell borrow refusal code");
        assertTrue(vm.revertToState(snapshot));

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _borrowAction(1e18);

        vm.expectRevert(MoonwellBorrowFuse.MoonwellBorrowFuseBorrowFailed.selector);
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);

        assertEq(IVenusVToken(TestAddresses.BASE_M_CBETH).borrowBalanceStored(address(_plasmaVault)), 0, "no debt");
        assertEq(IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault)), 0, "no cbETH received");
    }

    // ---------------------------------------------------------------------------------------------------------
    // repayBorrow
    // ---------------------------------------------------------------------------------------------------------

    /// @notice RepayBorrow answering with a non-zero code reverts with RepayFailed
    /// @dev The code is mocked (a healthy position cannot be made to refuse a repayment on the pinned block).
    ///      The whole execute reverts, so the allowance granted before the call is rolled back: it is 0, and the
    ///      debt and the cbETH balance are unchanged.
    function testRepayBorrowMockedCodeRevertsWithRepayFailedAndLeavesNoAllowance() public {
        _openPosition(50e18, 1e18);
        uint256 debtBefore = IVenusVToken(TestAddresses.BASE_M_CBETH).borrowBalanceStored(address(_plasmaVault));
        assertGt(debtBefore, 0, "position must carry debt");

        vm.mockCall(
            TestAddresses.BASE_M_CBETH,
            abi.encodeWithSignature("repayBorrow(uint256)", 1e18),
            abi.encode(_MOCKED_CODE)
        );
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature(
                "exit((address,uint256))",
                MoonwellBorrowFuseExitData({asset: TestAddresses.BASE_CBETH, amount: 1e18})
            )
        });

        vm.expectRevert(MoonwellBorrowFuse.MoonwellBorrowFuseRepayFailed.selector);
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);

        assertEq(
            IERC20(TestAddresses.BASE_CBETH).allowance(address(_plasmaVault), TestAddresses.BASE_M_CBETH),
            0,
            "no allowance left for mCBETH"
        );
        assertEq(
            IVenusVToken(TestAddresses.BASE_M_CBETH).borrowBalanceStored(address(_plasmaVault)),
            debtBefore,
            "debt unchanged"
        );
        assertEq(IERC20(TestAddresses.BASE_CBETH).balanceOf(address(_plasmaVault)), 1e18, "cbETH untouched");
    }

    // ---------------------------------------------------------------------------------------------------------
    // enterMarkets
    // ---------------------------------------------------------------------------------------------------------

    /// @notice EnterMarkets answering [9] reverts with EnterMarketFailed(mWSTETH, 9), no membership
    function testEnterMarketMockedCodeRevertsWithEnterMarketFailed() public {
        _mockEnterMarkets(_codes(_MOCKED_CODE, 0, 1));

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _enterMarketsAction(_oneMarket(TestAddresses.BASE_M_WSTETH));

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseEnterMarketFailed.selector,
                TestAddresses.BASE_M_WSTETH,
                _MOCKED_CODE
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);

        assertFalse(_isMember(TestAddresses.BASE_M_WSTETH), "no membership");
    }

    /// @notice A batch answered [0, 9] names the second mToken with its code
    function testEnterMarketBatchWithSecondCodeNamesSecondMToken() public {
        _mockEnterMarkets(_codes(0, _MOCKED_CODE, 2));

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _enterMarketsAction(_twoMarkets());

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseEnterMarketFailed.selector,
                TestAddresses.BASE_M_CBBTC,
                _MOCKED_CODE
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
    }

    /// @notice A batch answered [9, 9] names the first mToken
    function testEnterMarketBatchWithBothCodesNamesFirstMToken() public {
        _mockEnterMarkets(_codes(_MOCKED_CODE, _MOCKED_CODE, 2));

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _enterMarketsAction(_twoMarkets());

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseEnterMarketFailed.selector,
                TestAddresses.BASE_M_WSTETH,
                _MOCKED_CODE
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
    }

    /// @notice The transient variant reverts with the same error
    function testEnterMarketTransientMockedCodeRevertsWithEnterMarketFailed() public {
        _mockEnterMarkets(_codes(0, _MOCKED_CODE, 2));

        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _setMarketInputsAction(_twoMarkets());
        actions[1] = FuseAction({
            fuse: _moonwellAddresses.enableMarketFuse,
            data: abi.encodeWithSignature("enterTransient()")
        });

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseEnterMarketFailed.selector,
                TestAddresses.BASE_M_CBBTC,
                _MOCKED_CODE
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
    }

    /// @notice A real batch of two markets succeeds and enters both
    function testEnterMarketBatchSucceedsOnRealComptroller() public {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _enterMarketsAction(_twoMarkets());

        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);

        assertTrue(_isMember(TestAddresses.BASE_M_WSTETH), "mWSTETH entered");
        assertTrue(_isMember(TestAddresses.BASE_M_CBBTC), "mCBBTC entered");
    }

    // ---------------------------------------------------------------------------------------------------------
    // exitMarket
    // ---------------------------------------------------------------------------------------------------------

    /// @notice ExitMarket refused for a market backing an open debt reverts with the real
    ///         code, the membership stays
    function testExitMarketWithOpenDebtRevertsWithMeasuredCode() public {
        _openPosition(50e18, 1e18);

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _exitMarketsAction(_oneMarket(TestAddresses.BASE_M_WSTETH));

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseExitMarketFailed.selector,
                TestAddresses.BASE_M_WSTETH,
                _MEASURED_EXIT_MARKET_OPEN_DEBT_CODE
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);

        assertTrue(_isMember(TestAddresses.BASE_M_WSTETH), "membership kept");
    }

    /// @notice The transient variant reverts with the same measured code
    function testExitMarketTransientWithOpenDebtRevertsWithMeasuredCode() public {
        _openPosition(50e18, 1e18);

        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = _setMarketInputsAction(_oneMarket(TestAddresses.BASE_M_WSTETH));
        actions[1] = FuseAction({
            fuse: _moonwellAddresses.enableMarketFuse,
            data: abi.encodeWithSignature("exitTransient()")
        });

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseExitMarketFailed.selector,
                TestAddresses.BASE_M_WSTETH,
                _MEASURED_EXIT_MARKET_OPEN_DEBT_CODE
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);

        assertTrue(_isMember(TestAddresses.BASE_M_WSTETH), "membership kept");
    }

    /// @notice A mixed exit batch is all or nothing: mCBBTC (no debt behind it) would exit, mWSTETH (open
    ///         debt) is refused, the whole call reverts and mCBBTC stays a member
    function testExitMarketMixedBatchRevertsAsAWhole() public {
        _openPosition(50e18, 1e18);
        FuseAction[] memory enterCbbtc = new FuseAction[](1);
        enterCbbtc[0] = _enterMarketsAction(_oneMarket(TestAddresses.BASE_M_CBBTC));
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(enterCbbtc);
        assertTrue(_isMember(TestAddresses.BASE_M_CBBTC), "mCBBTC entered");

        address[] memory batch = new address[](2);
        batch[0] = TestAddresses.BASE_M_CBBTC;
        batch[1] = TestAddresses.BASE_M_WSTETH;
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _exitMarketsAction(batch);

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseExitMarketFailed.selector,
                TestAddresses.BASE_M_WSTETH,
                _MEASURED_EXIT_MARKET_OPEN_DEBT_CODE
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);

        assertTrue(_isMember(TestAddresses.BASE_M_CBBTC), "mCBBTC still a member (rolled back)");
        assertTrue(_isMember(TestAddresses.BASE_M_WSTETH), "mWSTETH still a member");
    }

    // ---------------------------------------------------------------------------------------------------------
    // asset outside the substrates
    // ---------------------------------------------------------------------------------------------------------

    /// @notice A borrow of a token with no mToken among the substrates reverts with the borrow error
    function testBorrowUnsupportedAssetRevertsWithBorrowError() public {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature(
                "enter((address,uint256))",
                MoonwellBorrowFuseEnterData({asset: TestAddresses.BASE_DAI, amount: 1e18})
            )
        });

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellBorrowFuse.MoonwellBorrowFuseUnsupportedAsset.selector,
                TestAddresses.BASE_DAI
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
    }

    /// @notice A repayment of a token with no mToken among the substrates reverts with the borrow error
    function testRepayUnsupportedAssetRevertsWithBorrowError() public {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({
            fuse: _moonwellAddresses.borrowFuse,
            data: abi.encodeWithSignature(
                "exit((address,uint256))",
                MoonwellBorrowFuseExitData({asset: TestAddresses.BASE_DAI, amount: 1e18})
            )
        });

        vm.expectRevert(
            abi.encodeWithSelector(
                MoonwellBorrowFuse.MoonwellBorrowFuseUnsupportedAsset.selector,
                TestAddresses.BASE_DAI
            )
        );
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
    }

    // ---------------------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------------------

    function _openPosition(uint256 supplyAmount_, uint256 borrowAmount_) private {
        FuseAction[] memory actions = new FuseAction[](3);
        actions[0] = _supplyAction(supplyAmount_);
        actions[1] = _enterMarketsAction(_oneMarket(TestAddresses.BASE_M_WSTETH));
        actions[2] = _borrowAction(borrowAmount_);
        vm.prank(TestAddresses.ALPHA);
        _plasmaVault.execute(actions);
        assertTrue(_isMember(TestAddresses.BASE_M_WSTETH), "position: mWSTETH entered");
    }

    function _supplyAction(uint256 amount_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _moonwellAddresses.suppluFuse,
                data: abi.encodeWithSignature(
                    "enter((address,uint256,uint256))",
                    MoonwellSupplyFuseEnterData({
                        asset: TestAddresses.BASE_WSTETH,
                        amount: amount_,
                        minMTokenAmountOut: 0
                    })
                )
            });
    }

    function _borrowAction(uint256 amount_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _moonwellAddresses.borrowFuse,
                data: abi.encodeWithSignature(
                    "enter((address,uint256))",
                    MoonwellBorrowFuseEnterData({asset: TestAddresses.BASE_CBETH, amount: amount_})
                )
            });
    }

    function _enterMarketsAction(address[] memory mTokens_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _moonwellAddresses.enableMarketFuse,
                data: abi.encodeWithSignature(
                    "enter((address[]))",
                    MoonwellEnableMarketFuseEnterData({mTokens: mTokens_})
                )
            });
    }

    function _exitMarketsAction(address[] memory mTokens_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _moonwellAddresses.enableMarketFuse,
                data: abi.encodeWithSignature(
                    "exit((address[]))",
                    MoonwellEnableMarketFuseExitData({mTokens: mTokens_})
                )
            });
    }

    function _setMarketInputsAction(address[] memory mTokens_) private view returns (FuseAction memory) {
        address[] memory fusesToSet = new address[](1);
        fusesToSet[0] = _moonwellAddresses.enableMarketFuse;

        bytes32[][] memory inputsByFuse = new bytes32[][](1);
        inputsByFuse[0] = new bytes32[](1 + mTokens_.length);
        inputsByFuse[0][0] = TypeConversionLib.toBytes32(mTokens_.length);
        for (uint256 i; i < mTokens_.length; ++i) {
            inputsByFuse[0][1 + i] = TypeConversionLib.toBytes32(mTokens_[i]);
        }

        return
            FuseAction({
                fuse: _transientStorageSetInputsFuse,
                data: abi.encodeWithSignature(
                    "enter((address[],bytes32[][]))",
                    TransientStorageSetInputsFuseEnterData({fuse: fusesToSet, inputsByFuse: inputsByFuse})
                )
            });
    }

    function _mockEnterMarkets(uint256[] memory codes_) private {
        vm.mockCall(_COMPTROLLER, abi.encodeWithSelector(MComptroller.enterMarkets.selector), abi.encode(codes_));
    }

    /// @dev Builds a code array of `length_` (1 or 2) entries holding `first_` and `second_`
    function _codes(uint256 first_, uint256 second_, uint256 length_) private pure returns (uint256[] memory codes) {
        codes = new uint256[](length_);
        codes[0] = first_;
        if (length_ > 1) {
            codes[1] = second_;
        }
    }

    function _oneMarket(address mToken_) private pure returns (address[] memory markets) {
        markets = new address[](1);
        markets[0] = mToken_;
    }

    function _twoMarkets() private pure returns (address[] memory markets) {
        markets = new address[](2);
        markets[0] = TestAddresses.BASE_M_WSTETH;
        markets[1] = TestAddresses.BASE_M_CBBTC;
    }

    function _isMember(address mToken_) private view returns (bool) {
        return IVenusComptroller(_COMPTROLLER).checkMembership(address(_plasmaVault), mToken_);
    }
}

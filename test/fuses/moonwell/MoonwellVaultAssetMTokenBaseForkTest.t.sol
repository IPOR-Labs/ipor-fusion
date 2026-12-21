// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {PriceOracleMiddleware} from "../../../contracts/price_oracle/PriceOracleMiddleware.sol";
import {
    MoonwellBorrowFuse,
    MoonwellBorrowFuseEnterData
} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {
    MoonwellEnableMarketFuse,
    MoonwellEnableMarketFuseEnterData
} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {MComptroller} from "../../../contracts/fuses/moonwell/ext/MComptroller.sol";
import {MErc20} from "../../../contracts/fuses/moonwell/ext/MErc20.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {MoonwellHelper, MoonWellAddresses} from "../../test_helpers/MoonwellHelper.sol";
import {PlasmaVaultHelper, DeployMinimalPlasmaVaultParams} from "../../test_helpers/PlasmaVaultHelper.sol";
import {PriceOracleMiddlewareHelper} from "../../test_helpers/PriceOracleMiddlewareHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";
import {VenusFixedPriceFeed} from "../venus/VenusTestMocks.sol";

/// @title MoonwellVaultAssetMTokenBaseForkTest
/// @notice A vault whose own underlying asset is an mToken (Moonwell mUSDC on Base) that is also granted in the
///         Moonwell market. The balance fuse counts those idle mTokens only once (it skips that supply), so they must
///         never become collateral: a debt against them would be hidden by the zero floor of the balance fuse. The
///         enable-market fuse refuses to enable that mToken, the borrow fuse refuses to borrow from its market (a
///         borrow enters the borrowed market) and refuses any borrow while the vault is a member of that market.
/// @dev Own fork block 22_136_996: suites with the same RPC URL and block share the fork backend, and none of the
///      tests here moves time.
contract MoonwellVaultAssetMTokenBaseForkTest is Test {
    using PriceOracleMiddlewareHelper for PriceOracleMiddleware;
    using PlasmaVaultHelper for PlasmaVault;
    using IporFusionAccessManagerHelper for IporFusionAccessManager;

    uint256 private constant FORK_BLOCK = 22136996;
    uint256 private constant USDC_DEPOSIT = 100_000e6;

    address private constant M_USDC = TestAddresses.BASE_M_USDC;
    address private constant USDC = TestAddresses.BASE_USDC;
    address private constant M_WSTETH = TestAddresses.BASE_M_WSTETH;
    address private constant M_CBETH = TestAddresses.BASE_M_CBETH;
    address private constant CBETH = TestAddresses.BASE_CBETH;

    PlasmaVault private _vault;
    MoonWellAddresses private _fuses;
    MComptroller private _comptroller = MComptroller(TestAddresses.BASE_MOONWELL_COMPTROLLER);

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_PROVIDER_URL"), FORK_BLOCK);

        // vault price of one mUSDC (8 decimals) in USD (8 decimals): exchange rate (USDC raw per mUSDC raw, WAD)
        // scaled from 6 to 8 decimals, USDC priced at 1 USD
        uint256 mUsdcPrice = (MErc20ExchangeRate(M_USDC).exchangeRateStored() * 1e10) / 1e18;

        vm.startPrank(TestAddresses.ATOMIST);
        PriceOracleMiddleware middleware = PriceOracleMiddlewareHelper.deployPriceOracleMiddleware(
            TestAddresses.ATOMIST,
            address(0)
        );
        middleware.addSource(M_USDC, address(new VenusFixedPriceFeed(int256(mUsdcPrice))));
        middleware.addSource(USDC, TestAddresses.BASE_CHAINLINK_USDC_PRICE);
        middleware.addSource(TestAddresses.BASE_WSTETH, PriceOracleMiddlewareHelper.deployWstEthPriceFeedOnBase());
        middleware.addSource(CBETH, TestAddresses.BASE_CHAINLINK_CBETH_PRICE);

        (_vault, ) = PlasmaVaultHelper.deployMinimalPlasmaVault(
            DeployMinimalPlasmaVaultParams({
                underlyingToken: M_USDC,
                underlyingTokenName: "mUSDC",
                priceOracleMiddleware: middleware.addressOf(),
                atomist: TestAddresses.ATOMIST
            })
        );
        IporFusionAccessManager accessManager = _vault.accessManagerOf();
        accessManager.setupInitRoles(
            _vault,
            address(0x123),
            address(new RewardsClaimManager(address(accessManager), address(_vault)))
        );
        vm.stopPrank();

        address[] memory mTokens = new address[](3);
        mTokens[0] = M_USDC;
        mTokens[1] = M_WSTETH;
        mTokens[2] = M_CBETH;
        _fuses = MoonwellHelper.addFullMarket(_vault, mTokens, address(_comptroller), vm);

        // the user mints mUSDC on Moonwell and deposits the mTokens
        deal(USDC, TestAddresses.USER, USDC_DEPOSIT);
        vm.startPrank(TestAddresses.USER);
        IERC20(USDC).approve(M_USDC, USDC_DEPOSIT);
        assertEq(MErc20(M_USDC).mint(USDC_DEPOSIT), 0, "mint mUSDC");
        uint256 mTokenBalance = IERC20(M_USDC).balanceOf(TestAddresses.USER);
        IERC20(M_USDC).approve(address(_vault), mTokenBalance);
        _vault.deposit(mTokenBalance, TestAddresses.USER);
        vm.stopPrank();

        assertEq(_vault.asset(), M_USDC, "vault asset is mUSDC");
    }

    function testShouldRevertWhenEnablingVaultUnderlyingMToken() public {
        _expectExecRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseVaultUnderlyingMToken.selector,
                M_USDC
            ),
            _enableAction(_one(M_USDC))
        );

        // also inside a batch: all or nothing
        address[] memory batch = new address[](2);
        batch[0] = M_WSTETH;
        batch[1] = M_USDC;
        _expectExecRevert(
            abi.encodeWithSelector(
                MoonwellEnableMarketFuse.MoonwellEnableMarketFuseVaultUnderlyingMToken.selector,
                M_USDC
            ),
            _enableAction(batch)
        );

        assertFalse(_comptroller.checkMembership(address(_vault), M_USDC), "mUSDC not entered");
        assertFalse(_comptroller.checkMembership(address(_vault), M_WSTETH), "mWSTETH not entered");
    }

    /// @notice A borrow of USDC enters mUSDC, which would turn the idle mTokens of the vault into collateral
    function testShouldRevertWhenBorrowingFromVaultUnderlyingMToken() public {
        _expectExecRevert(
            abi.encodeWithSelector(MoonwellBorrowFuse.MoonwellBorrowFuseVaultUnderlyingMToken.selector, M_USDC),
            _borrowAction(USDC, 1_000e6)
        );

        assertFalse(_comptroller.checkMembership(address(_vault), M_USDC), "mUSDC not entered");
        assertEq(MErc20(M_USDC).borrowBalanceStored(address(_vault)), 0, "no debt");
    }

    /// @notice A vault that entered mUSDC before the rule (here: directly through the comptroller) may not borrow
    ///         from any other market either, the idle mTokens would back that debt
    function testShouldRevertWhenBorrowingWhileVaultUnderlyingMTokenIsEntered() public {
        vm.prank(address(_vault));
        _comptroller.enterMarkets(_one(M_USDC));
        assertTrue(_comptroller.checkMembership(address(_vault), M_USDC), "mUSDC entered directly");

        _expectExecRevert(
            abi.encodeWithSelector(
                MoonwellBorrowFuse.MoonwellBorrowFuseVaultUnderlyingMTokenIsCollateral.selector,
                M_USDC
            ),
            _borrowAction(CBETH, 1e17)
        );

        assertEq(MErc20(M_CBETH).borrowBalanceStored(address(_vault)), 0, "no debt");
        assertEq(IERC20(CBETH).balanceOf(address(_vault)), 0, "nothing borrowed");
    }

    function _expectExecRevert(bytes memory revertData_, FuseAction memory action_) private {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = action_;
        vm.prank(TestAddresses.ALPHA);
        vm.expectRevert(revertData_);
        _vault.execute(actions);
    }

    function _enableAction(address[] memory mTokens_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _fuses.enableMarketFuse,
                data: abi.encodeWithSignature(
                    "enter((address[]))",
                    MoonwellEnableMarketFuseEnterData({mTokens: mTokens_})
                )
            });
    }

    function _borrowAction(address asset_, uint256 amount_) private view returns (FuseAction memory) {
        return
            FuseAction({
                fuse: _fuses.borrowFuse,
                data: abi.encodeWithSignature(
                    "enter((address,uint256))",
                    MoonwellBorrowFuseEnterData({asset: asset_, amount: amount_})
                )
            });
    }

    function _one(address token_) private pure returns (address[] memory tokens_) {
        tokens_ = new address[](1);
        tokens_[0] = token_;
    }
}

/// @dev Compound V2 exchange rate read of an mToken
interface MErc20ExchangeRate {
    function exchangeRateStored() external view returns (uint256);
}

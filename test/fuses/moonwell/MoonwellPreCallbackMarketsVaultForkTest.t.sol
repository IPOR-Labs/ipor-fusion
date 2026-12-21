// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {FuseAction, IPlasmaVault} from "../../../contracts/interfaces/IPlasmaVault.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {
    MoonwellSupplyFuse,
    MoonwellSupplyFuseEnterData
} from "../../../contracts/fuses/moonwell/MoonwellSupplyFuse.sol";
import {
    MoonwellBorrowFuse,
    MoonwellBorrowFuseEnterData
} from "../../../contracts/fuses/moonwell/MoonwellBorrowFuse.sol";
import {
    MoonwellEnableMarketFuse,
    MoonwellEnableMarketFuseEnterData
} from "../../../contracts/fuses/moonwell/MoonwellEnableMarketFuse.sol";
import {MoonwellBalanceFuse} from "../../../contracts/fuses/moonwell/MoonwellBalanceFuse.sol";
import {MoonwellPositionLib} from "../../../contracts/fuses/moonwell/MoonwellPositionLib.sol";
import {MComptroller} from "../../../contracts/fuses/moonwell/ext/MComptroller.sol";
import {MErc20} from "../../../contracts/fuses/moonwell/ext/MErc20.sol";
import {MPriceOracle} from "../../../contracts/fuses/moonwell/ext/MPriceOracle.sol";
import {
    MorphoFlashLoanFuse,
    MorphoFlashLoanFuseEnterData
} from "../../../contracts/fuses/morpho/MorphoFlashLoanFuse.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @title MoonwellPreCallbackMarketsVaultForkTest
/// @notice IL-9833: a health-lowering action inside a flash-loan callback is checked right after it runs, on every
///         vault build. Vault builds deployed before the vault refreshed the markets of a callback after the end of
///         `execute` refresh them only inside the callback, while the execution flag is still set, so a check
///         deferred to the end of the execute would never run there.
/// @dev A real vault deployed on Base before that change (dust TVL), on a Base fork: its fuse manager and ALPHA
///      accounts are pranked and the Moonwell fuses of this branch are added to it on market 21; the flash loan comes
///      from the Morpho flash-loan fuse already installed on the vault. Own fork block 45,000,000 (not used by other
///      suites); no test moves time.
contract MoonwellPreCallbackMarketsVaultForkTest is Test {
    uint256 private constant FORK_BLOCK = 45_000_000;
    uint256 private constant MARKET = 21;
    uint256 private constant MIN_HF = 1.15e18;

    address private constant VAULT = 0xFe8b23B493579e5c3a0A3BC5BBF20662B3072DE6;
    address private constant FUSE_MANAGER = 0xF6a9bd8F6DC537675D499Ac1CA14f2c55d8b5569;
    address private constant ALPHA = 0x48d3615d78B152819ea0367adF7b9944e399ac9a;
    address private constant MORPHO_FLASH_LOAN_FUSE = 0x20f305Ce4fC12F9171Fcd7C2fBcD7D11f6119265;

    address private constant COMPTROLLER = TestAddresses.BASE_MOONWELL_COMPTROLLER;
    address private constant M_WSTETH = TestAddresses.BASE_M_WSTETH;
    address private constant WSTETH = TestAddresses.BASE_WSTETH;
    address private constant WETH = TestAddresses.BASE_WETH;
    /// @dev Borrowed asset: mWETH pays a borrow out in native ETH, so USDC is borrowed
    address private constant M_USDC = TestAddresses.BASE_M_USDC;
    address private constant USDC = TestAddresses.BASE_USDC;

    MoonwellSupplyFuse private _supplyFuse;
    MoonwellBorrowFuse private _borrowFuse;
    MoonwellEnableMarketFuse private _enableFuse;
    MoonwellBalanceFuse private _balanceFuse;

    function setUp() public {
        vm.createSelectFork(vm.envString("BASE_PROVIDER_URL"), FORK_BLOCK);

        _supplyFuse = new MoonwellSupplyFuse(MARKET, COMPTROLLER, MIN_HF);
        _borrowFuse = new MoonwellBorrowFuse(MARKET, COMPTROLLER, MIN_HF);
        _enableFuse = new MoonwellEnableMarketFuse(MARKET, COMPTROLLER, MIN_HF);
        _balanceFuse = new MoonwellBalanceFuse(MARKET);

        address[] memory fuses = new address[](3);
        fuses[0] = address(_supplyFuse);
        fuses[1] = address(_borrowFuse);
        fuses[2] = address(_enableFuse);
        bytes32[] memory substrates = new bytes32[](2);
        substrates[0] = bytes32(uint256(uint160(M_WSTETH)));
        substrates[1] = bytes32(uint256(uint160(M_USDC)));

        vm.startPrank(FUSE_MANAGER);
        IPlasmaVaultGovernance(VAULT).addFuses(fuses);
        IPlasmaVaultGovernance(VAULT).addBalanceFuse(MARKET, address(_balanceFuse));
        IPlasmaVaultGovernance(VAULT).grantMarketSubstrates(MARKET, substrates);
        vm.stopPrank();

        assertTrue(_balanceFuse.supportsHealthFactorCheckAfterExecute(), "the balance fuse carries the marker");

        // 5 wstETH supplied to Moonwell and enabled as collateral, no debt
        deal(WSTETH, VAULT, 5e18);
        FuseAction[] memory open = new FuseAction[](2);
        open[0] = FuseAction(
            address(_supplyFuse),
            abi.encodeCall(MoonwellSupplyFuse.enter, (MoonwellSupplyFuseEnterData(WSTETH, 5e18, 0)))
        );
        address[] memory mTokens = new address[](1);
        mTokens[0] = M_WSTETH;
        open[1] = FuseAction(
            address(_enableFuse),
            abi.encodeCall(MoonwellEnableMarketFuse.enter, (MoonwellEnableMarketFuseEnterData(mTokens)))
        );
        vm.prank(ALPHA);
        IPlasmaVault(VAULT).execute(open);
    }

    /// @notice Control: a borrow at 99% of the Moonwell limit as a top-level action is refused
    function testTopLevelBorrowToTheVenueLimitIsRefused() public {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = _borrowAction(_usdcAtShareOfLimit(99));

        vm.prank(ALPHA);
        vm.expectPartialRevert(MoonwellPositionLib.MoonwellHealthFactorTooLow.selector);
        IPlasmaVault(VAULT).execute(actions);
    }

    /// @notice The same borrow inside the callback of a 1 wei flash loan is refused as well, right after it runs
    function testBorrowInsideFlashLoanCallbackIsChecked() public {
        FuseAction[] memory inCallback = new FuseAction[](1);
        inCallback[0] = _borrowAction(_usdcAtShareOfLimit(99));

        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction(
            MORPHO_FLASH_LOAN_FUSE,
            abi.encodeCall(
                MorphoFlashLoanFuse.enter,
                (
                    MorphoFlashLoanFuseEnterData({
                        token: WETH,
                        tokenAmount: 1,
                        callbackFuseActionsData: abi.encode(inCallback)
                    })
                )
            )
        );

        vm.prank(ALPHA);
        vm.expectPartialRevert(MoonwellPositionLib.MoonwellHealthFactorTooLow.selector);
        IPlasmaVault(VAULT).execute(actions);

        assertEq(MErc20(M_USDC).borrowBalanceStored(VAULT), 0, "no debt was opened");
    }

    function _borrowAction(uint256 usdc_) private view returns (FuseAction memory) {
        return
            FuseAction(
                address(_borrowFuse),
                abi.encodeCall(MoonwellBorrowFuse.enter, (MoonwellBorrowFuseEnterData(USDC, usdc_)))
            );
    }

    /// @dev USDC worth `percent_` of the Moonwell liquidity of the vault, at the Moonwell oracle price
    function _usdcAtShareOfLimit(uint256 percent_) private view returns (uint256) {
        (uint256 error, uint256 liquidity, ) = MComptroller(COMPTROLLER).getAccountLiquidity(VAULT);
        assertEq(error, 0, "getAccountLiquidity error");
        assertGt(liquidity, 0, "the collateral gives liquidity");
        uint256 price = MPriceOracle(MComptroller(COMPTROLLER).oracle()).getUnderlyingPrice(M_USDC);
        return (liquidity * percent_ * 1e18) / (100 * price);
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Vm} from "forge-std/Vm.sol";
import {FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {HyperlendSupplyFuse} from "../../../contracts/fuses/hyperlend/HyperlendSupplyFuse.sol";
import {HyperlendBorrowFuse} from "../../../contracts/fuses/hyperlend/HyperlendBorrowFuse.sol";
import {HyperlendForkTestBase} from "./HyperlendForkTestBase.sol";
import {HyperlendForkConstants as C} from "./HyperlendForkConstants.sol";

/// @title HyperlendForkSmokeTest
/// @notice IL-9776 T10. End-to-end smoke of the Hyperlend fuse family on a HyperEVM fork, everything through
///         `PlasmaVault.execute`: supply WHYPE, collateral on, borrow USDC under the cap, market value, repay, withdraw.
contract HyperlendForkSmokeTest is HyperlendForkTestBase {
    bytes32 internal constant POOL_SUPPLY = keccak256("Supply(address,address,address,uint256,uint16)");
    bytes32 internal constant POOL_BORROW = keccak256("Borrow(address,address,address,uint256,uint8,uint256,uint16)");
    bytes32 internal constant POOL_REPAY = keccak256("Repay(address,address,address,uint256,bool)");
    bytes32 internal constant POOL_WITHDRAW = keccak256("Withdraw(address,address,address,uint256)");

    function _forkBlock() internal pure override returns (uint256) {
        return 1;
    }

    function test_Smoke_SupplyCollateralBorrowRepayWithdraw() public {
        uint256 whypeAmount = 100e18;
        uint256 usdcBorrow = 100e6;
        _dealToVault(C.WHYPE, whypeAmount);

        // supply (the first supply turns the collateral flag on by itself) and explicit enable (idempotent)
        FuseAction[] memory open = new FuseAction[](2);
        open[0] = _supplyAction(C.WHYPE, whypeAmount);
        open[1] = _enableCollateralAction(C.WHYPE);
        Vm.Log[] memory logs = _executeRecordLogs(open);
        assertTrue(_hasLog(logs, C.POOL, POOL_SUPPLY), "pool Supply event");
        assertTrue(
            _hasLog(logs, address(vault), keccak256("HyperlendSupplyFuseEnter(address,address,uint256)")),
            "supply fuse event"
        );
        assertApproxEqAbs(_supplied(C.WHYPE), whypeAmount, ROUNDING_TOLERANCE, "aToken balance");
        assertEq(IERC20Like(C.WHYPE).balanceOf(address(vault)), 0, "WHYPE left the vault");
        assertTrue(_collateralFlag(C.WHYPE), "collateral flag on");

        // borrow USDC under the cap
        logs = _executeRecordLogs(_single(_borrowAction(C.USDC, usdcBorrow)));
        assertTrue(_hasLog(logs, C.POOL, POOL_BORROW), "pool Borrow event");
        assertApproxEqAbs(_debt(C.USDC), usdcBorrow, ROUNDING_TOLERANCE, "debt token balance");
        assertEq(IERC20Like(C.USDC).balanceOf(address(vault)), usdcBorrow, "borrowed USDC received");

        // market value: net of debt, matches independent arithmetic
        uint256 value = _marketValue();
        assertGt(value, 0, "market value positive");
        assertApproxEqRel(value, _expectedNetUnderlying(), 1e12, "market value vs independent USD arithmetic");

        // repay with underlying; the debt is 1 wei above the borrowed amount (ray rounding), top up the vault wallet
        _dealToVault(C.USDC, usdcBorrow + 1e6);
        logs = _executeRecordLogs(_single(_repayAction(C.USDC, type(uint256).max)));
        assertTrue(_hasLog(logs, C.POOL, POOL_REPAY), "pool Repay event");
        assertEq(_debt(C.USDC), 0, "debt cleared");

        // withdraw everything
        logs = _executeRecordLogs(_single(_withdrawAction(C.WHYPE, type(uint256).max)));
        assertTrue(_hasLog(logs, C.POOL, POOL_WITHDRAW), "pool Withdraw event");
        assertLe(_supplied(C.WHYPE), 1, "aToken drained");
        assertApproxEqAbs(IERC20Like(C.WHYPE).balanceOf(address(vault)), whypeAmount, ROUNDING_TOLERANCE, "WHYPE back");
        assertEq(_marketValue(), 0, "market value zero after exit");
    }

    function _single(FuseAction memory a_) internal pure returns (FuseAction[] memory r_) {
        r_ = new FuseAction[](1);
        r_[0] = a_;
    }
}

interface IERC20Like {
    function balanceOf(address account_) external view returns (uint256);
}

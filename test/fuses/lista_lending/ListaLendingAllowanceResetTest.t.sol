// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {Id, MarketParams, Position} from "@morpho-org/morpho-blue/src/interfaces/IMorpho.sol";

import {
    ListaLendingSupplyFuse,
    ListaLendingSupplyFuseEnterData
} from "../../../contracts/fuses/lista_lending/ListaLendingSupplyFuse.sol";
import {
    ListaLendingCollateralFuse,
    ListaLendingCollateralFuseEnterData
} from "../../../contracts/fuses/lista_lending/ListaLendingCollateralFuse.sol";
import {
    ListaLendingBorrowFuse,
    ListaLendingBorrowFuseExitData
} from "../../../contracts/fuses/lista_lending/ListaLendingBorrowFuse.sol";
import {
    ListaLendingFlashLoanFuse,
    ListaLendingFlashLoanFuseEnterData
} from "../../../contracts/fuses/lista_lending/ListaLendingFlashLoanFuse.sol";
import {ListaLendingSubstrateLib} from "../../../contracts/fuses/lista_lending/lib/ListaLendingSubstrateLib.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {CallbackData} from "../../../contracts/libraries/CallbackHandlerLib.sol";
import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";

/// @notice Plain mintable token
contract ListaLendingAllowanceToken is ERC20 {
    constructor() ERC20("Allowance token", "ALW") {}

    function mint(address to_, uint256 amount_) external {
        _mint(to_, amount_);
    }
}

/// @notice Collateral provider stand-in that pulls one unit LESS than the approved amount
contract ListaLendingShortPullProvider {
    using SafeERC20 for ERC20;

    uint256 public lastAllowanceSeen;
    uint256 public lastPulled;

    function supplyCollateral(MarketParams memory marketParams_, uint256 assets_, address, bytes calldata) external {
        lastAllowanceSeen = ERC20(marketParams_.collateralToken).allowance(msg.sender, address(this));
        lastPulled = assets_ - 1;
        ERC20(marketParams_.collateralToken).safeTransferFrom(msg.sender, address(this), lastPulled);
    }
}

/// @notice Moolah stand-in whose `supply`, `supplyCollateral`, `repay` and `flashLoan` pull LESS than the approved
///         amount (real Moolah pulls exactly the approved amount, so fork tests cannot see a missing reset)
contract ListaLendingShortPullMoolah {
    using SafeERC20 for ERC20;

    MarketParams public params;
    address public provider;
    uint128 public borrowShares;

    /// @dev Allowance the fuse had granted to this contract right before the last pull
    uint256 public lastAllowanceSeen;
    uint256 public lastPulled;

    function setParams(MarketParams memory params_) external {
        params = params_;
    }

    function setProvider(address provider_) external {
        provider = provider_;
    }

    function setBorrowShares(uint128 borrowShares_) external {
        borrowShares = borrowShares_;
    }

    function idToMarketParams(Id) external view returns (MarketParams memory) {
        return params;
    }

    function providers(Id, address) external view returns (address) {
        return provider;
    }

    function position(Id, address) external view returns (Position memory) {
        return Position({supplyShares: 0, borrowShares: borrowShares, collateral: 0});
    }

    function supply(
        MarketParams memory marketParams_,
        uint256 assets_,
        uint256,
        address,
        bytes calldata
    ) external returns (uint256, uint256) {
        _pull(marketParams_.loanToken, assets_ - 1);
        return (assets_ - 1, 0);
    }

    function supplyCollateral(MarketParams memory marketParams_, uint256 assets_, address, bytes calldata) external {
        _pull(marketParams_.collateralToken, assets_ - 1);
    }

    /// @dev Repays by shares and pulls a fixed amount, far below the maximum allowance the fuse grants
    function repay(
        MarketParams memory marketParams_,
        uint256,
        uint256 shares_,
        address,
        bytes calldata
    ) external returns (uint256, uint256) {
        _pull(marketParams_.loanToken, 100);
        return (100, shares_);
    }

    /// @dev Sends `assets_`, runs the callback on the caller and pulls back one unit less than the callback approved
    function flashLoan(address token_, uint256 assets_, bytes calldata data_) external {
        ERC20(token_).safeTransfer(msg.sender, assets_);
        Address.functionCall(msg.sender, abi.encodeWithSignature("onMoolahFlashLoan(uint256,bytes)", assets_, data_));
        _pull(token_, assets_ - 1);
    }

    function _pull(address token_, uint256 amount_) private {
        lastAllowanceSeen = ERC20(token_).allowance(msg.sender, address(this));
        lastPulled = amount_;
        ERC20(token_).safeTransferFrom(msg.sender, address(this), amount_);
    }
}

/// @notice Stands in for the Plasma Vault: keeps substrates in its own storage, runs a fuse by delegatecall and
///         answers `onMoolahFlashLoan` with the approval that `CallbackHandlerLib` performs
contract ListaLendingAllowanceHarness {
    using SafeERC20 for ERC20;

    function grantMarketSubstrates(uint256 marketId_, bytes32[] memory substrates_) external {
        PlasmaVaultConfigLib.grantMarketSubstrates(marketId_, substrates_);
    }

    function run(address fuse_, bytes memory callData_) external {
        Address.functionDelegateCall(fuse_, callData_);
    }

    function onMoolahFlashLoan(uint256, bytes calldata data_) external {
        CallbackData memory callbackData = abi.decode(data_, (CallbackData));
        ERC20(callbackData.asset).forceApprove(callbackData.addressToApprove, callbackData.amountToApprove);
    }
}

/// @title ListaLendingAllowanceResetTest
/// @notice Proves that every Lista Lending fuse resets the token allowance to zero after the pool call (IL-9834 T30,
///         fix #7 / A7). The pool and the provider pull less than approved, so the allowance is non-zero after the
///         call unless the fuse resets it. Each test first asserts that the mock saw an approval above what it
///         pulled (the twin assertion), then that the allowance is zero.
contract ListaLendingAllowanceResetTest is Test {
    uint256 private constant MARKET_ID = IporFusionMarkets.LISTA_LENDING;
    bytes32 private constant LISTA_MARKET = keccak256("lista-market-allowance-reset");
    uint256 private constant AMOUNT = 1_000e18;

    ListaLendingAllowanceToken private _loan;
    ListaLendingAllowanceToken private _collateral;
    ListaLendingShortPullMoolah private _moolah;
    ListaLendingShortPullProvider private _provider;
    ListaLendingAllowanceHarness private _vault;

    function setUp() public {
        _loan = new ListaLendingAllowanceToken();
        _collateral = new ListaLendingAllowanceToken();
        _moolah = new ListaLendingShortPullMoolah();
        _provider = new ListaLendingShortPullProvider();
        _vault = new ListaLendingAllowanceHarness();

        _moolah.setParams(
            MarketParams({
                loanToken: address(_loan),
                collateralToken: address(_collateral),
                oracle: address(0),
                irm: address(0),
                lltv: 0.8e18
            })
        );

        bytes32[] memory substrates = new bytes32[](4);
        substrates[0] = LISTA_MARKET;
        substrates[1] = ListaLendingSubstrateLib.encodeCollateral(address(_collateral));
        substrates[2] = ListaLendingSubstrateLib.encodeProvider(address(_provider));
        substrates[3] = bytes32(uint256(uint160(address(_loan))));
        _vault.grantMarketSubstrates(MARKET_ID, substrates);

        _loan.mint(address(_vault), AMOUNT);
        _loan.mint(address(_moolah), AMOUNT);
        _collateral.mint(address(_vault), AMOUNT);
    }

    function testSupplyResetsAllowanceAfterShortPull() public {
        ListaLendingSupplyFuse fuse = new ListaLendingSupplyFuse(MARKET_ID, address(_moolah));

        _vault.run(
            address(fuse),
            abi.encodeCall(ListaLendingSupplyFuse.enter, (ListaLendingSupplyFuseEnterData(LISTA_MARKET, AMOUNT)))
        );

        assertEq(_moolah.lastAllowanceSeen(), AMOUNT, "twin: approved the full amount");
        assertEq(_moolah.lastPulled(), AMOUNT - 1, "twin: pool pulled less than approved");
        assertEq(_loan.allowance(address(_vault), address(_moolah)), 0, "allowance reset after supply");
    }

    function testCollateralDirectResetsAllowanceAfterShortPull() public {
        ListaLendingCollateralFuse fuse = new ListaLendingCollateralFuse(MARKET_ID, address(_moolah));

        _vault.run(
            address(fuse),
            abi.encodeCall(
                ListaLendingCollateralFuse.enter,
                (ListaLendingCollateralFuseEnterData(LISTA_MARKET, AMOUNT))
            )
        );

        assertEq(_moolah.lastAllowanceSeen(), AMOUNT, "twin: approved the full amount");
        assertEq(_moolah.lastPulled(), AMOUNT - 1, "twin: pool pulled less than approved");
        assertEq(
            _collateral.allowance(address(_vault), address(_moolah)),
            0,
            "allowance reset after direct collateral"
        );
    }

    function testCollateralProviderResetsAllowanceAfterShortPull() public {
        _moolah.setProvider(address(_provider));
        ListaLendingCollateralFuse fuse = new ListaLendingCollateralFuse(MARKET_ID, address(_moolah));

        _vault.run(
            address(fuse),
            abi.encodeCall(
                ListaLendingCollateralFuse.enter,
                (ListaLendingCollateralFuseEnterData(LISTA_MARKET, AMOUNT))
            )
        );

        assertEq(_provider.lastAllowanceSeen(), AMOUNT, "twin: approved the full amount to the provider");
        assertEq(_provider.lastPulled(), AMOUNT - 1, "twin: provider pulled less than approved");
        assertEq(
            _collateral.allowance(address(_vault), address(_provider)),
            0,
            "provider allowance reset after collateral"
        );
        assertEq(_collateral.allowance(address(_vault), address(_moolah)), 0, "no allowance to the pool");
    }

    function testRepayResetsAllowanceAfterShortPull() public {
        _moolah.setBorrowShares(500);
        ListaLendingBorrowFuse fuse = new ListaLendingBorrowFuse(MARKET_ID, address(_moolah));

        _vault.run(
            address(fuse),
            abi.encodeCall(ListaLendingBorrowFuse.exit, (ListaLendingBorrowFuseExitData(LISTA_MARKET, 0, 500)))
        );

        assertEq(_moolah.lastAllowanceSeen(), type(uint256).max, "twin: approved the maximum");
        assertEq(_moolah.lastPulled(), 100, "twin: pool pulled far less than approved");
        assertEq(_loan.allowance(address(_vault), address(_moolah)), 0, "allowance reset after repay");
    }

    function testFlashLoanResetsAllowanceAfterShortPull() public {
        ListaLendingFlashLoanFuse fuse = new ListaLendingFlashLoanFuse(MARKET_ID, address(_moolah));

        _vault.run(
            address(fuse),
            abi.encodeCall(
                ListaLendingFlashLoanFuse.enter,
                (ListaLendingFlashLoanFuseEnterData(address(_loan), AMOUNT, bytes("")))
            )
        );

        assertEq(_moolah.lastAllowanceSeen(), AMOUNT, "twin: callback approved the full amount");
        assertEq(_moolah.lastPulled(), AMOUNT - 1, "twin: pool pulled less than approved");
        assertEq(_loan.allowance(address(_vault), address(_moolah)), 0, "allowance reset after flash loan");
    }
}

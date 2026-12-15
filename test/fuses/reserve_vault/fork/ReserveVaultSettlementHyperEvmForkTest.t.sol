// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAccessManager} from "@openzeppelin/contracts/access/manager/IAccessManager.sol";

import {PlasmaVault} from "../../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {FuseAction} from "../../../../contracts/interfaces/IPlasmaVault.sol";
import {Roles} from "../../../../contracts/libraries/Roles.sol";
import {UniversalReader} from "../../../../contracts/universal_reader/UniversalReader.sol";
import {CcipCrosschainDispatcher} from "../../../../contracts/crosschain/ccip/CcipCrosschainDispatcher.sol";
import {
    ReserveVaultSupplyFuse,
    ReserveVaultSupplyFuseEnterData,
    ReserveVaultSupplyFuseExitData
} from "../../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {ReserveVaultHookWiringLib} from "../../../../contracts/fuses/reserve_vault/lib/ReserveVaultHookWiringLib.sol";
import {IReserveVaultMemberVault} from "../../../../contracts/fuses/reserve_vault/ext/IReserveVaultMemberVault.sol";
import {IHyperCoreCapitalFlowMarker} from "../../../../contracts/fuses/reserve_vault/ext/IHyperCoreCapitalFlowMarker.sol";
import {IReserveVaultSettlementPreHook} from "../../../../contracts/fuses/reserve_vault/ext/IReserveVaultSettlementPreHook.sol";
import {ReserveVaultSettlementPreHook} from "../../../../contracts/handlers/pre_hooks/pre_hooks/ReserveVaultSettlementPreHook.sol";

import {HyperCoreTestHelper} from "../../hypercore/HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "../../hypercore/mocks/MockHyperCorePrecompiles.sol";

/// @title ReserveVaultSettlementHyperEvmForkTest
/// @notice Pinned HyperEVM fork on the live dev member vault and the live reserve vault: the settlement wrapper is
///         wired over the live HyperCore capital-flow hook through the live vault's own setter, and the first
///         settlement, the dispatcher valuation, the fuse swap, the exit and the gas are checked on real state.
/// @dev Requires `HYPEREVM_PROVIDER_URL` (an archive node). The block is private to this suite and the suite uses no
///      `vm.warp` / `vm.roll`. The live HyperCore hook reads the HyperCore precompiles, which a fork does not have:
///      the simulator is etched at the precompile addresses and set so that the market refresh returns the value the
///      vault already has cached, so the member vault's total assets are the live ones. Roles are written straight
///      into the access managers of the two vaults.
contract ReserveVaultSettlementHyperEvmForkTest is Test {
    uint256 private constant FORK_BLOCK = 53_515_689;

    // Live vaults and the live HyperCore capital-flow hook wired on the six share-priced selectors of the member vault.
    address private constant RESERVE_VAULT = 0xe2727A08C11FF2E454Cf197E73d85EB3e8674653;
    address private constant MEMBER_VAULT = 0x187D6Ef86361978A4652965129719E39233Ec07e;
    address private constant LIVE_HOOK = 0xD543A72000e5322BfEC2C1b4dd29D69Bf1E04728;
    // Live supply fuse of the reserve vault (the version with the boost market) and the member vault's balance fuse
    // of the boost market.
    address private constant OLD_SUPPLY_FUSE = 0xF154dCbEa7a52B1072f8f78498A6c7031fAF2934;
    // Crosschain dispatcher that holds most of the member vault's shares.
    address private constant DISPATCHER = 0xc17aA1381099AD151640560CfB2A448B4d73C70A;
    address private constant USDC = 0xb88339CB7199b77E23DB6E890353E22632Ba630f;

    uint256 private constant RESERVE_MARKET = 61;
    uint256 private constant SETTLEMENT_MARKET = 62;
    uint256 private constant HYPERCORE_MARKET = 55;
    uint32 private constant XYZ_PERP_DEX = 1;
    uint32 private constant NVDA_READ_INDEX = 10_002;
    uint64 private constant SIMULATED_L1_BLOCK = 1_251_600_000;

    // Entry check at the pinned block.
    uint256 private constant ENTRY_PRINCIPAL = 1_260_440;
    uint256 private constant ENTRY_RESERVE_SHARES = 157_165_586;
    uint256 private constant ENTRY_TARGET_SHARES = 138_077_767;
    uint256 private constant SHARE_SCALE = 100;

    address private constant USER = address(0x5E11);

    uint256 private constant DUST = 10;
    uint256 private constant ENTER_AMOUNT = 1_000;
    // Idle funds put into the member vault so that the exit of the whole principal has liquidity.
    uint256 private constant IDLE = 2_000_000;
    // Cached total assets of the member vault at the pinned block: market 55 plus market 100001.
    uint256 private constant ENTRY_ASSETS = 14_616_206;
    uint256 private constant SMALL_BLOCK_GAS = 3_000_000;
    // Ceilings of the wrapper's overhead: measurement times 1.2, rounded up to 5,000 gas.
    uint256 private constant FIRST_SETTLEMENT_OVERHEAD_CEILING = 30_000;
    uint256 private constant SETTLED_DEPOSIT_OVERHEAD_CEILING = 30_000;
    uint256 private constant EXIT_OVERHEAD_CEILING = 30_000;

    // keccak256(abi.encode(uint256(keccak256("io.ipor.fusion.param.ShareScaleMultiplier")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant SHARE_SCALE_SLOT = 0x5bb34fc23414cfe7e422518e1d8590877bcc5dcacad5f8689bfd98e9a05ac600;
    // keccak256(abi.encode(uint256(keccak256("io.ipor.Erc20CappedValidationFlag")) - 1)) & ~bytes32(uint256(0xff)); the
    // flag is 0 while the supply cap check is on
    bytes32 private constant SUPPLY_CAP_FLAG_SLOT = 0xaef487a7a52e82ae7bbc470b42be72a1d3c066fb83773bf99cce7e6a7df2f900;
    // keccak256(abi.encode(uint256(keccak256("io.ipor.CfgPlasmaVaultBalanceFuses")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant BALANCE_FUSES_SLOT = 0x150144dd6af711bac4392499881ec6649090601bd196a5ece5174c1400b1f700;

    IAccessManager private memberManager;
    IAccessManager private reserveManager;
    HyperCoreMockState private core;
    ReserveVaultSettlementPreHook private wrapper;
    ReserveVaultSupplyFuse private newFuse;

    function setUp() public {
        vm.createSelectFork(vm.envString("HYPEREVM_PROVIDER_URL"), FORK_BLOCK);

        memberManager = IAccessManager(PlasmaVault(MEMBER_VAULT).authority());
        reserveManager = IAccessManager(PlasmaVault(RESERVE_VAULT).authority());

        _etchSimulator();

        wrapper = new ReserveVaultSettlementPreHook(SETTLEMENT_MARKET, LIVE_HOOK);
        newFuse = new ReserveVaultSupplyFuse(RESERVE_MARKET);

        _grant(memberManager, Roles.PRE_HOOKS_MANAGER_ROLE, address(this));
        _grant(memberManager, Roles.FUSE_MANAGER_ROLE, address(this));
        _grant(memberManager, Roles.WHITELIST_ROLE, USER);
        _grant(reserveManager, Roles.ALPHA_ROLE, address(this));
        _grant(reserveManager, Roles.FUSE_MANAGER_ROLE, address(this));
    }

    // ---------------------------------------------------------------------
    // Entry check and live generation
    // ---------------------------------------------------------------------

    function testEntryCheckMatchesPinnedState() public view {
        assertEq(block.chainid, 999, "HyperEVM mainnet");
        assertEq(block.number, FORK_BLOCK, "pinned block");

        // The member vault is the one listed in the reserve vault's market 61 with this prefix and suffix.
        bytes32[] memory substrates = PlasmaVaultGovernance(RESERVE_VAULT).getMarketSubstrates(RESERVE_MARKET);
        uint256 matches;
        for (uint256 i; i < substrates.length; ++i) {
            address listed = address(uint160(uint256(substrates[i])));
            if (uint32(uint160(listed) >> 128) == 0x187d6ef8 && uint16(uint160(listed)) == 0xc07e) {
                assertEq(listed, MEMBER_VAULT, "the one matching substrate is the member vault");
                ++matches;
            }
        }
        assertEq(matches, 1, "exactly one matching substrate");

        assertEq(_principal(), ENTRY_PRINCIPAL, "principal C lent to the member vault");
        assertEq(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), ENTRY_RESERVE_SHARES, "member vault shares of C");

        assertEq(IERC4626(MEMBER_VAULT).asset(), USDC, "member vault asset");
        assertEq(IERC4626(RESERVE_VAULT).asset(), USDC, "reserve vault asset");

        // The settlement market lists C and the live hook is wired on all six share-priced selectors.
        bytes32[] memory settlementSubstrates = PlasmaVaultGovernance(MEMBER_VAULT).getMarketSubstrates(
            SETTLEMENT_MARKET
        );
        assertEq(settlementSubstrates.length, 1, "one reserve vault");
        assertEq(address(uint160(uint256(settlementSubstrates[0]))), RESERVE_VAULT, "market 62 lists C");

        bytes4[6] memory selectors = _selectors();
        for (uint256 i; i < selectors.length; ++i) {
            assertEq(
                PlasmaVaultGovernance(MEMBER_VAULT).getPreHookImplementation(selectors[i]),
                LIVE_HOOK,
                "live hook on the selector"
            );
        }
    }

    /// @dev The generation of the live clone is the one the settlement is written for: share scale 100, a
    ///      `PLASMA_VAULT_BASE()` getter, unlimited supply cap and no fee that mints shares.
    function testLiveCloneGenerationFitsTheSettlement() public view {
        assertEq(uint256(vm.load(MEMBER_VAULT, SHARE_SCALE_SLOT)), SHARE_SCALE, "share scale slot");

        address base = IReserveVaultMemberVault(MEMBER_VAULT).PLASMA_VAULT_BASE();
        assertGt(base.code.length, 0, "base has code");
        assertEq(base, 0xaC849Ffe5866f45392C56ff56835b864Ee5186E4, "base of the live clone");

        assertEq(PlasmaVaultGovernance(MEMBER_VAULT).getTotalSupplyCap(), type(uint256).max, "supply cap is unlimited");
    }

    // ---------------------------------------------------------------------
    // Setter, first settlement, dispatcher valuation
    // ---------------------------------------------------------------------

    function testWrapperPassesLiveSetterAndForwardsTheCapitalFlowMarker() public {
        _wire();

        bytes4[6] memory selectors = _selectors();
        for (uint256 i; i < selectors.length; ++i) {
            assertEq(
                PlasmaVaultGovernance(MEMBER_VAULT).getPreHookImplementation(selectors[i]),
                address(wrapper),
                "wrapper on the selector"
            );
        }
        // The live setter's wiring check accepted the wrapper through the forwarded marker of the live hook.
        assertEq(
            wrapper.HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            IHyperCoreCapitalFlowMarker(LIVE_HOOK).HYPERCORE_CAPITAL_FLOW_PRE_HOOK_ID(),
            "forwarded marker"
        );
        assertEq(wrapper.RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID(), ReserveVaultHookWiringLib.SETTLEMENT_PRE_HOOK_ID);
        assertEq(wrapper.INNER_PRE_HOOK(), LIVE_HOOK, "inner hook");
        assertEq(wrapper.MARKET_ID(), SETTLEMENT_MARKET, "settlement market");
    }

    function testFirstSettlementByDustDepositAndDispatcherValuation() public {
        _wire();

        uint256 supplyBefore = IERC20(MEMBER_VAULT).totalSupply();
        uint256 reserveSharesBefore = IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT);
        uint256 assetsBefore = IERC4626(MEMBER_VAULT).totalAssets();
        uint256 other = supplyBefore - reserveSharesBefore;
        uint256 target = _expectedTarget(ENTRY_PRINCIPAL, other, assetsBefore);

        // The preview of the hook, computed on the same cached balances, agrees with the independent computation.
        IReserveVaultSettlementPreHook.SettlementPreview memory preview = _preview();
        assertEq(preview.totalAssets, assetsBefore, "preview assets");
        assertEq(preview.totalPrincipal, ENTRY_PRINCIPAL, "preview principal");
        assertEq(preview.otherShares, other, "preview other shares");
        assertEq(preview.shareScale, SHARE_SCALE, "preview share scale");
        assertEq(preview.currentShares[0], reserveSharesBefore, "preview current shares");
        assertEq(preview.targetShares[0], target, "preview target shares");
        assertFalse(preview.insolvent);
        assertFalse(preview.limitReached);

        // Dispatcher: idle and queued tokens are zero, so its attested balance is the value of its member vault shares.
        uint256 held = IERC20(MEMBER_VAULT).balanceOf(DISPATCHER);
        uint256 accountedBefore = CcipCrosschainDispatcher(payable(DISPATCHER)).accountedBalance();
        assertEq(
            accountedBefore,
            Math.mulDiv(held, assetsBefore + 1, supplyBefore + SHARE_SCALE),
            "accounted balance before the settlement"
        );

        // The refresh of market 55 returns the cached value, so the brief's literal holds as well.
        _prepareDust(DUST);
        vm.expectEmit(false, false, false, true, MEMBER_VAULT);
        emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
            address(wrapper),
            RESERVE_VAULT,
            ENTRY_PRINCIPAL,
            reserveSharesBefore,
            target,
            assetsBefore,
            false
        );
        _depositPrepared(DUST);

        assertEq(target, ENTRY_TARGET_SHARES, "157,165,586 become 138,077,767 shares");
        assertEq(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), target, "C holds the target shares");

        uint256 supplyAfter = IERC20(MEMBER_VAULT).totalSupply();
        uint256 assetsAfter = IERC4626(MEMBER_VAULT).totalAssets();
        assertEq(assetsAfter, assetsBefore + DUST, "only the dust deposit changed the total assets");

        // C is priced by its principal: its shares are worth what it has lent, never less.
        uint256 reserveValue = Math.mulDiv(target, assetsAfter + 1, supplyAfter + SHARE_SCALE);
        assertGe(reserveValue, ENTRY_PRINCIPAL, "C is worth at least its principal");
        assertLe(reserveValue, ENTRY_PRINCIPAL + 1, "and at most one unit more");

        // Dispatcher after the settlement: the 19 million shares C no longer holds are no longer diluting its value.
        uint256 accountedAfter = CcipCrosschainDispatcher(payable(DISPATCHER)).accountedBalance();
        assertEq(
            accountedAfter,
            Math.mulDiv(held, assetsAfter + 1, supplyAfter + SHARE_SCALE),
            "accounted balance after the settlement"
        );
        assertGt(accountedAfter, accountedBefore, "the settlement raises the dispatcher valuation");
    }

    /// @dev A loss on market 55 makes C hold more shares than before; the extra shares are minted through the base
    ///      of the live clone.
    function testSettlementMintsSharesToCAfterALoss() public {
        _wire();
        _depositDust(DUST);

        uint256 reserveSharesBefore = IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT);
        uint256 cachedMarket = PlasmaVault(MEMBER_VAULT).totalAssetsInMarket(HYPERCORE_MARKET);
        uint256 lossAmount = cachedMarket / 20;
        _setPerpEquity(cachedMarket - lossAmount);

        uint256 assetsAfterLoss = IERC4626(MEMBER_VAULT).totalAssets() - lossAmount;
        uint256 other = IERC20(MEMBER_VAULT).totalSupply() - reserveSharesBefore;
        uint256 target = _expectedTarget(ENTRY_PRINCIPAL, other, assetsAfterLoss);
        assertGt(target, reserveSharesBefore, "a loss needs more shares of C");
        uint256 userSharesBefore = _userShares();

        _prepareDust(DUST);
        vm.expectEmit(false, false, false, true, MEMBER_VAULT);
        emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
            address(wrapper),
            RESERVE_VAULT,
            ENTRY_PRINCIPAL,
            reserveSharesBefore,
            target,
            assetsAfterLoss,
            false
        );
        _depositPrepared(DUST);

        assertEq(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), target, "C holds the minted target");
        assertEq(
            IERC20(MEMBER_VAULT).totalSupply(),
            other + target + (_userShares() - userSharesBefore),
            "supply moved by the mint and the new deposit only"
        );
    }

    // ---------------------------------------------------------------------
    // Old fuse with the wrapper, fuse swap, exits
    // ---------------------------------------------------------------------

    /// @dev Migration window at the pinned state: the live fuse with the wrapper wired. Both the partial and the
    ///      full exit go through, because the withdraw burns exactly the settled shares of C, so the live fuse has
    ///      no surplus shares left to redeem.
    function testOldFuseWithWrapperPartialAndFullExit() public {
        _wire();
        _provideIdle(IDLE);
        uint256 reserveUsdc = IERC20(USDC).balanceOf(RESERVE_VAULT);
        uint256 snapshot = vm.snapshotState();

        uint256 partial_ = ENTRY_PRINCIPAL / 2;
        PlasmaVault(RESERVE_VAULT).execute(_exitActions(OLD_SUPPLY_FUSE, partial_));
        assertEq(_principal(), ENTRY_PRINCIPAL - partial_, "partial exit lowers the principal");
        assertEq(IERC20(USDC).balanceOf(RESERVE_VAULT), reserveUsdc + partial_, "C received the assets");
        assertGt(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), 0, "C keeps shares for the rest");

        vm.revertToState(snapshot);

        PlasmaVault(RESERVE_VAULT).execute(_exitActions(OLD_SUPPLY_FUSE, ENTRY_PRINCIPAL));
        assertEq(_principal(), 0, "full exit clears the principal");
        assertEq(IERC20(USDC).balanceOf(RESERVE_VAULT), reserveUsdc + ENTRY_PRINCIPAL, "C received the principal");
        assertEq(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), 0, "no surplus shares are left");
    }

    /// @dev The settlement mint above a binding cap on the live base. The cap is set to the current supply, so the
    ///      vault is full; a loss on market 55 then makes C hold more shares, and the settlement that a small
    ///      withdraw triggers mints them above the cap. The cap check is on again after the call: a plain deposit is
    ///      refused because of the cap.
    function testSettlementMintPassesAboveABindingCapOnTheLiveClone() public {
        _wire();
        _provideIdle(IDLE);
        _grant(memberManager, Roles.ATOMIST_ROLE, address(this));

        // The first settlement is done by a dust deposit. The holder is the crosschain dispatcher, which has held its
        // shares for long; a fresh depositor would be locked by the redemption delay and the suite does not warp.
        _grant(memberManager, Roles.WHITELIST_ROLE, DISPATCHER);
        _depositDust(DUST);
        uint256 holderShares = IERC20(MEMBER_VAULT).balanceOf(DISPATCHER);
        assertGt(holderShares, 0, "the holder has shares");

        uint256 supplyBefore = IERC20(MEMBER_VAULT).totalSupply();
        PlasmaVaultGovernance(MEMBER_VAULT).setTotalSupplyCap(supplyBefore);
        assertEq(PlasmaVaultGovernance(MEMBER_VAULT).getTotalSupplyCap(), supplyBefore, "cap equals the supply");
        assertEq(uint256(vm.load(MEMBER_VAULT, SUPPLY_CAP_FLAG_SLOT)), 0, "cap check on before");
        assertEq(IERC4626(MEMBER_VAULT).maxDeposit(USER), 0, "the vault is full");

        // The cap really binds: a plain deposit is refused.
        _prepareDust(DUST);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxDeposit.selector, USER, DUST, 0));
        vm.prank(USER);
        IERC4626(MEMBER_VAULT).deposit(DUST, USER);

        // A loss of 5 percent of market 55: C needs more shares.
        uint256 reserveSharesBefore = IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT);
        uint256 cachedMarket = PlasmaVault(MEMBER_VAULT).totalAssetsInMarket(HYPERCORE_MARKET);
        uint256 lossAmount = cachedMarket / 20;
        _setPerpEquity(cachedMarket - lossAmount);
        uint256 assetsAfterLoss = IERC4626(MEMBER_VAULT).totalAssets() - lossAmount;
        uint256 other = supplyBefore - reserveSharesBefore;
        uint256 target = _expectedTarget(ENTRY_PRINCIPAL, other, assetsAfterLoss);
        uint256 minted = target - reserveSharesBefore;
        assertGt(minted, 0, "a loss needs more shares of C");

        // A small withdraw by the holder: the hook mints the shortfall to C although the supply is at the cap.
        uint256 withdrawAmount = 1_000;
        vm.prank(DISPATCHER);
        uint256 burned = IERC4626(MEMBER_VAULT).withdraw(withdrawAmount, DISPATCHER, DISPATCHER);

        assertEq(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), target, "C holds the target shares");
        assertEq(
            IERC20(MEMBER_VAULT).totalSupply(),
            supplyBefore + minted - burned,
            "supply moved by the settlement mint and the burn of the withdraw"
        );
        assertGt(
            IERC20(MEMBER_VAULT).totalSupply(),
            PlasmaVaultGovernance(MEMBER_VAULT).getTotalSupplyCap(),
            "the supply is above the cap"
        );
        assertEq(IERC20(MEMBER_VAULT).balanceOf(DISPATCHER), holderShares - burned, "the holder's shares were burned");
        assertEq(IERC20(USDC).balanceOf(DISPATCHER), withdrawAmount, "the holder received the assets");

        // The cap check is on again.
        assertEq(uint256(vm.load(MEMBER_VAULT, SUPPLY_CAP_FLAG_SLOT)), 0, "cap check on after the settlement");
        _prepareDust(DUST);
        vm.expectRevert(abi.encodeWithSelector(ERC4626.ERC4626ExceededMaxDeposit.selector, USER, DUST, 0));
        vm.prank(USER);
        IERC4626(MEMBER_VAULT).deposit(DUST, USER);
    }

    /// @dev The migration window in a Core loss: the live fuse with the wrapper wired. The live fuse takes its boost
    ///      path before the settlement of the wrapper has run; both exits still pass, C receives the amount, and the
    ///      full exit leaves C without shares.
    function testOldFuseWithWrapperExitsInACoreLossOf10Percent() public {
        _oldFuseExitsInACoreLoss(10);
    }

    function testOldFuseWithWrapperExitsInACoreLossOf36Percent() public {
        _oldFuseExitsInACoreLoss(36);
    }

    function _oldFuseExitsInACoreLoss(uint256 lossPercent_) private {
        _wire();
        _provideIdle(IDLE);
        uint256 cachedMarket = PlasmaVault(MEMBER_VAULT).totalAssetsInMarket(HYPERCORE_MARKET);
        _setPerpEquity(cachedMarket - Math.mulDiv(cachedMarket, lossPercent_, 100));

        uint256 reserveUsdc = IERC20(USDC).balanceOf(RESERVE_VAULT);
        uint256 snapshot = vm.snapshotState();

        uint256 partial_ = ENTRY_PRINCIPAL / 2;
        PlasmaVault(RESERVE_VAULT).execute(_exitActions(OLD_SUPPLY_FUSE, partial_));
        assertEq(_principal(), ENTRY_PRINCIPAL - partial_, "partial exit lowers the principal");
        assertEq(IERC20(USDC).balanceOf(RESERVE_VAULT), reserveUsdc + partial_, "C received the partial amount");
        assertGt(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), 0, "C keeps shares for the rest");

        vm.revertToState(snapshot);

        PlasmaVault(RESERVE_VAULT).execute(_exitActions(OLD_SUPPLY_FUSE, ENTRY_PRINCIPAL));
        assertEq(_principal(), 0, "full exit clears the principal");
        assertEq(IERC20(USDC).balanceOf(RESERVE_VAULT), reserveUsdc + ENTRY_PRINCIPAL, "C received the principal");
        assertEq(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), 0, "no shares are left after the full exit");
    }

    function testFuseSwapEnterRefusedWithoutWrapperAndAcceptedWithIt() public {
        _swapFuse();
        assertTrue(PlasmaVaultGovernance(RESERVE_VAULT).isFuseSupported(address(newFuse)), "new fuse added");
        assertFalse(PlasmaVaultGovernance(RESERVE_VAULT).isFuseSupported(OLD_SUPPLY_FUSE), "old fuse removed");

        // The member vault still has the live hook only: no deposit into it.
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultHookWiringLib.ReserveVaultSettlementPreHookNotWired.selector,
                MEMBER_VAULT,
                PlasmaVault.deposit.selector,
                LIVE_HOOK
            )
        );
        PlasmaVault(RESERVE_VAULT).execute(_enterActions(ENTER_AMOUNT));
        assertEq(_principalOf(address(newFuse)), ENTRY_PRINCIPAL, "principal unchanged by the refused enter");

        _wire();

        uint256 reserveSharesBefore = IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT);
        uint256 assets = IERC4626(MEMBER_VAULT).totalAssets();
        uint256 other = IERC20(MEMBER_VAULT).totalSupply() - reserveSharesBefore;
        uint256 settledShares = _expectedTarget(ENTRY_PRINCIPAL, other, assets);
        uint256 mintedByDeposit = Math.mulDiv(ENTER_AMOUNT, other + settledShares + SHARE_SCALE, assets + 1);

        vm.expectEmit(false, false, false, true, RESERVE_VAULT);
        emit ReserveVaultSupplyFuse.ReserveVaultSupplyFuseEnter(
            address(newFuse),
            MEMBER_VAULT,
            USDC,
            ENTER_AMOUNT,
            mintedByDeposit,
            ENTRY_PRINCIPAL + ENTER_AMOUNT
        );
        PlasmaVault(RESERVE_VAULT).execute(_enterActions(ENTER_AMOUNT));

        assertEq(_principalOf(address(newFuse)), ENTRY_PRINCIPAL + ENTER_AMOUNT, "enter raised the principal");
        assertEq(
            IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT),
            settledShares + mintedByDeposit,
            "settled shares plus the shares of the deposit"
        );
    }

    function testRemovingMarket62BalanceFuseAndRefreshRole() public {
        address boostBalanceFuse = _settlementBalanceFuse();
        assertTrue(boostBalanceFuse != address(0), "the live vault has a balance fuse on market 62");
        assertTrue(
            PlasmaVaultGovernance(MEMBER_VAULT).isBalanceFuseSupported(SETTLEMENT_MARKET, boostBalanceFuse),
            "balance fuse supported before"
        );
        assertTrue(_hasRole(memberManager, Roles.UPDATE_MARKETS_BALANCES_ROLE, RESERVE_VAULT), "refresh role of C");
        assertTrue(_contains(PlasmaVaultGovernance(MEMBER_VAULT).getActiveMarketsInBalanceFuses(), SETTLEMENT_MARKET));
        uint256 assetsBefore = IERC4626(MEMBER_VAULT).totalAssets();

        _removeSettlementMarketBalanceFuseAndRefreshRole();

        assertFalse(
            PlasmaVaultGovernance(MEMBER_VAULT).isBalanceFuseSupported(SETTLEMENT_MARKET, boostBalanceFuse),
            "balance fuse removed"
        );
        assertFalse(_contains(PlasmaVaultGovernance(MEMBER_VAULT).getActiveMarketsInBalanceFuses(), SETTLEMENT_MARKET));
        assertFalse(_hasRole(memberManager, Roles.UPDATE_MARKETS_BALANCES_ROLE, RESERVE_VAULT), "refresh role gone");
        assertEq(IERC4626(MEMBER_VAULT).totalAssets(), assetsBefore, "market 62 carried no value");

        // The market still lists C, so the wrapper settles as before.
        _wire();
        uint256 other = IERC20(MEMBER_VAULT).totalSupply() - IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT);
        _depositDust(DUST);
        assertEq(
            IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT),
            _expectedTarget(ENTRY_PRINCIPAL, other, assetsBefore),
            "settlement runs without the balance fuse and the role"
        );
    }

    /// @dev Final configuration: wrapper wired, new fuse in C, market 62 balance fuse and refresh role removed, idle
    ///      funds in the member vault. The full exit is a plain `withdraw` of the whole principal.
    function testFullExitWithNewFuse() public {
        _swapFuse();
        _removeSettlementMarketBalanceFuseAndRefreshRole();
        _wire();
        _provideIdle(IDLE);

        uint256 reserveUsdc = IERC20(USDC).balanceOf(RESERVE_VAULT);
        uint256 reserveSharesBefore = IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT);
        uint256 assets = IERC4626(MEMBER_VAULT).totalAssets();
        assertEq(assets, ENTRY_ASSETS + IDLE, "cached markets plus the idle funds");
        uint256 other = IERC20(MEMBER_VAULT).totalSupply() - reserveSharesBefore;
        uint256 target = _expectedTarget(ENTRY_PRINCIPAL, other, assets);

        vm.expectEmit(false, false, false, true, MEMBER_VAULT);
        emit IReserveVaultSettlementPreHook.ReserveVaultSettlementPreHookSettled(
            address(wrapper),
            RESERVE_VAULT,
            ENTRY_PRINCIPAL,
            reserveSharesBefore,
            target,
            assets,
            false
        );
        vm.expectEmit(false, false, false, true, RESERVE_VAULT);
        emit ReserveVaultSupplyFuse.ReserveVaultSupplyFuseExit(
            address(newFuse),
            MEMBER_VAULT,
            USDC,
            ENTRY_PRINCIPAL,
            target,
            0
        );
        PlasmaVault(RESERVE_VAULT).execute(_exitActions(address(newFuse), ENTRY_PRINCIPAL));

        assertEq(_principalOf(address(newFuse)), 0, "principal cleared");
        assertEq(IERC20(USDC).balanceOf(RESERVE_VAULT), reserveUsdc + ENTRY_PRINCIPAL, "C received the principal");
        assertEq(IERC20(USDC).balanceOf(MEMBER_VAULT), IDLE - ENTRY_PRINCIPAL, "idle funds paid the exit");
        assertEq(IERC20(MEMBER_VAULT).balanceOf(RESERVE_VAULT), 0, "C holds no shares after the full exit");
        assertEq(IERC20(MEMBER_VAULT).totalSupply(), other, "only the other holders' shares are left");
    }

    // ---------------------------------------------------------------------
    // Gas
    // ---------------------------------------------------------------------

    /// @dev Each test measures the same call on the same state twice: first with the live hook alone, then, after a
    ///      state revert, with the wrapper over it. The state revert leaves the warm and cold access pattern as it
    ///      was, so the difference is the overhead of the wrapper. The overhead is pinned by a ceiling, not an equality.

    function testGasOverheadOfTheFirstSettlementOnADeposit() public {
        uint256 snapshot = vm.snapshotState();
        uint256 without = _measureDust();
        vm.revertToState(snapshot);

        _wire();
        uint256 with_ = _measureDust();

        emit log_named_uint("deposit without wrapper", without);
        emit log_named_uint("deposit with wrapper, first settlement", with_);
        assertGt(with_, without, "the wrapper costs gas");
        assertLe(with_ - without, FIRST_SETTLEMENT_OVERHEAD_CEILING, "overhead of the first settlement");
        assertLt(with_, SMALL_BLOCK_GAS, "within the small block");
    }

    function testGasOverheadOfASettledDeposit() public {
        _depositDust(DUST);
        uint256 snapshot = vm.snapshotState();
        uint256 without = _measureDust();
        vm.revertToState(snapshot);

        // Same state, but the wrapper is wired only now: the next deposit settles for the first time and the one
        // after it finds the shares in place.
        _wire();
        _depositDust(DUST);
        uint256 with_ = _measureDust();

        emit log_named_uint("second deposit without wrapper", without);
        emit log_named_uint("second deposit with wrapper", with_);
        assertGt(with_, without, "the wrapper costs gas");
        assertLe(with_ - without, SETTLED_DEPOSIT_OVERHEAD_CEILING, "overhead on shares already in place");
        assertLt(with_, SMALL_BLOCK_GAS, "within the small block");
    }

    function testGasOverheadOfAPartialExit() public {
        _swapFuse();
        _provideIdle(IDLE);
        uint256 snapshot = vm.snapshotState();
        uint256 without = _measureExit(ENTRY_PRINCIPAL / 2);
        vm.revertToState(snapshot);

        _wire();
        uint256 with_ = _measureExit(ENTRY_PRINCIPAL / 2);

        emit log_named_uint("partial exit without wrapper", without);
        emit log_named_uint("partial exit with wrapper", with_);
        assertGt(with_, without, "the wrapper costs gas");
        assertLe(with_ - without, EXIT_OVERHEAD_CEILING, "overhead on an exit");
        assertLt(with_, SMALL_BLOCK_GAS, "within the small block");
    }

    function testGasOverheadOfAFullExit() public {
        _swapFuse();
        _provideIdle(IDLE);
        uint256 snapshot = vm.snapshotState();
        uint256 without = _measureExit(ENTRY_PRINCIPAL);
        vm.revertToState(snapshot);

        _wire();
        uint256 with_ = _measureExit(ENTRY_PRINCIPAL);

        emit log_named_uint("full exit without wrapper", without);
        emit log_named_uint("full exit with wrapper", with_);
        assertGt(with_, without, "the wrapper costs gas");
        assertLe(with_ - without, EXIT_OVERHEAD_CEILING, "overhead on a full exit");
        assertLt(with_, SMALL_BLOCK_GAS, "within the small block");
    }

    // ---------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------

    function _selectors() private pure returns (bytes4[6] memory selectors) {
        selectors[0] = PlasmaVault.deposit.selector;
        selectors[1] = PlasmaVault.depositWithPermit.selector;
        selectors[2] = PlasmaVault.mint.selector;
        selectors[3] = PlasmaVault.withdraw.selector;
        selectors[4] = PlasmaVault.redeem.selector;
        selectors[5] = PlasmaVault.redeemFromRequest.selector;
    }

    /// @dev Sets the wrapper on the six share-priced selectors through the live vault's own setter.
    function _wire() private {
        bytes4[6] memory fixedSelectors = _selectors();
        bytes4[] memory selectors = new bytes4[](6);
        address[] memory implementations = new address[](6);
        bytes32[][] memory substrates = new bytes32[][](6);
        for (uint256 i; i < 6; ++i) {
            selectors[i] = fixedSelectors[i];
            implementations[i] = address(wrapper);
            substrates[i] = new bytes32[](0);
        }
        PlasmaVaultGovernance(MEMBER_VAULT).setPreHookImplementations(selectors, implementations, substrates);
    }

    /// @dev Adds the new supply fuse to C and removes the live one.
    function _swapFuse() private {
        address[] memory toAdd = new address[](1);
        toAdd[0] = address(newFuse);
        PlasmaVaultGovernance(RESERVE_VAULT).addFuses(toAdd);
        address[] memory toRemove = new address[](1);
        toRemove[0] = OLD_SUPPLY_FUSE;
        PlasmaVaultGovernance(RESERVE_VAULT).removeFuses(toRemove);
    }

    function _removeSettlementMarketBalanceFuseAndRefreshRole() private {
        PlasmaVaultGovernance(MEMBER_VAULT).removeBalanceFuse(SETTLEMENT_MARKET, _settlementBalanceFuse());
        _revoke(memberManager, Roles.UPDATE_MARKETS_BALANCES_ROLE, RESERVE_VAULT);
    }

    function _settlementBalanceFuse() private view returns (address) {
        return
            address(
                uint160(uint256(vm.load(MEMBER_VAULT, keccak256(abi.encode(SETTLEMENT_MARKET, BALANCE_FUSES_SLOT)))))
            );
    }

    function _exitActions(address fuse_, uint256 amount_) private pure returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(
            fuse_,
            abi.encodeCall(ReserveVaultSupplyFuse.exit, (ReserveVaultSupplyFuseExitData(MEMBER_VAULT, amount_)))
        );
    }

    function _enterActions(uint256 amount_) private view returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction(
            address(newFuse),
            abi.encodeCall(ReserveVaultSupplyFuse.enter, (ReserveVaultSupplyFuseEnterData(MEMBER_VAULT, amount_)))
        );
    }

    /// @dev Principal recorded by C for the member vault, read in C's context through the code of `fuse_`.
    function _principalOf(address fuse_) private view returns (uint256) {
        return
            abi.decode(
                UniversalReader(RESERVE_VAULT)
                    .read(fuse_, abi.encodeCall(ReserveVaultSupplyFuse.getPrincipal, (MEMBER_VAULT)))
                    .data,
                (uint256)
            );
    }

    function _principal() private view returns (uint256) {
        return _principalOf(OLD_SUPPLY_FUSE);
    }

    function _preview() private view returns (IReserveVaultSettlementPreHook.SettlementPreview memory) {
        return
            abi.decode(
                UniversalReader(MEMBER_VAULT)
                    .read(address(wrapper), abi.encodeCall(IReserveVaultSettlementPreHook.previewSettlement, ()))
                    .data,
                (IReserveVaultSettlementPreHook.SettlementPreview)
            );
    }

    /// @dev Independent computation of the settlement of one solvent reserve vault with other holders:
    ///      T = ceil((O + k + 1) * (G + 1) / (G + 1 - P)), target = ceil(P * T / (G + 1)).
    function _expectedTarget(
        uint256 principal_,
        uint256 otherShares_,
        uint256 totalAssets_
    ) private pure returns (uint256) {
        uint256 assetsPlusOne = totalAssets_ + 1;
        uint256 total = Math.mulDiv(
            otherShares_ + SHARE_SCALE + 1,
            assetsPlusOne,
            assetsPlusOne - principal_,
            Math.Rounding.Ceil
        );
        return Math.mulDiv(principal_, total, assetsPlusOne, Math.Rounding.Ceil);
    }

    function _provideIdle(uint256 amount_) private {
        deal(USDC, MEMBER_VAULT, amount_);
    }

    function _depositDust(uint256 amount_) private {
        _prepareDust(amount_);
        _depositPrepared(amount_);
    }

    /// @dev Funds and approves the depositor, so that an `expectEmit` can sit right before the deposit itself.
    function _prepareDust(uint256 amount_) private {
        deal(USDC, USER, amount_);
        vm.prank(USER);
        IERC20(USDC).approve(MEMBER_VAULT, amount_);
    }

    function _depositPrepared(uint256 amount_) private {
        vm.prank(USER);
        IERC4626(MEMBER_VAULT).deposit(amount_, USER);
    }

    function _measureDust() private returns (uint256 gasUsed) {
        deal(USDC, USER, DUST);
        vm.startPrank(USER);
        IERC20(USDC).approve(MEMBER_VAULT, DUST);
        uint256 gasBefore = gasleft();
        IERC4626(MEMBER_VAULT).deposit(DUST, USER);
        gasUsed = gasBefore - gasleft();
        vm.stopPrank();
    }

    function _measureExit(uint256 amount_) private returns (uint256 gasUsed) {
        FuseAction[] memory actions = _exitActions(address(newFuse), amount_);
        uint256 gasBefore = gasleft();
        PlasmaVault(RESERVE_VAULT).execute(actions);
        gasUsed = gasBefore - gasleft();
    }

    function _userShares() private view returns (uint256) {
        return IERC20(MEMBER_VAULT).balanceOf(USER);
    }

    /// @dev Sets the equity of the vault on the NVDA perp dex, which is what the market 55 refresh values.
    function _setPerpEquity(uint256 equity_) private {
        core.setAccountMarginSummary(
            XYZ_PERP_DEX,
            MEMBER_VAULT,
            HyperCoreMockState.AccountMarginSummary({
                accountValue: int64(uint64(equity_)),
                marginUsed: 0,
                ntlPos: 0,
                rawUsd: 0
            })
        );
    }

    function _contains(uint256[] memory list_, uint256 value_) private pure returns (bool) {
        for (uint256 i; i < list_.length; ++i) {
            if (list_[i] == value_) return true;
        }
        return false;
    }

    function _hasRole(IAccessManager manager_, uint64 role_, address account_) private view returns (bool isMember) {
        (isMember, ) = manager_.hasRole(role_, account_);
    }

    function _revoke(IAccessManager manager_, uint64 role_, address account_) private {
        bytes32 roleSlot = keccak256(abi.encode(uint256(role_), uint256(1)));
        vm.store(address(manager_), keccak256(abi.encode(account_, roleSlot)), bytes32(0));
        assertFalse(_hasRole(manager_, role_, account_), "role cleared");
    }

    // ---------------------------------------------------------------------
    // Setup helpers
    // ---------------------------------------------------------------------

    function _etchSimulator() private {
        core = HyperCoreTestHelper.etchPrecompiles(vm);
        // Later than the last order block the live vault has recorded, so no order is in flight.
        core.setL1BlockNumber(SIMULATED_L1_BLOCK);
        core.setCoreUserExists(MEMBER_VAULT, true);
        // The NVDA perp of the vault's market 55 (read index = dex * 10000 + 2); the vault holds no position in it.
        core.setPerpAssetInfo(
            NVDA_READ_INDEX,
            HyperCoreMockState.PerpAssetInfo({
                coin: "xyz:NVDA",
                marginTableId: 1,
                szDecimals: 3,
                maxLeverage: 10,
                onlyIsolated: false
            })
        );
        // The refresh values the vault at its cached market value: the whole equity sits on the NVDA perp dex.
        _setPerpEquity(PlasmaVault(MEMBER_VAULT).totalAssetsInMarket(HYPERCORE_MARKET));
    }

    /// @dev Writes the role membership of `account_` (active since timestamp 1, no execution delay) into the access
    ///      manager, then checks it through the manager's own view.
    function _grant(IAccessManager manager_, uint64 role_, address account_) private {
        bytes32 roleSlot = keccak256(abi.encode(uint256(role_), uint256(1)));
        vm.store(address(manager_), keccak256(abi.encode(account_, roleSlot)), bytes32(uint256(1)));
        (bool isMember, uint32 delay) = manager_.hasRole(role_, account_);
        assertTrue(isMember, "role written");
        assertEq(delay, 0, "no execution delay");
    }
}

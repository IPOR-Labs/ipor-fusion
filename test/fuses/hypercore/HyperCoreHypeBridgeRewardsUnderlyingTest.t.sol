// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {HyperCoreHypeBridgeFlowTestBase} from "./HyperCoreHypeBridgeFlowTestBase.sol";
import {FusionFactoryLogicLib} from "../../../contracts/factory/lib/FusionFactoryLogicLib.sol";
import {IHyperCoreHypeBridgeAdapter} from "../../../contracts/interfaces/IHyperCoreHypeBridgeAdapter.sol";
import {Roles} from "../../../contracts/libraries/Roles.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {ContextManager} from "../../../contracts/managers/context/ContextManager.sol";
import {PriceOracleMiddlewareManager} from "../../../contracts/managers/price/PriceOracleMiddlewareManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {HyperCoreSpotSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSpotSubstrateLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {CoreSimulatorLib} from "./simulation/CoreSimulatorLib.sol";

/// @title HyperCoreHypeBridgeRewardsUnderlyingTest
/// @notice The HYPE bridge on a factory vault whose underlying token is WHYPE and that has a rewards manager, against
///         the offline HyperCore simulator. On such a vault the bridged token is the vault's underlying, so a record
///         that watched the WHYPE balance of the vault could be bound to the rewards manager and moved by the manager's
///         pushes and by donations. The record of the bridge watches the delivery counter of the vault's adapter
///         instead (the adapter is never the underlying token), so it is never bound to the manager.
/// @dev The fixture first builds the USDC vault of the flow base (simulator, fuses, hooks, price feed, adapter code),
///      then clones a second vault from the same factory with WHYPE as the underlying token and repoints every
///      field of the base to it. Differences from the base vault, on purpose:
///      - WHYPE is the underlying token, so the vault balance of WHYPE is counted once by the vault itself: WHYPE is
///        not granted in the ERC20 balance market and there is no dependency of market 55 on it;
///      - the vault has the rewards manager the factory creates (`_rewards`), funded with fully vested WHYPE.
///      Independent expectations are built from balances only (`_expectedNavWhype`), never from a stored or
///      reported value.
contract HyperCoreHypeBridgeRewardsUnderlyingTest is HyperCoreHypeBridgeFlowTestBase {
    /// @dev HYPE on the HyperCore account of the vault at the start, in HyperCore units (100 HYPE).
    uint64 internal constant CORE_HYPE_WEI = 100e8;
    /// @dev Bridged amount, in HyperCore units (10 HYPE), and the same amount in wei of WHYPE.
    uint64 internal constant ROUTE_CORE_WEI = 10e8;
    uint256 internal constant ROUTE_EVM_WEI = 10e18;
    /// @dev WHYPE deposited by the user, WHYPE held by the rewards manager (fully vested) and the WHYPE donation.
    uint256 internal constant USER_DEPOSIT = 1_000e18;
    uint256 internal constant REWARDS = 50e18;
    uint256 internal constant DONATION = 25e18;
    uint256 internal constant VESTING_SECONDS = 1_000;
    /// @dev Transfer timeout above the rescue delay (30 days), so a rescue can run before the timeout.
    uint240 internal constant LONG_TIMEOUT = 30 days;
    /// @dev `PendingAction` slot offsets (see the layout of `HyperCorePendingLib.PendingAction`): 6 = effect kind,
    ///      token index and effect asset, 7 = `timeoutAt`, 8 = `expectedBalance`, 9 = `lastOrderL1Block` (low 8
    ///      bytes) followed by the rewards manager and its anchor, 10 and 11 = the two sums, 12 = the counter snapshot.
    uint256 internal constant SLOT_EFFECT = 6;
    uint256 internal constant SLOT_TIMEOUT_AT = 7;
    uint256 internal constant SLOT_EXPECTED_BALANCE = 8;
    uint256 internal constant SLOT_ORDER_AND_MANAGER = 9;
    uint256 internal constant SLOT_RAW_SUM = 10;
    uint256 internal constant SLOT_VESTED_SUM = 11;
    uint256 internal constant SLOT_COUNTER = 12;

    address internal _keeper = makeAddr("REWARDS_KEEPER");
    address internal _donor = makeAddr("DONOR");

    RewardsClaimManager internal _rewards;

    function setUp() public override {
        super.setUp();
        _repointToWhypeVault();
    }

    // ------------------------------------------------------------------
    // exit on a vault with WHYPE as underlying and a rewards manager
    // ------------------------------------------------------------------

    /// @dev The record of an exit is not bound to the rewards manager. A push of vested WHYPE larger than the amount
    ///      in transit and a WHYPE donation larger than that amount, inside the window and after the native HYPE
    ///      reached the adapter, leave it open; the payout of the adapter settles it.
    function testExitSettlesAfterTheAdapterPayoutDespiteTheRewardsManagerPushAndDonation() public {
        _fundRewards();
        _giveWhypeVaultCoreHype(CORE_HYPE_WEI);
        uint256 navStart = _vault.totalAssets();
        assertEq(navStart, _expectedNavWhype(), "start: the NAV equals the balances, WHYPE counted once");

        _exitBridge(ROUTE_CORE_WEI);
        assertTrue(_isPending(), "the exit opens a record");
        _assertRecordWatchesTheAdapter();
        _assertBindingEmpty("right after the exit");
        assertEq(
            _vault.totalAssets(),
            navStart - ROUTE_EVM_WEI,
            "in the window the amount in transit is counted zero times"
        );

        CoreSimulatorLib.nextBlock();
        assertEq(
            uint8(_finalizeAdapter()),
            uint8(IHyperCoreHypeBridgeAdapter.Step.BridgeOut),
            "the first operator call bridges out"
        );
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterNativeWei(), ROUTE_EVM_WEI, "the native HYPE reached the adapter");
        assertEq(_deliveredWei(), 0, "nothing is delivered to the vault yet");
        _passWindow();

        // the manager pushes its vested WHYPE into the vault: more than the amount in transit, no value moves
        uint256 vested = _rewards.balanceOf();
        assertGe(vested, ROUTE_EVM_WEI, "the vested WHYPE alone is larger than the amount in transit");
        uint256 vaultWhypeBefore = _vaultWhypeWei();
        uint256 navBeforePush = _vault.totalAssets();
        _rewards.transferVestedTokensToVault();
        assertEq(_vaultWhypeWei(), vaultWhypeBefore + vested, "the push moved the vested WHYPE into the vault");
        assertEq(_vault.totalAssets(), navBeforePush, "the push is neutral for the NAV");
        assertTrue(_isPending(), "a manager push does not settle the record");
        _expectRefreshRefused();

        // a donation of WHYPE to the vault, also larger than the amount in transit
        _mintWhype(_donor, DONATION);
        vm.prank(_donor);
        _whype.transfer(address(_vault), DONATION);
        assertGe(DONATION, ROUTE_EVM_WEI, "the donation alone is larger than the amount in transit");
        assertTrue(_isPending(), "a WHYPE donation does not settle the record");
        _expectRefreshRefused();
        _assertBindingEmpty("after the push and the donation");
        assertEq(_deliveredWei(), 0, "neither of them is a delivery of the adapter");

        // the payout of the adapter is the delivery that settles the record
        _finalizeAdapter();
        assertEq(_deliveredWei(), ROUTE_EVM_WEI, "the adapter counted its payout");
        assertTrue(_isPending(), "the record closes at the next refresh");
        _expectRefreshSettles();
        assertEq(_vault.totalAssets(), _expectedNavWhype(), "after the settlement: the NAV equals the balances");
        assertEq(_vault.totalAssets(), navStart + DONATION, "the exit changed no value, the donation is the gain");
        assertEq(_hypeWei(), CORE_HYPE_WEI - ROUTE_CORE_WEI, "the vault was debited the amount on Core");
    }

    /// @dev The record settles after the payout also when nobody touched the manager or the vault balance: the
    ///      binding fields are zero and the delivery counter is the only thing that moved.
    function testExitSettlesAfterTheAdapterPayoutWithoutAnyOtherInflow() public {
        _fundRewards();
        _giveWhypeVaultCoreHype(CORE_HYPE_WEI);
        uint256 navStart = _vault.totalAssets();

        _exitBridge(ROUTE_CORE_WEI);
        _assertBindingEmpty("right after the exit");
        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        CoreSimulatorLib.nextBlock();
        _passWindow();
        _expectRefreshRefused();

        _finalizeAdapter();
        _expectRefreshSettles();
        assertEq(_vault.totalAssets(), navStart, "the NAV is whole after the settlement");
        assertEq(_vaultWhypeWei(), USER_DEPOSIT + ROUTE_EVM_WEI, "the vault received exactly the amount as WHYPE");
    }

    // ------------------------------------------------------------------
    // full rescue of WHYPE before the timeout
    // ------------------------------------------------------------------

    /// @dev The adapter holds the native HYPE of a stuck exit. The owner requests the rescue and executes it after
    ///      seven days, before the (raised) transfer timeout. The WHYPE arrives once, as the underlying token of the
    ///      vault; the record stays open (no delivery is counted), every flow stays refused and the timeout settles it.
    function testFullWhypeRescueBeforeTheTimeoutArrivesOnceAndTheTimeoutSettlesTheRecord() public {
        _grantTransferTimeout(LONG_TIMEOUT);
        _fundRewards();
        _giveWhypeVaultCoreHype(CORE_HYPE_WEI);
        uint256 navStart = _vault.totalAssets();

        _exitBridge(ROUTE_CORE_WEI);
        uint64 pendingUntil = _pendingUntil();
        uint64 timeoutAt = uint64(_slot(SLOT_TIMEOUT_AT));
        assertEq(timeoutAt, pendingUntil + LONG_TIMEOUT, "the record has the raised timeout");
        CoreSimulatorLib.nextBlock();
        _finalizeAdapter();
        CoreSimulatorLib.nextBlock();
        assertEq(_adapterNativeWei(), ROUTE_EVM_WEI, "the native HYPE of the exit sits on the adapter");
        assertEq(_vault.totalAssets(), navStart - ROUTE_EVM_WEI, "before the rescue the amount is counted zero times");

        _requestRescue();
        _warpRescueDelay();
        vm.roll(block.number + 1);
        assertLt(block.timestamp, timeoutAt, "the rescue runs before the timeout");

        uint256 vaultWhypeBefore = _vaultWhypeWei();
        _rescueToVault(address(_whype));
        assertEq(_vaultWhypeWei(), vaultWhypeBefore + ROUTE_EVM_WEI, "the whole amount arrived as WHYPE");
        assertEq(_adapterNativeWei(), 0, "no native HYPE is left on the adapter");
        assertEq(_adapterWhypeWei(), 0, "no WHYPE is left on the adapter");
        assertEq(_vault.totalAssets(), navStart, "the recovered WHYPE is in the NAV at once, counted once");
        assertEq(_vault.totalAssets(), _expectedNavWhype(), "the NAV equals the balances");

        // the rescue is not a delivery: the record stays open and nothing moves
        assertEq(_deliveredWei(), 0, "the rescue did not change the delivery counter");
        assertEq(_deliveredStored(), 0, "the stored counter is untouched");
        assertTrue(_isPending(), "the record stays open after the rescue");
        _assertBindingEmpty("after the rescue");
        _expectRefreshRefused();
        _assertFlowsRefused(pendingUntil);

        // one second before the timeout the record is still open
        vm.warp(timeoutAt - 1);
        vm.roll(block.number + 1);
        assertTrue(_isPending(), "still open one second before the timeout");
        _expectRefreshRefused();

        // at the timeout the record settles without a delivery, and the WHYPE is still counted once
        vm.warp(timeoutAt);
        vm.roll(block.number + 1);
        _refreshAndTotalAssets();
        assertFalse(_isPending(), "the timeout settles the record");
        assertEq(_deliveredWei(), 0, "no delivery was ever counted");
        assertEq(_vault.totalAssets(), navStart, "after the timeout the WHYPE is counted once");
        assertEq(_vault.totalAssets(), _expectedNavWhype(), "after the timeout the NAV equals the balances");
        assertEq(_vaultWhypeWei(), vaultWhypeBefore + ROUTE_EVM_WEI, "the vault balance of WHYPE did not change");
    }

    // ------------------------------------------------------------------
    // fixture
    // ------------------------------------------------------------------

    /// @dev Clones a second vault from the factory of the base with WHYPE as the underlying token and repoints every
    ///      field of the base to it. The fuses of the base are stateless and are added to the new vault.
    function _repointToWhypeVault() internal {
        FusionFactoryLogicLib.FusionInstance memory instance = _fusionFactory.clone(
            "HyperCore WHYPE Vault",
            "hcvWHYPE",
            address(_whype),
            0,
            _owner,
            0
        );
        _vault = PlasmaVault(instance.plasmaVault);
        _accessManager = IporFusionAccessManager(instance.accessManager);
        _priceManager = PriceOracleMiddlewareManager(instance.priceManager);
        _contextManager = ContextManager(instance.contextManager);

        _wireRoles();
        _configurePriceOracle();
        address[] memory assets = new address[](1);
        assets[0] = address(_whype);
        address[] memory sources = new address[](1);
        sources[0] = address(_markFeed);
        vm.prank(_atomist);
        _priceManager.setAssetsPriceSources(assets, sources);

        address[] memory fuses = new address[](2);
        fuses[0] = address(_bridgeFuse);
        fuses[1] = address(_createFuse);
        vm.startPrank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).addFuses(fuses);
        PlasmaVaultGovernance(address(_vault)).addBalanceFuse(MARKET_ID, address(_balanceFuse));
        vm.stopPrank();

        _grantMarket55Substrates();
        _installHooks();
        _installBridgeHooks();

        vm.startPrank(_atomist);
        _accessManager.grantRole(Roles.WHITELIST_ROLE, _user, 0);
        _accessManager.grantRole(Roles.UPDATE_REWARDS_BALANCE_ROLE, _keeper, 0);
        vm.stopPrank();

        _rewards = RewardsClaimManager(PlasmaVaultGovernance(address(_vault)).getRewardsClaimManagerAddress());
        assertTrue(address(_rewards) != address(0), "the factory vault has a rewards manager");
        assertEq(_vault.asset(), address(_whype), "WHYPE is the underlying token");

        _createAdapter();

        _mintWhype(_user, USER_DEPOSIT);
        vm.startPrank(_user);
        _whype.approve(address(_vault), USER_DEPOSIT);
        _vault.deposit(USER_DEPOSIT, _user);
        vm.stopPrank();
    }

    /// @dev The substrates of the base for market 55 (copy: the grant of the base also grants WHYPE in market 7, which
    ///      would count the underlying twice here). No grant in market 7 and no dependency of market 55 on it.
    function _grantMarket55Substrates() internal {
        bytes32[] memory substrates = new bytes32[](13);
        substrates[0] = HyperCoreSubstrateLib.encodeSpotToken(USDC_TOKEN, address(_usdc));
        substrates[1] = HyperCoreSubstrateLib.encodePerpMarket(HYPE_PERP, 1_000_000e6, false);
        substrates[2] = HyperCoreSubstrateLib.encodeDestination(HyperCoreLib.systemAddress(USDC_TOKEN));
        substrates[3] = HyperCoreSubstrateLib.encodeDestination(address(_vault));
        substrates[4] = HyperCoreSubstrateLib.encodeBuilder(_builder, 100);
        substrates[5] = HyperCoreSubstrateLib.encodeSendCap(USDC_TOKEN, type(uint128).max);
        substrates[6] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, 2);
        substrates[7] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.MaxUsdClassTransferUsd6,
            1_000_000e6
        );
        substrates[8] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.NavJumpFloorUsd6, 0);
        substrates[9] = HyperCoreSubstrateLib.encodeSpotToken(HYPE_TOKEN, address(_whype));
        substrates[10] = HyperCoreSpotSubstrateLib.encodeSpotMarket(
            SPOT_MARKET,
            MAX_NOTIONAL_USD6,
            BAND_BPS,
            SPOT_WINDOW
        );
        substrates[11] = HyperCoreSpotSubstrateLib.encodeSpotBalanceCap(HYPE_TOKEN, BALANCE_CAP_USD6);
        substrates[12] = HyperCoreSubstrateLib.encodeSendCap(HYPE_TOKEN, SEND_CAP_WEI);
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(MARKET_ID, substrates);
    }

    /// @dev Adds the transfer timeout to the grants of market 55 (the grant replaces the whole list).
    function _grantTransferTimeout(uint240 seconds_) internal {
        bytes32[] memory current = PlasmaVaultGovernance(address(_vault)).getMarketSubstrates(MARKET_ID);
        bytes32[] memory extended = new bytes32[](current.length + 1);
        for (uint256 i; i < current.length; ++i) {
            extended[i] = current[i];
        }
        extended[current.length] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.TransferTimeoutSeconds,
            seconds_
        );
        vm.prank(_fuseManager);
        PlasmaVaultGovernance(address(_vault)).grantMarketSubstrates(MARKET_ID, extended);
    }

    /// @dev Wraps native HYPE into WHYPE for `to_` (the token stays fully backed).
    function _mintWhype(address to_, uint256 amount_) internal {
        vm.deal(address(this), address(this).balance + amount_);
        _whype.deposit{value: amount_}();
        _whype.transfer(to_, amount_);
    }

    /// @dev Funds the rewards manager with `REWARDS` of fully vested WHYPE, so `balanceOf()` of the manager is the
    ///      whole amount for the rest of the test.
    function _fundRewards() internal {
        vm.prank(_atomist);
        _rewards.setupVestingTime(VESTING_SECONDS);
        _mintWhype(address(_rewards), REWARDS);
        vm.prank(_keeper);
        _rewards.updateBalance();
        vm.warp(block.timestamp + VESTING_SECONDS + 1);
        vm.roll(block.number + 1);
        assertEq(_rewards.balanceOf(), REWARDS, "the rewards are fully vested");
    }

    /// @dev Activates the vault's HyperCore account, sets its HYPE balance and caches market 55 (no market 7 here).
    function _giveWhypeVaultCoreHype(uint64 hypeWei_) internal {
        CoreSimulatorLib.forceAccountActivation(address(_vault));
        CoreSimulatorLib.forceSpotBalance(address(_vault), HYPE_TOKEN, hypeWei_);
        _refreshAndTotalAssets();
    }

    // ------------------------------------------------------------------
    // reads and assertions
    // ------------------------------------------------------------------

    /// @dev The NAV from balances only, in wei of WHYPE: the WHYPE of the vault (the underlying token, counted once),
    ///      the vested WHYPE of the rewards manager, and the HYPE on the HyperCore account of the vault (one HyperCore
    ///      unit is 1e10 wei; HYPE and WHYPE have the same price).
    function _expectedNavWhype() internal view returns (uint256) {
        return _vaultWhypeWei() + _rewards.balanceOf() + _hypeWei() * WEI_PER_CORE_UNIT;
    }

    function _slot(uint256 offset_) internal view returns (uint256) {
        return uint256(vm.load(address(_vault), bytes32(uint256(PENDING_SLOT) + offset_)));
    }

    /// @dev The record is an EVM balance effect of the adapter (not of WHYPE) with the threshold of the amount.
    function _assertRecordWatchesTheAdapter() internal view {
        uint256 effect = _slot(SLOT_EFFECT);
        assertEq(uint8(effect), HyperCorePendingLib.EFFECT_EVM_BALANCE, "the effect is an EVM balance effect");
        assertEq(address(uint160(effect >> 72)), _adapter(), "the effect asset is the adapter");
        assertTrue(address(uint160(effect >> 72)) != address(_whype), "the effect asset is not WHYPE");
        assertTrue(address(uint160(effect >> 72)) != _vault.asset(), "the effect asset is not the underlying token");
        assertEq(_slot(SLOT_EXPECTED_BALANCE), ROUTE_EVM_WEI, "the threshold is the delivery counter plus the amount");
    }

    /// @dev Every rewards-binding field of the record is zero: manager, anchor, both sums and the counter snapshot.
    function _assertBindingEmpty(string memory when_) internal view {
        assertEq(_slot(SLOT_ORDER_AND_MANAGER) >> 64, 0, string.concat("no manager and no anchor bound ", when_));
        assertEq(_slot(SLOT_RAW_SUM), 0, string.concat("no raw sum ", when_));
        assertEq(_slot(SLOT_VESTED_SUM), 0, string.concat("no vested sum ", when_));
        assertEq(_slot(SLOT_COUNTER), 0, string.concat("no counter snapshot ", when_));
    }

    /// @dev Every flow that needs a settled record is refused with the end of the window: a user deposit and a new
    ///      transfer in both directions.
    function _assertFlowsRefused(uint64 pendingUntil_) internal {
        bytes memory refusal = abi.encodeWithSelector(
            HyperCorePendingLib.HyperCoreActionPending.selector,
            pendingUntil_
        );

        _mintWhype(_user, ROUTE_EVM_WEI);
        vm.startPrank(_user);
        _whype.approve(address(_vault), ROUTE_EVM_WEI);
        vm.expectRevert(refusal);
        _vault.deposit(ROUTE_EVM_WEI, _user);
        vm.stopPrank();

        vm.expectRevert(refusal);
        _enterBridge(ROUTE_EVM_WEI);

        vm.expectRevert(refusal);
        _exitBridge(ROUTE_CORE_WEI);
    }
}

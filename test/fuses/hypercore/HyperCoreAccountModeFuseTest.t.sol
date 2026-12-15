// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";

import {PlasmaVault, FuseAction} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {IporFusionAccessManager} from "../../../contracts/managers/access/IporFusionAccessManager.sol";
import {RewardsClaimManager} from "../../../contracts/managers/rewards/RewardsClaimManager.sol";
import {IPriceOracleMiddleware} from "../../../contracts/price_oracle/IPriceOracleMiddleware.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";

import {HyperCoreAccountModeFuse} from "../../../contracts/fuses/hypercore/HyperCoreAccountModeFuse.sol";
import {HyperCoreBalanceFuse} from "../../../contracts/fuses/hypercore/HyperCoreBalanceFuse.sol";
import {HyperCorePendingSafeExecutor} from "../../../contracts/fuses/hypercore/HyperCorePendingSafeExecutor.sol";
import {HyperCoreLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreLib.sol";
import {HyperCoreSubstrateLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreSubstrateLib.sol";
import {HyperCorePendingLib} from "../../../contracts/fuses/hypercore/lib/HyperCorePendingLib.sol";
import {HyperCoreValuationLib} from "../../../contracts/fuses/hypercore/lib/HyperCoreValuationLib.sol";
import {NavJumpFloorFixture} from "./HyperCoreNavJumpFloorFixture.sol";

import {HyperCoreTestHelper, HyperCoreMockUsdc} from "./HyperCoreTestHelper.sol";
import {HyperCoreMockState} from "./mocks/MockHyperCorePrecompiles.sol";
import {MockCoreWriter} from "./mocks/MockCoreWriter.sol";
import {CoreWriterLib} from "./simulation/src/CoreWriterLib.sol";
import {HLConstants} from "./simulation/src/common/HLConstants.sol";

import {PlasmaVaultHelper} from "../../test_helpers/PlasmaVaultHelper.sol";
import {IporFusionAccessManagerHelper} from "../../test_helpers/IporFusionAccessManagerHelper.sol";
import {TestAddresses} from "../../test_helpers/TestAddresses.sol";

/// @dev Minimal price oracle double; QUOTE_CURRENCY matches the deployed middleware so it is accepted as a replacement.
contract AccountModeTestPriceOracle is IPriceOracleMiddleware {
    mapping(address => uint256) public prices;
    mapping(address => uint256) public priceDecimals;

    function setAssetPriceWithDecimals(address asset_, uint256 price_, uint256 decimals_) external {
        prices[asset_] = price_;
        priceDecimals[asset_] = decimals_;
    }

    function getAssetPrice(address asset_) external view returns (uint256 assetPrice, uint256 decimals) {
        assetPrice = prices[asset_];
        decimals = priceDecimals[asset_];
    }

    function getAssetsPrices(
        address[] calldata assets_
    ) external view returns (uint256[] memory assetPrices, uint256[] memory decimalsList) {
        assetPrices = new uint256[](assets_.length);
        decimalsList = new uint256[](assets_.length);
        for (uint256 i; i < assets_.length; ++i) {
            assetPrices[i] = prices[assets_[i]];
            decimalsList[i] = priceDecimals[assets_[i]];
        }
    }

    function getSourceOfAssetPrice(address) external pure returns (address) {
        return address(0);
    }

    function setAssetsPricesSources(address[] calldata, address[] calldata) external {}

    // solhint-disable-next-line func-name-mixedcase
    function QUOTE_CURRENCY() external pure returns (address) {
        return address(0x0000000000000000000000000000000000000348);
    }

    // solhint-disable-next-line func-name-mixedcase
    function QUOTE_CURRENCY_DECIMALS() external pure returns (uint256) {
        return 18;
    }
}

/// @dev Stands in for a PlasmaVault storage context: runs a fuse by delegatecall and can grant market substrates in
///      its own storage. It is etched at chosen addresses so the fuse sees `address(this)` equal to that address.
contract AccountModeDelegatingHarness {
    function run(address fuse_, bytes calldata data_) external {
        (bool ok, bytes memory ret) = fuse_.delegatecall(data_);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function grant(uint256 marketId_, bytes32[] calldata substrates_) external {
        PlasmaVaultConfigLib.grantMarketSubstrates(marketId_, substrates_);
    }
}

/// @dev Reference encoder: the vendored hyper-evm-lib sends the same action through its own library code.
contract AccountModeReferenceEncoder {
    function setDisabled(address user_) external {
        CoreWriterLib.setAbstraction(user_, HLConstants.ABSTRACTION_DISABLED);
    }
}

/// @notice Unit tests of `HyperCoreAccountModeFuse` on the HyperCore mocks, through a real PlasmaVault.
contract HyperCoreAccountModeFuseTest is Test {
    uint256 private constant MARKET_ID = 55;
    bytes32 private constant PENDING_SLOT = 0xff3841d45e92b4b113213ebf16e5e18527d87d1b739008d460c4a8565edaf200;
    bytes4 private constant ENTER_SELECTOR = 0xe97dcb62;
    bytes4 private constant MARKER_SELECTOR = 0xaa3c22d8;
    uint64 private constant USDC_TOKEN = 0;
    address private constant GOLDEN_ACCOUNT = 0x41C46C328036FA7865d5CB15d531D7C5120f05C8;

    HyperCoreMockState private core;
    MockCoreWriter private coreWriter;
    PlasmaVault private vault;
    HyperCoreMockUsdc private usdc;
    AccountModeTestPriceOracle private oracle;
    HyperCoreAccountModeFuse private fuse;
    HyperCoreBalanceFuse private balanceFuse;
    AccountModeDelegatingHarness private harnessTemplate;

    function setUp() public {
        core = HyperCoreTestHelper.etchPrecompiles(vm);
        coreWriter = HyperCoreTestHelper.etchCoreWriter(vm);

        vm.startPrank(TestAddresses.ATOMIST);
        address withdrawManager;
        (vault, withdrawManager, usdc, ) = HyperCoreTestHelper.deployVaultWithHyperCoreMarket(TestAddresses.ATOMIST);
        IporFusionAccessManager accessManager = PlasmaVaultHelper.accessManagerOf(vault);
        IporFusionAccessManagerHelper.setupInitRoles(
            accessManager,
            vault,
            withdrawManager,
            address(new RewardsClaimManager(address(accessManager), address(vault)))
        );
        vm.stopPrank();

        oracle = new AccountModeTestPriceOracle();
        vm.prank(TestAddresses.ATOMIST);
        PlasmaVaultGovernance(address(vault)).setPriceOracleMiddleware(address(oracle));
        oracle.setAssetPriceWithDecimals(address(usdc), 1e8, 8);

        fuse = new HyperCoreAccountModeFuse(MARKET_ID);
        balanceFuse = new HyperCoreBalanceFuse(MARKET_ID);
        harnessTemplate = new AccountModeDelegatingHarness();

        vm.startPrank(TestAddresses.FUSE_MANAGER);
        address[] memory fuses = new address[](1);
        fuses[0] = address(fuse);
        PlasmaVaultHelper.addFusesToVault(vault, fuses);
        PlasmaVaultHelper.addBalanceFusesToVault(vault, MARKET_ID, address(balanceFuse));
        vm.stopPrank();

        _grantSubstrates(new bytes32[](0));
        core.setCoreUserExists(address(vault), true);
    }

    // ---------------------------------------------------------------------------------------------
    // constructor and surface
    // ---------------------------------------------------------------------------------------------

    function testConstructorRevertsOnZeroMarketId() public {
        vm.expectRevert(HyperCoreAccountModeFuse.HyperCoreAccountModeFuseInvalidMarketId.selector);
        new HyperCoreAccountModeFuse(0);
    }

    function testConstructorStoresVersionAndMarketId() public {
        HyperCoreAccountModeFuse other = new HyperCoreAccountModeFuse(77);
        assertEq(other.MARKET_ID(), 77, "market id");
        assertEq(other.VERSION(), address(other), "version is the deployed address");
        assertEq(fuse.MARKET_ID(), MARKET_ID, "fixture market id");
        assertEq(fuse.VERSION(), address(fuse), "fixture version");
    }

    function testEnterSelectorIsPinned() public pure {
        assertEq(HyperCoreAccountModeFuse.enter.selector, ENTER_SELECTOR);
        assertEq(ENTER_SELECTOR, bytes4(keccak256("enter()")));
    }

    // ---------------------------------------------------------------------------------------------
    // payload
    // ---------------------------------------------------------------------------------------------

    /// @dev Exactly one CoreWriter call, 68 bytes, equal to the pattern derived from the specification
    function testEnterSendsExactlyOneActionWithSpecPayload() public {
        assertEq(coreWriter.callCount(), 0, "precondition: no action yet");

        _execute();

        assertEq(coreWriter.callCount(), 1, "exactly one CoreWriter call");
        assertEq(coreWriter.actionsLength(), 1, "exactly one recorded action");
        bytes memory sent = coreWriter.lastAction();
        assertEq(sent.length, 68, "68 bytes");
        assertEq(sent, abi.encodePacked(hex"01000010", abi.encode(address(vault), uint8(1))));
        assertEq(coreWriter.actionAt(0), sent, "recorded action equals the last action");
    }

    /// @dev The same bytes as the independent encoder of the vendored hyper-evm-lib
    function testEnterPayloadEqualsIndependentEncoder() public {
        AccountModeReferenceEncoder refEncoder = new AccountModeReferenceEncoder();
        refEncoder.setDisabled(address(vault));
        assertEq(coreWriter.callCount(), 1, "the reference encoder sent one action");
        bytes memory expected = coreWriter.lastAction();
        assertEq(expected.length, 68, "reference payload is 68 bytes");

        _execute();

        assertEq(coreWriter.callCount(), 2, "the fuse sent one more action");
        assertEq(coreWriter.lastAction(), expected, "fuse bytes equal the reference bytes");
    }

    /// @dev Golden bytes for the mainnet test vault address, written out as literals
    function testEnterGoldenBytesForTestVaultAddress() public {
        vm.etch(GOLDEN_ACCOUNT, address(harnessTemplate).code);
        AccountModeDelegatingHarness golden = AccountModeDelegatingHarness(GOLDEN_ACCOUNT);
        golden.grant(MARKET_ID, _floorOnly());
        core.setCoreUserExists(GOLDEN_ACCOUNT, true);

        golden.run(address(fuse), abi.encodeWithSelector(ENTER_SELECTOR));

        bytes memory goldenBytes = hex"01000010"
        hex"00000000000000000000000041c46c328036fa7865d5cb15d531d7c5120f05c8"
        hex"0000000000000000000000000000000000000000000000000000000000000001";
        assertEq(coreWriter.callCount(), 1, "one action");
        assertEq(goldenBytes.length, 68, "golden length");
        assertEq(coreWriter.lastAction(), goldenBytes, "golden bytes");

        AccountModeReferenceEncoder refEncoder = new AccountModeReferenceEncoder();
        refEncoder.setDisabled(GOLDEN_ACCOUNT);
        assertEq(coreWriter.lastAction(), goldenBytes, "reference encoder agrees with the golden bytes");
    }

    // ---------------------------------------------------------------------------------------------
    // events and pending record
    // ---------------------------------------------------------------------------------------------

    function testEnterEmitsEnqueuedThenEnterEvent() public {
        bytes memory payload = abi.encodePacked(hex"01000010", abi.encode(address(vault), uint8(1)));

        vm.expectEmit(false, false, false, true, address(vault));
        emit HyperCorePendingLib.HyperCoreActionEnqueued(
            1,
            uint8(HyperCorePendingLib.ActionClass.Transfer),
            0,
            uint64(block.timestamp + 2),
            0,
            core.getL1BlockNumber(),
            uint64(block.number),
            16,
            keccak256(payload)
        );
        vm.expectEmit(false, false, false, true, address(vault));
        emit HyperCoreAccountModeFuse.HyperCoreAccountModeFuseEnter(address(fuse), address(vault), 1);

        _execute();
    }

    function testEnterRecordsTransferPendingWithDefaultWindow() public {
        uint256 t0 = block.timestamp;
        _execute();

        (
            uint64 pendingUntil,
            uint8 actionClass,
            uint24 actionId,
            bytes32 payloadHash,
            uint256 cachedValueWad,
            uint8 effectKind
        ) = _readPending();
        assertEq(pendingUntil, t0 + 2, "default window is 2 seconds");
        assertEq(actionClass, uint8(HyperCorePendingLib.ActionClass.Transfer), "transfer class");
        assertEq(actionId, 16, "action id 16");
        assertEq(payloadHash, keccak256(abi.encodePacked(hex"01000010", abi.encode(address(vault), uint8(1)))));
        assertEq(payloadHash, keccak256(HyperCoreLib.encodeSetAbstractionDisabled(address(vault))), "library encoder");
        assertEq(cachedValueWad, 0, "no Core value in this scene");
        assertEq(effectKind, 0, "time-only record");
    }

    function testEnterUsesConfiguredWindow() public {
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, 9);
        _grantSubstrates(extra);

        uint256 t0 = block.timestamp;
        _execute();

        (uint64 pendingUntil, , , , , ) = _readPending();
        assertEq(pendingUntil, t0 + 9, "configured window");
    }

    function testFuzzEnterUsesConfiguredWindow(uint64 window_) public {
        window_ = uint64(bound(window_, 2, 365 days));
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, window_);
        _grantSubstrates(extra);

        uint256 t0 = block.timestamp;
        _execute();

        (uint64 pendingUntil, , , , , ) = _readPending();
        assertEq(pendingUntil, t0 + window_, "configured window");
    }

    /// @dev The record caches the live value taken before the action; during the window the balance fuse reports it
    function testEnterCachesNonZeroLiveValueAndBalanceFuseReportsItInWindow() public {
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = HyperCoreSubstrateLib.encodeSpotToken(USDC_TOKEN, address(usdc));
        _grantSubstrates(extra);

        // 1,000 USDC on Core spot (weiDecimals = 8), priced 1:1 by the oracle.
        core.setSpotBalance(
            address(vault),
            USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: 1_000e8, hold: 0, entryNtl: 0})
        );
        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = MARKET_ID;
        vm.prank(TestAddresses.ATOMIST);
        vault.updateMarketsBalances(marketIds);
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "precondition: stored market value");

        _execute();

        (, , , , uint256 cachedValueWad, ) = _readPending();
        assertEq(cachedValueWad, 1_000e18, "snapshot equals the live value taken before the action");

        // The live value drops, but inside the window the balance fuse keeps reporting the snapshot.
        core.setSpotBalance(
            address(vault),
            USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: 0, hold: 0, entryNtl: 0})
        );
        vm.prank(TestAddresses.ATOMIST);
        vault.updateMarketsBalances(marketIds);
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "balance fuse returns the cached value in the window");
    }

    // ---------------------------------------------------------------------------------------------
    // refusals of the fuse
    // ---------------------------------------------------------------------------------------------

    function testEnterRevertsWhenAccountNotActivated() public {
        core.setCoreUserExists(address(vault), false);

        vm.expectRevert(HyperCoreAccountModeFuse.HyperCoreAccountModeFuseAccountNotActivated.selector);
        _execute();

        assertEq(coreWriter.callCount(), 0, "no action sent");
    }

    function testEnterRevertsWhenPendingRecordIsOpen() public {
        _execute();
        (uint64 pendingUntil, , , , , ) = _readPending();

        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _execute();

        assertEq(coreWriter.callCount(), 1, "no second action");
    }

    /// @dev Check order: the pending-record check comes before the account check
    function testEnterRevertsWithPendingNotAccountErrorWhenBothApply() public {
        _execute();
        (uint64 pendingUntil, , , , , ) = _readPending();
        core.setCoreUserExists(address(vault), false);

        vm.expectRevert(abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, pendingUntil));
        _execute();

        assertEq(coreWriter.callCount(), 1, "no second action");
    }

    function testSecondEnterInSameExecuteReverts() public {
        FuseAction[] memory actions = new FuseAction[](2);
        actions[0] = FuseAction({fuse: address(fuse), data: abi.encodeWithSelector(ENTER_SELECTOR)});
        actions[1] = FuseAction({fuse: address(fuse), data: abi.encodeWithSelector(ENTER_SELECTOR)});

        vm.expectRevert(
            abi.encodeWithSelector(HyperCorePendingLib.HyperCoreActionPending.selector, uint64(block.timestamp + 2))
        );
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);

        assertEq(coreWriter.callCount(), 0, "the whole batch was rolled back");
    }

    function testEnterRevertsOnWindowBelowMinimum() public {
        for (uint240 window = 0; window < 2; ++window) {
            bytes32[] memory extra = new bytes32[](1);
            extra[0] = HyperCoreSubstrateLib.encodeConfig(
                HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds,
                window
            );
            _grantSubstrates(extra);

            vm.expectRevert(
                abi.encodeWithSelector(HyperCoreAccountModeFuse.HyperCoreAccountModeFuseInvalidWindow.selector, window)
            );
            _execute();
        }
        assertEq(coreWriter.callCount(), 0, "no action sent");
    }

    function testFuzzEnterRevertsOnInvalidWindow(uint240 window_) public {
        window_ = uint240(bound(window_, 0, 1));
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, window_);
        _grantSubstrates(extra);

        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreAccountModeFuse.HyperCoreAccountModeFuseInvalidWindow.selector, window_)
        );
        _execute();
        assertEq(coreWriter.callCount(), 0, "no action sent");
    }

    function testEnterRevertsOnWindowOverflowingUint64() public {
        uint240 overflowing = uint240(type(uint64).max) + 1;
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = HyperCoreSubstrateLib.encodeConfig(
            HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds,
            overflowing
        );
        _grantSubstrates(extra);

        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreAccountModeFuse.HyperCoreAccountModeFuseInvalidWindow.selector, overflowing)
        );
        _execute();
        assertEq(coreWriter.callCount(), 0, "no action sent");
    }

    /// @dev A reverted transaction rolls back mock state, so `callCount` cannot show the order; `expectCall` with count 0
    ///      records every call made before the revert and fails if the CoreWriter was reached at all
    function testEnterWindowZeroRevertsBeforeAnyCoreWriterCall() public {
        _assertInvalidWindowRevertsBeforeCoreWriter(0);
    }

    function testEnterWindowOneRevertsBeforeAnyCoreWriterCall() public {
        _assertInvalidWindowRevertsBeforeCoreWriter(1);
    }

    function testEnterWindowAboveUint64RevertsBeforeAnyCoreWriterCall() public {
        _assertInvalidWindowRevertsBeforeCoreWriter(uint240(type(uint64).max) + 1);
    }

    function _assertInvalidWindowRevertsBeforeCoreWriter(uint240 window_) private {
        bytes32[] memory extra = new bytes32[](1);
        extra[0] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.WindowTransferSeconds, window_);
        _grantSubstrates(extra);

        vm.expectCall(address(coreWriter), abi.encodeWithSelector(coreWriter.sendRawAction.selector), 0);
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreAccountModeFuse.HyperCoreAccountModeFuseInvalidWindow.selector, window_)
        );
        _execute();
    }

    function testEnterRevertsWhenAccountExistsReadFails() public {
        core.setFail(address(0x0000000000000000000000000000000000000810), true);

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCoreLib.HyperCorePrecompileFailed.selector,
                address(0x0000000000000000000000000000000000000810)
            )
        );
        _execute();
        assertEq(coreWriter.callCount(), 0, "no action sent");
    }

    // ---------------------------------------------------------------------------------------------
    // access through the vault
    // ---------------------------------------------------------------------------------------------

    function testCallerWithoutAlphaRoleIsRejected() public {
        address stranger = makeAddr("stranger");
        FuseAction[] memory actions = _singleAction();

        vm.expectRevert(abi.encodeWithSignature("AccessManagedUnauthorized(address)", stranger));
        vm.prank(stranger);
        vault.execute(actions);

        assertEq(coreWriter.callCount(), 0, "no action sent");
    }

    function testFuseNotAddedToVaultIsRejected() public {
        HyperCoreAccountModeFuse unlisted = new HyperCoreAccountModeFuse(MARKET_ID);
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: address(unlisted), data: abi.encodeWithSelector(ENTER_SELECTOR)});

        vm.expectRevert(abi.encodeWithSignature("UnsupportedFuse()"));
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);

        assertEq(coreWriter.callCount(), 0, "no action sent");
    }

    /// @dev The pending-safe entry contract rejects a batch with this fuse: it carries no marker
    function testPendingSafeExecutorRejectsTheFuse() public {
        HyperCorePendingSafeExecutor entry = new HyperCorePendingSafeExecutor();

        vm.expectRevert(
            abi.encodeWithSelector(
                HyperCorePendingSafeExecutor.HyperCorePendingSafeExecutorActionNotAllowed.selector,
                uint256(0),
                address(fuse),
                ENTER_SELECTOR
            )
        );
        vm.prank(TestAddresses.ALPHA);
        entry.execute(address(vault), _singleAction());

        assertEq(coreWriter.callCount(), 0, "no action sent");
    }

    /// @dev A raw call of the marker selector on the fuse must not return the single accepted answer (32 bytes, 1)
    function testFuseDoesNotAnswerTheMarkerCall() public view {
        (bool ok, bytes memory ret) = address(fuse).staticcall(abi.encodeWithSelector(MARKER_SELECTOR, ENTER_SELECTOR));
        bool accepted = ok && ret.length == 32 && abi.decode(ret, (uint256)) == 1;
        assertFalse(accepted, "the fuse is not pending-safe");
        assertFalse(ok, "the fuse has no fallback, so the call reverts");
    }

    // ---------------------------------------------------------------------------------------------
    // fuzz: the account and the mode cannot be chosen
    // ---------------------------------------------------------------------------------------------

    /// @dev At any address the fuse runs at, the account word is that address and the mode word is 1, whoever calls
    function testFuzzPayloadAccountIsAlwaysTheExecutingContract(address target_, address caller_) public {
        assumeNotForgeAddress(target_);
        vm.assume(uint160(target_) > type(uint96).max);
        vm.assume(target_.code.length == 0);
        vm.assume(target_ != address(this) && target_ != address(core) && target_ != address(vm));
        vm.assume(target_ != address(coreWriter) && target_ != address(fuse) && target_ != address(oracle));
        vm.assume(target_ != address(vault) && target_ != address(usdc) && target_ != address(balanceFuse));
        vm.assume(target_ != address(harnessTemplate));

        vm.etch(target_, address(harnessTemplate).code);
        AccountModeDelegatingHarness harness = AccountModeDelegatingHarness(target_);
        harness.grant(MARKET_ID, _floorOnly());
        core.setCoreUserExists(target_, true);

        vm.prank(caller_);
        harness.run(address(fuse), abi.encodeWithSelector(ENTER_SELECTOR));

        bytes memory sent = coreWriter.lastAction();
        assertEq(coreWriter.callCount(), 1, "one action");
        assertEq(sent.length, 68, "68 bytes");
        assertEq(bytes4(sent), bytes4(hex"01000010"), "header: version 1, action 16");
        assertEq(_wordAt(sent, 4), bytes32(uint256(uint160(target_))), "account word is the executing contract");
        assertEq(_wordAt(sent, 36), bytes32(uint256(1)), "mode word is 1");
        assertEq(sent, abi.encodePacked(hex"01000010", abi.encode(target_, uint8(1))));
    }

    /// @dev Bytes appended to the calldata of `enter()` change nothing in the sent payload
    function testFuzzAppendedCalldataDoesNotChangePayload(bytes calldata junk_) public {
        FuseAction[] memory actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: address(fuse), data: abi.encodePacked(ENTER_SELECTOR, junk_)});
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);

        assertEq(coreWriter.callCount(), 1, "one action");
        assertEq(coreWriter.lastAction(), abi.encodePacked(hex"01000010", abi.encode(address(vault), uint8(1))));
    }

    // ---------------------------------------------------------------------------------------------
    // NAV jump gate and repeated use
    // ---------------------------------------------------------------------------------------------

    /// @dev Without `Config{NavJumpFloorUsd6}` the market-55 valuation refuses, so `enter()` cannot run before the
    ///      floor is granted: it reaches `HyperCoreValuationLib.liveValueWad` and stops before any CoreWriter call.
    function testEnterRevertsWhenNavJumpFloorNotConfigured() public {
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).grantMarketSubstrates(MARKET_ID, new bytes32[](0));

        FuseAction[] memory actions = _singleAction();
        vm.expectRevert(HyperCoreValuationLib.HyperCoreNavJumpFloorNotConfigured.selector);
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);

        assertEq(coreWriter.callCount(), 0, "no CoreWriter call");
        assertEq(uint64(uint256(vm.load(address(vault), PENDING_SLOT))), 0, "no pending record");
    }

    /// @dev A stored market value far from the live value trips the breaker inside `enter()`, with the full data.
    function testEnterRevertsWhenNavJumpBreakerTrips() public {
        bytes32[] memory extra = new bytes32[](2);
        extra[0] = HyperCoreSubstrateLib.encodeSpotToken(USDC_TOKEN, address(usdc));
        extra[1] = HyperCoreSubstrateLib.encodeConfig(HyperCoreSubstrateLib.ConfigKey.MaxNavJumpBps, 1_000);
        _grantSubstrates(extra);

        core.setSpotBalance(
            address(vault),
            USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: 1_000e8, hold: 0, entryNtl: 0})
        );
        uint256[] memory marketIds = new uint256[](1);
        marketIds[0] = MARKET_ID;
        vm.prank(TestAddresses.ATOMIST);
        vault.updateMarketsBalances(marketIds);
        assertEq(vault.totalAssetsInMarket(MARKET_ID), 1_000e6, "precondition: stored market value");

        // The live value triples against a 10 percent tolerance and a zero floor.
        core.setSpotBalance(
            address(vault),
            USDC_TOKEN,
            HyperCoreMockState.SpotBalance({total: 3_000e8, hold: 0, entryNtl: 0})
        );

        FuseAction[] memory actions = _singleAction();
        vm.expectRevert(
            abi.encodeWithSelector(HyperCoreValuationLib.HyperCoreNavJumpExceeded.selector, 1_000e18, 3_000e18, 1_000)
        );
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);

        assertEq(coreWriter.callCount(), 0, "no CoreWriter call");
        assertEq(uint64(uint256(vm.load(address(vault), PENDING_SLOT))), 0, "no pending record");
    }

    /// @dev After the window and a later Core block the next `enter()` is accepted: a second identical action and a
    ///      new record with the next nonce and a new window.
    function testEnterSucceedsAgainAfterSettlement() public {
        _execute();
        bytes memory first = coreWriter.lastAction();
        (uint64 firstUntil, , , , , ) = _readPending();

        vm.warp(block.timestamp + 3);
        vm.roll(block.number + 1);
        core.setL1BlockNumber(core.getL1BlockNumber() + 1);

        vm.expectEmit(false, false, false, true, address(vault));
        emit HyperCorePendingLib.HyperCoreActionEnqueued(
            2,
            uint8(HyperCorePendingLib.ActionClass.Transfer),
            0,
            uint64(block.timestamp + 2),
            0,
            core.getL1BlockNumber(),
            uint64(block.number),
            16,
            keccak256(first)
        );
        _execute();

        assertEq(coreWriter.callCount(), 2, "a second action was sent");
        assertEq(coreWriter.lastAction(), first, "identical 68 bytes");
        assertEq(first.length, 68, "68 bytes");
        (uint64 secondUntil, , , , , ) = _readPending();
        assertEq(secondUntil, uint64(block.timestamp + 2), "a new window");
        assertGt(secondUntil, firstUntil, "the window moved on");
    }

    // ---------------------------------------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------------------------------------

    function _singleAction() private view returns (FuseAction[] memory actions) {
        actions = new FuseAction[](1);
        actions[0] = FuseAction({fuse: address(fuse), data: abi.encodeWithSelector(ENTER_SELECTOR)});
    }

    function _execute() private {
        FuseAction[] memory actions = _singleAction();
        vm.prank(TestAddresses.ALPHA);
        vault.execute(actions);
    }

    function _floorOnly() private pure returns (bytes32[] memory) {
        return NavJumpFloorFixture.withFloor(new bytes32[](0));
    }

    /// @dev Replaces the vault's market substrates with `extra_` plus the explicit zero NAV jump floor
    function _grantSubstrates(bytes32[] memory extra_) private {
        vm.prank(TestAddresses.FUSE_MANAGER);
        PlasmaVaultGovernance(address(vault)).grantMarketSubstrates(MARKET_ID, NavJumpFloorFixture.withFloor(extra_));
    }

    function _wordAt(bytes memory data_, uint256 offset_) private pure returns (bytes32 word) {
        assembly {
            word := mload(add(add(data_, 32), offset_))
        }
    }

    function _readPending()
        private
        view
        returns (
            uint64 pendingUntil,
            uint8 actionClass,
            uint24 actionId,
            bytes32 payloadHash,
            uint256 cachedValueWad,
            uint8 effectKind
        )
    {
        bytes32 slot0 = vm.load(address(vault), PENDING_SLOT);
        pendingUntil = uint64(uint256(slot0));
        actionClass = uint8(uint256(slot0) >> 192);

        bytes32 slot1 = vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 1));
        actionId = uint24(uint256(slot1) >> 64);

        payloadHash = vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 2));
        cachedValueWad = uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 4)));
        effectKind = uint8(uint256(vm.load(address(vault), bytes32(uint256(PENDING_SLOT) + 6))));
    }
}

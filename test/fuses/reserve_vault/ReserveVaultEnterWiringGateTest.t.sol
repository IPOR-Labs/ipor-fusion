// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {PlasmaVault} from "../../../contracts/vaults/PlasmaVault.sol";
import {PlasmaVaultGovernance} from "../../../contracts/vaults/PlasmaVaultGovernance.sol";
import {PlasmaVaultConfigLib} from "../../../contracts/libraries/PlasmaVaultConfigLib.sol";
import {
    ReserveVaultSupplyFuse,
    ReserveVaultSupplyFuseEnterData
} from "../../../contracts/fuses/reserve_vault/ReserveVaultSupplyFuse.sol";
import {ReserveVaultHookWiringLib} from "../../../contracts/fuses/reserve_vault/lib/ReserveVaultHookWiringLib.sol";

import {ReserveVaultSettlementPreHook} from "../../../contracts/handlers/pre_hooks/pre_hooks/ReserveVaultSettlementPreHook.sol";

import {MockERC4626} from "../../test_helpers/MockErc4626.sol";
import {ReserveVaultTestBase} from "./ReserveVaultTestBase.sol";

/// @dev A pre-hook without the settlement marker
contract HookWithoutMarker {
    function run(bytes4) external {}
}

/// @dev A pre-hook that exposes the marker getter but answers with another value
contract HookWithWrongMarker {
    function RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID() external pure returns (bytes32) {
        return keccak256("ipor.fusion.somethingElse");
    }

    function run(bytes4) external {}
}

/// @dev A pre-hook whose marker getter reverts
contract HookWithRevertingMarker {
    function RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID() external pure returns (bytes32) {
        revert("no marker");
    }

    function run(bytes4) external {}
}

/// @dev A pre-hook with the right marker whose market id getter reverts
contract HookWithRevertingMarketId {
    function RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID() external pure returns (bytes32) {
        return keccak256("ipor.fusion.reserveVault.SettlementPreHook");
    }

    function MARKET_ID() external pure returns (uint256) {
        revert("no market id");
    }

    function run(bytes4) external {}
}

/// @dev A pre-hook with the right marker whose market id getter answers with two words
contract HookWithLongMarketId {
    function RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID() external pure returns (bytes32) {
        return keccak256("ipor.fusion.reserveVault.SettlementPreHook");
    }

    function MARKET_ID() external pure returns (uint256, uint256) {
        return (62, 1);
    }

    function run(bytes4) external {}
}

/// @dev A pre-hook with the right marker whose market id getter answers with no data at all
contract HookWithEmptyMarketId {
    function RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID() external pure returns (bytes32) {
        return keccak256("ipor.fusion.reserveVault.SettlementPreHook");
    }

    function MARKET_ID() external pure {}

    function run(bytes4) external {}
}

/// @dev An inner hook of the settlement wrapper that does nothing
contract NoopInnerHook {
    function run(bytes4) external {}
}

/// @dev A granted substrate whose hooks getter reverts
contract MemberWithRevertingGetter {
    function getPreHookImplementation(bytes4) external pure returns (address) {
        revert("no hooks");
    }
}

/// @dev A granted substrate whose hooks getter answers with two words instead of one address
contract MemberWithLongAnswer {
    function getPreHookImplementation(bytes4) external pure returns (address, uint256) {
        return (address(0xBEEF), 1);
    }
}

/// @dev A granted substrate whose hooks getter answers with a word that is not an address
contract MemberWithNonAddressWord {
    fallback(bytes calldata) external returns (bytes memory) {
        return abi.encode(type(uint256).max);
    }
}

/// @dev The enter gate of `ReserveVaultSupplyFuse`: `enter` refuses a member vault that does not have one settlement
///      hook, carrying the marker and built for market 62, on all six share-priced selectors. Every case goes through `C.execute`; `exit` is
///      never gated.
contract ReserveVaultEnterWiringGateTest is ReserveVaultTestBase {
    uint256 private constant AMOUNT = 10_000_000;

    function setUp() public override {
        super.setUp();
        _userDeposit(USERS_DEPOSIT);
        _fundC(PRINCIPAL);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Refusals
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldRevertEnterWhenMemberVaultHasNoHooks() public {
        // given: none of the six selectors of A has a hook
        _unwireFlowHooks(vaultA);

        // when/then: the first selector, deposit, is reported with no implementation
        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, address(0)));
        _reserveEnter(vaultA, AMOUNT);

        // and: nothing moved
        assertEq(_principal(vaultA), 0, "no principal");
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "C idle unchanged");
    }

    function testShouldRevertEnterWhenAnyOneOfSixSelectorsHasNoHook() public {
        bytes4[] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            // given: the hook is on five selectors and the selector i has none
            _unwireFlowHooks(vaultA);
            _wireAllExcept(vaultA, selectors[i], settlementHook);

            // when/then: exactly that selector is reported, with no implementation
            vm.expectRevert(_notWired(address(vaultA), selectors[i], address(0)));
            _reserveEnter(vaultA, AMOUNT);
        }
    }

    function testShouldRevertEnterWhenTwoDifferentSettlementHooksAreWired() public {
        // given: A has the settlement hook everywhere except on `mint`, where another settlement hook (also with the
        // marker) is wired
        address otherHook = _newSettlementHook(address(0));
        assertTrue(otherHook != settlementHook, "two hook contracts");
        _setPreHook(vaultA, PlasmaVault.mint.selector, otherHook);

        // when/then: the selector that differs from the hook of `deposit` is reported with the hook found there
        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.mint.selector, otherHook));
        _reserveEnter(vaultA, AMOUNT);
    }

    function testShouldRevertEnterWhenHookOnDepositHasNoMarker() public {
        // given: one hook without the marker getter on all six selectors
        address hook = address(new HookWithoutMarker());
        _wireSettlementHook(vaultA, hook);

        // when/then: the check stops at deposit, the hook is not a settlement hook
        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, hook));
        _reserveEnter(vaultA, AMOUNT);
    }

    function testShouldRevertEnterWhenHookHasWrongMarker() public {
        // given: one hook with a marker getter that answers with another value, on all six selectors
        address hook = address(new HookWithWrongMarker());
        _wireSettlementHook(vaultA, hook);

        // when/then
        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, hook));
        _reserveEnter(vaultA, AMOUNT);
    }

    function testShouldRevertEnterWhenMarkerGetterOfHookReverts() public {
        // given: one hook whose marker getter reverts, on all six selectors
        address hook = address(new HookWithRevertingMarker());
        _wireSettlementHook(vaultA, hook);

        // when/then: a failed marker read counts as no marker
        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, hook));
        _reserveEnter(vaultA, AMOUNT);
    }

    function testShouldRevertEnterWhenWrapperIsBuiltForAnotherMarket() public {
        // given: a real settlement wrapper built for market 61 and another for market 63, each wired on all six
        uint256[2] memory otherMarkets = [uint256(61), uint256(63)];
        for (uint256 i; i < otherMarkets.length; ++i) {
            address hook = address(new ReserveVaultSettlementPreHook(otherMarkets[i], address(0)));
            _wireSettlementHook(vaultA, hook);
            assertEq(ReserveVaultSettlementPreHook(hook).MARKET_ID(), otherMarkets[i], "wrapper market id");

            // when/then: the first selector is reported with the wrapper found there
            vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, hook));
            _reserveEnter(vaultA, AMOUNT);

            // and: nothing moved
            assertEq(_principal(vaultA), 0, "no principal");
            assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "C idle unchanged");
            assertEq(vaultA.balanceOf(address(vaultC)), 0, "C holds no A shares");
        }
    }

    function testShouldRevertEnterWhenMarketIdGetterOfHookReverts() public {
        address hook = address(new HookWithRevertingMarketId());
        _wireSettlementHook(vaultA, hook);

        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, hook));
        _reserveEnter(vaultA, AMOUNT);
    }

    function testShouldRevertEnterWhenMarketIdGetterOfHookAnswersWithTwoWords() public {
        address hook = address(new HookWithLongMarketId());
        _wireSettlementHook(vaultA, hook);

        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, hook));
        _reserveEnter(vaultA, AMOUNT);
    }

    function testShouldRevertEnterWhenMarketIdGetterOfHookAnswersWithNothing() public {
        address hook = address(new HookWithEmptyMarketId());
        _wireSettlementHook(vaultA, hook);

        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, hook));
        _reserveEnter(vaultA, AMOUNT);
    }

    function testShouldRevertEnterWhenHookIsNotAContract() public {
        // given: an address without code on all six selectors
        address hook = address(0xDEAD);
        _wireSettlementHook(vaultA, hook);

        // when/then
        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, hook));
        _reserveEnter(vaultA, AMOUNT);
    }

    function testShouldRevertEnterWhenMemberVaultIsPlainErc4626WithoutHooksGetter() public {
        // given: a plain ERC-4626 vault without the hooks getter, granted as a member vault of C
        MockERC4626 plain = new MockERC4626(usdc, "Plain", "PLN");
        _grantMember(address(plain));

        // when/then: the read of the getter fails, which counts as an unwired selector
        vm.expectRevert(_notWired(address(plain), PlasmaVault.deposit.selector, address(0)));
        _enterInto(address(plain), AMOUNT);
    }

    function testShouldRevertEnterWhenHooksGetterReverts() public {
        address member = address(new MemberWithRevertingGetter());
        _grantMember(member);

        vm.expectRevert(_notWired(member, PlasmaVault.deposit.selector, address(0)));
        _enterInto(member, AMOUNT);
    }

    function testShouldRevertEnterWhenHooksGetterAnswersWithMoreThanOneWord() public {
        address member = address(new MemberWithLongAnswer());
        _grantMember(member);

        vm.expectRevert(_notWired(member, PlasmaVault.deposit.selector, address(0)));
        _enterInto(member, AMOUNT);
    }

    function testShouldRevertEnterWhenHooksGetterAnswersWithNonAddressWord() public {
        address member = address(new MemberWithNonAddressWord());
        _grantMember(member);

        vm.expectRevert(_notWired(member, PlasmaVault.deposit.selector, address(0)));
        _enterInto(member, AMOUNT);
    }

    function testShouldRevertEnterWhenMemberVaultHasNoCode() public {
        address member = address(0xABCD);
        _grantMember(member);

        vm.expectRevert(_notWired(member, PlasmaVault.deposit.selector, address(0)));
        _enterInto(member, AMOUNT);
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Order of the checks
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldCheckSubstrateBeforeWiring() public {
        // given: a vault that is not a substrate of the reserve market and has no hooks either
        address outsider = address(0x0B0B);

        // when/then: the substrate check answers first
        vm.expectRevert(
            abi.encodeWithSelector(
                ReserveVaultSupplyFuse.ReserveVaultSupplyFuseUnsupportedVault.selector,
                "enter",
                outsider
            )
        );
        _enterInto(outsider, AMOUNT);
    }

    function testShouldReturnOnZeroAmountBeforeWiringCheck() public {
        // given: A is not wired
        _unwireFlowHooks(vaultA);

        // when: a zero amount enters
        _reserveEnter(vaultA, 0);

        // then: no revert and no principal
        assertEq(_principal(vaultA), 0, "no principal");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Pass
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldEnterWhenSettlementHookIsOnAllSixSelectors() public {
        // given: the default setup has the settlement hook on all six selectors of A
        bytes4[] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            assertEq(
                PlasmaVaultGovernance(address(vaultA)).getPreHookImplementation(selectors[i]),
                settlementHook,
                "hook on every selector"
            );
        }

        // when
        _reserveEnter(vaultA, AMOUNT);

        // then
        assertEq(_principal(vaultA), AMOUNT, "principal recorded");
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL - AMOUNT, "C idle decreased");
        assertGt(vaultA.balanceOf(address(vaultC)), 0, "C holds A shares");
    }

    function testShouldEnterWhenSettlementHookWrapsAnInnerHook() public {
        // given: a settlement hook that wraps an inner hook, wired on all six selectors of A
        address wrapper = _newSettlementHook(address(new NoopInnerHook()));
        _wireSettlementHook(vaultA, wrapper);

        // when
        _reserveEnter(vaultA, AMOUNT);

        // then: the wrapper carries the marker, so the gate lets the enter through
        assertEq(_principal(vaultA), AMOUNT, "principal recorded");
        assertGt(vaultA.balanceOf(address(vaultC)), 0, "C holds A shares");
    }

    function testShouldEnterAfterRewiringAnUnwiredMemberVault() public {
        // given: A was unwired and refused
        _unwireFlowHooks(vaultA);
        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, address(0)));
        _reserveEnter(vaultA, AMOUNT);

        // when: the hook is wired again
        _wireSettlementHook(vaultA, settlementHook);
        _reserveEnter(vaultA, AMOUNT);

        // then
        assertEq(_principal(vaultA), AMOUNT, "principal recorded after rewiring");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Exit is not gated
    // ---------------------------------------------------------------------------------------------------------------

    function testShouldExitFromMemberVaultWhoseHooksWereRemoved() public {
        // given: C lent to A while A was wired, then the hook was removed from A
        _reserveEnter(vaultA, AMOUNT);
        _unwireFlowHooks(vaultA);
        vm.expectRevert(_notWired(address(vaultA), PlasmaVault.deposit.selector, address(0)));
        _reserveEnter(vaultA, 1);

        // when: C exits the whole principal
        _reserveExit(vaultA, AMOUNT);

        // then: the exit went through without a hook
        assertEq(_principal(vaultA), 0, "principal cleared");
        assertEq(usdc.balanceOf(address(vaultC)), PRINCIPAL, "C got its assets back");
    }

    // ---------------------------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------------------------

    function _notWired(address member_, bytes4 selector_, address implementation_) private pure returns (bytes memory) {
        return
            abi.encodeWithSelector(
                ReserveVaultHookWiringLib.ReserveVaultSettlementPreHookNotWired.selector,
                member_,
                selector_,
                implementation_
            );
    }

    /// @dev Wires `hook_` on every share-priced selector of `vault_` except `skip_`, which keeps its current setting
    function _wireAllExcept(PlasmaVault vault_, bytes4 skip_, address hook_) private {
        bytes4[] memory selectors = _flowSelectors();
        for (uint256 i; i < selectors.length; ++i) {
            if (selectors[i] != skip_) {
                _setPreHook(vault_, selectors[i], hook_);
            }
        }
    }

    /// @dev Grants `member_` as a substrate of the reserve market of C
    function _grantMember(address member_) private {
        bytes32[] memory substrates = new bytes32[](1);
        substrates[0] = PlasmaVaultConfigLib.addressToBytes32(member_);
        vm.prank(FUSE_MANAGER);
        PlasmaVaultGovernance(address(vaultC)).grantMarketSubstrates(RESERVE_MARKET, substrates);
    }

    function _enterInto(address member_, uint256 amount_) private {
        _execute(
            vaultC,
            address(supplyFuse),
            abi.encodeCall(ReserveVaultSupplyFuse.enter, (ReserveVaultSupplyFuseEnterData(member_, amount_)))
        );
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {IporFusionMarkets} from "../../../contracts/libraries/IporFusionMarkets.sol";
import {IPlasmaVaultGovernance} from "../../../contracts/interfaces/IPlasmaVaultGovernance.sol";
import {VenusForkTestBase} from "./VenusForkTestBase.sol";
import {VenusForkConstants as C} from "./VenusForkConstants.sol";
import {IVenusVToken} from "./VenusTestInterfaces.sol";

/// @title VenusForkSmokeTest
/// @notice IL-9833. Wiring of the Venus core pool on the four unchanged Moonwell fuses (market 64) and facts about
///         the core pool the fuses rely on.
contract VenusForkSmokeTest is VenusForkTestBase {
    function _forkBlockOffset() internal pure override returns (uint256) {
        return 40;
    }

    function testMarketIdAndFuseWiring() public {
        assertEq(IporFusionMarkets.VENUS_CORE, 64, "market id constant");
        assertEq(supplyFuse.MARKET_ID(), 64, "supply fuse market id");
        assertEq(borrowFuse.MARKET_ID(), 64, "borrow fuse market id");
        assertEq(enableFuse.MARKET_ID(), 64, "enable fuse market id");
        assertEq(balanceFuse.MARKET_ID(), 64, "balance fuse market id");
        assertEq(address(enableFuse.COMPTROLLER()), C.COMPTROLLER, "enable fuse comptroller");

        IPlasmaVaultGovernance gov = IPlasmaVaultGovernance(address(vault));
        bytes32[] memory substrates = gov.getMarketSubstrates(MARKET);
        assertEq(substrates.length, 4, "market 64 substrate count");
        assertEq(substrates[0], _b(C.V_USDT), "substrate vUSDT");
        assertEq(substrates[1], _b(C.V_USDC), "substrate vUSDC");
        assertEq(substrates[2], _b(C.V_BTC), "substrate vBTC");
        assertEq(substrates[3], _b(C.V_WBNB), "substrate vWBNB");
        assertFalse(gov.isMarketSubstrateGranted(MARKET, _b(C.V_BNB)), "vBNB is not granted");

        uint256[] memory deps = gov.getDependencyBalanceGraph(MARKET);
        assertEq(deps.length, 1, "one dependency");
        assertEq(deps[0], IporFusionMarkets.ERC20_VAULT_BALANCE, "dependency is market 7");

        _refresh();
        assertEq(_marketBalance(), 0, "empty market 64 is worth zero");
        assertEq(_supplied(C.V_USDT), 0, "no position in vUSDT");
    }

    /// @dev The supply, borrow and enable fuses are built with the same comptroller and the same minimum health factor.
    function testAllThreeFusesShareComptrollerAndMinimum() public view {
        assertEq(supplyFuse.COMPTROLLER(), C.COMPTROLLER, "supply fuse comptroller");
        assertEq(borrowFuse.COMPTROLLER(), C.COMPTROLLER, "borrow fuse comptroller");
        assertEq(address(enableFuse.COMPTROLLER()), C.COMPTROLLER, "enable fuse comptroller");

        uint256 minimum = _minHealthFactor();
        assertEq(supplyFuse.MIN_HEALTH_FACTOR(), minimum, "supply fuse minimum");
        assertEq(borrowFuse.MIN_HEALTH_FACTOR(), minimum, "borrow fuse minimum");
        assertEq(enableFuse.MIN_HEALTH_FACTOR(), minimum, "enable fuse minimum");
    }

    /// @dev The deferred health factor check runs only when the balance fuse of the market reports the marker.
    function testBalanceFuseReportsHealthCheckMarker() public view {
        assertTrue(balanceFuse.supportsHealthFactorCheckAfterExecute(), "balance fuse reports the marker");
    }

    function testVTokenUnderlyingsAndDecimalsMatchConstants() public view {
        assertEq(IVenusVToken(C.V_USDT).underlying(), C.USDT, "vUSDT underlying");
        assertEq(IVenusVToken(C.V_USDC).underlying(), C.USDC, "vUSDC underlying");
        assertEq(IVenusVToken(C.V_BTC).underlying(), C.BTCB, "vBTC underlying");
        assertEq(IVenusVToken(C.V_WBNB).underlying(), C.WBNB, "vWBNB underlying");
        assertEq(IVenusVToken(C.V_ETH).underlying(), C.ETH, "vETH underlying");
        address[5] memory tokens = [C.USDT, C.USDC, C.BTCB, C.WBNB, C.ETH];
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(_decimals(tokens[i]), 18, "token has 18 decimals");
        }
    }

    function testCorePoolUnderlyingsAreUnique() public {
        address[] memory markets = COMPTROLLER.getAllMarkets();
        emit log_named_uint("core pool markets", markets.length);

        bool hasUsdt;
        bool hasUsdc;
        bool hasBtc;
        bool hasWbnb;
        bool hasBnb;
        address[] memory seen = new address[](markets.length);
        uint256 seenCount;
        for (uint256 i; i < markets.length; ++i) {
            if (markets[i] == C.V_BNB) {
                hasBnb = true;
                continue;
            }
            if (markets[i] == C.V_USDT) hasUsdt = true;
            if (markets[i] == C.V_USDC) hasUsdc = true;
            if (markets[i] == C.V_BTC) hasBtc = true;
            if (markets[i] == C.V_WBNB) hasWbnb = true;

            address underlying = IVenusVToken(markets[i]).underlying();
            for (uint256 j; j < seenCount; ++j) {
                assertTrue(seen[j] != underlying, "two vTokens share an underlying");
            }
            seen[seenCount++] = underlying;
        }
        assertTrue(hasUsdt && hasUsdc && hasBtc && hasWbnb, "granted vTokens are core pool markets");
        assertTrue(hasBnb, "vBNB is a core pool market");
        assertEq(seenCount, markets.length - 1, "every non-vBNB market was checked");
    }

    function _decimals(address token_) private view returns (uint8) {
        (bool ok, bytes memory data) = token_.staticcall(abi.encodeWithSignature("decimals()"));
        assertTrue(ok, "decimals() call");
        return abi.decode(data, (uint8));
    }
}

// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {FuseTypes} from "../../../contracts/deploy/initialization/FuseTypes.sol";
import {FuseMetadataTypes} from "../../../contracts/deploy/initialization/FuseMetadataTypes.sol";

contract FuseTypesHyperCoreTest is Test {
    function testShouldHaveMatchingIdsAndNamesLength() public pure {
        uint16[] memory ids = FuseTypes.getAllFuseIds();
        string[] memory names = FuseTypes.getAllFuseNames();

        assertEq(ids.length, names.length, "ids and names length mismatch");
    }

    function testShouldHaveUniqueAndStrictlyIncreasingIds() public pure {
        uint16[] memory ids = FuseTypes.getAllFuseIds();

        for (uint256 i = 1; i < ids.length; i++) {
            assertGt(ids[i], ids[i - 1], "fuse ids are not strictly increasing");
        }
    }

    function testFuseIdArraysPinFullMembership() public pure {
        uint16[] memory ids = FuseTypes.getAllFuseIds();
        string[] memory names = FuseTypes.getAllFuseNames();

        assertEq(ids.length, 119, "unexpected fuse ids count");
        assertEq(names.length, 119, "unexpected fuse names count");

        // ids 1..114 are contiguous at indices 0..113; id 115 is reserved (IL-8543); id 116 is at index 114;
        // id 117 at index 115; id 118 at index 116; ids 119 and 120 are last
        for (uint256 i = 0; i < 114; i++) {
            assertEq(ids[i], uint16(i + 1), "fuse id mismatch at index");
        }
        assertEq(ids[114], 116, "fuse id at index 114 must be 116");
        assertEq(ids[115], 117, "fuse id at index 115 must be 117");
        assertEq(ids[116], 118, "fuse id at index 116 must be 118");
        assertEq(ids[117], 119, "fuse id at index 117 must be 119");
        assertEq(ids[118], 120, "last fuse id must be 120");

        string[] memory expected = new string[](119);
        expected[0] = "AAVE_V2_BALANCE_FUSE";
        expected[1] = "AAVE_V2_SUPPLY_FUSE";
        expected[2] = "AAVE_V3_BALANCE_FUSE";
        expected[3] = "AAVE_V3_SUPPLY_FUSE";
        expected[4] = "AAVE_V3_BORROW_FUSE";
        expected[5] = "BURN_REQUEST_FEE_FUSE";
        expected[6] = "SPARK_BALANCE_FUSE";
        expected[7] = "SPARK_SUPPLY_FUSE";
        expected[8] = "COMPOUND_V2_BALANCE_FUSE";
        expected[9] = "COMPOUND_V2_SUPPLY_FUSE";
        expected[10] = "COMPOUND_V3_BALANCE_FUSE";
        expected[11] = "COMPOUND_V3_SUPPLY_FUSE";
        expected[12] = "COMPOUND_V3_CLAIM_FUSE";
        expected[13] = "CURVE_CHILD_LIQUIDITY_GAUGE_BALANCE_FUSE";
        expected[14] = "CURVE_CHILD_LIQUIDITY_GAUGE_SUPPLY_FUSE";
        expected[15] = "CURVE_CHILD_LIQUIDITY_GAUGE_ERC4626_BALANCE_FUSE";
        expected[16] = "CURVE_STABLESWAP_NG_SINGLE_SIDE_BALANCE_FUSE";
        expected[17] = "CURVE_STABLESWAP_NG_SINGLE_SIDE_SUPPLY_FUSE";
        expected[18] = "CURVE_GAUGE_TOKEN_CLAIM_FUSE";
        expected[19] = "ERC20_BALANCE_FUSE";
        expected[20] = "ERC4626_BALANCE_FUSE";
        expected[21] = "ERC4626_SUPPLY_FUSE";
        expected[22] = "EULER_V2_BALANCE_FUSE";
        expected[23] = "EULER_V2_SUPPLY_FUSE";
        expected[24] = "EULER_V2_BORROW_FUSE";
        expected[25] = "EULER_V2_COLLATERAL_FUSE";
        expected[26] = "EULER_V2_CONTROLLER_FUSE";
        expected[27] = "FLUID_INSTADAPP_STAKING_BALANCE_FUSE";
        expected[28] = "FLUID_INSTADAPP_STAKING_SUPPLY_FUSE";
        expected[29] = "FLUID_INSTADAPP_CLAIM_FUSE";
        expected[30] = "FLUID_PROOF_CLAIM_FUSE";
        expected[31] = "GEARBOX_V3_FARM_BALANCE_FUSE";
        expected[32] = "GEARBOX_V3_FARM_SUPPLY_FUSE";
        expected[33] = "GEARBOX_V3_FARM_D_TOKEN_CLAIM_FUSE";
        expected[34] = "HARVEST_DO_HARD_WORK_FUSE";
        expected[35] = "MOONWELL_BALANCE_FUSE";
        expected[36] = "MOONWELL_SUPPLY_FUSE";
        expected[37] = "MOONWELL_BORROW_FUSE";
        expected[38] = "MOONWELL_ENABLE_MARKET_FUSE";
        expected[39] = "MOONWELL_CLAIM_FUSE";
        expected[40] = "MORPHO_BALANCE_FUSE";
        expected[41] = "MORPHO_BORROW_FUSE";
        expected[42] = "MORPHO_COLLATERAL_FUSE";
        expected[43] = "MORPHO_FLASH_LOAN_FUSE";
        expected[44] = "MORPHO_SUPPLY_FUSE";
        expected[45] = "MORPHO_SUPPLY_WITH_CALLBACK_DATA_FUSE";
        expected[46] = "MORPHO_CLAIM_FUSE";
        expected[47] = "PENDLE_REDEEM_PT_AFTER_MATURITY_FUSE";
        expected[48] = "PENDLE_SWAP_PT_FUSE";
        expected[49] = "PLASMA_VAULT_REQUEST_SHARES_FUSE";
        expected[50] = "PLASMA_VAULT_REDEEM_FROM_REQUEST_FUSE";
        expected[51] = "RAMSES_V2_BALANCE_FUSE";
        expected[52] = "RAMSES_V2_COLLECT_FUSE";
        expected[53] = "RAMSES_V2_MODIFY_POSITION_FUSE";
        expected[54] = "RAMSES_V2_NEW_POSITION_FUSE";
        expected[55] = "RAMSES_CLAIM_FUSE";
        expected[56] = "UNISWAP_V2_SWAP_FUSE";
        expected[57] = "UNISWAP_V3_BALANCE_FUSE";
        expected[58] = "UNISWAP_V3_COLLECT_FUSE";
        expected[59] = "UNISWAP_V3_MODIFY_POSITION_FUSE";
        expected[60] = "UNISWAP_V3_NEW_POSITION_FUSE";
        expected[61] = "UNISWAP_V3_SWAP_FUSE";
        expected[62] = "UNIVERSAL_TOKEN_SWAPPER_FUSE";
        expected[63] = "UNIVERSAL_TOKEN_SWAPPER_ETH_FUSE";
        expected[64] = "UNIVERSAL_TOKEN_SWAPPER_WITH_VERIFICATION_FUSE";
        expected[65] = "AAVE_V3_WITH_PRICE_ORACLE_BALANCE_FUSE";
        expected[66] = "FLUID_INSTADAPP_POOL_SUPPLY_FUSE";
        expected[67] = "FLUID_INSTADAPP_POOL_BALANCE_FUSE";
        expected[68] = "PENDLE_BALANCE_FUSE";
        expected[69] = "UNIVERSAL_READER_BALANCE_FUSE";
        expected[70] = "META_MORPHO_MARKET_0001_SUPPLY_FUSE";
        expected[71] = "META_MORPHO_MARKET_0001_BALANCE_FUSE";
        expected[72] = "UNISWAP_V3_SWAP_POSITIONS_BALANCE_FUSE";
        expected[73] = "COMPOUND_V3_USDC_BALANCE_FUSE";
        expected[74] = "COMPOUND_V3_WETH_BALANCE_FUSE";
        expected[75] = "ERC4626_MARKET_1_BALANCE_FUSE";
        expected[76] = "ERC4626_MARKET_2_BALANCE_FUSE";
        expected[77] = "ERC4626_MARKET_3_BALANCE_FUSE";
        expected[78] = "ERC4626_MARKET_4_BALANCE_FUSE";
        expected[79] = "ERC4626_MARKET_5_BALANCE_FUSE";
        expected[80] = "ERC4626_MARKET_6_BALANCE_FUSE";
        expected[81] = "ERC4626_MARKET_7_BALANCE_FUSE";
        expected[82] = "ERC4626_MARKET_8_BALANCE_FUSE";
        expected[83] = "ERC4626_MARKET_9_BALANCE_FUSE";
        expected[84] = "ERC4626_MARKET_10_BALANCE_FUSE";
        expected[85] = "ERC4626_MARKET_11_BALANCE_FUSE";
        expected[86] = "ERC4626_MARKET_12_BALANCE_FUSE";
        expected[87] = "ERC4626_MARKET_13_BALANCE_FUSE";
        expected[88] = "ERC4626_MARKET_14_BALANCE_FUSE";
        expected[89] = "COMPOUND_V3_USDC_SUPPLY_FUSE";
        expected[90] = "COMPOUND_V3_WETH_SUPPLY_FUSE";
        expected[91] = "ERC4626_MARKET_1_SUPPLY_FUSE";
        expected[92] = "ERC4626_MARKET_2_SUPPLY_FUSE";
        expected[93] = "ERC4626_MARKET_3_SUPPLY_FUSE";
        expected[94] = "ERC4626_MARKET_4_SUPPLY_FUSE";
        expected[95] = "ERC4626_MARKET_5_SUPPLY_FUSE";
        expected[96] = "ERC4626_MARKET_6_SUPPLY_FUSE";
        expected[97] = "ERC4626_MARKET_7_SUPPLY_FUSE";
        expected[98] = "ERC4626_MARKET_8_SUPPLY_FUSE";
        expected[99] = "ERC4626_MARKET_9_SUPPLY_FUSE";
        expected[100] = "ERC4626_MARKET_10_SUPPLY_FUSE";
        expected[101] = "ERC4626_MARKET_11_SUPPLY_FUSE";
        expected[102] = "ERC4626_MARKET_12_SUPPLY_FUSE";
        expected[103] = "ERC4626_MARKET_13_SUPPLY_FUSE";
        expected[104] = "ERC4626_MARKET_14_SUPPLY_FUSE";
        expected[105] = "COMPOUND_V3_USDC_BORROW_FUSE";
        expected[106] = "COMPOUND_V3_USDC_WITH_PRICE_ORACLE_BALANCE_FUSE";
        expected[107] = "HyperCoreDepositFuse";
        expected[108] = "HyperCoreMarginFuse";
        expected[109] = "HyperCoreSendFuse";
        expected[110] = "HyperCoreOrderFuse";
        expected[111] = "HyperCoreCancelFuse";
        expected[112] = "HyperCoreBuilderFeeFuse";
        expected[113] = "HyperCoreBalanceFuse";
        expected[114] = "HyperCoreMultiMarketOrderFuse";
        expected[115] = "HyperCoreSpotOrderFuse";
        expected[116] = "HyperCoreAccountModeFuse";
        expected[117] = "HyperCoreHypeBridgeFuse";
        expected[118] = "HyperCoreHypeBridgeCreateFuse";

        for (uint256 i = 0; i < expected.length; i++) {
            assertEq(names[i], expected[i], "fuse name mismatch at index");
        }
        assertEq(names[114], FuseTypes.HYPERCORE_MULTI_MARKET_ORDER_FUSE_NAME, "fuse name at index 114 mismatch");
        assertEq(names[115], FuseTypes.HYPERCORE_SPOT_ORDER_FUSE_NAME, "fuse name at index 115 mismatch");
        assertEq(names[116], FuseTypes.HYPERCORE_ACCOUNT_MODE_FUSE_NAME, "fuse name at index 116 mismatch");
        assertEq(names[117], FuseTypes.HYPERCORE_HYPE_BRIDGE_FUSE_NAME, "fuse name at index 117 mismatch");
        assertEq(names[118], FuseTypes.HYPERCORE_HYPE_BRIDGE_CREATE_FUSE_NAME, "last fuse name mismatch");
    }

    function testShouldMapHyperCoreDepositFuseIdToName() public pure {
        _assertIdMapsToName(FuseTypes.HYPERCORE_DEPOSIT_FUSE_ID, FuseTypes.HYPERCORE_DEPOSIT_FUSE_NAME);
    }

    function testShouldMapHyperCoreMarginFuseIdToName() public pure {
        _assertIdMapsToName(FuseTypes.HYPERCORE_MARGIN_FUSE_ID, FuseTypes.HYPERCORE_MARGIN_FUSE_NAME);
    }

    function testShouldMapHyperCoreSendFuseIdToName() public pure {
        _assertIdMapsToName(FuseTypes.HYPERCORE_SEND_FUSE_ID, FuseTypes.HYPERCORE_SEND_FUSE_NAME);
    }

    function testShouldMapHyperCoreOrderFuseIdToName() public pure {
        _assertIdMapsToName(FuseTypes.HYPERCORE_ORDER_FUSE_ID, FuseTypes.HYPERCORE_ORDER_FUSE_NAME);
    }

    function testShouldMapHyperCoreCancelFuseIdToName() public pure {
        _assertIdMapsToName(FuseTypes.HYPERCORE_CANCEL_FUSE_ID, FuseTypes.HYPERCORE_CANCEL_FUSE_NAME);
    }

    function testShouldMapHyperCoreBuilderFeeFuseIdToName() public pure {
        _assertIdMapsToName(FuseTypes.HYPERCORE_BUILDER_FEE_FUSE_ID, FuseTypes.HYPERCORE_BUILDER_FEE_FUSE_NAME);
    }

    function testShouldMapHyperCoreBalanceFuseIdToName() public pure {
        _assertIdMapsToName(FuseTypes.HYPERCORE_BALANCE_FUSE_ID, FuseTypes.HYPERCORE_BALANCE_FUSE_NAME);
    }

    function testShouldMapHyperCoreMultiMarketOrderFuseIdToName() public pure {
        _assertIdMapsToName(
            FuseTypes.HYPERCORE_MULTI_MARKET_ORDER_FUSE_ID,
            FuseTypes.HYPERCORE_MULTI_MARKET_ORDER_FUSE_NAME
        );
    }

    function testShouldMapHyperCoreSpotOrderFuseIdToName() public pure {
        assertEq(FuseTypes.HYPERCORE_SPOT_ORDER_FUSE_ID, 117, "spot order fuse id must be 117");
        assertEq(FuseTypes.HYPERCORE_SPOT_ORDER_FUSE_NAME, "HyperCoreSpotOrderFuse", "spot order fuse name mismatch");
        _assertIdMapsToName(FuseTypes.HYPERCORE_SPOT_ORDER_FUSE_ID, FuseTypes.HYPERCORE_SPOT_ORDER_FUSE_NAME);
    }

    function testShouldMapHyperCoreAccountModeFuseIdToName() public pure {
        assertEq(FuseTypes.HYPERCORE_ACCOUNT_MODE_FUSE_ID, 118, "account mode fuse id must be 118");
        assertEq(
            FuseTypes.HYPERCORE_ACCOUNT_MODE_FUSE_NAME,
            "HyperCoreAccountModeFuse",
            "account mode fuse name mismatch"
        );
        _assertIdMapsToName(FuseTypes.HYPERCORE_ACCOUNT_MODE_FUSE_ID, FuseTypes.HYPERCORE_ACCOUNT_MODE_FUSE_NAME);
    }

    function testShouldMapHyperCoreHypeBridgeFuseIdsToNames() public pure {
        assertEq(FuseTypes.HYPERCORE_HYPE_BRIDGE_FUSE_ID, 119, "hype bridge fuse id must be 119");
        assertEq(
            FuseTypes.HYPERCORE_HYPE_BRIDGE_FUSE_NAME,
            "HyperCoreHypeBridgeFuse",
            "hype bridge fuse name mismatch"
        );
        _assertIdMapsToName(FuseTypes.HYPERCORE_HYPE_BRIDGE_FUSE_ID, FuseTypes.HYPERCORE_HYPE_BRIDGE_FUSE_NAME);

        assertEq(FuseTypes.HYPERCORE_HYPE_BRIDGE_CREATE_FUSE_ID, 120, "hype bridge create fuse id must be 120");
        assertEq(
            FuseTypes.HYPERCORE_HYPE_BRIDGE_CREATE_FUSE_NAME,
            "HyperCoreHypeBridgeCreateFuse",
            "hype bridge create fuse name mismatch"
        );
        _assertIdMapsToName(
            FuseTypes.HYPERCORE_HYPE_BRIDGE_CREATE_FUSE_ID,
            FuseTypes.HYPERCORE_HYPE_BRIDGE_CREATE_FUSE_NAME
        );
    }

    function testShouldHaveHyperCoreMultiMarketOrderFuseId116Present() public pure {
        uint16[] memory ids = FuseTypes.getAllFuseIds();

        assertEq(FuseTypes.HYPERCORE_MULTI_MARKET_ORDER_FUSE_ID, 116, "multi market order fuse id must be 116");

        bool found = false;
        for (uint256 i = 0; i < ids.length; i++) {
            if (ids[i] == 116) {
                found = true;
                break;
            }
        }
        assertTrue(found, "fuse id 116 not present");
    }

    function testShouldNotExposeReservedHyperCoreSettlementFuseId115() public pure {
        uint16[] memory ids = FuseTypes.getAllFuseIds();

        for (uint256 i = 0; i < ids.length; i++) {
            assertTrue(ids[i] != 115, "fuse id 115 is reserved (removed HyperCoreSettlementFuse, IL-8543)");
        }
    }

    function testShouldHaveHyperCoreIds108To114Present() public pure {
        uint16[] memory ids = FuseTypes.getAllFuseIds();

        uint16[7] memory expectedIds = [
            uint16(108),
            uint16(109),
            uint16(110),
            uint16(111),
            uint16(112),
            uint16(113),
            uint16(114)
        ];

        for (uint256 i = 0; i < expectedIds.length; i++) {
            bool found = false;
            for (uint256 j = 0; j < ids.length; j++) {
                if (ids[j] == expectedIds[i]) {
                    found = true;
                    break;
                }
            }
            assertTrue(found, "expected HyperCore fuse id not present");
        }
    }

    function testShouldExposeHyperCoreProtocolMetadataCode() public pure {
        assertEq(FuseMetadataTypes.FUSE_METADATA_PROTOCOL_INFO_HYPERCORE_CODE, "HYPERCORE");
    }

    function _assertIdMapsToName(uint16 expectedId, string memory expectedName) internal pure {
        uint16[] memory ids = FuseTypes.getAllFuseIds();
        string[] memory names = FuseTypes.getAllFuseNames();

        bool found = false;
        for (uint256 i = 0; i < ids.length; i++) {
            if (ids[i] == expectedId) {
                found = true;
                assertEq(names[i], expectedName, "id/name index mismatch");
                break;
            }
        }
        assertTrue(found, "expected fuse id not found in getAllFuseIds()");
    }
}

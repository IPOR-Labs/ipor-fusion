// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.30;

/// @title Predefined markets used in the IPOR Fusion protocol
/// @notice For documentation purposes: When new markets are added by authorized property of PlasmaVault during runtime, they should be added and described here as well.
library IporFusionMarkets {
    /// @dev AAVE V3 market
    uint256 public constant AAVE_V3 = 1;

    /// @dev Compound V3 market USDC
    uint256 public constant COMPOUND_V3_USDC = 2;

    /// @dev Gearbox V3 market
    uint256 public constant GEARBOX_POOL_V3 = 3;
    /// @dev if this marketId is added to the PlasmaVault, one need add dependence graph with balance of GEARBOX_POOL_V3
    uint256 public constant GEARBOX_FARM_DTOKEN_V3 = 4;

    /// @dev Fluid Instadapp market
    uint256 public constant FLUID_INSTADAPP_POOL = 5;
    uint256 public constant FLUID_INSTADAPP_STAKING = 6;

    uint256 public constant ERC20_VAULT_BALANCE = 7;

    /// @dev if this marketId is added to the PlasmaVault, one need add dependence graph with balance of ERC20_VAULT_BALANCE
    uint256 public constant UNISWAP_SWAP_V3_POSITIONS = 8;

    /// @dev Uniswap market
    /// @dev if this marketId is added to the PlasmaVault, one need add dependence graph with balance of ERC20_VAULT_BALANCE
    uint256 public constant UNISWAP_SWAP_V2 = 9;
    /// @dev if this marketId is added to the PlasmaVault, one need add dependence graph with balance of ERC20_VAULT_BALANCE
    uint256 public constant UNISWAP_SWAP_V3 = 10;

    /// @dev Euler market. A vault that borrows an asset other than its underlying on Euler needs that token as a substrate of
    ///      ERC20_VAULT_BALANCE (7) and a dependency edge EULER_V2 (11) -> ERC20_VAULT_BALANCE (7), so that borrowing,
    ///      withdrawing and instant withdraw refresh the token balance together with the Euler market
    uint256 public constant EULER_V2 = 11;

    /// @dev universal token swapper, one need add dependence graph with balance of ERC20_VAULT_BALANCE
    uint256 public constant UNIVERSAL_TOKEN_SWAPPER = 12;

    /// @dev Universal token swapper V2, one need add dependence graph with balance of ERC20_VAULT_BALANCE
    /// @dev Substrate type: UniversalTokenSwapperSubstrateType (Token, Target or Slippage)
    /// @dev Substrate layout (bytes32): [0:1] type (1 byte) | [1:32] data (31 bytes) - see UniversalTokenSwapperSubstrateLib
    /// @dev Substrate values:
    ///      - Token: Allowed token addresses for swapping - tokenIn, tokenOut and dust-check tokens
    ///        (encoded with UniversalTokenSwapperSubstrateLib.encodeTokenSubstrate)
    ///      - Target: Allowed DEX/target addresses that can be called during a swap
    ///        (encoded with UniversalTokenSwapperSubstrateLib.encodeTargetSubstrate)
    ///      - Slippage: Custom slippage limit in WAD, uint248, 1e18 = 100%
    ///        (encoded with UniversalTokenSwapperSubstrateLib.encodeSlippageSubstrate)
    uint256 public constant UNIVERSAL_TOKEN_SWAPPER_V2 = 12_02;

    /// @dev Compound V3 market USDT
    uint256 public constant COMPOUND_V3_USDT = 13;

    /// @dev Morpho market
    uint256 public constant MORPHO = 14;

    /// @dev Spark market
    uint256 public constant SPARK = 15;

    /// @dev Curve market
    uint256 public constant CURVE_POOL = 16;
    uint256 public constant CURVE_LP_GAUGE = 17;

    uint256 public constant RAMSES_V2_POSITIONS = 18;

    /// @dev Morpho flash loan market, one need add dependence graph with balance of ERC20_VAULT_BALANCE
    uint256 public constant MORPHO_FLASH_LOAN = 19;

    /// @dev AAVE V3 lido market
    uint256 public constant AAVE_V3_LIDO = 20;

    /// @dev Moonwell market
    uint256 public constant MOONWELL = 21;

    /// @dev Morpho rewards market
    uint256 public constant MORPHO_REWARDS = 22;

    /// @dev Pendle market
    uint256 public constant PENDLE = 23;

    /// @dev Fluid rewards market
    uint256 public constant FLUID_REWARDS = 24;

    /// @dev Curve gauge ERC4626 market
    uint256 public constant CURVE_GAUGE_ERC4626 = 25;

    /// @dev Compound V3 market WETH
    uint256 public constant COMPOUND_V3_WETH = 26;

    uint256 public constant HARVEST_HARD_WORK = 27;

    /// @dev TAC staking market
    uint256 public constant TAC_STAKING = 28;

    /// @dev Liquity V2 market
    uint256 public constant LIQUITY_V2 = 29;

    uint256 public constant AERODROME = 30;

    /// @dev Velodrome Superchain market
    uint256 public constant VELODROME_SUPERCHAIN = 31;

    /// @dev Velodrome Superchain Slipstream market
    /// @dev Substrate type: VelodromeSuperchainSlipstreamSubstrate
    uint256 public constant VELODROME_SUPERCHAIN_SLIPSTREAM = 32;

    /// @dev Velodrome Superchain Slipstream market
    /// @dev Substrate type: AerodromeSlipstreamSubstrate
    uint256 public constant AREODROME_SLIPSTREAM = 33;

    /// @dev StakeDaoV2 market
    /// @dev Substrate type: address
    /// @dev Substrate values: address of the Stake DAO Reward Vault contract
    uint256 public constant STAKE_DAO_V2 = 34;

    /// @dev Silo Finance V2 market
    /// @dev Substrate type: address
    /// @dev Substrate values: address of the Silo Config contract
    uint256 public constant SILO_V2 = 35;

    /// @dev Balancer market
    /// @dev Substrate type: BalancerSubstrate (pool or gauge addresses)
    /// @dev Substrate values: Balancer pool or gauge addresses
    /// @dev Supports both Balancer pools and liquidity gauges for LP token management
    uint256 public constant BALANCER = 36;

    /// @dev Yield Basis LT market
    /// @dev Substrate type: address
    /// @dev Substrate values: Yield Basis LT tokens addresses
    uint256 public constant YIELD_BASIS_LT = 37;

    /// @dev Enso Finance market
    /// @dev Substrate type: EnsoSubstrate
    /// @dev Substrate values: Encoded combination of target address and function selector
    /// @dev Example substrate encoding:
    ///      - For token transfers: EnsoSubstrateLib.encode(Substrate({
    ///          target_: USDC,
    ///          functionSelector_: ERC20.transfer.selector
    ///        }))
    ///      - For swaps: EnsoSubstrateLib.encode(Substrate({
    ///          target_: swapTarget,
    ///          functionSelector_: ISwap.swap.selector
    ///        }))
    /// @dev Used for executing Enso Finance operations via EnsoExecutor contract
    /// @dev Supports token transfers, swaps and other operations defined in DelegateEnsoShortcuts

    uint256 public constant ENSO = 38;

    /// @dev Ebisu market
    /// @dev Substrate type: EbisuZapperSubstrate

    uint256 public constant EBISU = 39;

    /// @dev Async Action market
    /// @dev Substrate type: AsyncActionFuseSubstrate
    /// @dev Substrate values: Three types of substrates are supported:
    ///      - ALLOWED_AMOUNT_TO_OUTSIDE: Limits on asset amounts that can be transferred to AsyncExecutor
    ///        Encoded as: AsyncActionFuseLib.encodeAsyncActionFuseSubstrate(AsyncActionFuseSubstrate({
    ///          substrateType: AsyncActionFuseSubstrateType.ALLOWED_AMOUNT_TO_OUTSIDE,
    ///          data: AsyncActionFuseLib.encodeAllowedAmountToOutside(AllowedAmountToOutside({
    ///            asset: tokenAddress,
    ///            amount: maxAmount (uint88, max 2^88 - 1)
    ///          }))
    ///        }))
    ///      - ALLOWED_TARGETS: Permitted target addresses and function selectors for execution
    ///        Encoded as: AsyncActionFuseLib.encodeAsyncActionFuseSubstrate(AsyncActionFuseSubstrate({
    ///          substrateType: AsyncActionFuseSubstrateType.ALLOWED_TARGETS,
    ///          data: AsyncActionFuseLib.encodeAllowedTargets(AllowedTargets({
    ///            target: contractAddress,
    ///            selector: functionSelector
    ///          }))
    ///        }))
    ///      - ALLOWED_EXIT_SLIPPAGE: Maximum slippage threshold for balance validation (18-decimal fixed-point, 1e18 = 100%)
    ///        Encoded as: AsyncActionFuseLib.encodeAsyncActionFuseSubstrate(AsyncActionFuseSubstrate({
    ///          substrateType: AsyncActionFuseSubstrateType.ALLOWED_EXIT_SLIPPAGE,
    ///          data: AsyncActionFuseLib.encodeAllowedSlippage(AllowedSlippage({
    ///            slippage: slippageValue (uint248, max 2^248 - 1)
    ///          }))
    ///        }))
    /// @dev Used for executing asynchronous multi-step operations via AsyncExecutor contract
    /// @dev Validates token transfers and target/selector combinations against granted substrates before execution
    /// @dev Supports batch execution of multiple calls with ETH value forwarding
    uint256 public constant ASYNC_ACTION = 40;

    /// @dev Morpho liquidity in markets market
    uint256 public constant MORPHO_LIQUIDITY_IN_MARKETS = 41;

    /// @dev Odos Swapper market for optimized token swapping via Odos Smart Order Routing V3
    /// @dev Substrate type: OdosSubstrateType (Token or Slippage)
    /// @dev Substrate values:
    ///      - Token: Allowed token addresses for swapping (encoded with OdosSubstrateLib.encodeTokenSubstrate)
    ///      - Slippage: Custom slippage limit in WAD (encoded with OdosSubstrateLib.encodeSlippageSubstrate)
    /// @dev Used for executing Odos swaps via OdosSwapExecutor contract
    uint256 public constant ODOS_SWAPPER = 42;

    /// @dev Velora Swapper market for optimized token swapping via Velora/ParaSwap Augustus v6.2
    /// @dev Substrate type: VeloraSubstrateType (Token or Slippage)
    /// @dev Substrate values:
    ///      - Token: Allowed token addresses for swapping (encoded with VeloraSubstrateLib.encodeTokenSubstrate)
    ///      - Slippage: Custom slippage limit in WAD (encoded with VeloraSubstrateLib.encodeSlippageSubstrate)
    /// @dev Used for executing Velora swaps via VeloraSwapExecutor contract
    uint256 public constant VELORA_SWAPPER = 43;

    /// @dev SparkLend market (Aave V3 fork) - supply/borrow lending on Ethereum mainnet
    /// @dev Integrated via Aave V3 fuses pointed at SparkLend's PoolAddressesProvider
    ///      (0x02C3eA4e34C0cBd694D2adFa2c690EECbC1793eE, Ethereum mainnet):
    ///      - Supply:     AaveV3SupplyFuse
    ///      - Borrow:     AaveV3BorrowFuse
    ///      - Collateral: AaveV3CollateralFuse (toggles asset as collateral / eMode)
    ///      - Balance:    AaveV3WithPriceOracleMiddlewareBalanceFuse (net = aToken supply - debt, priced via PriceOracleMiddleware)
    /// @dev Substrates: underlying ERC20 asset addresses listed on SparkLend (e.g. DAI, USDC, USDS, WETH, wstETH).
    ///      Each asset to be supplied, borrowed or used as collateral must be granted as a substrate for this market.
    uint256 public constant SPARK_LEND = 44;

    /// @dev Midas RWA market (mTBILL, mBASIS)
    /// @dev Substrate type: MidasSubstrateType (M_TOKEN, DEPOSIT_VAULT, REDEMPTION_VAULT, INSTANT_REDEMPTION_VAULT, ASSET)
    /// @dev Substrate values: Encoded combination of type flag and address (see MidasSubstrateLib)
    uint256 public constant MIDAS = 45;

    /// @dev Napier market
    uint256 public constant NAPIER = 46;

    /// @dev Dolomite market
    /// @dev Substrate type: DolomiteSubstrate (asset, subAccountId, canBorrow)
    /// @dev Substrate values: Encoded combination of asset address, sub-account ID, and borrow permission
    uint256 public constant DOLOMITE = 47;

    /// @dev Sky LitePSM market - converts USDC to yield-bearing sUSDS via LitePSMWrapper (zero-fee USDC<->USDS conversion + sUSDS ERC4626 deposit)
    /// @dev Balance fuse: ZeroBalanceFuse (this market holds no assets directly; sUSDS balance tracked on a separate market via Erc4626BalanceFuse)
    /// @dev Substrates: none
    uint256 public constant LITE_PSM = 48;

    /// @dev Aave V4 Hub & Spoke market (one market for every Spoke; no E-Mode in Aave V4)
    /// @dev Substrate type: AaveV4SubstrateType.Reserve - one substrate per Aave V4 reserve the vault may use
    /// @dev Substrate value: AaveV4SubstrateLib.encodeReserve(spoke, reserveId, isCollateral, canBorrow)
    ///      bytes32 layout: [255..248] type = 0x01 | [247..88] spoke address | [87..56] reserveId (uint32)
    ///                      | [55..48] flags (bit0 isCollateral, bit1 canBorrow) | [47..0] zero
    ///      - any grant for (spoke, reserveId): supply, withdraw, repay, disable collateral
    ///      - isCollateral: reserve may be enabled as collateral (AaveV4CollateralFuse)
    ///      - canBorrow: reserve may be borrowed (AaveV4BorrowFuse)
    ///      - instant withdraw only from reserves granted without isCollateral
    ///      The same underlying can be listed twice on one Spoke (e.g. USDC via Prime and Core hubs on Bluechip),
    ///      which is why the reserve id - not the asset - identifies the market.
    uint256 public constant AAVE_V4 = 49;

    /// @dev External State market — generic integration family for off-chain strategies
    ///      operated under custodian dual-approval. One vault hosts at most one External State
    ///      integration via this fuse family
    ///      (see ExternalStateExecutorStorageLib.ExternalStateMultipleMarketsNotSupported).
    ///
    /// @dev Balance fuse: ExternalStateBalanceFuse (reads cached per-balance-account values from
    ///      ExternalStateExecutor; no on-chain price oracle for the off-chain leg — values are
    ///      written by 2-of-N custodians via propose/confirm).
    ///
    /// @dev Substrate types (encoded via ExternalStateSubstrateLib; first byte = type tag):
    ///      - ASSET                — ERC20 token transferred from vault into the executor on enter
    ///                               and from executor back to vault on exit (e.g. USDC, USDT).
    ///      - BALANCE_ACCOUNT      — off-chain account whose underlying balance is tracked
    ///                               (e.g. a custodian sub-account holding T-Bills).
    ///      - CUSTODIAN            — EOA / multisig authorized to propose or confirm balance updates.
    ///      - TARGET               — contract address that ExternalStateOperationFuse is allowed to call
    ///                               from the executor context (e.g. an issuer's mint/redeem router).
    ///      - STALENESS_MAX        — maximum age (seconds) of the oldest balance update before the
    ///                               pre-hook blocks user operations.
    ///      - BIG_CHANGE_BPS       — basis-points threshold; a custodian confirm that moves total
    ///                               balance by more than this trips the pre-hook pause flag.
    ///      - DUST_THRESHOLD       — maximum residual executor balance (as percent of one base token,
    ///                               100 = one whole token) tolerated during propose / confirm.
    ///      - MIN_UPDATE_INTERVAL  — minimum seconds between successive confirms for the same
    ///                               balance account.
    ///
    /// @dev Example configuration for a USDC-backed T-Bill strategy:
    ///      one ASSET (USDC), two CUSTODIAN multisigs (proposer + confirmer), three BALANCE_ACCOUNT
    ///      addresses (one per custody sub-account), one TARGET (issuer's mint contract), plus the
    ///      four singleton parameters (STALENESS_MAX, BIG_CHANGE_BPS, DUST_THRESHOLD, MIN_UPDATE_INTERVAL).
    uint256 public constant EXTERNAL_STATE = 50;

    /// @dev Reservoir Agua Global Carry Vault market (aguaUSDCgc).
    ///      Synchronous 4626-compliant deposit, asynchronous (request -> complete) exit with an
    ///      optional fee-charging early-redemption path. Substrate types are encoded via
    ///      AguaSubstrateLib: VAULT (the Agua vault, which is also its own share token) and
    ///      ASSET (the allowed deposit/redemption asset, e.g. USDC).
    uint256 public constant AGUA_GLOBAL_CARRY = 51;

    /// @dev Term Finance market - fixed-rate, fixed-term repo (lender AND borrower sides)
    /// @dev Substrate type: TYPE-byte encoded bytes32 via `TermFinanceSubstrateLib`
    /// @dev Substrate values:
    ///      - TYPE 0x00 SERVICER: `TermRepoServicer` proxy addresses (upper byte = 0x00,
    ///        backward-compatible with raw `addressToBytes32(servicer)` from lender side)
    ///      - TYPE 0x01 COLLATERAL_TOKEN: ERC20 collateral token addresses accepted by a
    ///        borrower's TermRepoCollateralManager (upper byte = 0x01)
    /// @dev Balance fuse: TermFinanceBalanceFuse with per-servicer unsigned aggregation across 5 legs:
    ///      held repo tokens (+), pending offers (+), pending bids (+), locked collateral (+),
    ///      debt PV (-). Every servicer is floored at 0 on its own (limited liability of a Term Repo) and
    ///      repo tokens of a servicer are netted with its own debt; after maturity a repo token is valued at
    ///      face x the servicer's recovery ratio (`shortfallHaircutMantissa`). No external self-call is used (under delegatecall `address(this)` is
    ///      the vault, so `try this.fn(...)` would hit the vault fallback); instead each foreign
    ///      Term Finance read is wrapped in its own per-call try/catch, degrading an UNTRACKED
    ///      servicer leg to 0 on revert. A TRACKED leg re-raises (`*PriceZeroForTracked`,
    ///      `*DebtReadFailedForTrackedServicer`, `*DebtRateFailedForTrackedServicer`) to freeze
    ///      share math. Per-servicer saturation at MAX_VALUE_PER_LEG_UINT = 1e36 USD-WAD.
    /// @dev if this marketId is added to the PlasmaVault, one need add dependence graph with
    ///      balance of ERC20_VAULT_BALANCE — purchase tokens (USDC/WETH) are returned to the
    ///      vault on `RedeemFuse.enter`, `OfferFuse.exit` (pre-reveal cancel), `BidFuse.exit`
    ///      (unlock bid), `CollateralFuse.exit` (unlock collateral), and on bid clearing
    ///      (loan disbursement); the vault's ERC20 balance must be re-evaluated atomically
    ///      with TERM_FINANCE on every action that exits the position.
    uint256 public constant TERM_FINANCE = 52;

    /// @dev Uniswap V4 concentrated liquidity positions market
    /// @dev Substrates (two-level whitelist, see UniswapV4SubstrateLib):
    ///      - PoolId (raw bytes32, keccak256(abi.encode(PoolKey))) — transitively whitelists the
    ///        pool's hook address, fee tier and tick spacing (all part of the PoolKey)
    ///      - token addresses (substrate-as-asset) for both pool currencies, required for
    ///        price-oracle valuation and asset distribution protection
    /// @dev Native-currency pools (currency0 == address(0)) are not supported; use WETH pools
    uint256 public constant UNISWAP_V4 = 53;

    /// @dev Polygon sPOL unstake market (Ethereum mainnet) — values POL pending in the sPOLController
    ///      unstake cooldown queue (~80 checkpoints / ~3 days, driven by the Polygon StakeManager).
    /// @dev Market ID is intentionally out of sequence: the mainnet fuses were deployed with
    ///      MARKET_ID = 424243 (0x67933) baked in as an immutable, so this constant must match the deployments.
    /// @dev Fuses (Ethereum mainnet deployments, v3 executor generation):
    ///      - SPOLUnstakeFuse (enter = sellSPOL, exit = withdrawPOL, sweep): 0x1faffa606D0674728Cf20763b94F99A1156C61cc
    ///      - SPOLBalanceFuse (balance fuse of this market):                0x2170717E80999f8D2F8168282c419bB1D8Bc7faa
    ///      - ReadSPOLUnstakeExecutor (keeper lens, not a fuse):            0x830Fcaf08fA48D9270355Ddc836A4CCf20900916
    /// @dev SUPERSEDED, do NOT wire: v2 SPOLUnstakeFuse 0xF7379E4D945B2CAA89630d4F81a7A3863629Fd02 and
    ///      v1 SPOLBalanceFuse 0x69A206f638019e3a419CF3408991df9E87538949. With the vault itself as the
    ///      controller-side user, a permissionless withdrawPOL(vault) lands POL in the vault wallet outside
    ///      execute() while this market still reports the claim as pending, which double-counts it in totalAssets.
    /// @dev External protocol (github.com/0xPolygon/sPOL-contracts, Ethereum mainnet):
    ///      - sPOLController (substrate of this market):                0xEaadA411F2600570796c341552b9869DA708a28B
    ///      - sPOL token:                                               0x3B790d651e950497c7723D47B24E6f61534f7969
    ///      - POL token:                                                0x455e53CBB86018Ac2B8092FdCd39d8444aFFC3F6
    ///      - Polygon StakeManagerProxy (epoch / withdrawalDelay = 80): 0x5e3Ef299fDDf15eAa0432E6e66473ace8c13D908
    /// @dev Substrate type: address
    /// @dev Substrate values: the single sPOLController the vault may unstake through (SPOLBalanceFuse
    ///      reverts with SPOLBalanceFuseMultipleSubstratesNotSupported if more than one is granted)
    /// @dev Executor model: SPOLUnstakeFuse routes sellSPOL / withdrawPOL through a per-vault
    ///      SPOLUnstakeExecutor (onlyPlasmaVault, deployed lazily on the first enter, address kept in the
    ///      vault-local ERC-7201 slot "io.ipor.spolUnstake.Executor"). The executor, not the vault, is
    ///      msg.sender on the controller, so it owns the unstake queue.
    /// @dev Balance fuse semantics: sums the executor's open unstake nonces on the controller (in-cooldown +
    ///      matured-but-unclaimed, via controller.getUserOpenNonces(executor)) plus any POL already held by
    ///      the executor, priced with PriceOracleMiddleware using controller.polToken(). Queued amounts are
    ///      POL-denominated and FIXED at sellSPOL time (convertSPOLtoPOL at the sell-time rate).
    /// @dev Required configuration:
    ///      - SPOLBalanceFuse as the balance fuse of this market, sPOLController granted as substrate;
    ///      - sPOL granted as substrate of ERC20_VAULT_BALANCE (the vault wallet holds sPOL before unstaking);
    ///      - dependency graph: this market -> ERC20_VAULT_BALANCE (enter moves wallet sPOL into the pending
    ///        queue and exit/sweep move POL back to the wallet, so both markets must re-evaluate together);
    ///      - POL and sPOL price sources configured in the vault's PriceOracleMiddleware.
    /// @dev Exit semantics: exit calls withdrawPOL through the executor and forwards only the freshly
    ///      claimed POL delta to the vault. The controller reverts with NoOpenNonces / NoNoncesReady when
    ///      the queue is empty or nothing has matured, and those reverts bubble up. Claims are FIFO and stop
    ///      at the first non-matured nonce.
    /// @dev Third-party claims: sPOLController.withdrawPOL(address) is permissionless. A claim made for the
    ///      executor parks the POL on the executor, where SPOLBalanceFuse still counts it, so totalAssets
    ///      stays unchanged. The sweep action moves that POL (or any token donated to the executor)
    ///      into the vault wallet.
    uint256 public constant SPOL_UNSTAKE = 424_243;

    /// @dev Crosschain market - a PlasmaVault deploys capital into PlasmaVaults on remote chains via a
    ///      fuse-driven crosschain layer. Two transports are supported: Stargate V2 (LayerZero V2) and
    ///      Chainlink CCIP.
    /// @dev Substrate type: typed bytes32 via `CrosschainSubstrateLib`
    /// @dev Substrate values:
    ///      - EXECUTOR: the crosschain executor address(es) (Stargate or CCIP) the fuses are allowed to drive
    ///        and value; the executor's `MANAGER()` must equal the PlasmaVault (asserted in the fuses).
    ///      - REMOTE_VAULT: a (chainId, remote PlasmaVault) pair; the command fuses validate command targets
    ///        and dispatcher allowlist updates against it. The allowlist is also enforced on the destination
    ///        dispatcher.
    /// @dev Balance fuse: `CrosschainBalanceFuse` reads `executor.getBalance()` for each granted EXECUTOR
    ///      (in that executor's ASSET decimals) and converts it to USD-WAD via `IPriceOracleMiddleware`,
    ///      mirroring `AsyncActionBalanceFuse`.
    /// @dev A crosschain NAV validation pre-hook (staleness / blocked-chain fail-closed) gates the
    ///      source PlasmaVault's share-price-sensitive selectors, mirroring `RWAPausePreHook`.
    /// @dev Fuse family overview: contracts/fuses/crosschain/README.md
    /// @dev An executor whose `ASSET()` is not the vault underlying delivers a token that leaves this market's value on
    ///      claim. It is valued again only through ERC20_VAULT_BALANCE (7): the FUSE_MANAGER must grant the token there and
    ///      add the dependency edge CROSSCHAIN (54) -> ERC20_VAULT_BALANCE (7), otherwise NAV is understated until
    ///      market 7 is refreshed (IL-9688).
    uint256 public constant CROSSCHAIN = 54;

    /// @dev HyperCore positions and actions through the HyperEVM CoreWriter and read precompiles.
    /// @dev Substrate types: HyperCoreSubstrateLib.SubstrateType (SpotToken = 1, PerpMarket = 2, Destination = 3,
    ///      Builder = 4, Config = 5, SendCap = 6, PerpPositionCap = 7; 0 is Undefined and invalid).
    /// @dev Substrate encoding: every substrate is one bytes32 word built and parsed ONLY by HyperCoreSubstrateLib
    ///      (use its encode* / decode* helpers, never hand-pack). Bits 255..248 hold the SubstrateType; bits
    ///      247..0 hold the type-specific data; every unused data bit must be zero or decode reverts with
    ///      HyperCoreInvalidSubstrate. Data layouts (bit ranges inside the 256-bit word):
    ///      - SpotToken: tokenIndex uint64 in 223..160, evmAsset address in 159..0 (bits 247..224 zero).
    ///      - PerpMarket: asset uint32 in 247..216, maxNotionalUsd6 uint88 in 215..128 (per-order cap, USD 6
    ///        decimals), reduceOnlyRequired in bit 120 (0 or 1); bits 127..121 and 119..0 zero.
    ///      - Destination: address in 159..0 (bits 247..160 zero); a granted spot-send / transfer target.
    ///      - Builder: maxFeeRateDecibps uint64 in 223..160, builder address in 159..0 (bits 247..224 zero).
    ///      - Config: ConfigKey uint8 in 247..240, value uint240 in 239..0. ConfigKey values: 1 WindowTransferSeconds,
    ///        2 WindowOrderSeconds (reserved, ignored since IL-8543), 3 MaxUsdClassTransferUsd6, 4 PerpDexIds
    ///        (bitmap of enabled HIP-3 dex indices, bit n = dex n, dex 0 is implicit), 5 SettlementMode (reserved,
    ///        ignored since IL-8543), 6 SpotSendBridgeEnabled, 7 TransferTimeoutSeconds,
    ///        8 ActivationFeeAllowanceUsdcWei, 9 MaxNavJumpBps, 10 MaxMarkOracleDeviationBps, 11 NavJumpFloorUsd6,
    ///        12 NavZeroBaselineCapUsd6 (optional USD6 cap on the live Core value while the stored market value is
    ///        zero; grant it only after the whole HyperCore fuse and pre-hook set is swapped). A key may be
    ///        granted at most once; key 0 and keys above 12 are invalid.
    ///      - SendCap: tokenIndex uint64 in 191..128, maxWei uint128 in 127..0 (bits 247..192 zero); one per token.
    ///      - PerpPositionCap: asset uint32 in 247..216, maxPositionNotionalUsd6 uint88 in 215..128 (aggregate
    ///        position cap, USD 6 decimals), bits 127..0 zero; one per asset.
    /// @dev The vault account is its own HyperCore address; encode helpers live in HyperCoreSubstrateLib.
    uint256 public constant HYPERCORE = 55;

    /// @dev Compound V3 Institutional USDC market (ciUSDCv3) on Ethereum, Comet 0x207158a267CBD2598BB3d611D8CBdEE2709F2F8C
    ///      (CometWithExtendedAssetList), base token USDC; collateral WETH, wstETH, cbBTC, WBTC. A separate Comet from
    ///      COMPOUND_V3_USDC (cUSDCv3), so the Compound V3 fuses are deployed again with this market ID.
    /// @dev Substrates: asset addresses as bytes32 (PlasmaVaultConfigLib), as for COMPOUND_V3_USDC.
    /// @dev Fuses: CompoundV3SupplyFuse and CompoundV3WithPriceOracleMiddlewareBalanceFuse. No COMP rewards are configured.
    /// @dev Governance differs from cUSDCv3: the governor is a Safe and the ProxyAdmin is owned by a Safe, with no
    ///      timelock; see contracts/fuses/compound_v3/README.md.
    uint256 public constant COMPOUND_V3_INSTITUTIONAL_USDC = 57;

    /// @dev Reserve vault market, used in the reserve vault (the lender) that deposits into its member vaults and
    ///      records the principal per member vault. Market IDs 56 and 58 to 60 are reserved.
    /// @dev Substrates: member vault addresses as bytes32 (PlasmaVaultConfigLib).
    /// @dev Fuses: ReserveVaultSupplyFuse (enter, exit) and ReserveVaultBalanceFuse (balance = recorded principal).
    /// @dev See contracts/fuses/reserve_vault/README.md.
    uint256 public constant RESERVE_VAULT = 61;

    /// @dev Reserve vault settlement market, used in the member vaults. The constant keeps its historical name from an
    ///      earlier valuation mechanism; the market is now the list of the reserve vaults that the member vault settles.
    ///      Its substrates are read by the settlement pre-hook of the member vault, which sets the shares of each
    ///      listed reserve vault before every deposit and withdrawal so that they are worth the principal that reserve
    ///      vault has lent. The market has no balance fuse, no action fuse and values nothing: the member vault only
    ///      needs the substrates, and the reserve vault needs no market refresh role there.
    /// @dev Substrates: reserve vault addresses as bytes32 (PlasmaVaultConfigLib), one canonical address word each.
    /// @dev Fuses: none. Market 62 must not have dependency graph edges.
    /// @dev See contracts/fuses/reserve_vault/README.md.
    uint256 public constant RESERVE_VAULT_BOOST = 62;

    /// @dev Hyperlend core pool (Aave V3 fork on HyperEVM, POOL_REVISION 10), looped long positions with a USD
    ///      stable debt against a HYPE-type collateral.
    /// @dev Substrate layout (bytes32 words):
    ///      - Asset: plain address word, bytes32(uint256(uint160(asset))), bits 255..160 are zero.
    ///      - MaxLtv: tag 0x01 in bits 255..248, zeros in bits 247..64, the cap in WAD in bits 63..0 (1e18 = 100%).
    ///      Unknown tags (>= 0x02), the zero word and a tag-0x00 word with non-zero bits 247..160 are ignored by
    ///      valuation and grant nothing. Effective cap = min(constructor MAX_LTV, lowest canonical MaxLtv);
    ///      a missing MaxLtv substrate means the constructor MAX_LTV only.
    /// @dev Fuses of the family (contracts/fuses/hyperlend): HyperlendSupplyFuse, HyperlendBorrowFuse,
    ///      HyperlendCollateralFuse, HyperlendRepayWithATokensFuse and HyperlendBalanceFuse.
    /// @dev The Hyperlend PoolAddressesProvider (HyperEVM: 0x72c98246a98bFe64022a3190e7710E157497170C) is passed
    ///      in the fuse constructor, it is not a substrate.
    /// @dev A vault that uses Hyperlend needs the dependency edge HYPERLEND (63) -> ERC20_VAULT_BALANCE (7) and WHYPE granted
    ///      as a substrate of ERC20_VAULT_BALANCE (7), otherwise WHYPE withdrawn from or borrowed on Hyperlend leaves market 63
    ///      and appears nowhere in NAV, see contracts/fuses/hyperlend/README.md.
    uint256 public constant HYPERLEND = 63;

    /// @dev Venus core pool on BNB Chain (a Compound V2 fork), comptroller 0xfD36E2c2a6789Db23113685031d7F16329158384.
    /// @dev Substrates are core pool vToken addresses as bytes32 (PlasmaVaultConfigLib).
    /// @dev Fuses of the family: the Moonwell family (contracts/fuses/moonwell) redeployed with this market id:
    ///      MoonwellSupplyFuse, MoonwellBorrowFuse, MoonwellEnableMarketFuse (constructors take the Venus comptroller
    ///      and the minimum health factor, IL-9860) and MoonwellBalanceFuse. There is no Venus-specific code; contract, event
    ///      and error names keep the Moonwell prefix.
    /// @dev vBNB (0xA07c5b74C9B40447a954e1466938b865b6BBea36) must never be granted: it has no underlying(), one such
    ///      substrate breaks the vToken lookup (listed first) or the valuation refresh (listed last) for every asset,
    ///      and the vault cannot receive native BNB. Use vWBNB (0x6bCa74586218dB34cdB402295796b79663d816e9) instead.
    /// @dev Every granted vToken needs a price source for its underlying in the price middleware before it is granted.
    /// @dev A vault that uses Venus needs the dependency edge VENUS_CORE (64) -> ERC20_VAULT_BALANCE (7) and
    ///      non-underlying tokens granted in market 7, see contracts/fuses/moonwell/README.md.
    uint256 public constant VENUS_CORE = 64;

    /// @dev Lista Lending market: supply, collateral, borrow and balance fuses on Lista's Moolah lending markets
    ///      (a Morpho Blue fork on BNB Chain, core 0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C).
    /// @dev Substrate type: bytes32 word, one of three kinds, parsed and encoded ONLY by ListaLendingSubstrateLib:
    ///      - market word: Id of a Moolah market, keccak256(abi.encode(MarketParams)), as in Morpho market 14;
    ///        grants supply/withdraw, repay, collateral withdrawal and pricing of supply and debt for that market
    ///      - collateral word: byte 0x01 in bits 255..248, zeros in bits 247..160, collateral token address in bits 159..0;
    ///        approves the token as collateral in every granted market whose collateralToken matches; without it there
    ///        is no collateral deposit, borrow or collateral valuation
    ///      - provider word: byte 0x02 in bits 255..248, zeros in bits 247..160, collateral provider address in bits 159..0;
    ///        allows ListaLendingCollateralFuse to route collateral through that provider when Moolah registers one for the
    ///        collateral token of the market (stage 2, for example slisBNB)
    ///      A market word is recognised by the absence of both patterns; Ids come from keccak256, so a collision is negligible.
    /// @dev Grant matrix: deposit, withdraw, repay and collateral withdrawal need the market word only; collateral deposit
    ///      and borrow need the market word and the collateral word of the market's collateralToken; on a market where Moolah
    ///      registers a collateral provider, collateral deposit and withdrawal also need that provider's word (0x02).
    /// @dev Dependence graph: add a dependency edge LISTA_LENDING (65) -> ERC20_VAULT_BALANCE (7). Borrow, collateral withdrawal
    ///      and withdraw return tokens to the vault, so the vault's ERC20 balance must be re-evaluated in the same execute.
    /// @dev Balance fuse: ListaLendingBalanceFuse (per granted market: supply assets rounded down minus debt rounded up, in the loan token,
    ///      plus collateral only when the market's collateral token has a collateral word; all converted to USD via the price oracle middleware;
    ///      each market is floored at zero, so an underwater market contributes 0 and never reverts the refresh).
    /// @dev Instant withdraw: ListaLendingSupplyFuse implements IFuseInstantWithdraw; params[0] is the amount, params[1] is the Moolah
    ///      market Id. Add only markets whose loan token is the vault's underlying asset.
    uint256 public constant LISTA_LENDING = 65;

    /// @dev Lista Lending flash loan market, one need add dependence graph with balance of ERC20_VAULT_BALANCE
    /// @dev Substrate type: substrate-as-asset (ERC20 token addresses granted for flash loans)
    /// @dev Substrate values: token addresses allowed as the flash-loan asset on the Moolah core
    /// @dev Balance fuse: ZeroBalanceFuse, the loan is repaid within the same execute, so no balance is held here;
    ///      the market must still be registered with a balance fuse because every touched market is refreshed in execute
    /// @dev Dependence graph: add a dependency edge LISTA_LENDING_FLASH_LOAN (66) -> ERC20_VAULT_BALANCE (7)
    /// @dev Callback: register CallbackHandlerMoolah through updateCallbackHandler(handler, Moolah, 0x13a1a562),
    ///      the selector of onMoolahFlashLoan(uint256,bytes)
    uint256 public constant LISTA_LENDING_FLASH_LOAN = 66;

    // Market IDs 67 to 69 are reserved.

    /// @dev Valdora market: deposits into Valdora vaults (ERC20 share vaults with asynchronous redemption), redemption
    ///      requests, cancellation and claim of the payout. The whole position is held by a per-vault ValdoraExecutor
    ///      contract, never by the Plasma Vault itself.
    /// @dev Substrate type: substrate-as-asset, the address of a Valdora vault as bytes32 (PlasmaVaultConfigLib).
    ///      Every action reads the substrate first and only then calls the Valdora vault.
    /// @dev Fuses of the family (contracts/fuses/valdora): ValdoraSupplyFuse (enter = deposit, exit = redemption request,
    ///      cancel = cancel a request), ValdoraClaimFuse (enter = move the payout from the executor to the Plasma Vault,
    ///      deployExecutor) and ValdoraBalanceFuse (read-only valuation).
    /// @dev Balance fuse: for every granted Valdora vault the sum of executor shares converted with assetForShares, the
    ///      recorded asset amount of the pending redemption requests of the executor and the executor balance of the
    ///      vault asset, converted to USD via the price oracle middleware. A missing price for a non-zero position
    ///      reverts the refresh.
    /// @dev Dependence graph: when the Valdora asset is not the vault underlying asset, add a dependency edge
    ///      VALDORA (70) -> ERC20_VAULT_BALANCE (7), because the claim moves the asset to the Plasma Vault and the ERC20
    ///      balance must be re-evaluated in the same execute.
    /// @dev Instant withdraw: not supported.
    uint256 public constant VALDORA = 70;

    /// @dev Market 1 for ERC4626 Vault
    uint256 public constant ERC4626_0001 = 100_001;

    /// @dev Market 2 for ERC4626 Vault
    uint256 public constant ERC4626_0002 = 100_002;

    /// @dev Market 3 for ERC4626 Vault
    uint256 public constant ERC4626_0003 = 100_003;

    /// @dev Market 4 for ERC4626 Vault
    uint256 public constant ERC4626_0004 = 100_004;

    /// @dev Market 5 for ERC4626 Vault
    uint256 public constant ERC4626_0005 = 100_005;

    /// @dev Market 6 for ERC4626 Vault
    uint256 public constant ERC4626_0006 = 100_006;

    /// @dev Market 7 for ERC4626 Vault
    uint256 public constant ERC4626_0007 = 100_007;

    /// @dev Market 8 for ERC4626 Vault
    uint256 public constant ERC4626_0008 = 100_008;

    /// @dev Market 9 for ERC4626 Vault
    uint256 public constant ERC4626_0009 = 100_009;

    /// @dev Market 10 for ERC4626 Vault
    uint256 public constant ERC4626_0010 = 100_010;

    /// @dev Market 11 for ERC4626 Vault
    uint256 public constant ERC4626_0011 = 100_011;

    /// @dev Market 12 for ERC4626 Vault
    uint256 public constant ERC4626_0012 = 100_012;

    /// @dev Market 13 for ERC4626 Vault
    uint256 public constant ERC4626_0013 = 100_013;

    /// @dev Market 14 for ERC4626 Vault
    uint256 public constant ERC4626_0014 = 100_014;

    /// @dev Market 15 for ERC4626 Vault
    uint256 public constant ERC4626_0015 = 100_015;

    /// @dev Market 16 for ERC4626 Vault
    uint256 public constant ERC4626_0016 = 100_016;

    /// @dev Market 17 for ERC4626 Vault
    uint256 public constant ERC4626_0017 = 100_017;

    /// @dev Market 18 for ERC4626 Vault
    uint256 public constant ERC4626_0018 = 100_018;

    /// @dev Market 19 for ERC4626 Vault
    uint256 public constant ERC4626_0019 = 100_019;

    /// @dev Market 20 for ERC4626 Vault
    uint256 public constant ERC4626_0020 = 100_020;

    /// @dev Meta Morpho Market 1
    uint256 public constant META_MORPHO_0001 = 200_001;

    /// @dev Meta Morpho Market 2
    uint256 public constant META_MORPHO_0002 = 200_002;

    /// @dev Meta Morpho Market 3
    uint256 public constant META_MORPHO_0003 = 200_003;

    /// @dev Meta Morpho Market 4
    uint256 public constant META_MORPHO_0004 = 200_004;

    /// @dev Meta Morpho Market 5
    uint256 public constant META_MORPHO_0005 = 200_005;

    /// @dev Meta Morpho Market 6
    uint256 public constant META_MORPHO_0006 = 200_006;

    /// @dev Meta Morpho Market 7
    uint256 public constant META_MORPHO_0007 = 200_007;

    /// @dev Meta Morpho Market 8
    uint256 public constant META_MORPHO_0008 = 200_008;

    /// @dev Meta Morpho Market 9
    uint256 public constant META_MORPHO_0009 = 200_009;

    /// @dev Meta Morpho Market 10
    uint256 public constant META_MORPHO_0010 = 200_010;

    /// @dev Lotus market (third-party range 400_001-400_999) - supply, collateral and borrow positions in the tranches
    ///      of Lotus, a tranched lending protocol
    /// @dev Substrate type: (Lotus market Id, tranche index, roles) grant, encoded as two bytes32 words
    /// @dev Substrate values: [lotusId ^ keccak256(tranche), tranche | idBits], where
    ///      tranche = roles << 248 | trancheIndex and idBits are bits 64-247 of keccak256(lotusId),
    ///      so no word repeats across tranches or markets; roles bitmap SUPPLY = 1, COLLATERAL = 2, BORROW = 4
    uint256 public constant LOTUS = 400_107;

    /// @dev Lotus ERC4626 wrap market - wraps and unwraps a Lotus carry vault's loan token, itself an ERC4626 vault.
    ///      Fuses: Erc4626SupplyFuse with ZeroBalanceFuse, since ERC20_VAULT_BALANCE values the loan token held
    /// @dev Substrate type: substrate-as-asset (ERC4626 vault address)
    /// @dev Substrate values: the loan token address
    uint256 public constant LOTUS_ERC4626_WRAP = 400_108;

    /// @dev Lotus ERC4626 yield market - ERC4626 vaults a Lotus carry vault supplies its loan token into.
    ///      Fuses: Erc4626SupplyFuse with ZeroBalanceFuse, since the vault's LOTUS balance fuse
    ///      (LotusCarryTradeBalanceFuse) values these shares
    /// @dev Substrate type: substrate-as-asset (ERC4626 vault addresses)
    /// @dev Substrate values: ERC4626 vault addresses
    uint256 public constant LOTUS_ERC4626_YIELD = 400_109;

    /// @dev Merkl rewards market - gates which received reward tokens MerklClaimWrapperFuse may forward
    /// @dev Substrate type: substrate-as-asset (the final reward token addresses granted to this market)
    /// @dev Substrate values: reward token addresses allowed to be forwarded to the RewardsClaimManager
    uint256 public constant MERKL = type(uint256).max - 3;

    /// @dev Exchange Rate Limiter market for pre-hook execution
    /// @dev Substrate type: bytes32 packed ExchangeRateLimiterConfig (see ExchangeRateLimiterConfigLib)
    /// @dev Substrate values:
    /// @dev  - PREHOOKS/POSTHOOKS: Hook { hookAddress, index } packed into bytes31 and wrapped into bytes32 with HookType
    /// @dev  - VALIDATOR: ValidatorData { exchangeRate, threshold } packed into bytes31 and wrapped into bytes32 with HookType
    /// @dev Threshold is expressed in 1e18 precision, where 1e18 = 100%
    /// @dev Used by ExchangeRateLimiterPreHook to orchestrate pre/post hooks and validate exchange rate drift
    uint256 public constant EXCHANGE_RATE_VALIDATOR = type(uint256).max - 2;

    /// @dev Special market ID used to validate balances of substrates (assets) defined in this market.
    /// @dev This market ID is used only for balance validation purposes and does not represent an actual market.
    uint256 public constant ASSETS_BALANCE_VALIDATION = type(uint256).max - 1;

    /// @dev Market used in cases where the fuse does not require maintaining any balance and there are no dependent balances.
    uint256 public constant ZERO_BALANCE_MARKET = type(uint256).max;
}

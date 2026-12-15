# Hyperlend Integration

## Overview

The Hyperlend integration lets an IPOR Fusion Plasma Vault supply, borrow, repay and manage collateral on
**Hyperlend** (an Aave V3 fork on HyperEVM, chain 999, `POOL_REVISION` 10) and value the position in the vault NAV.

The family is **dedicated**: it is a copy of the Aave V3 fuse pattern with its own substrate layout and an
**LTV cap** that every operation raising the vault's LTV must respect (see _Code origin_). It imports nothing from
`contracts/fuses/aave_v3/`; a test enforces this.

All fuses are stateless, run via `delegatecall` from `PlasmaVault.execute`, and the vault acts for itself on the pool
(`onBehalfOf == address(this)`). Supply, borrow, collateral and repay fuses also expose `enterTransient` /
`exitTransient` (the repay-with-aTokens fuse has `enter` only).

## Contracts

| Contract                              | Constructor                                 | Immutables                                                             | Purpose                                                                                                                                       |
| ------------------------------------- | ------------------------------------------- | ---------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| `HyperlendSupplyFuse`                 | `(marketId, poolAddressesProvider, maxLtv)` | `VERSION`, `MARKET_ID`, `HYPERLEND_POOL_ADDRESSES_PROVIDER`, `MAX_LTV` | `supply` / `withdraw`; `instantWithdraw` (`IFuseInstantWithdraw`); cap check after a withdrawal of a collateral-flagged asset                 |
| `HyperlendBorrowFuse`                 | `(marketId, poolAddressesProvider, maxLtv)` | same four                                                              | variable-rate `borrow` (cap check after) / `repay` (never blocked); `INTEREST_RATE_MODE = 2`                                                  |
| `HyperlendCollateralFuse`             | `(marketId, poolAddressesProvider, maxLtv)` | same four                                                              | enable (never blocked) / disable (cap check after) an asset as collateral                                                                     |
| `HyperlendRepayWithATokensFuse`       | `(marketId, poolAddressesProvider)`         | `VERSION`, `MARKET_ID`, `HYPERLEND_POOL_ADDRESSES_PROVIDER`            | `repayWithATokens`, `enter` only, never blocked, no cap                                                                                       |
| `HyperlendBalanceFuse`                | `(marketId, poolAddressesProvider)`         | `VERSION`, `MARKET_ID`, `HYPERLEND_POOL_ADDRESSES_PROVIDER`            | NAV: `F + max(0, C - D)` in USD (WAD)                                                                                                         |
| `lib/HyperlendSubstrateLib`           |                                             |                                                                        | substrate encoding, recognition, effective-cap helper (`internal` functions, inlined)                                                         |
| `lib/HyperlendPositionLib`            |                                             |                                                                        | position read in USD (`getPositionUsd`) and the cap check (`checkLtvCap`), shared by the cap fuses and the balance fuse (`internal`, inlined) |
| `ext/IHyperlendPool`                  |                                             |                                                                        | trimmed pool interface                                                                                                                        |
| `ext/IHyperlendPoolDataProvider`      |                                             |                                                                        | trimmed data provider interface (`getUserReserveData`, `getReserveTokensAddresses`)                                                           |
| `ext/IHyperlendPoolAddressesProvider` |                                             |                                                                        | `getPool()`, `getPoolDataProvider()`                                                                                                          |

Constructors revert with `Errors.WrongValue` for `marketId == 0` and for `maxLtv == 0` or `maxLtv > 1e18`, and with
`Errors.WrongAddress` for a zero provider. Operations on an asset without an Asset grant revert with the fuse's
`...UnsupportedAsset(action, asset)` error.

## Market 63 and the substrate layout

The family uses a single market: **Market ID 63** (`IporFusionMarkets.HYPERLEND`). A substrate is a `bytes32` word of
one of two kinds:

| Kind   | Layout                                                                                                        |
| ------ | ------------------------------------------------------------------------------------------------------------- |
| Asset  | plain address word: bits 255..160 zero, bits 159..0 = asset address (type tag `0x00`, `ASSET_SUBSTRATE_TYPE`) |
| MaxLtv | tag `0x01` in bits 255..248 (`MAX_LTV_SUBSTRATE_TYPE`), zeros in bits 247..64, cap in WAD in bits 63..0       |

- An asset is usable by the fuses only when its Asset word is granted (`isSubstrateAsAssetGranted`).
- `HyperlendSubstrateLib.encodeMaxLtv(value)` reverts with `HyperlendMaxLtvOutOfRange` for `value > 1e18`; `0` is allowed.
- Unknown tags, the zero word and Asset-like words with dirty bits 247..160 are ignored by the valuation and grant
  nothing.
- The type tag is always compared as `uint8`, never cast to an enum, so a foreign word can never panic.

## The LTV cap

Decision (Pete): caps live in **substrates, per vault**. The only fuse-level parameter is the global limit, the
constructor immutable `MAX_LTV`.

**Definition.** `D` = debt and `C` = supply of assets whose collateral flag is on, both in USD (WAD) priced by the
vault's `PriceOracleMiddleware`. Per asset, debt is rounded up and collateral is rounded down, so rounding always works
against the borrower. Supply with the flag off (`F`) never enters `C`.

**Formula.** The check reverts with `HyperlendLtvCapExceeded(debtUsd, collateralUsd, maxLtv)` when

```
D * 1e18 > effective * C
```

Equality passes. `C = 0` with `D > 0` always reverts.

**Effective cap** = `min(constructor MAX_LTV, lowest canonical MaxLtv substrate)`:

- no MaxLtv word: only the constructor `MAX_LTV` applies;
- a MaxLtv value above `MAX_LTV` is clipped to it; the lowest word wins when there are several;
- MaxLtv `0` = no borrow (any debt reverts the check);
- a MaxLtv word with non-zero reserved bits 247..64 reverts with `HyperlendInvalidMaxLtvSubstrate` **only when the vault
  has debt**. With zero total debt `checkLtvCap` returns before it reads MaxLtv words or prices, so a malformed word
  does not block supply, repay or withdrawal.

**Where the cap is checked** (after the pool call, outside any try/catch):

- `HyperlendBorrowFuse.enter` (after borrow);
- `HyperlendCollateralFuse.exit` (after disabling collateral; always, even if the flag was already off);
- `HyperlendSupplyFuse.exit`, `exitTransient` and `instantWithdraw`, **only when the asset's collateral flag was on
  before the withdrawal** (the flag and balance are read before the pool call because a full withdrawal clears the
  flag). A withdrawal of an unflagged deposit changes neither `C` nor `D` and is never checked.

**Never blocked:** supply, enabling collateral, repay (`HyperlendBorrowFuse.exit`) and repay with aTokens.

**Changing the cap** = re-granting the whole substrate list: `grantMarketSubstrates` replaces the list, so every Asset
word must be sent again together with the new MaxLtv word.

**Deployment rule:** deploy the three cap fuses (supply, borrow, collateral) with the **same** `MAX_LTV`. A mismatch
makes the cap depend on which fuse performs the operation.

**Replacing a cap fuse.** When tightening the constructor `MAX_LTV`, deploy and install the replacement supply, borrow
and collateral cap fuses together, and remove every superseded instance from the vault's supported fuses in the same
atomic governance update. Installing a replacement does not disable an old instance: `FusesLib.addFuse` adds by address,
and `PlasmaVault.execute` runs any supported fuse, so ALPHA can still call a looser old instance until it is removed. A
MaxLtv substrate at or below the new limit bounds every instance in the meantime (see _The LTV cap_).

**Replacing the supply fuse.** The supply fuse also serves instant withdrawal. When it is replaced, update every
instant-withdraw entry that points to the old supply fuse to the replacement, keeping its parameters and intended order,
in the same update. On the vault implementation reviewed here, an entry whose fuse is no longer supported is skipped
(`PlasmaVaultMarketsLib`, IL-9534 check): it neither reverts nor migrates to the replacement. Removing the old fuse alone
therefore drops that liquidity source. Vaults running a markets lib built before that check keep calling the stale
entry, so they need the rewrite before the removal. Recommended order: add the new fuses, rewrite the instant-withdraw
list with its parameters, then remove the old fuses (see the note on `PlasmaVaultGovernance.removeFuses`).

**Deleveraging runbook (vault above the cap).** The cap runs after each action, so a batch
`[Supply.exit WHYPE -> swap -> Borrow.exit]` reverts at the first leg while the vault is above the cap (example: LTV
0.25, cap 0.3, withdrawing 30% of the WHYPE gives 0.357). Repay first, using any of:

1. repay from idle or buffer assets: `HyperlendBorrowFuse.exit` (never blocked);
2. `HyperlendRepayWithATokensFuse` from the supplied buffer (never blocked, no cap);
3. a flash-loan route, if the vault has one configured (it must not reach the Hyperlend pool through a generic fuse,
   see _Hazards_);
4. temporarily raise or remove the cap: FUSE_MANAGER re-grants the whole substrate list with a higher MaxLtv word or
   none (bounded by the constructor `MAX_LTV`), then withdraw, and re-grant the tighter cap afterwards.

Only after the LTV is back under the cap can the collateral be withdrawn.

**What the cap is not:** it blocks operations, not price moves. A price drop can push the vault above the cap without
any fuse call; nothing is reverted or liquidated by this family. Monitor the health factor off-chain.

## Valuation (`HyperlendBalanceFuse`)

The market is worth `F + max(0, C - D)` in USD (WAD), where `F` is supply without the collateral flag. The vault holds
one account in the pool, that account is the isolation unit (floor rule: wiki decision
_fusion-lending-balance-fuse-floor-per-isolated-position_). `F` survives a liquidation and counts in full; an underwater
account contributes `F` only, so the value is never negative and the fuse never reverts on an underwater position.

- Supply is rounded down, debt up, per asset. An empty substrate list returns 0 without any external call.
- A price is read only for an asset with a position. The fuse reverts with `Errors.UnsupportedQuoteCurrencyFromOracle`
  when the middleware returns price 0 for it, because a silent zero would understate NAV.
- Fork finding: with the current `PriceOracleMiddleware` a **feed price of 0 reverts inside the middleware**
  (`IPriceOracleMiddleware.UnexpectedPriceResult`) before the fuse's own error, so do not rely on the fuse error for a
  zero feed price. Either way the call reverts.
- Every granted asset costs one `getUserReserveData(asset, vault)` call.
- The balance fuse does not signal bad debt.

## USDC buffer recipe

Hyperlend turns the collateral flag on by itself on the first supply from a zero balance. For a USDC buffer that should
not count as collateral (so that it never enters `C` and can be withdrawn without a cap check):

1. In **one `execute`**: `HyperlendSupplyFuse.enter(USDC, amount)` then `HyperlendCollateralFuse.exit(USDC)`.

The flag comes back after a full withdrawal and after a third-party supply `onBehalfOf` the vault from a zero balance.

When the vault is **above the cap**:

- an existing unflagged buffer can be withdrawn and topped up with a plain supply: the pool keeps the flag off when the
  balance was already above zero (confirmed on the fork);
- creating or recreating the buffer, when the supply turned the flag on, needs a disable, and the disable is rejected
  above the cap. First repay or add collateral;
- do **not** send a disable for an asset whose flag is already off while above the cap. The pool call is a silent
  no-op, but the cap is checked anyway and reverts.

## Required vault configuration

- Dependency graph: `63 -> ERC20_VAULT_BALANCE` (borrowed assets and withdrawn buffers sit in the vault balance).
- The ERC20 balance fuse on market 7 (`ERC20_VAULT_BALANCE`) must have **WHYPE** granted as a market 7 substrate.
  `Erc20BalanceFuse.balanceOf` reads only market 7's own substrates and skips the underlying, so without that grant WHYPE
  withdrawn from or borrowed on Hyperlend leaves market 63 and appears nowhere in NAV.
- WHYPE and USDC must be priced in the vault's `PriceOracleMiddleware`. The WHYPE price source is delivered by
  **IL-9777**; without it, the market refresh and the cap check revert after the first WHYPE supply (a price is read for
  any asset with a position).
- Grant the Asset words of every asset the vault may touch, and optionally a MaxLtv word.
- **Every granted Asset word must be a listed Hyperlend reserve and priced in the vault's middleware before it is
  granted.** The valuation and the cap call `getUserReserveData` for every granted Asset word. For an asset that is not
  a Hyperlend reserve the aToken address is 0 and the call reverts, which freezes `balanceOf` of market 63 and every
  `execute` that touches it. An instant-withdraw entry for such an asset reverts with empty data and the markets lib
  does not skip it, so the whole redemption reverts.
- **Third-party supply.** Anyone can supply `onBehalfOf` the vault. A supply that creates a non-zero aToken balance
  for the vault (2 wei of WHYPE was enough on the fork block; 1 wei reverts in the pool with `InvalidAmount()`) makes
  that granted reserve's price a dependency of the market valuation: the price is read for any asset with a position,
  and a missing or zero price reverts the market refresh and the cap check. A supply of a non-granted asset is
  invisible to the valuation and the cap.
- **Monitor price availability for every granted reserve, even while its position is empty.** A price source can fail
  after the grant; a correct grant at deployment does not remove this risk.
- **Recovery:** restore a working price source first, keep or restore the Asset grant, and refresh the market before
  resuming normal operation. Removing an Asset word only hides the position from NAV and the cap; it neither closes
  the position nor lets the withdrawal or repayment paths handle it while the grant is absent (see
  _Substrate changes with an open position_).

## Substrate changes with an open position

The fuses do not police grant or revoke consequences (Pete's rule; the consequences are documented here):

- **Removing an Asset word** excludes all of that reserve's supply and debt from F, C and D (only granted Asset words
  are read). The reported value becomes `F + max(0, C - D)` over the remaining granted reserves, so the NAV change is
  not necessarily equal to the removed supply or debt. The cap no longer sees that reserve's debt.
- **Operator rule:** before removing an Asset word, close its supply and debt positions. When changing only MaxLtv,
  resend every existing Asset word, because the substrate list is replaced as a whole.
- **Repayment after a grant removal:** if an Asset grant was removed while debt remained, restore that Asset word before
  using `HyperlendBorrowFuse.exit` or `HyperlendRepayWithATokensFuse.enter`. Both repayment paths require the grant. So
  does withdrawal through `HyperlendSupplyFuse` (`exit` and `instantWithdraw`).
- **Never grant Hyperlend aTokens or variable debt tokens as substrates of other markets.** A token-moving fuse (for
  example `UniversalTokenSwapperFuse`) with an aToken substrate moves collateral-flagged aTokens out without
  `checkLtvCap` (only the pool's own health factor check applies), and an aToken in `ERC20_VAULT_BALANCE` (market 7,
  also a dependency of 63) is counted twice in NAV.
- **Raising or removing MaxLtv** takes effect immediately for the next operation; existing debt is not reduced.
- Collateral enabled on a reserve with liquidation threshold 0 is counted as `C`.

## Vault prices vs Hyperlend liquidation

The vault prices positions with its `PriceOracleMiddleware`, which reads `latestRoundData` of the feeds. Hyperlend
liquidates on its own oracle, which reads the RedStone feeds through `latestAnswer`. The two can diverge, so the cap
and the NAV are not a liquidation guarantee.

The global limit `0.98` used by deployments is **above Hyperlend's own LTV of 65%** for WHYPE (liquidation threshold
81.47%). Without a MaxLtv substrate, therefore, only Hyperlend's own limits bind a borrow: a borrow beyond Hyperlend's
liquidation threshold is rejected by the pool itself with `HealthFactorLowerThanLiquidationThreshold()` (fork test). Set a MaxLtv substrate for
every vault that needs a tighter bound.

## Instant withdraw

`HyperlendSupplyFuse.instantWithdraw(bytes32[] params)`:

| Index       | Value                                             |
| ----------- | ------------------------------------------------- |
| `params[0]` | amount in the vault underlying (set by the vault) |
| `params[1]` | asset address (right-aligned in the word)         |

- The amount is clipped to the vault's aToken balance and to the free liquidity of the reserve,
  `min(underlying balance of the aToken, pool.getVirtualUnderlyingBalance(asset))`, because the pool pays a withdrawal
  in full or not at all. The ALPHA `exit` is not clipped by liquidity (above it the pool reverts).
- `params[0]` is overwritten by the vault with the amount left to withdraw, in **vault-underlying units**. Configure
  instant-withdraw entries **only for the vault underlying** (USDC): an entry with `params[1] = WHYPE` in a USDC vault
  would withdraw a 6-decimal amount as WHYPE wei.
- A liquidity clip of 0 returns `(asset, 0)` with no event. The virtual-accounting bit 252 is not tested (decision
  D-015), based on the Z6 fork proof, which holds for WHYPE and USDC only. **Re-run the Z6 virtual-balance check (fork
  proof) before adding a new asset to instant withdraw**; otherwise an asset with virtual accounting off would be skipped
  silently.
- The pool call is wrapped in `try/catch`: a failure emits `HyperlendSupplyFuseExitFailed` and does not revert.
- The cap check is **outside** the try/catch. A cap revert makes the vault skip the entry
  (`InstantWithdrawalFuseFailed`) only on vaults whose markets lib skips reverting entries (**IL-9659**). On older vaults
  the whole redemption reverts.
- Measured redemption gas on the fork (T22 run, `-vv`; all far below the 3M HyperEVM small block):
    - redemption pulling USDC from Hyperlend, no debt, unflagged buffer: `withdraw` 330,141 / `redeem` 353,488;
    - cap path with a flagged buffer and debt: the Hyperlend entry is skipped and the second source serves it: 359,158;
    - under the cap, the Hyperlend pull passes: 384,662.

## Risk-reducing actions while a transfer is pending

While a HyperCore transfer is pending, `PlasmaVault.execute` is refused by default. The only exception is the entry
contract `HyperCorePendingSafeExecutor`, which forwards a batch only when every action in it is marked pending-safe by
its fuse. Three Hyperlend entries carry the marker (`isHyperCorePendingSafe`):

- `HyperlendSupplyFuse.enter`, selector `0xd5ee7916`: supply. It adds collateral and cannot raise debt.
- `HyperlendBorrowFuse.exit`, selector `0x92876ac8`: repay. It lowers debt and cannot open exposure.
- `HyperlendRepayWithATokensFuse.enter`, selector `0x41b11ae7`: repay with aTokens. It lowers debt and collateral
  together and pulls no underlying in or out of the vault.

The selector `0xd5ee7916` is also `HyperlendBorrowFuse.enter`, which is **not** marked. The marker is read from the fuse
that the action names, so the same calldata passes only through `HyperlendSupplyFuse`.

Not marked, and why:

- `HyperlendBorrowFuse.enter` (borrow): adds debt and moves pool funds into the vault.
- `HyperlendSupplyFuse.exit` and `instantWithdraw`: remove collateral, which can push the position over the LTV cap.
- `HyperlendCollateralFuse` enable and disable: change which supply counts as collateral. A disable is also rejected
  above the cap.
- `enterTransient` and `exitTransient` on every fuse: not entry functions of a forwarded action.

Excluding the explicit collateral actions does not stop automatic collateral enabling. The first supply from a zero
balance turns the flag on by itself (see _Hyperlend facts_), so a supply in the window can still change collateral.

The _USDC buffer recipe_ does not work in the window through the entry contract. Its second step,
`HyperlendCollateralFuse.exit`, has no marker, so the whole batch is refused. In the window you may only top up an
existing buffer with `HyperlendSupplyFuse.enter`, which keeps the flag off when the balance is already above zero. Create
or recreate the buffer after settlement.

**Bridge window rule (Core to EVM transfer).** While a Core to EVM transfer is pending, the vault balance of the bridged
token is what settlement waits for. A plain repay of that token (`HyperlendBorrowFuse.exit`) lowers the balance, so
settlement can be delayed until the timeout. Repay with aTokens (`HyperlendRepayWithATokensFuse.enter`) instead, which
does not move the underlying. If that is not possible, wait for settlement. A top-up supply of the bridged token moves
the underlying out of the vault in the same way, so it has the same effect.

The entry contract, the pre-hook and the full list of pending-safe fuses are described in the
[HyperCore README](../hypercore/README.md#risk-reducing-actions-while-a-transfer-is-pending).

## Hazards for operators

- **Do not add Aave V3 fuses** pointing at the Hyperlend provider, nor generic fuses with pool access (call-anything,
  swap or flash-loan fuses that can reach the Hyperlend pool). They bypass the LTV cap.
- Do not rely on the cap for protection against price moves (see above).
- **Do not configure another Hyperlend market ID for the same vault and pool account.** Market IDs do not isolate pool
  positions: the vault's pool account is the same, while each market reads only its own granted reserves. Debt opened
  through another market ID is invisible to market 63's valuation and cap.
- **Do not treat a marked Hyperlend action as safe in a Core to EVM bridge window.** Only the three entries in
  [Risk-reducing actions while a transfer is pending](#risk-reducing-actions-while-a-transfer-is-pending) pass the
  window. A plain repay or a supply of the bridged token delays settlement until the timeout; use the aToken repay
  instead. The stretched window can also trip the NAV-jump breaker at the first market-55 refresh after the timeout.

## Hyperlend facts (HyperEVM fork, block 52,367,159)

| Item                    | Value                                                     |
| ----------------------- | --------------------------------------------------------- |
| PoolAddressesProvider   | `0x72c98246a98bFe64022a3190e7710E157497170C`              |
| Pool                    | `0x00A89d7a5A02160f20150EbEA7a2b5E4879A1A8b`              |
| Pool data provider      | `0x4f4d4cA1e0a8A21FE0B460613bEbe917f2eb4326`              |
| Price oracle            | `0xC9Fb4fbE842d57EAc1dF3e641a281827493A630e`              |
| `POOL_REVISION`         | 10                                                        |
| WHYPE (`0x5555...5555`) | LTV 65%, liquidation threshold 81.47%                     |
| USDC                    | `0xb88339CB7199b77E23DB6E890353E22632Ba630f` (6 decimals) |

Behaviour the code relies on:

- Ray rounding: the aToken balance reads 1 wei below the nominal amount, the debt 1 wei above.
- `setUserUseReserveAsCollateral(asset, false)` with the flag off or a zero balance is a **silent no-op**;
  `setUserUseReserveAsCollateral(asset, true)` at a zero balance reverts `UnderlyingBalanceZero()`. The fuses do not
  pre-check either case.
- The first supply from a zero balance turns the collateral flag on; a full withdrawal clears it.
- Repay with `type(uint256).max` repays exactly the debt; the pool pulls less than approved, so the borrow fuse resets
  the allowance to 0 after repaying.
- Repay with aTokens and `type(uint256).max`: `HyperlendRepayWithATokensFuse` forwards `max` unchanged to the pool; its
  own zero and no-op handling applies only to finite amounts. The pool's reverts reach the caller as the bare pool
  errors, and the whole `PlasmaVault.execute` reverts:
    - zero aToken balance with outstanding debt: `InvalidBurnAmount()` (`0x2075cc10`; the test pins the selector only), debt
      unchanged;
    - aTokens but zero debt: `NoDebtOfSelectedType()` (`0xf0788fb2`); there is no no-op success and no event with
      `amountRepaid = 0`.
- Repay with aTokens and a **finite** amount, aTokens but zero debt: the fuse forwards the clipped amount and the pool
  also reverts `NoDebtOfSelectedType()` (`0xf0788fb2`), so the whole batch reverts (a finite amount is not a no-op
  here; the fuse's own no-op applies only to a zero amount or a zero aToken balance).
- A finite amount larger than the debt repays only the debt. The fuse measures the repaid amount, not the amount sent,
  and checks `minAmount` against it.

**Operator rule:** a repay with aTokens reverts the whole batch when the vault has no debt of that asset (finite amount
or `max`), and a `max` repay also reverts with a zero aToken balance. Check the debt (and, for `max`, the aToken
balance) before any repay with aTokens, not only before `max`.

Pinned by `HyperlendRepayWithATokensFuseForkTest` (HyperEVM fork): `test_Max_WithZeroATokenBalance_RevertsInvalidBurnAmount`,
`test_Max_WithZeroDebt_RevertsNoDebtOfSelectedType` and `test_Finite_WithZeroDebt_RevertsNoDebtOfSelectedType`.

## Code origin

Per decisions D-005 / D-006 the family is dedicated and duplication is accepted. It was copied from the Aave V3 family
(`AaveV3SupplyFuse`, `AaveV3BorrowFuse`, `AaveV3CollateralFuse`, `AaveV3RepayWithATokensFuse`, and the `AaveV4BalanceFuse`
pattern for valuation) at repository commit `e7031e386`; the last change to `contracts/fuses/aave_v3/` at that point is
`eeaf57ff` (IL-9558).

Deviations from the Aave V3 files:

- no e-mode field in the supply `enter` data;
- the LTV cap (constructor `MAX_LTV`, MaxLtv substrate, `HyperlendPositionLib.checkLtvCap`) in supply exit, borrow enter
  and collateral exit;
- repay resets the pool allowance to 0 after the call;
- `HyperlendRepayWithATokensFuse` reverts `RepaidAmountBelowMinimum(asset, minAmount, 0)` for `amount == 0` with
  `minAmount > 0` (the Aave V3 copy returns silently; the Aave V3 code is left unchanged);
- the instant-withdraw liquidity clip does not test the virtual-accounting bit 252 of the pool configuration: Hyperlend
  has `getVirtualUnderlyingBalance`, so it is always applied;
- constructor validation through `Errors.WrongValue` / `Errors.WrongAddress`.

**Rule: fixes to the Aave V3 fuses are NOT inherited.** On every Aave V3 fuse fix, port it by hand and check this
family.

## Tests

Unit tests (`test/fuses/hyperlend/`): `HyperlendSubstrateLibTest`, `HyperlendPositionLibTest`,
`HyperlendBalanceFuseTest`, `HyperlendFuseConstructorsTest`, `HyperlendFamilyIsolationTest`.

Fork tests (HyperEVM, base block 52,367,159 plus a per-suite offset so suites do not share a fork backend):

| Suite                                                                            | Offset |
| -------------------------------------------------------------------------------- | ------ |
| `HyperlendPoolCompatibilityForkTest` (Z1-Z12: real pool assumptions, plain user) | +0     |
| `HyperlendForkSmokeTest`                                                         | +1     |
| `HyperlendSupplyFuseForkTest`                                                    | +2     |
| `HyperlendBorrowFuseForkTest`                                                    | +3     |
| `HyperlendBorrowFuseGlobalCapForkTest`                                           | +13    |
| `HyperlendCollateralFuseForkTest`                                                | +4     |
| `HyperlendRepayWithATokensFuseForkTest`                                          | +5     |
| `HyperlendBalanceFuseForkTest`                                                   | +6     |
| `HyperlendInstantWithdrawForkTest`                                               | +7     |

Fork suites require the environment variable **`HYPEREVM_PROVIDER_URL`** (an archive-capable HyperEVM RPC). They do not
skip when it is missing, they fail.

`HyperlendFamilyIsolationTest` proves decision D-006: it scans every `.sol` file under `contracts/fuses/hyperlend/` and
fails if any references the Aave V3 fuse directory, and it checks that the expected 10 files exist.

# Lista Lending Fuses

Fuses that let a Plasma Vault supply, borrow, manage collateral, run flash loans and be valued on **Lista Lending**
(the lending core **Moolah** of Lista DAO on **BNB Chain**, chain id 56, core `0x8F73b65B4caAf64FBA2aF91cC5D4a2A1318E5D8C`).

> **Status.** Fuses are market-generic: the core address is an immutable constructor argument and no market is
> hard-coded. They are covered by Foundry fork tests on BNB Chain (`test/fuses/lista_lending/`), which need an archive
> endpoint in `BSC_PROVIDER_URL` (see _Tests and RPC_). Production price sources for USD1, slisBNB and XAUt are not part of
> this family (IL-9855). SDK support is tracked in IL-9859 and IL-9857 (see _Not supported_). Deployment, `ipor-abi`
> entries and the fuse whitelist are separate follow-ups.

## Table of contents

- [Overview and why a separate family](#overview-and-why-a-separate-family)
- [Contracts](#contracts)
- [Markets 65 and 66, substrate words, grant matrix](#markets-65-and-66-substrate-words-grant-matrix)
- [Vault configuration](#vault-configuration)
- [Alpha flows](#alpha-flows)
- [Instant withdraw](#instant-withdraw)
- [Valuation (`ListaLendingBalanceFuse`)](#valuation-listalendingbalancefuse)
- [Which Lista markets are supported](#which-lista-markets-are-supported)
- [Collateral providers (slisBNB)](#collateral-providers-slisbnb)
- [Lista rules the fuses pass through](#lista-rules-the-fuses-pass-through)
- [Lista administration and recommendations](#lista-administration-and-recommendations)
- [Price requirements](#price-requirements)
- [Substrate changes with an open position](#substrate-changes-with-an-open-position)
- [Not supported](#not-supported)
- [Code origin](#code-origin)
- [Tests and RPC](#tests-and-rpc)

## Overview and why a separate family

Moolah is a fork of Morpho Blue: `MarketParams`, `Position`, `Market`, the market `Id` and the share math are the same,
so the fuses use the Morpho Blue types and `MorphoBalancesLib.expectedMarketBalances`. Lista adds its own layer
(collateral providers, liquidation brokers, market whitelists, a vault blacklist, a minimum loan, a pausable core), and
it drops a few Morpho pieces. The existing Morpho family (market 14) therefore cannot be pointed at Moolah and this
family exists next to it. It is a renamed copy of the Lido Lend family (a Morpho Blue fork as well) with the deviations
listed in _Code origin_.

| Morpho Blue behaviour                                                                 | On Moolah                                                                                                                                              | Proof                                                                    |
| ------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------ |
| `position`, `market`, `idToMarketParams` getters                                      | works, decodes as the Morpho types; market `Id` is `keccak256(abi.encode(MarketParams))`                                                               | `ListaLendingCompatibilityForkTest.testZ2MorphoTypedGettersAndMarketIds` |
| `supply`, `withdraw`, `supplyCollateral`, `borrow`, `repay`, `accrueInterest`         | same ABI; `accrueInterest` is permissionless                                                                                                           | `testZ5PlainMarketBtcbUsd1FullLifecycle`, `ListaLendingSupplyForkTest`   |
| batched raw storage reader (Morpho's slot reader)                                     | **does not exist**; the storage layout is also different, so a Morpho library that reads positions through raw slots cannot be used                    | `testZ1MoolahHasNoExtSloads`, `ListaLendingFamilyIsolationTest`          |
| Morpho libraries built on raw slot reads (borrow assets, supply assets of a position) | **not used**; the borrow fuse and the balance fuse read `market()` and `position()` and use the share math themselves                                  | `ListaLendingFamilyIsolationTest.testFamilyShouldNotUseForbiddenStrings` |
| `flashLoan(address,uint256,bytes)`                                                    | same call, but the callback is `onMoolahFlashLoan(uint256,bytes)` (`0x13a1a562`), so the vault needs its own callback handler; no fee; `whenNotPaused` | `testZ6FlashLoanCallbackAndExactRepayment`, `CallbackHandlerMoolahTest`  |
| plain supply of collateral                                                            | a market can have a **collateral provider** (slisBNB) that takes the token and books it for the vault                                                  | `testZ3ProvidersAndBrokers`, `ListaLendingProviderForkTest`              |
| permissionless markets and users                                                      | per-market whitelist for entries, vault blacklist, `minLoan` (about 15.027 USD1), pausable core, liquidation **brokers**                               | `testZ7MinLoanAboutFifteenUsd`, `ListaLendingMoolahRulesForkTest`        |
| oracle `price()` per market                                                           | the Lista oracles answer `peek(token)` with 8 decimals; the fuses never read them (the vault uses its own price middleware)                            | `testZ10FeedsWorkAsOracleSources`                                        |

## Contracts

All fuses are stateless, run by `delegatecall` from `PlasmaVault.execute`, and the vault acts for itself on Moolah
(`onBehalf` and `receiver` are the vault). Constructor of every fuse: `(marketId, moolah)`. A zero `marketId` reverts
with `Errors.WrongValue`, a zero `moolah` with `Errors.WrongAddress` (the market id is checked first,
`ListaLendingFuseConstructorsTest`). Immutables: `VERSION`, `MARKET_ID`, `MOOLAH`. No fuse has transient variants.

| Contract                                   | Purpose                                                                                                                                                     |
| ------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ListaLendingSupplyFuse`                   | `enter` (supply the loan token), `exit` (withdraw; `type(uint256).max` = whole position), `instantWithdraw` (`IFuseInstantWithdraw`)                        |
| `ListaLendingCollateralFuse`               | `enter` / `exit` collateral, directly or through the market's collateral provider                                                                           |
| `ListaLendingBorrowFuse`                   | `enter` (borrow by assets or by shares), `exit` (repay by assets or by shares; whole debt by shares when the amount covers the debt)                        |
| `ListaLendingFlashLoanFuse`                | `enter`: flash loan of a granted token with the actions to run in the callback; zero amount returns early                                                   |
| `ListaLendingBalanceFuse`                  | NAV of market 65 in USD (WAD), see _Valuation_                                                                                                              |
| `lib/ListaLendingSubstrateLib`             | the only place that encodes and recognises the three kinds of market-65 words and checks grants (`internal`, inlined)                                       |
| `ext/IMoolah`, `ext/IMoolahProvider`       | trimmed interfaces: the registry getters `providers(id, token)` and `brokers(id)`, and the provider calls `supplyCollateral`, `withdrawCollateral`, `TOKEN` |
| `handlers/callbacks/CallbackHandlerMoolah` | `onMoolahFlashLoan(uint256,bytes)`: decodes the callback data and answers it; nothing else is implemented                                                   |

Data structs of the action fuses: `{bytes32 marketId; uint256 amount}` for supply and collateral (enter and exit),
`{bytes32 marketId; uint256 assets; uint256 shares}` for borrow and repay, `{address token; uint256 amount; bytes callbackFuseActionsData}`
for the flash loan. The market id is a plain `bytes32` in structs and errors. Fuse errors:
`ListaLendingSupplyFuseUnsupportedMarket(action, marketId)`, `ListaLendingCollateralFuseUnsupportedMarket`,
`ListaLendingCollateralFuseUnsupportedCollateral(token)`, `ListaLendingCollateralFuseUnsupportedProvider(provider)`,
`ListaLendingBorrowFuseUnsupportedMarket`, `ListaLendingBorrowFuseUnsupportedCollateral(token)`,
`ListaLendingFlashLoanFuseUnsupportedToken(token)`. Lista errors pass through unchanged.

## Markets 65 and 66, substrate words, grant matrix

Two vault markets (`IporFusionMarkets`):

- **65 `LISTA_LENDING`**: supply, collateral, borrow and balance fuses. Substrates are `bytes32` words of three kinds, decided only by `ListaLendingSubstrateLib`:

| Kind            | Layout                                                                 | What it grants                                                                                                                                   |
| --------------- | ---------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| Market word     | the raw Lista market `Id` (any word that is neither of the two below)  | supply, withdraw, repay and collateral withdrawal in that market; the balance fuse values the market                                             |
| Collateral word | `0x01` in bits 255..248, zeros in 247..160, token address in 159..0    | the token as collateral in every granted market whose `collateralToken` it is: collateral deposit, borrow, and counting of the collateral in NAV |
| Provider word   | `0x02` in bits 255..248, zeros in 247..160, provider address in 159..0 | routing the collateral path through that provider when Moolah registers it for the collateral token                                              |

A word with type byte `0x01` or `0x02` and zero bits 247..160 is always a collateral or provider word and is never
accepted as a market `Id`; every other word is a market `Id`. A real `keccak256` id matches a typed pattern with
probability about 2^-95. Tests: `ListaLendingSubstrateLibTest` (layouts, classification, fuzz, grants scoped to the
market id) and `ListaLendingSubstrateRulesForkTest.testShouldRefuseCollateralWordPassedAsMarket`,
`testShouldRefuseProviderWordPassedAsMarket`.

- **66 `LISTA_LENDING_FLASH_LOAN`**: the flash loan fuse. Substrates are plain token addresses (`isSubstrateAsAssetGranted`)
  of the tokens that may be flash-borrowed. `ListaLendingSubstrateRulesForkTest.testShouldRefuseFlashLoanTokenOutsideMarket66`.

**Grant matrix** (market 65):

| Action                             | Market word | Collateral word of the market's `collateralToken` | Provider word (only when Moolah registers a provider for that token) |
| ---------------------------------- | :---------: | :-----------------------------------------------: | :------------------------------------------------------------------: |
| Supply, withdraw, instant withdraw |     yes     |                         -                         |                                  -                                   |
| Repay                              |     yes     |                         -                         |                                  -                                   |
| Collateral withdrawal              |     yes     |                         -                         |                                 yes                                  |
| Collateral deposit                 |     yes     |                        yes                        |                                 yes                                  |
| Borrow                             |     yes     |                        yes                        |                                  -                                   |

Rationale: debt must always have priced collateral, and Alpha must always be able to take out collateral that a stranger
donated or whose approval was revoked. Tests: `testShouldBlockCollateralSupplyAndBorrowWithoutCollateralWord` and
`testShouldNotBlockRepayAndCollateralWithdrawalWithoutCollateralWord`.

## Vault configuration

1. **Fuses.** Add the four action fuses and register `ListaLendingBalanceFuse` as the balance fuse of market 65.
2. **Market 66 needs `ZeroBalanceFuse`.** This is a requirement: `execute` refreshes every market it touched, and a market
   without a balance fuse ends in `MarketWithoutBalanceFuse`. The flash loan is repaid inside one `execute`, so no balance
   is held there. Market 66 is therefore not a "no balance fuse" market. The test vault registers `ZeroBalanceFuse` on 66
   (`ListaLendingForkTestBase`).
3. **Dependency graph.** Add the edges **65 -> 7** and **66 -> 7** (`ERC20_VAULT_BALANCE`): borrow, withdraw and collateral
   withdrawal return tokens to the vault, so the vault's ERC20 balance has to be refreshed in the same `execute`.
   Every suite asserts `totalAssets()` as left by `execute` against an independent calculator, which fails on a wrong graph
   (`_assertNav` in the test base).
4. **Market 7 and prices.** Grant market 7 the tokens the vault can hold (collateral tokens, borrowed tokens, flash-loan
   tokens; the underlying asset is not a market 7 substrate in the tested configuration). **Every token granted in
   market 7 must have a price source in the vault's price oracle middleware**, see _Valuation_ for what happens otherwise.
   The balance fuse also needs a price for the loan token and for each approved collateral token.
5. **Callback handler.** Register `CallbackHandlerMoolah` with `updateCallbackHandler(handler, Moolah, 0x13a1a562)`. Without
   it the flash-loan callback reverts the whole `execute` with `HandlerNotFound()`
   (`ListaLendingFlashLoanForkTest.testShouldRevertWithHandlerNotFoundWhenHandlerIsNotRegistered`).
6. **Substrates.** Market 65: market words of the Lista markets, collateral words of their collateral tokens, provider
   words for markets that use a provider. Market 66: the flash-loan tokens.
7. **Instant withdraw.** See _Instant withdraw_; only markets whose loan token is the vault's underlying asset.

## Alpha flows

All flows run through `PlasmaVault.execute` as Alpha. Every action in the fork suites asserts the fuse event and the
change of the vault's `position()` in Moolah, and the loan-token allowance to Moolah is zero after each action
(`_assertAllowanceZero`).

- **Supply and withdraw** (`ListaLendingSupplyForkTest`). Supply approves Moolah for the exact amount and resets it.
  Withdraw is trimmed to the vault position and to the free liquidity of the market; a request that covers the whole
  position while the whole position is liquid goes **by shares**, so a full exit leaves no dust
  (`testShouldClearTheWholePositionOnFullExitBtcbMarket`, `...XautMarket`). A request above the position is trimmed
  (`testShouldTrimAmountAboveThePositionToThePosition`), a withdrawal above the free liquidity is trimmed to it
  (`testShouldTrimWithdrawalToFreeLiquidityWhenSecondAccountBorrowedTheRest`), no liquidity or a zero amount makes no
  call (`testShouldDoNothingWhenThereIsNoFreeLiquidity`, `testShouldMakeNoCallForZeroAmount`). The fuse does not call
  `accrueInterest`; free liquidity does not change with accrual and an exact-liquidity withdrawal passes with interest
  not yet booked (`ListaLendingSupplyAccruedForkTest`).
- **Collateral and borrow** (`ListaLendingCollateralBorrowForkTest`). Collateral deposit needs the collateral word, is
  trimmed to the vault's balance and uses an exact allowance that is reset. Borrow is one step (no activation delay)
  and needs the market word and the collateral word. A borrow below Lista's `minLoan` (about 15.027 USD1, measured)
  reverts with Lista's error (`ListaLendingMoolahRulesForkTest.testShouldRefuseBorrowBelowMinimumLoan_AndAllowTheMinimum`).
  A borrow with both `assets` and `shares` set is refused by Moolah with `inconsistent input`; the same `assets` alone pass
  (`testShouldRevertWithInconsistentInput_WhenBorrowAssetsAndSharesBothGiven_ThenBorrowWithAssetsOnly`).
  Collateral withdrawal with debt reverts `insufficient collateral` and works after a repay
  (`testShouldRefuseCollateralWithdrawalWithDebtAndAllowAfterRepay`). Through a provider, borrow and repay need only the
  market word and the collateral word, not the provider word
  (`ListaLendingProviderForkTest.testShouldBorrowAndRepay_WhenProviderWordNotGranted`), and a part of the collateral can be
  withdrawn through the provider (`testShouldWithdrawPartOfCollateralThroughProvider`).
- **Withdraw has no minimum, supply does.** On the lender side `Moolah.withdraw` does not check `minLoan`; `supply` does (the
  borrower side is different: borrow and repay check it too, see _Collateral and borrow_ and _Repay_). A withdrawal can
  therefore leave a remainder below `minLoan`, and the remainder stays in the position
  (`ListaLendingSupplyForkTest.testShouldWithdrawLeavingRemainderBelowMinLoan_ThenRequireNextSupplyToReachMinLoan`). The next
  supply must lift the **whole position** to at least `minLoan`; a top-up that leaves the position below it reverts with
  `remain supply too low`, a small top-up that lifts the position to `minLoan` or more passes. This is a loud revert on the
  supply, not a block on withdrawals.
- **Repay** (`ListaLendingBorrowEdgesForkTest`). `shares > 0` repays `min(shares, position shares)` by shares and takes
  precedence over `assets`. Otherwise an `assets` value at or above the current debt (computed with accrued interest)
  repays **the whole debt by shares**, so no dust remains (`testShouldRepayWholeDebtByShares_WhenAssetsEqualDebt`,
  `...WhenAssetsAboveDebt`). An amount below the debt is a partial repay, and Lista refuses a remainder below the minimum
  with `remain borrow too low` (`testShouldRevert_WhenRepayAssetsLeaveDebtBelowMinLoan`, `testShouldRepayPartially_WhenRemainingDebtAboveMinLoan`):
  with `debt - 1` the remainder is dust and the call reverts. After interest accrues the old principal no longer repays the
  debt (`testShouldHandleRepayEdgesWithAccruedInterest`). The vault must hold the repaid amount; a full repay needs the
  debt rounded up, about 1 wei above the borrowed amount (`ListaLendingProviderForkTest.testShouldRoundTripSlisBnbThroughProvider`).
  The repay allowance is raised to the maximum for the call and reset to zero right after (`ListaLendingAllowanceResetTest.testRepayResetsAllowanceAfterShortPull`).
  **Lista oracle outage.** Moolah reads the market price through the Lista oracle in some actions only, and the oracle
  reverts `invalid resilient oracle price` when a price is older than the **configured** `timeDeltaTolerance` of its token
  (86,700 s for USD1 and 360 s for BTCB at the pinned fork block; tested only as the advance tolerance plus one second, not a
  measured expiry boundary, see _Lista oracle freshness_). Measured with the oracle mocked to revert
  (`ListaLendingMoolahRulesForkTest.testShouldUnwindWithFullRepay_WhenListaOracleReverts`):

    | Action during the outage                                    | Result                                       |
    | ----------------------------------------------------------- | -------------------------------------------- |
    | partial repay (the minimum-loan check reads the price)      | refused                                      |
    | supply                                                      | refused (and still refused after the unwind) |
    | borrow                                                      | refused                                      |
    | collateral withdrawal while debt remains                    | refused                                      |
    | **full repay by shares** (debt ends at zero, no price read) | passes                                       |
    | collateral withdrawal after the full repay                  | passes                                       |
    | supply withdrawal                                           | passes                                       |

    **Runbook.** During an outage unwind in this order: full repay by shares (call `exit` on the borrow fuse with a
    `shares` value, or with `assets` at or above the debt, which also repays by shares), then withdraw the collateral, then
    the supply. Do not plan on partial repay, borrow or supply while the oracle is down. Prefer the repay with
    `shares = type(uint256).max`: the fuse trims it to the position's shares and makes no extra read of the interest rate
    model. The repay by `assets` at or above the debt reads the model once to compute the current debt; with Lista's models
    today that read fails exactly when the repay itself would fail (read from the Lista source, not tested), so the two ways do
    not differ in practice, but the shares path has the fewest reads. The table above was measured with
    `assets = type(uint256).max`; both ways end in the same `Moolah.repay(params, 0, borrowShares, ...)` (read from the fuse
    code, not tested separately). The trim of an oversized `shares` value is tested in
    `ListaLendingBorrowEdgesForkTest.testShouldTrimRepayShares_WhenSharesAbovePosition`.

- **Flash-loan loop** (`ListaLendingFlashLoanForkTest`). `enter` checks the token against market 66, calls
  `flashLoan` with callback data that approves Moolah for exactly the borrowed amount, and resets the allowance to zero
  afterwards. The callback runs ordinary fuse actions. The repayment may be funded by a borrow made inside the callback
  (`testShouldFundRepaymentFromBorrowMadeInCallback`: the whole flash goes to a supply in a second market, then collateral
  and a borrow restore the funds for the repayment); an unfunded repayment reverts with Moolah's `transferFrom reverted`
  and leaves positions unchanged (`testShouldRevertWhenRepaymentIsNotFundedInCallback`). A token granted in market 66 but
  on Lista's flash-loan blacklist reverts `token blacklisted`; a Lista pause reverts `EnforcedPause()` and works again after
  the unpause; a token outside market 66 reverts `ListaLendingFlashLoanFuseUnsupportedToken`; a zero amount returns early
  with an event with amount 0 (`testShouldDoNothingOnZeroAmount`). The flash loan has no fee (`testZ6FlashLoanCallbackAndExactRepayment`);
  because the approval is exactly the borrowed amount, a fee introduced by a Lista upgrade makes the repayment exceed the
  allowance and the whole `execute` reverts (no value moves) until a new fuse version exists. Unregistering the handler with
  `updateCallbackHandler(address(0), Moolah, 0x13a1a562)` removes the ability
  (`CallbackHandlerMoolahTest`, `ListaLendingFlashLoanForkTest`).

## Instant withdraw

`ListaLendingSupplyFuse` implements `IFuseInstantWithdraw`. The vault configuration entry is the supply fuse with
`params = [0, marketId]` (`params[0]` is filled with the amount by the vault, `params[1]` is the Lista market id). Add only
markets whose loan token is the vault's underlying asset (the fuse does not check it, same as the Morpho family).

- The vault pulls `assets + 10` wei from the markets (`WITHDRAW_FROM_MARKETS_OFFSET`); the fuse trims to position and free
  liquidity, as in `exit`. Reads (`position`, `idToMarketParams`, market totals) are outside any `try`, so a failing read is
  loud. Only `Moolah.withdraw` is in `try/catch` and only on the instant path.
- Under a Lista pause `Moolah.withdraw` reverts: the fuse emits `ListaLendingSupplyFuseExitFailed` and withdraws nothing.
  The vault then pays from idle funds and reverts on the underlying-asset transfer when idle is not enough
  (USD1 text `ERC20: transfer amount exceeds balance`) (`ListaLendingInstantWithdrawForkTest.testShouldSkipMarketOnListaPauseAndPayFreeFunds`,
  `testShouldEmitExitFailedForEveryMarketOnPause`, `testShouldRevertWhenListaLiquidityPlusIdleIsTooSmall`).
- **Which skips leave an event.** Only a reverting `Moolah.withdraw` emits `ListaLendingSupplyFuseExitFailed`. A market
  skipped because the position is empty or the market has no free liquidity returns silently, with no event and no `Moolah.withdraw` call (the fuse still reads `idToMarketParams` and
  `position`, and for the liquidity check the market totals and the interest rate model, outside any `try`).
  Monitoring that needs to see the second case reads the market state on chain.
- A withdrawal that leaves a remainder below `minLoan` is paid normally, because Moolah does not check the minimum on
  withdraw (`testShouldPayUserWithdraw_WhenRemainderIsBelowMinLoan`).
- An entry without liquidity is skipped and a second source pays the rest (`testShouldSkipEntryWithoutLiquidityAndLetSecondPay`,
  `testShouldTrimToFreeLiquidityAndLetSecondSourcePayTheRest`); so are an empty market
  (`testShouldSkipEmptyMarketSilentlyAndLetSecondPay`) and a market whose withdraw fails with an `ExitFailed` event
  (`testShouldSkipOneMarketWithExitFailedAndStillPayFromSecond`); when idle covers the withdrawal the fuse is not called
  (`testShouldNotCallFuseWhenIdleCoversUserWithdraw`).
- An entry whose market word is not granted fails in the fuse and the vault skips it with `InstantWithdrawalFuseFailed`
  (`testShouldSkipEntryWhoseMarketWordIsNotGranted`).

Collateral withdrawal, borrow and repay are Alpha-only; there is no instant path for them.

## Valuation (`ListaLendingBalanceFuse`)

The balance fuse values market 65 in USD, 18 decimals (WAD). It iterates the granted **market words** only: collateral and
provider words are skipped (`ListaLendingBalanceFuseForkTest.testShouldSkipNonMarketWords`,
`ListaLendingBalanceFuseTest.testShouldSkipCollateralAndProviderWords`). The price of every token comes from the vault's
price oracle middleware.

**Per-market floor.** For each isolated market:

```
value(market) = max(0, (S - D) * loanTokenPrice + approved collateral * collateralPrice)
balance       = sum of value(market) as uint256
```

`S` is the supply in the loan token rounded down, `D` the debt rounded up, both with the interest accrued up to the current
block (`expectedMarketBalances`). `S - D` is converted to USD once (one conversion, one rounding). The valuation with accrued interest on a borrow position
is proven by `ListaLendingBorrowInterestForkTest.testShouldHandleRepayEdgesWithAccruedInterest` (compared with
`ListaLendingNavCalculator`). An underwater market
contributes 0: it does not lower the other markets, does not make the sum negative and does not revert
(`ListaLendingBalanceFuseFloorForkTest.testShouldValueOnlyHealthyMarketWhenOtherMarketIsUnderwater`,
`testShouldReturnZeroWhenOnlyMarketIsUnderwater`, `testShouldKeepValueOfHealthyConfiguration`, and the same three on mocks in
`ListaLendingBalanceFuseTest`, plus the fuzz tests `testFuzzShouldEqualSumOfFlooredMarketValues`,
`testFuzzShouldNotRevertWhenMarketIsUnderwater`). Rounding: `testShouldRoundSupplyDownOnOddValues`,
`testShouldRoundDebtUpOnOddValues`, `testShouldConvertNetOfSupplyAndDebtOnce`.

**Reads.** An empty position contributes 0 and needs no price and no further read (`testShouldNeedNoPriceForEmptyPosition`,
`testShouldNotReadPriceForEmptyPosition`). The market totals (and therefore the interest rate model) are read only when the
vault has supply or borrow shares; a position that holds only collateral, a donation included, reads neither totals nor
the rate model (`testShouldValueCollateralOnlyPositionWithoutReadingMarketTotalsOrIrm`). A zero net is not priced. There is no
`try/catch`: a missing price for a token that has a position reverts with the middleware's `UnsupportedAsset`
(`ListaLendingBalanceFuseForkTest.testShouldRevertWithUnsupportedAssetWhenCollateralPriceMissingForPosition`), a zero price or
a failing feed with `UnexpectedPriceResult` (`ListaLendingBalanceFuseTest.testShouldRevertWithUnexpectedPriceResultWhenLoanTokenPriceIsZero`,
`ListaLendingBalanceFuseForkTest.testShouldRevertWithUnexpectedPriceResultWhenCollateralPriceIsZeroForPosition`; an empty
position needs no price: `ListaLendingBalanceFuseTest.testShouldNotReadZeroPriceForEmptyPosition`), and a reverting rate model or Moolah view reverts the valuation
(`testShouldRevertWhenIrmRevertsForBorrowPosition`, `testShouldRevertWhenMarketTotalsRevertForSupplyPosition`). The result
agrees with an independent calculator that never calls the fuse (`testShouldAgreeWithCalculatorForDepositDebtAndCollateral`).
The Moolah getters used are plain storage reads, so valuation keeps working while Moolah is paused
(`ListaLendingMoolahRulesForkTest.testShouldKeepValuationWorking_WhenMoolahIsPaused`).

**Mixed market: the floor does not guarantee conservatism.** When the vault both supplies the loan token and borrows in the
same market, the plain supply is netted against the debt although it is not collateral. This plain floor is **not
guaranteed to be conservative against what is left after a liquidation**: the liquidator takes an incentive out of the
collateral, and the bad debt the position leaves is written off against all lenders of the market, the vault included.
Example (LLTV 0.70, market supply 200, vault supply 100, vault debt 105, collateral worth 100): the fuse values the market
at 95; a liquidation of the whole collateral repays about 91 and writes off about 14, and the vault's supply is then worth
about 93. The value is overstated once the vault holds a large share of the supply (already at 50% in the example) and
understated when the share is small (`ListaLendingBalanceFuseTest.testShouldValueMixedMarketAboveWhatIsLeftAfterLiquidation`).
On the fork, in the XAUt -> USD1 market (LLTV 0.77, liquidation incentive about 1.074) with the vault holding 52.38% of the
supply, the valuation before a real liquidation is 18,213,476.18 USD1 and after it 18,210,252.59 USD1: about 3,223.6 USD1
overstated (`ListaLendingBalanceFuseFloorForkTest.testShouldValueMixedMarketAboveWhatIsLeftAfterRealLiquidation`).
**Do not supply and borrow in the same Lista market with one vault.** A refined mixed-market valuation can be added as a new
fuse version.

**Revoked collateral word.** When the collateral word of a market is revoked while the vault has debt there, the collateral
is hidden from the valuation: the market is valued at the negative net debt, so it contributes 0 and does not revert, and
the NAV is understated by whatever the hidden collateral was worth above the debt. Re-granting the word restores the value
(`ListaLendingBalanceFuseFloorForkTest.testShouldReturnZeroWhenCollateralWordRevokedWithDebtAndRestoreOnRegrant`).

**Donations.** Moolah lets anyone supply collateral or the loan token on behalf of the vault.

- Collateral of a token whose collateral word is not granted is **ignored** by the valuation and Alpha can withdraw it with
  the market word alone (`ListaLendingDonationForkTest.testShouldIgnoreDonatedXautAndLetAlphaWithdrawItWithMarketWordAlone`);
  Alpha cannot deposit it (`testShouldRefuseAlphaSupplyingXautWithoutCollateralWord`).
- **Rule: a token granted in market 7 must have a price.** The withdrawal returns the token to the vault, the market 7
  refresh then prices it, and a token granted in market 7 without a price makes the whole withdrawal revert with
  `UnsupportedAsset()` at that refresh (`testShouldRevertWithdrawalWhenXautIsGrantedInMarket7WithoutPrice`). Either grant the
  token in market 7 only together with a price source, or keep it out of market 7.
- Donated loan-token supply counts as a normal deposit (`testShouldCountDonatedLoanTokenSupplyAsDeposit`). Anyone can open
  such a position for the vault in **every granted market**, with at least `minLoan` (about 15 USD1) because Moolah checks
  the minimum on supply; the vault keeps the funds and Alpha can withdraw them. From then on the valuation reads that market
  (totals, interest rate model and the price of the loan token) on every refresh, also in a market the vault never entered.
  The valuation has no `try/catch`, so a failing read there is loud and blocks every refresh of market 65: an Alpha `execute`
  on market 65, `updateMarketsBalances`, and a withdrawal that must pull from market 65 revert. Deposits and withdrawals paid
  from idle funds do not refresh the market and continue at the last cached value of market 65, so the effect is stale
  pricing, not a halt (core vault rule, read from `PlasmaVault`, not tested in this family). Rules: grant market words only for markets the vault uses; make sure the loan token has a price
  in the middleware before granting the market word; if the read of a market breaks, Alpha can try to withdraw the position, but the exit itself reads the market totals and
  the interest rate model, so it fails too when those reads are the broken ones; then the atomist revokes the market word,
  which removes the market from the valuation (`ListaLendingBalanceFuseTest.testShouldReturnZeroForEmptySubstrateList`; the
  NAV drops by the market value and the word must be re-granted before an exit, see _Substrate changes with an open
  position_).
- **Market limit.** Accrued interest and donated positions count toward a market limit of market 65, and the limit is
  checked in `PlasmaVault.execute` after an Alpha operation, not on deposits, user withdrawals or refreshes. Keep headroom
  below the limit. If the market sits above it, an `execute` on that market reverts with `MarketLimitExceeded` until Alpha
  brings the market under the limit in the same transaction or the atomist raises the limit. This is a core vault
  rule (read from `PlasmaVault`, not tested in this family), accepted as a known risk in IL-8628; it is not specific to Lista and nobody loses funds.
- Collateral donated through a provider that the fuse cannot use (`BNBProvider`) is not withdrawable by the fuse, see
  _Which Lista markets are supported_.

## Which Lista markets are supported

| Market kind                                                              | Support                                                                                                                                                                                                                              | Tests                                                                                                                                                                                 |
| ------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Plain markets (no provider, no broker): BTCB -> USD1, XAUt -> USD1       | supply, collateral, borrow, repay, withdraw, valuation                                                                                                                                                                               | `ListaLendingSupplyForkTest`, `ListaLendingCollateralBorrowForkTest`, `testZ5...`                                                                                                     |
| slisBNB collateral, WBNB loan (market `0x2bb6...c5ec`)                   | collateral **through the provider**, borrow WBNB, repay, valuation; the provider word is required                                                                                                                                    | `ListaLendingProviderForkTest`                                                                                                                                                        |
| `BNBProvider` markets (native BNB collateral, BNB -> USD1)               | **lender only**: supply and withdraw USD1 works. BNB collateral is not supported: enter reverts (`FailedInnerCall()`), exit reverts (`transfer failed`), so collateral donated through `BNBProvider` cannot be withdrawn by the fuse | `ListaLendingMoolahRulesForkTest.testShouldSupplyAndWithdrawUsd1_OnNativeProviderMarket`, `ListaLendingProviderForkTest.testShouldRevertEnterAndExit_WhenBnbProviderGrantedByMistake` |
| Broker markets (for example slisBNB -> WBNB with broker `0x2269...3cac`) | **not supported** for borrowing: borrow and repay revert `not broker`. Supply and withdraw work, but a direct supply earns **0%**; do not supply there                                                                               | `testShouldRefuseBorrow_AndAllowSupplyWithdraw_OnBrokerMarket`, `testShouldEarnNothingOnBrokerMarket_WhileSupplyOnPlainMarketEarns`                                                   |

On a market where a collateral provider is registered the market word alone is not enough, see the next section.

## Collateral providers (slisBNB)

`ListaLendingCollateralFuse` reads `providers(id, collateralToken)` from Moolah **only to choose the path**:

- no provider: the direct path (`Moolah.supplyCollateral` / `withdrawCollateral`, allowance to Moolah);
- a provider registered: the provider word of that address must be granted on market 65, on **both enter and exit**,
  otherwise the fuse reverts with `ListaLendingCollateralFuseUnsupportedProvider(provider)`. Enter approves the provider for
  the exact amount, calls `provider.supplyCollateral(marketParams, amount, vault, "")` and resets the allowance to zero; exit
  calls `provider.withdrawCollateral(marketParams, amount, vault, vault)`.

The provider address never comes from calldata and is never trusted from Lista alone: Lista's MANAGER can attach or swap a
provider without a timelock, and the fuse approves the provider and calls it from the vault context. Because the word is
needed on exit as well, when Lista attaches a provider to a market that already holds vault collateral (a donation included),
that collateral leaves only after the atomist grants the provider word
(`ListaLendingProviderForkTest.testShouldRefuseExit_UntilWordGranted_WhenListaAttachesProviderToPlainMarket`). When Lista
swaps the provider, enter and exit are refused until the new provider word is granted
(`testShouldRefuseEnterAndExit_WhenListaSwapsProvider_ThenAllowAfterRestore`); a swap is a remove followed by an add, and
between the two the market has no provider (the direct path). Provider-word checks: `testShouldRefuseEnter_WhenProviderWordNotGranted_ThenAllowWithWord`,
`testShouldRefuseExit_WhenProviderWordNotGranted_ThenAllowWithWord`.

The fuse checks neither the provider's `TOKEN()` nor the effect of the provider call: providers and Moolah are changed by the
same Lista administration (see below). A substituted provider can let a stranger take the vault's collateral even without
debt, which is the documented trust in Lista (`testShouldLetSubstitutedProviderWithdrawVaultCollateral_WhileRealProviderRefusesStranger`).

**Auxiliary token.** The slisBNB provider books an auxiliary Lista token for the vault: on enter the vault receives
about the same amount (about 1:1 to the collateral) of the token at `0x4b30fcAA7945fE9fDEFD2895aae539ba102Ed6F6`, and exit
burns it. The fuse neither values nor manages it. It is **not valued**: while collateral sits in the provider path the vault
holds an unpriced token (it is not granted in market 7), so it is absent from the NAV; the collateral itself is valued through
the position (`ListaLendingProviderForkTest.testShouldRoundTripSlisBnbThroughProvider`, "auxiliary token" assertions).
Do not grant it in market 7 without a price.

## Lista rules the fuses pass through

Measured on the fork (`ListaLendingMoolahRulesForkTest`, `ListaLendingFlashLoanForkTest`, `ListaLendingInstantWithdrawForkTest`).
The fuses neither change nor check these; the errors pass through.

- **Pause.** Under a Lista pause every money movement reverts `EnforcedPause()`; only valuation and refresh keep working;
  only MANAGER can unpause (`testShouldRefuseEveryMoneyMovement_WhenMoolahIsPaused`,
  `testShouldAllowOnlyManagerToUnpause_ThenMoneyMovesAgain`). A pause blocks repay and withdraw too, so plan positions for
  that. The pause can be set by the PAUSER role.
- **Market whitelist.** It blocks only entries (supply, collateral in, borrow, `not whitelist`); exits and repay stay open
  (`testShouldRefuseEntries_WhenVaultIsNotOnMarketWhitelist`).
- **Vault blacklist.** It blocks only supply (`blacklisted`); withdrawal works (`testShouldRefuseSupplyAndAllowWithdraw_WhenVaultIsBlacklisted`).
- **Broker markets.** Borrow and repay revert `not broker`. A broker attached by MANAGER to a market with vault debt **blocks
  repay and borrow until MANAGER detaches it** (`testShouldRefuseRepay_WhenBrokerIsAttachedToMarketWithDebt`,
  `testShouldBlockRepay_WhenManagerAttachesBrokerToPlainMarket`). See also the write-off power of a broker in _Lista
  administration and recommendations_.
- **Minimum loan.** About 15.027 USD1 on the tested markets. A supply of `minLoan - 1` or of exactly `minLoan` (15.0267 USD1)
  is refused with `remain supply too low`; the accepted threshold is 34 wei above `minLoan` because Lista checks the assets
  of the minted shares (`testShouldRefuseSupplyBelowMinimumAndAllowValidSupply`).
- **Permissioned liquidation.** `liquidate` requires the caller to be on Lista's liquidation whitelist of the market. Read on
  chain, not tested: the BTCB -> USD1 and XAUt -> USD1 markets list the same 3 addresses at the pinned block. Bad debt is
  written off only inside `liquidate`, which also needs the Lista oracle. So a bad position of the vault cannot be
  liquidated by an outsider, and while the oracle reverts no liquidation happens either. The vault itself is not on the
  whitelist and the fuses have no liquidation action.
- **Roles.** `setProvider`, `setMarketBroker`, `setWhiteList`, `setVaultBlacklist` and `unpause` need the MANAGER role
  (`testShouldRequireManagerRole_ForListaAdministration`, `testZ8SafesHoldRoles`).
- **Flash loan.** No fee, `whenNotPaused`, a MANAGER-maintained token blacklist (see _Alpha flows_).

## Lista administration and recommendations

The vault depends on components that the fuses cannot pin. Read on chain at the pinned block (not tested except where a test
is named):

- **MANAGER role of Moolah.** 5 holders: a Safe with a 3-of-6 threshold and **no timelock** (`testZ8SafesHoldRoles`), plus
  4 Lista contracts (EmergencySwitchHub, BatchManagementUtils, MarketFactory, PositionMigrator). The contracts are limited by
  their own code (for example MarketFactory sets brokers and providers only on markets it creates), but the trust root is
  not one Safe.
- **PAUSER role.** A Safe with a 1-of-15 threshold, plus the EmergencySwitchHub contract.
- **Upgrades.** Moolah, the interest rate model (IRM) and the slisBNB provider are upgradeable by a Lista TimeLock with a
  minimum delay of 24 hours. An IRM or provider upgrade can change valuation, so it may need a new fuse version.
- **Oracle.** The Lista resilient oracle is owned by a Safe **without** a timelock (not by the TimeLock above).
- **IRM BOT role.** Held by an EOA and one contract at the pinned block. It sets a market's borrow-rate cap and floor with no
  delay.

What these roles can do, and what it means for the vault:

- **Attach or change a collateral provider** of a market: the provider can then withdraw the collateral of the vault in that
  market (and the fuse approves it for deposits). The provider word is the atomist's counter-measure (see above); a
  provider swap is visible as a provider registration event (the registration event is called `AddProvider`; the event name
  is not asserted by a test).
- **Attach a provider for the loan token** of a market (for example `BNBProvider` is registered for the WBNB loan token of
  the slisBNB markets). Moolah skips the borrower authorization check of `borrow` when the caller is the market's loan-token
  provider and the receiver is that provider (Moolah code, not exercised by a test). The real `BNBProvider` checks the
  authorization itself, so the exposure is a provider that MANAGER registers or swaps. **The vault cannot grant or withhold
  this power**: no word or action of the vault controls it, so there is no vault-side counter-measure. The exposure is the
  borrowing capacity (LLTV times collateral) of every market where the vault holds collateral. Use monitoring (below) and
  keep collateral positions small.
- **Attach a broker** to a market. Two effects:
    1. Repay and borrow of the vault stop (`not broker`) until MANAGER detaches it.
    2. **Write-off against lenders.** The broker can write off any direct borrower's debt (`liquidateBrokerPosition`), which
       lowers the market's total supply by the written-off assets, so the lenders bear it pro rata. Measured on the fork:
       after MANAGER attached a broker, the broker wrote off a direct borrower's 1,000,000 USD1 debt; total supply fell by the
       same amount and the vault (50,000 USD1 supplied) lost 1,008.16 USD1, its pro-rata share; a non-broker caller got
       `not broker` (`ListaLendingMoolahRulesForkTest.testShouldWriteOffDirectBorrowerDebtAgainstLenders_WhenManagerAttachesBroker`).
       The market was about 91% utilized at that block (about 89% at the pinned base block, read on chain). A lender is
       therefore exposed up to the market's utilization. With a broker attached Moolah also ignores a direct borrower's debt in
       the health check: the borrower can withdraw all collateral and keep the debt, and cannot be liquidated
       (`testShouldIgnoreDirectBorrowerDebtInHealthCheck_WhenBrokerIsAttached`). The setting and the write-off can happen in
       one transaction, so monitoring cannot react in time and the fuses have no guard against it; this is accepted trust in
       Lista's MANAGER.
- **Set the interest rate cap and floor (BOT role of the IRM).** The cap has no upper bound and the floor may be set up to
  the cap, with no delay and no booking of past interest at the new rate. Measured: the BOT (an EOA, read from
  `getRoleMember(BOT, 0)`) set both to a value 1,000,000 times higher, `borrowRateView` returned it in the same block, and
  the MANAGER and other callers were refused (`testShouldLetIrmBotSetRateCapAndFloorWithoutDelay`). With a rate of 1e15 per
  second for one hour the NAV of a lender rose by a factor of 8.3 without a revert; with 1e21 per second the interest
  overflows Moolah's `uint128` totals, `updateMarketsBalances` and the fuse withdraw revert `max uint128 exceeded`, and
  `totalAssets()` answers from the stale cache. All Moolah operations on that market revert until the rate is lowered
  (`testShouldFollowExtremeRateAndRevertOnUint128Overflow_WhenIrmBotRaisesCapAndFloor`). For a borrower a high rate eats
  the health margin quickly. This is accepted trust in the BOT key.
- **Swap the slisBNBx minter of the slisBNB provider.** Every provider enter, exit and liquidation calls the minter's
  `rebalance`; the provider's MANAGER (the same Safe) can swap the minter with no delay, and while a provider is set Moolah
  forbids the direct collateral path. A broken minter therefore blocks slisBNB collateral movements (read from the
  provider code, not tested).
- Change whitelists and the vault blacklist, and unpause.

**Donation counted in NAV.** `BNBProvider.supplyCollateral(marketParams, onBehalf, data)` accepts any `onBehalf`. If the
WBNB collateral word is granted, the balance fuse counts such donated collateral, and the fuse cannot withdraw it (see _Which
Lista markets are supported_). Read from the provider code, not tested.

The market oracles also sit under Lista's administration, and a Lista oracle can revert `invalid resilient oracle price` when a
price is older than the token's configured tolerance (USD1 86,700 s, BTCB 360 s at the pinned fork block; the BTCB -> USD1
market can therefore go stale within minutes; see _Lista oracle freshness_ and _Alpha flows_, Repay, for the outage runbook).

**Recommendations.**

1. Start with **lender positions** (supply of the loan token). Their exits stay open under whitelist and blacklist, and
   there is no collateral or provider exposure. They are still exposed to a broker write-off up to the market's
   utilization: **size lender positions by the utilization of the market** and prefer less utilized markets.
2. Take **collateral and borrow positions in small scale** first, only on markets whose collateral is held directly (or
   through the slisBNB provider with the provider word granted), and keep **borrow positions with health headroom** under
   active monitoring, because the rate cap and the oracle sit under hot or untimelocked keys.
3. **Monitor** (a follow-up ticket is pending for a keeper or monitoring job; until then monitor by hand): provider
   `AddProvider` and `RemoveProvider` events, `SetMarketBroker` and `Liquidate` events emitted for a broker, `Pause`, the IRM
   events `BorrowRateCapUpdate` and `BorrowRateFloorUpdate` on the IRM of every market used, the slisBNB provider event
   `SlisBNBxMinterChanged`, plus whitelist changes. React by revoking the matching words or by exiting. Event names are read
   from the Lista sources and are not asserted by a test.
4. Do not supply and borrow in the same market (see _Valuation_) and do not hold unpriced tokens in market 7.

## Price requirements

- The vault's `PriceOracleMiddleware` must have a price source for the **loan token** of every valued market (USD1 in the
  tested markets, even when USD1 is the vault's underlying asset), for every **approved collateral token** and for every token
  granted in **market 7**. A missing source reverts the valuation or the refresh (see above).
- Price decimals: the middleware answers `(price, decimals)` and the fuse converts with it. Feeds and Lista's `peek` use 8
  decimals; the vault middleware normalises its answers to 18 (`testZ10FeedsWorkAsOracleSources`).
- The tests build their own middleware and use these sources: Chainlink USD1/USD, BTC/USD, BNB/USD, XAU/USD and Lista's
  slisBNB feed (`ListaLendingBscAddresses`). **Production price sources for USD1 and slisBNB are not provided by this family**
  and need their own source registration and feeds (IL-9855).
- **XAUt.** The XAUt -> USD1 market needs a price for the XAUt token. The test feed (Chainlink XAU/USD) prices the metal, not
  the token, and the difference between the two was not checked. The production source for XAUt is undecided and belongs to
  IL-9855.
- **Lista oracle freshness.** The real Lista resilient oracle refuses a price older than the **configured**
  `timeDeltaTolerance` of the token; at the pinned fork block it is 86,700 s for USD1 and 360 s for BTCB. The test advances
  time by tolerance plus one second and sees `peek` revert with `invalid resilient oracle price`. This shows a revert after
  the tested time advance, **not** the exact moment a price expires: the source prices already have some age at the fork
  block, so they expire earlier. The error passes through the supply fuse unchanged; a withdrawal does not read the oracle
  and still works (`ListaLendingOracleStalenessForkTest.testShouldRevertPeekWithInvalidResilientOraclePrice_WhenPriceIsOlderThanTolerance`,
  fork offset 15, one test because it uses `vm.warp`).
- The vault values positions with its middleware, Lista liquidates with its own oracle. The two can differ: a position
  that looks healthy for the vault can be liquidatable at Lista, and the reverse.

## Substrate changes with an open position

The fuses do not validate substrate changes against open positions; the atomist is responsible.

- **Market word revoked** with a position open: the fuse stops valuing that market (the NAV drops by its value) and supply,
  withdraw, repay and collateral withdrawal in it revert with `...UnsupportedMarket`
  (`ListaLendingSubstrateRulesForkTest.testShouldRefuseMarketOutsideTheListInEveryFuse`). Re-grant before exiting.
- **Collateral word revoked**: collateral is hidden from the NAV (see _Valuation_); collateral deposit and borrow are refused,
  repay and collateral withdrawal still work (`testShouldNotBlockRepayAndCollateralWithdrawalWithoutCollateralWord`).
- **Provider word revoked or the provider changed by Lista**: collateral deposit and withdrawal through the provider are
  refused until the right word is granted (see _Collateral providers_).
- **Market 7 token granted without a price**: withdrawals and borrows that return that token revert at the refresh.
- `PlasmaVaultConfigLib` rejects a duplicate grant of the same word; a grant replaces the whole list, so list every word.

## Not supported

- **SDK.** The Python SDK (`ipor-fusion.py`) has no encoders, readers or chain data for these markets. Follow-up tickets:
  **IL-9859** (add the Lista Lending markets 65 and 66 with fuse encoders and risk coverage) and **IL-9857** (add BNB Chain
  (56) as a supported chain). No SDK code is part of this change. Note for the SDK: market 66 needs a balance fuse and must
  not be treated as a "no balance fuse" market, and the registry directory for BNB Chain has to be named `bsc`.
- Transient variants (`enterTransient`, `exitTransient`) of any fuse.
- `settle`, liquidation, and supply-with-callback fuses; only supply, collateral, borrow, repay, flash loan and balance.
- Collateral through `BNBProvider` (native BNB) and markets with a liquidation broker.
- Valuation or management of the provider's auxiliary token.
- The refined mixed-market valuation (see _Valuation_).
- Flash-loan fees; production price feeds, including XAUt (IL-9855); deployment, `ipor-abi` entries, the fuse whitelist.

## Code origin

The family is a renamed copy of the **Lido Lend family @ `995d8ad4`** (the Lido Lend fuse directory at that commit, with these deviations:

1. repay does not call the Morpho balances helper's borrow-assets read (it uses raw slot reads Moolah does not have); the
   borrow fuse has a private `_currentDebtAssets` that uses `expectedMarketBalances` and `SharesMathLib.toAssetsUp`, and
   the Lido Lend code and the Morpho libraries stay untouched;
2. the supply fuse implements `IFuseInstantWithdraw`; exit and instant withdraw share one `_exit`;
3. there is no `settle` fuse and no market controller interface;
4. the balance fuse skips every word that is not a market word (collateral and provider words);
5. the flash loan has its own callback handler and works only when Moolah is not paused;
6. the collateral fuse has the provider path.

`ListaLendingFamilyIsolationTest` scans every Solidity file of this directory and the Moolah callback handler and fails on
raw slot reads, the Morpho storage libraries, any import from the Morpho or Lido Lend fuse directories, and the borrow- and
supply-assets helpers that read through raw slots. Fixes made later in the Lido Lend family are **not inherited**: port them
by hand and review this family as a diff against the template at `995d8ad4`.

## Tests and RPC

Tests are in `test/fuses/lista_lending/`:

- Without RPC: `ListaLendingSubstrateLibTest`, `CallbackHandlerMoolahTest`, `ListaLendingBalanceFuseTest` (mock positions:
  floor, rounding, skipped words, mixed-market boundary, fuzz), `ListaLendingFuseConstructorsTest`,
  `ListaLendingFamilyIsolationTest`, `ListaLendingAllowanceResetTest`.
- Fork tests (BNB Chain): `ListaLendingCompatibilityForkTest` (Moolah facts), `ListaLendingForkSmokeTest`,
  `ListaLendingSupplyForkTest`, `ListaLendingSupplyAccruedForkTest`, `ListaLendingInstantWithdrawForkTest`,
  `ListaLendingCollateralBorrowForkTest`, `ListaLendingBorrowEdgesForkTest`, `ListaLendingBalanceFuseForkTest`,
  `ListaLendingBalanceFuseFloorForkTest`, `ListaLendingDonationForkTest`, `ListaLendingSubstrateRulesForkTest`,
  `ListaLendingFlashLoanForkTest`, `ListaLendingMoolahRulesForkTest` (with `ListaLendingOracleStalenessForkTest`, offset 15),
  `ListaLendingProviderForkTest`, `ListaLendingMoolahIrmRateForkTest` and `ListaLendingMoolahBrokerRateForkTest` (in the
  rules file), `ListaLendingBorrowInterestForkTest` (in the borrow edges file). The suites call the fuses
  through `PlasmaVault.execute` on real Moolah and compare the valuation with `ListaLendingNavCalculator`, which never calls
  a fuse.

Fork tests read `BSC_PROVIDER_URL` with `vm.envString`; a missing variable fails the test, nothing is skipped. It **must be an
archive endpoint**: public BNB nodes keep only about the last 10,000 blocks of state (about 75 minutes, measured), so a pinned
block would expire. The fork block is `vm.envOr("BSC_FORK_BLOCK_BASE", BLOCK_BASE) + offset`: `BLOCK_BASE` is pinned in
`ListaLendingBscAddresses` and each test contract has its own offset (Lista uses offsets 0 to 39, the Venus suites use 40 to
59, which share the same variable). `BSC_FORK_BLOCK_BASE` is a local-only override for runs without an archive: a run with it
is provisional evidence, CI never sets it. Every scenario builds its own state and checks its preconditions in `setUp`. A
contract that calls `vm.warp` or `vm.roll` has exactly one test, because forge shares the fork backend between suites with the
same URL and block.

```
forge test --match-path 'test/fuses/lista_lending/*'
```

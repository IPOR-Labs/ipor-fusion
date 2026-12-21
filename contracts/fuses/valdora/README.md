# Valdora Integration

## Overview

The Valdora integration lets an IPOR Fusion vault deposit its asset (USDT on BNB Chain) into a Valdora vault, ask for
a redemption, cancel the request and take the payout, while the Fusion vault value stays correct after every step,
also while a redemption waits for Valdora.

**What Valdora is.** A Valdora vault (for example "AI Bottleneck Basket" on BNB Chain,
`0xf437576C77212E5d3Dc98CE64749A2E815dB950F`) is an upgradeable (UUPS) share vault. It is **not** ERC-4626: it has
no `convertToAssets`, `withdraw` or `redeem`. The facts this integration relies on, read from the verified Valdora
source and from the chain on 2026-12-17:

- `deposit(uint256 amount)` mints shares; anyone can deposit. The deposited asset is forwarded at once to a
  `fundsManager` account, so the Valdora contract itself holds no asset.
- `requestRedeem(uint256 shares)` burns the shares and returns `(uint64 requestId, uint256 assetAmount)`. The payout
  amount is fixed at request time from the share price of that moment. Request ids start at 0.
- `cancelRedeem(uint64 id)` can only be called by the account that created the request; the shares are minted back.
  It works while the vault is paused.
- A `redeem manager` account approves (`approveRequest(id, overrideNav, hasOverride)`) or rejects a request. The
  approval pays the asset out **in the approval transaction, to the account that created the request**. The manager
  may override the payout rate by at most 2% against the rate of the request (an administrator can raise this limit).
- The share price is `assetForShares(shares)` = shares x `latestAum` / `totalSupply`; `latestAum` is written by an
  `aum updater` account, by at most 2% per call and at most once per 24 hours (an administrator can loosen both).
- `userRequests(user, ...)` returns every request of an address for its whole history, so it is not used for
  valuation.
- The integration supports only vaults with `vaultType() == 1` (redemption by request, "externally managed"). Type 0
  pays redemptions at once and returns id 0 without a request record, which is indistinguishable from the first real
  request, so the fuses refuse such a vault.

**Why a separate family.** The Valdora payout is made in a Valdora transaction, outside `PlasmaVault.execute`. If the
Fusion vault itself were the requester, the payout would land in the vault balance while the cached value of the
market still contained the same pending redemption: the vault value would be overstated until the next refresh of the
market, and a user redeeming Fusion shares in that window would be overpaid at the cost of the others. The family
therefore keeps the whole position on a small per-vault contract, the `ValdoraExecutor`. The payout lands on the
executor, which the balance fuse counts, and a separate `claim` action moves it to the vault inside `execute`, where
the market and the vault balance change in the same transaction. The same idea is used by the Midas family.

## Market Structure

The integration uses a single market:

- **Market ID 70** (`IporFusionMarkets.VALDORA`) - deposit, request, cancel, claim and balance.

The market has no debt, so the rule "floor each isolated lending position at zero" does not apply.

## Substrates

One substrate is the plain address of a Valdora vault (`bytes32` = the address, left-padded). Every action checks the
substrate with `PlasmaVaultConfigLib.isSubstrateAsAssetGranted(MARKET_ID, valdoraVault)` before it calls the Valdora
address, so only vaults granted by the Atomist can be used.

## Key Components

| Contract                           | Purpose                                                                                                 |
| ---------------------------------- | ------------------------------------------------------------------------------------------------------- |
| `ValdoraSupplyFuse`                | `enter` deposits, `exit` creates a redemption request, `cancel` cancels a pending request               |
| `ValdoraClaimFuse`                 | `enter` moves the payout from the executor to the vault, `deployExecutor` creates the executor          |
| `ValdoraBalanceFuse`               | market 70 value in USD (18 decimals); a view that writes nothing                                        |
| `ValdoraExecutor`                  | per-vault custody contract holding the shares, the requests (it is the requester) and unclaimed payouts |
| `ValdoraRequestLib`                | the one rule that classifies a tracked request, shared by valuation and pruning                         |
| `ValdoraPendingRequestsStorageLib` | ERC-7201 list of tracked request ids per Valdora vault, at most 10 per vault                            |
| `ValdoraExecutorStorageLib`        | ERC-7201 storage of the executor address; creates the executor once                                     |
| `ext/IValdoraVault`                | subset of the Valdora vault interface; `status` and `vaultType` are decoded as `uint8`                  |
| `lib/ValdoraConstants`             | vault type 1, request statuses 0 to 3, limit 10                                                         |

The three fuses are stateless (`VERSION` and `MARKET_ID` immutables only) and run through `delegatecall` from
`PlasmaVault.execute`. They have no `enterTransient` / `exitTransient` variants and there is no instant withdraw from
this market.

The `ValdoraExecutor` is **not** a fuse. It is called directly (no `delegatecall`) and only by its Fusion vault
(`PLASMA_VAULT`, immutable). Its ABI is exactly five signatures: `PLASMA_VAULT()`, `deposit(address,uint256)`,
`requestRedeem(address,uint256)`, `cancelRedeem(address,uint64)` and `claim(address)`. It has no `receive`, no
`fallback`, no generic call and no share transfer. Every function takes only the Valdora vault address and reads
`asset()` itself. `claim` sends the whole balance of that asset to `PLASMA_VAULT` only. The executor is immutable.

## Actions and Data Structures

Field order and types are binding for encoders.

```solidity
struct ValdoraSupplyFuseEnterData {
    address valdoraVault; // granted substrate
    uint256 amount; // asset units, capped at the vault balance of the asset
    uint256 minSharesOut; // minimum increase of the executor's share balance
}

struct ValdoraSupplyFuseExitData {
    address valdoraVault; // granted substrate
    uint256 shares; // capped at the executor's share balance
    uint256 minAssetAmount; // minimum assetAmount recorded by Valdora for the request
}

struct ValdoraSupplyFuseCancelData {
    address valdoraVault; // granted substrate
    uint64 requestId; // an id in the tracked list of this Valdora vault
}

struct ValdoraClaimFuseEnterData {
    address valdoraVault; // granted substrate whose asset is claimed
}
```

| Action                            | What it does                                                                                                                                                                                                                                       |
| --------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ValdoraSupplyFuse.enter`         | Returns without effect for `amount == 0` or an empty vault balance. Otherwise: substrate check, `vaultType() == 1`, creates the executor if missing, sends the asset to it, deposits, and reverts when the share increase is below `minSharesOut`. |
| `ValdoraSupplyFuse.exit`          | Substrate check, executor must exist, prunes closed requests, returns for `shares == 0` or an empty share balance, requires `vaultType() == 1`, requests redemption, reads the record back, checks `minAssetAmount`, tracks the id.                |
| `ValdoraSupplyFuse.cancel`        | Substrate check, executor must exist, prunes closed requests, the id must be in the tracked list, cancels at Valdora, removes the id.                                                                                                              |
| `ValdoraClaimFuse.enter`          | Substrate check, executor must exist, prunes closed requests, moves the whole balance of the Valdora vault asset from the executor to the vault. A zero balance does not revert.                                                                   |
| `ValdoraClaimFuse.deployExecutor` | Creates the executor if it does not exist; emits the executor address also when it already existed.                                                                                                                                                |

Details the code guarantees (each is covered by the named tests):

- **Share guard on the measured increase.** `minSharesOut` is compared with the increase of the executor's share
  balance, not with the value Valdora returns. The first deposit into an empty Valdora vault mints 1000 shares less
  than reported, so the guard there is `shares - 1000`
  (`ValdoraFreshVaultForkTest.testShouldGuardFirstDepositOnShareDelta`,
  `ValdoraSupplyFuseTest.testShouldRevertEnterWhenSharesDeltaBelowMinimumOnFirstDeposit`). The event carries the measured
  increase.
- **The approval is reset to zero** after the deposit also when Valdora pulls less than approved
  (`ValdoraExecutorTest.testShouldApproveExactAmountThenResetApprovalToZero`,
  `ValdoraExecutorTest.testShouldResetApprovalToZeroWhenValdoraPullsLessThanApproved`).
- **Checks after a request.** The fuse reads the created record and requires `user == executor`, status Pending and
  `shares` equal to the requested amount, otherwise `ValdoraSupplyFuseInvalidRequest`
  (`ValdoraSupplyFuseTest.testShouldRevertExitWhenRecordUserIsNotExecutor`,
  `...RecordStatusIsNotPending`, `...RecordSharesDifferFromRequested`). `minAssetAmount` is compared with the
  `assetAmount` recorded by Valdora, not with the value returned by `requestRedeem`
  (`ValdoraSupplyFuseTest.testShouldCheckMinAssetAmountAgainstRecordedAmountNotReturnedAmount`).
- **Request id 0 is valid** and is tracked and valued like any other id
  (`ValdoraFreshVaultForkTest.testShouldHandleRequestIdZero`, `testShouldCancelRequestIdZero`).
- **An instant-payout vault (type 0) is refused** by deposit and request with
  `ValdoraSupplyFuseUnsupportedVaultType` and nothing moves
  (`ValdoraFreshVaultForkTest.testShouldRevertOnInternallyManagedVault`).

## Tracked Requests and the Request Rule

The ids of the requests created by the executor are kept in vault storage, per Valdora vault, in a list of at most 10
entries. Only the executor creates requests, so nobody else can lengthen the list. A request of another account in the
same Valdora vault never enters the value (`ValdoraPendingLimitForkTest.testShouldNotCountForeignRequestInValue`).

For an id from the list, `ValdoraRequestLib` reads the Valdora record and has exactly three outcomes, used by the
valuation and by the pruning alike:

| Outcome                                                                                                                                                       | Valuation                                                                                  | Pruning                                         |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------ | ----------------------------------------------- |
| **Open**: `user == executor` and status 0 (Pending)                                                                                                           | `assetAmount` is counted                                                                   | the id stays                                    |
| **Closed**: `user == executor` and status 1 (Fulfilled), 2 (Rejected) or 3 (Cancelled)                                                                        | not counted                                                                                | the id is removed, event `ValdoraRequestPruned` |
| **Error**: any other status, or `user != executor` (including the all-zero record Valdora returns for an unknown id, whose zero status would read as Pending) | reverts with `ValdoraRequestLibUnknownRequestStatus` or `ValdoraRequestLibRequestNotOwned` | reverts, no id is removed                       |

Proven by `ValdoraRequestLibTest` (14 tests, including
`testShouldRevertGetOpenAssetAmountOnUnknownStatus`, `...OnForeignUser`, `...OnAllZeroRecord`,
`testShouldRevertPruneOnUnknownStatusAndLeaveListUnchanged`), `ValdoraBalanceFuseTest`
(`testShouldRevertWithUnknownStatusError`, `testShouldRevertWhenRecordBelongsToOtherUser`,
`testShouldSkipFulfilledRejectedAndCancelledRequests`) and the action fuse tests
(`ValdoraSupplyFuseTest.testShouldRevertExitOnUnknownStatusAndKeepList`, `...testShouldRevertCancelOnUnknownStatusAndKeepList`,
`ValdoraClaimFuseTest.testShouldRevertClaimOnUnknownStatusAndKeepList`).

**Effect of the error outcome.** An error is deliberate and loud: a status the library does not know may be a claim that
is still unsettled, so counting it as zero would silently understate the vault value and pruning would erase the trace
of it. While the error lasts:

- the refresh of market 70 reverts, so every `execute` that has to refresh this market reverts, and with a
  balance-refreshing pre-hook (see Configuration) also user deposits and withdrawals revert;
- `exit`, `cancel` and `claim` revert (they all prune first);
- the id stays in vault storage, the list is not touched;
- a payout already made by Valdora lies on the executor; while the refresh reverts, the market value cached at the last
  successful refresh stays in the vault total, and that cached value still covers the pending amount of the request, so
  the payout is not lost from the total, but it is not re-measured until the market can be refreshed again.

The block lasts until a new version of the fuses that knows the new Valdora state exists and the Atomist replaces the
fuses. Replace the balance fuse in place with `addBalanceFuse` (it swaps the fuse without calling it); do not remove it
first, because `removeBalanceFuse` calls `balanceOf()` of the old fuse and reverts while that fuse reverts. Do not revoke
the substrate as a quick unblock: that hides the whole position from the value (see Configuration). A Valdora upgrade that changes the shape of `request(id)` has the same effect through a decoding error.

The list limit is enforced when an id is added: the 11th live request reverts with
`ValdoraPendingRequestsStorageLibLimitExceeded` and rolls back, including the request created at Valdora
(`ValdoraPendingLimitForkTest.testShouldRevertEleventhRequestAndRollBack`). A slot is freed when a request is closed
and pruned (`testShouldFreeSlotAfterApproveAndClaim`, `testShouldFreeSlotAfterRejectWithPruningEvent`). The limit
bounds the cost of a refresh because the balance fuse reads every stored id.

## Balance Calculation

For each granted Valdora vault `v` with asset `A`, in asset units:

```
amount(v) = assetForShares(shares of executor in v)      // only when the share balance is > 0
          + sum of assetAmount of tracked requests of v that are open
amount(A) = sum over granted vaults of asset A of amount(v)
          + balance of A held by the executor            // counted once per asset, not once per vault
value     = sum over assets of amount(A) x price(A) from the vault's price oracle middleware, as USD with 18 decimals
```

Properties and the tests that prove them:

- A pending redemption does not move the Fusion share price: the burned shares are replaced by the recorded
  `assetAmount` (`ValdoraLifecycleForkTest.testShouldNotMoveSharePriceOnRedeemRequest`).
- Approval on the Valdora side moves value from "pending" to "unclaimed payout on the executor" and the vault value does
  not change, with no Fusion action in between
  (`ValdoraLifecycleForkTest.testShouldNotChangeTotalAssetsWhenValdoraApprovesWithoutFusionAction`). This is the
  double-counting the executor design prevents.
- The whole lifecycle (deposit, partial request, approval, claim, second request, approval, claim) matches an
  independent calculation after every step (`ValdoraLifecycleForkTest.testShouldKeepTotalAssetsThroughTwoRedemptions`).
  The calculator reads raw Valdora state and the price feed and calls neither a fuse nor `assetForShares`.
- Cancel and reject return the position; with unchanged AUM the value returns exactly, and after an AUM change the shares
  are valued at the new rate (`ValdoraCancelRejectForkTest.testShouldRestoreValueOnCancelWithUnchangedAum`,
  `...testShouldRestoreValueOnRejectWithUnchangedAum`, `...testShouldValueRestoredSharesAtCurrentNavAfterAumChange`).
- A pending request keeps its recorded amount when AUM changes; the shares move with the AUM
  (`ValdoraOverrideNavForkTest.testShouldKeepPendingAmountWhenAumChanges`).
- A payout at a rate raised or lowered by 2% shows in the value after the next refresh and after the claim
  (`ValdoraOverrideNavForkTest.testShouldPayOutAtNavRaisedByTwoPercent`, `...LoweredByTwoPercent`); a deviation beyond 2%
  is refused by Valdora and the request stays pending (`testShouldRevertWhenOverrideNavDeviatesBeyondTwoPercent`).
- `assetForShares` is not called when the executor holds no shares
  (`ValdoraBalanceFuseTest.testShouldNotCallAssetForSharesWhenNoShares`).
- The price is asked only for a non-zero amount, but the amount is not under the control of the vault: anyone can send
  1 wei of the asset, or one Valdora share, to the public executor address. So **every granted Valdora vault needs a
  price source for its asset before it is granted**, also when it is unused. A granted vault whose asset has no price
  source does not block the market only while nothing has been sent to the executor; after a donation the refresh of the
  market reverts with the middleware error until the Atomist adds a price source or revokes the substrate
  (`ValdoraBalanceFuseTest.testShouldRevertWhenAssetDonatedToExecutorOfGrantedVaultWithoutPrice`,
  `...testShouldRevertWhenShareDonatedToExecutorOfGrantedVaultWithoutPrice`, `...testShouldNotQueryPriceWhenAmountIsZero`).
  The fuse does not ignore a non-zero amount of an unpriced asset, because that would undervalue the position silently. A
  non-zero position without a price reverts the refresh with the middleware error and does not report zero
  (`ValdoraDependencyGraphForkTest.testShouldRevertRefreshWhenAssetPriceMissing`, which runs through the balance fuse of
  market 70, `testShouldNotAskForPriceWhenPositionIsZero`,
  `ValdoraBalanceFuseTest.testShouldRevertWhenPriceMissingForNonZeroAmount`, `...testShouldRevertWhenPriceIsZero`).
- The balance fuse returns 0 when there are no substrates or the executor is not deployed
  (`ValdoraBalanceFuseTest.testShouldReturnZeroWhenNoSubstrates`, `...WhenNoExecutor`).
- Decimals 18/18 (BNB, USDT) and 6/6 with a share price above 1 (Ethereum, USDC, rate about 1.0125) are both covered. The
  request amount is rounded down by Valdora (`ValdoraEthereumForkTest.testShouldRoundRequestAmountDownAtRateAboveOne`).

The value is cached by the vault and refreshed only when `execute` touches the market, when a pre-hook refreshes it or
when `updateMarketsBalances` is called. A Valdora-side event (approval, rejection, AUM change) is visible only after the
next refresh.

## Configuration

1. **Fuses.** `addFuses` with `ValdoraSupplyFuse(70)` and `ValdoraClaimFuse(70)`; `addBalanceFuse(70, ValdoraBalanceFuse(70))`.
2. **Substrates.** Grant the Valdora vault addresses on market 70. Only granted vaults can be deposited into, requested
   from, cancelled or claimed, and only granted vaults are valued.
3. **Price source of the asset, before granting.** The vault's price oracle middleware must price the asset of every
   Valdora vault that is granted, also an unused one: a donation of 1 wei of the asset or of one share to the executor
   makes the amount non-zero and then a missing price blocks the refresh of the market. On BNB Chain, USDT:
   Chainlink USDT/USD `0xB97Ad0E74fa7d920791E90258A6E2085088b4320` (8 decimals)
   (`ValdoraForkSmokeTest.testShouldPriceUsdtThroughVaultMiddleware`, which proves the underlying price lookup of the
   refresh; the balance fuse path is `ValdoraDependencyGraphForkTest.testShouldRevertRefreshWhenAssetPriceMissing`).
   Without a price source a non-zero position cannot be refreshed.
4. **Dependency edge, when the vault's underlying differs from the Valdora asset.** Add the edge
   `VALDORA (70) -> ERC20_VAULT_BALANCE (7)` and grant the Valdora asset as a substrate of market 7. Then a deposit or a
   claim refreshes the asset balance of the vault in the same transaction and the vault value is right right after the
   action (`ValdoraDependencyGraphForkTest.testShouldValueDepositInSameTransactionThroughDependencyGraph`,
   `...testShouldValueClaimInSameTransactionThroughDependencyGraph`; the suite uses a vault on USD1 with USDT in market 7).
5. **Recommended: a balance-refreshing pre-hook** (the kind the vault already uses for other markets) on deposit and
   withdraw, so that Valdora-side changes (approval at a changed rate, new AUM) reach the vault value before users enter
   or leave. This is a recommendation; no test in this family installs a pre-hook. It also means a blocked refresh (see
   the request rule) blocks user deposits and withdrawals.
6. **No instant withdraw** is configured for this market.

Revoking a substrate while a position is open hides the position from the valuation and makes `cancel`, `exit` and `claim`
revert with the unsupported-vault error until the substrate is granted again
(`ValdoraBalanceFuseTest.testShouldHideRevokedSubstratePosition`,
`ValdoraRejectionsForkTest.testShouldRevertEveryActionWhenSubstrateRevoked`). The family has no guard against this on
purpose; do not revoke a substrate with an open position or unclaimed payout. Revoking is not a way to unblock a
refresh either: the position then disappears from the vault value.

## Instructions for the Alpha

1. **First call `deployExecutor`** (`ValdoraClaimFuse.deployExecutor`) and pass the executor address to the Valdora
   curator. The executor, not the Fusion vault, is the depositor and the requester, so it is the address Valdora sees. If
   Valdora keeps an allow-list of addresses off chain, it must contain the executor
   (`ValdoraForkSmokeTest.testShouldDeployExecutorThroughClaimFuse`). `deposit` also creates the executor if it is missing.
2. **Deposit** with `minSharesOut` set from a quote; on the first deposit into an empty Valdora vault remember the 1000
   share difference. **Request** with `minAssetAmount` set from `assetForShares`; Valdora fixes the amount at request time.
3. **Claim after every approval.** The payout lies on the executor until `ValdoraClaimFuse.enter` runs. It is counted in
   the vault value, but a user cannot withdraw it until it is claimed. Valdora pays out in its own transaction, so a Fusion action is
   needed afterwards.
4. **After a rejection, claim with a zero amount.** Nothing is paid, the shares are back on the executor, and the claim
   only prunes the rejected id and frees its slot (`ValdoraCancelRejectForkTest.testShouldPruneRejectedRequestOnZeroAmountClaim`,
   `ValdoraClaimFuseTest.testShouldPruneRejectedRequestWithZeroClaim`).
5. **Cancel** needs the id in the tracked list. An id that is closed (approved, rejected, cancelled) is pruned first and
   then reported as not found (`ValdoraSupplyFuseTest.testShouldRevertCancelWhenRequestIsAlreadyFinished`). After the
   cancel the record is read back; if Valdora did not cancel it, the call reverts with
   `ValdoraSupplyFuseCancelNotApplied(address valdoraVault, uint64 requestId, uint8 status)` and the id stays tracked
   (`ValdoraSupplyFuseTest.testShouldRevertCancelWhenValdoraDoesNotCancelAndKeepList`). A request of
   another account cannot be cancelled (`ValdoraCancelRejectForkTest.testShouldRevertCancelOfForeignRequestIdZero`).
6. **The limit is 10 live requests per Valdora vault.** Settle or cancel before creating more.
7. While Valdora is paused, deposit and request revert; cancel and claim still work and the value is still computed
   (`ValdoraRejectionsForkTest.testShouldRevertDepositAndRequestWhenValdoraPaused`,
   `...testShouldCancelClaimAndValueWhenValdoraPaused`).

### Reading the executor address

- The event `ValdoraExecutorCreated(address executor, address plasmaVault)` is emitted once, by the Fusion vault (the
  library runs in its context), when the executor is created. `ValdoraClaimFuseExecutorCreated(version, executor)` is
  emitted by every `deployExecutor` call, also when the executor already exists.
- Storage: the ERC-7201 slot `0x321fc3f8036b7d47ea1a54e296646e2a2e9f00b587552c031a3bc8732fb09b00`
  (`io.ipor.valdora.Executor`) holds the executor address in the vault's storage; it reads as zero before creation
  (`ValdoraExecutorStorageLibTest.testShouldUseErc7201SlotFromFormula`,
  `ValdoraForkSmokeTest.testShouldReadExecutorFromMirroredSlot`).
- The tracked ids are under the slot `0xb4f17e213770fefe08ac455a6007b3762a51e8af69b2e0583d316da2af93f400`
  (`io.ipor.valdora.PendingRequests`, a `mapping(address valdoraVault => uint64[])`). The requests of the executor are
  also available from Valdora itself with `userRequests(executor, ...)`.
- There is no reader contract in this family.

## Risk Note for the Atomist

Granting a Valdora vault as a substrate means trusting its operators. Facts below come from the verified Valdora source and
from the chain on 2026-12-17; none of them can be removed by this integration.

- **The position is a claim on an operator.** Every deposit is forwarded to a `fundsManager` account (a plain account on BNB Chain). Share value (`latestAum`) and the payout rate are written by plain accounts and by the administrator
  Safe; the Fusion vault value follows what they write, within Valdora's limits (2% per AUM update and 24 hours, and a
  2% payout override, both adjustable by the administrator up to 50% with a 60 second interval and 10%).
- **Administration.** The administrator is a 2-of-3 Safe (`0x20A5e3134578AE1C1dD1572424B609BC714dbfad`) with no timelock.
  It can upgrade the vault code (UUPS), pause it, change roles and loosen the limits at once.
- **A pause blocks deposits, requests, approvals and share transfers between addresses.** It does not block cancel. While
  Valdora is paused a pending redemption cannot be approved, so the money stays out of reach.
- **The "up to 7 days" redemption time has no support on chain.** On BNB Chain no redemption had been approved at the time
  of the check and the only request waited 43 days; on Ethereum the only approved redemption waited 34 days. The amounts were
  small test amounts, there is no other data. Plan liquidity as if a redemption can take longer than a week.
- **A Valdora upgrade can break the valuation.** If it changes the shape of `request(id)`, or adds a status,
  the refresh of market 70 reverts (see the request rule). That blocks `execute` on this market and, with a
  balance-refreshing pre-hook, user deposits and withdrawals, until the Atomist replaces the balance fuse in place with
  `addBalanceFuse` (not remove and add: `removeBalanceFuse` calls the failing `balanceOf()`; and not by revoking the
  substrate, which hides the position). **A change of `asset()` does not necessarily revert.** The fuse reads `asset()`
  live and the executor's balance of that token: after a fulfilled payout in the old asset and without shares, it reads
  the balance of the new asset (zero), skips the closed request and returns 0; with shares it prices `assetForShares`
  in the new asset. The position can be silently omitted or mispriced, and an old-asset payout cannot be taken through
  `claim` either (it reads `asset()` too). A token other than the asset of a granted vault that was paid out to the
  executor cannot be recovered either.
- **Who bears the Valdora steps.** A pending request is valued at its full recorded `assetAmount`, while the payout can be
  overridden by up to 2% and `latestAum` can step by up to 2% per update. A holder who leaves before the approval exits at
  the full recorded amount, and a lower payout or an AUM step lands on those who stay. A step in `latestAum` or a payout
  override is visible in the vault value only after the next refresh.
- **No audit report.** The Valdora code refers to audit finding numbers, but no audit report of the EVM contracts was found.
- **Concentration.** On BNB Chain the live vault held about 0.1 USDT of AUM at the time of the check, so a Fusion deposit
  would be almost the whole vault.

## Limitations on the Fusion Side

1. **Cached value between refreshes.** A change on the Valdora side (approval at a rate that differs by up to 2% from the
   request, a new AUM of up to 2% per day) is not in the vault value until the market is refreshed. Use a refreshing
   pre-hook. An approval without a rate change does not move the total, as the tests above show.
2. **Unclaimed payout is not withdrawable.** It is in the vault value, but the vault holds no asset for it until the Alpha
   claims.
3. **Valdora sees the executor, not the vault.** See "Instructions for the Alpha", step 1.
4. **The executor is immutable and holds the whole position.** It has exactly four Valdora operations and no share
   transfer. If a Valdora upgrade changes the redeem flow (pull-based payout, renamed functions), the executor cannot
   follow it and the position can be recovered only through Valdora's administrator. A defect in it can only be fixed by
   a new executor and moving the position through a redemption. Later fuse versions must stay compatible with the existing executor and the
   two storage slots above.
5. **Revoking a substrate with an open position** hides it from the valuation and blocks cancel and claim (see
   Configuration). The family does not guard against it.
6. **Any other token sent to the executor is lost.** The executor can only send out the asset of a Valdora vault, and only
   to the Fusion vault.
7. **Refresh cost grows with the granted vaults.** Every granted Valdora vault adds up to 10 request reads. The
   operational ceiling for a refresh of market 70 is **1,000,000 gas**, fixed before measuring. The measured baseline is
   **418,569 gas**, for a full `PlasmaVault.updateMarketsBalances([70])` with one granted Valdora vault and 10 pending
   requests, measured cold (the test runs with `isolate = true`, so each top-level call is a separate transaction with cold
   storage) at the pinned block. The ceiling is proven for **one** granted Valdora vault with 10 requests. Nothing bounds
   the number of granted vaults and each further one adds a similar cost, so with full lists a third granted vault can
   cross the ceiling: do not grant more than two Valdora vaults to one Fusion vault without measuring again. The test asserts both numbers and that the
   measurement stays within 1% of the baseline
   (`ValdoraPendingLimitForkTest.testShouldKeepColdRefreshWithTenRequestsWithinGasCeiling`).
8. **Fork tests depend on the state of Valdora at the pinned blocks** and need archive RPC access (see Tests).

## Tests

`test/fuses/valdora/`: 8 unit contracts with 123 tests and 9 fork contracts with 51 tests (174 in total). Fork suites need
the environment variables `BSC_PROVIDER_URL` (an archive node) and `ETHEREUM_PROVIDER_URL`. Each BNB suite forks its own
block, `139868000` plus an offset 0 to 7 (so no two suites share a fork backend); the Ethereum suite uses `26649800`. The
Valdora roles (approve, reject, AUM update, pause) are played with `vm.prank` as the real Valdora accounts.

Unit tests (no RPC):

| Suite                                  | Tests | What it proves                                                                                                                                                                                                              |
| -------------------------------------- | ----- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ValdoraPendingRequestsStorageLibTest` | 12    | add, remove (swap and pop), duplicate, limit 10 and the 11th, isolation between vaults, the ERC-7201 slot from its formula                                                                                                  |
| `ValdoraExecutorStorageLibTest`        | 6     | the slot, creation once, host as `PLASMA_VAULT`, creation event, zero vault refused                                                                                                                                         |
| `ValdoraExecutorTest`                  | 21    | foreign callers refused per function, share delta, approval reset (also with leftover allowance), claim only to the vault, exactly five signatures, no `receive` or `fallback`, native transfer and unknown selector revert |
| `ValdoraRequestLibTest`                | 14    | the three outcomes of the request rule and pruning, list unchanged after an error                                                                                                                                           |
| `ValdoraBalanceFuseTest`               | 24    | valuation cases: shares, pending, unclaimed payout, shared asset counted once, two decimals, closed statuses, errors, price cases, donation to the executor of an unpriced vault, revoked substrate                         |
| `ValdoraSupplyFuseTest`                | 32    | deposit, request and cancel branches, post-request checks, minimum guards, limit, pruning before add                                                                                                                        |
| `ValdoraClaimFuseTest`                 | 8     | claim, zero claim, prune on claim, pending kept, error keeps the list, `deployExecutor` twice                                                                                                                               |
| `ValdoraFuseConstructorsTest`          | 6     | zero market id refused, version and market id stored                                                                                                                                                                        |

Fork tests on BNB Chain (the live Valdora vault, a real `PlasmaVault`, an independent NAV calculator):

| Suite                            | Tests | Block offset | What it proves                                                                                                                                |
| -------------------------------- | ----- | ------------ | --------------------------------------------------------------------------------------------------------------------------------------------- |
| `ValdoraForkSmokeTest`           | 9     | 0            | market id pin, preconditions, USDT priced through the vault middleware, executor deployment, helper paths, fresh Valdora vault, slot read     |
| `ValdoraLifecycleForkTest`       | 3     | 1            | two full redemptions, no double count after a Valdora approval, share price unchanged by a request                                            |
| `ValdoraCancelRejectForkTest`    | 6     | 2            | cancel and reject restore value, changed AUM, zero claim prunes a rejection, foreign and finished ids refused                                 |
| `ValdoraOverrideNavForkTest`     | 4     | 3            | payout at a rate raised and lowered by 2%, deviation beyond 2% refused, pending amount fixed under AUM change                                 |
| `ValdoraPendingLimitForkTest`    | 6     | 4            | several requests counted once, the 11th reverts, slots freed, foreign request outside the value, cold gas of a refresh                        |
| `ValdoraRejectionsForkTest`      | 10    | 5            | each action refused for an ungranted vault, revoked substrate, minimum guards, executor missing, paused Valdora                               |
| `ValdoraFreshVaultForkTest`      | 5     | 6            | first deposit guard, request id 0, instant-payout vault refused, two vaults with one asset (fresh proxy over the real Valdora implementation) |
| `ValdoraDependencyGraphForkTest` | 4     | 7            | vault on USD1 with USDT in market 7 and the edge 70 -> 7, value right after deposit and claim, missing price reverts                          |

Fork tests on Ethereum:

| Suite                     | Tests | What it proves                                                                                                                                     |
| ------------------------- | ----- | -------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ValdoraEthereumForkTest` | 4     | on "Meridian Gold & FX" (`0x37cEEF7548335a81e5c8B79471d324166E3fDA60`, USDC, 6/6 decimals, rate above 1): full path, rounding down, one AUM change |

The SDK encoders for these fuses, the readers and the whitelist are not part of this change; the SDK follow-up is IL-9956.

# Reserve Vault Fuses

## Overview

A reserve vault **C** lends its assets to **member vaults** (**A**, **B**, ...) and takes back exactly the amount it
lent, as long as the member vault holds the funds idle. The member vault settles C's claim itself: a pre-hook runs
before every deposit and withdrawal of the member vault and sets the number of member vault shares that C holds so that
they are worth C's recorded principal. The other holders of the member vault are priced on what is left. A loss of the
member vault is therefore carried by its other holders and a gain stays with them, whatever the order in which the
holders and C leave, and C's exit is one plain `withdraw`.

| Contract / library              | Runs in                               | Purpose                                                                                                                               |
| ------------------------------- | ------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| `ReserveVaultSupplyFuse`        | C, through `C.execute`                | `enter` = deposit into a member vault and record the principal (gated on the hook wiring); `exit` = one `withdraw`; `getPrincipal`    |
| `ReserveVaultBalanceFuse`       | C                                     | `balanceOf()` = the recorded principal of all member vaults, in USD (WAD), rounded up                                                 |
| `ReserveVaultSettlementPreHook` | A and B, as pre-hook of six selectors | Settles the shares of the reserve vaults, optionally after one inner pre-hook; insolvency block; `readPrincipal`, `previewSettlement` |
| `ReserveVaultSettlementLib`     | A and B (inside the hook)             | Reads the state and the principals, applies the result (burns, then mints), emits the event, builds the preview                       |
| `ReserveVaultSettlementMathLib` | A and B (inside the hook)             | Pure computation of the target share counts, with the arithmetic limit                                                                |
| `ReserveVaultHookWiringLib`     | C (inside `enter`)                    | Checks that the member vault has the settlement hook on its six share-priced selectors; defines the settlement marker                 |
| `ReserveVaultStorageLib`        | C storage                             | Principal ledger in an ERC-7201 namespace (`io.ipor.reserveVault.Principal`)                                                          |
| `ReserveVaultBoostLib`          | C (inside the balance fuse)           | USD conversion rounded up; the file keeps its historical name so that the balance fuse stays unchanged                                |

The fuses are stateless (immutables `VERSION` and `MARKET_ID`) and run by `delegatecall`. The hook has the immutables
`VERSION` (its own address), `MARKET_ID` (market 62) and `INNER_PRE_HOOK`; it is delegatecalled by the member vault, so
it reads and writes the member vault's storage. The libraries are `internal` and compiled into their callers, nothing is
linked.

### Topology

```
  A (member vault)  --- standard ERC4626 fuses --->  C (reserve vault)
  B (member vault)  --- standard ERC4626 fuses --->  C
  C  --- ReserveVaultSupplyFuse (market 61) --->  A, B   (principal recorded in C)
  A, B  --- settlement pre-hook (substrates of market 62 = C) --->  reads the principal from C
```

- A and B deposit into C with the standard ERC4626 supply fuse, so they hold C shares. C's share price is the price of
  its own assets: its balance in the underlying asset plus the recorded principal (see
  [ReserveVaultBalanceFuse](#reservevaultbalancefuse)). It does not move with the share price of A or B.
- C deposits into A and B with `ReserveVaultSupplyFuse.enter` and records the deposited amount as principal.
- Before every deposit and withdrawal of A, the hook of A reads C's principal and sets C's shares of A to the smallest
  count that makes them worth the principal (see [The settlement](#the-settlement)).
- `exit` takes back at most the principal with one `withdraw`. There is no boost, no valuation window and no surplus
  step.
- The same asset (for example USDC) can count in the TVL of two vaults: A deposits into C, C deposits into A.

## Markets and Substrates

| Market                | `IporFusionMarkets` | Lives in | Substrates                                 | Fuses                                               |
| --------------------- | ------------------- | -------- | ------------------------------------------ | --------------------------------------------------- |
| `RESERVE_VAULT`       | 61                  | C        | member vault addresses (A, B) as `bytes32` | `ReserveVaultSupplyFuse`, `ReserveVaultBalanceFuse` |
| `RESERVE_VAULT_BOOST` | 62                  | A and B  | reserve vault addresses (C) as `bytes32`   | none                                                |

- Market 62 keeps its historical constant name `RESERVE_VAULT_BOOST`. Today it is only the **list of the reserve vaults
  that the member vault settles**. It has no balance fuse, no action fuse, values nothing and must have no dependency
  graph edge.
- Market 61 needs both fuses in C. `ReserveVaultSupplyFuse` and `ReserveVaultBalanceFuse` are constructed with `61`.
- A vault is usable for market 61 only if it is granted as a substrate:
  `PlasmaVaultConfigLib.isSubstrateAsAssetGranted(61, vault)`.
- **Substrates of market 62 are clean addresses**: one canonical address word per reserve vault. The hook decodes a
  substrate with `bytes32ToAddress`, which drops the upper bits, and counts an address that it has already read **once**
  (a second substrate with the same address is skipped without a revert). The fuses do not police grants, so grant clean
  addresses.
- **`grantMarketSubstrates` replaces the whole substrate list of the market.** To add a second reserve vault to market
  62, grant the full list (the existing reserve vaults and the new one) in one call. A call with only the new reserve
  vault removes the first one: the member vault then prices it as an ordinary holder.
- Every substrate of market 62 is fully trusted by the member vault, see [Trust](#trust-and-failure-modes).
- **A wrongly listed address loses its shares.** Any listed address that answers the principal read and has an empty
  ledger reads a principal of 0 (every `PlasmaVault` has a reader), so its target is 0 and the settlement burns all of
  its member vault shares at the next flow call. A vault listed in market 62 by mistake (for example a parent vault with
  a position in the member vault) loses the whole position (`ReserveVaultSettlementPreHookTest`: a `PlasmaVault` with
  zero principal loses all its shares). The fuses do not police grants: list only reserve vaults.

## ReserveVaultBalanceFuse

`balanceOf()` iterates the substrates of market 61 and values the recorded principal, not C's shares and not the member
vault's share price. A gain or a loss in A therefore does not change the balance, and C's share price stays 1:1 with its
own assets through enter, loss, gain and exit.

- A member vault with zero principal is skipped before any external call.
- Only the principal of member vaults whose `asset()` equals C's underlying asset is summed, and the sum is converted to
  USD **once**, rounded up, at the price from C's oracle. A principal in any other asset is converted separately for
  each member vault, with the same function, also when two member vaults share that asset.
- A member vault with principal whose `asset()` reverts, an asset without a price source, or a zero price makes
  `balanceOf()` revert instead of valuing at zero.
- Called directly on the fuse it reads the fuse's own empty storage and returns 0.

## The settlement

The member vault has the `ReserveVaultSettlementPreHook` on exactly six selectors: `deposit`, `depositWithPermit`,
`mint`, `withdraw`, `redeem` and `redeemFromRequest`. These are the calls that price shares. `execute` and
`updateMarketsBalances` are not hooked: the hook run under any other selector reverts
`ReserveVaultSettlementPreHookWrongSelector`.

Order inside one call (`run`):

1. the selector must be one of the six;
2. the inner pre-hook, if one is set, by `delegatecall` (a revert of it passes through unchanged);
3. the settlement: read, compute, then burns, then mints, then one event per reserve vault whose shares changed;
4. at the arithmetic limit: see [Arithmetic limit](#arithmetic-limit);
5. insolvency block: see [Insolvent member vault](#insolvent-member-vault).

The hook does **not** refresh any market. It settles on the total assets that the inner hook left. When the member
vault has no instant-withdraw market, these are the same total assets on which the call is priced a moment later. A
`withdraw` or `redeem` that pulls from an instant-withdraw market first refreshes the pulled markets, so a loss that no
call has booked yet changes the total assets between the settlement and the payout (see
[Instant-withdraw markets](#instant-withdraw-markets-and-unbooked-losses)). Running the hook again on an unchanged state
changes no balance and emits no event.

Notation:

| Symbol     | Meaning                                                                                            |
| ---------- | -------------------------------------------------------------------------------------------------- |
| `N`        | number of reserve vaults of the member vault (distinct addresses from the substrates of market 62) |
| `P_i`, `P` | principal recorded in reserve vault `i` for this member vault; their sum                           |
| `s_i`, `R` | member vault shares of reserve vault `i`; their sum                                                |
| `O`        | shares of every other holder: `totalSupply() - R`                                                  |
| `G`, `A1`  | `totalAssets()` of the member vault; `A1 = G + 1`                                                  |
| `k`        | share scale multiplier of the member vault (100 in the tests, offset 2)                            |
| `E`        | equity of the other holders while solvent: `A1 - P`                                                |
| solvent    | `P < A1`, that is `P <= G`; insolvent: `P >= A1`, that is `P > G`                                  |

The principal is read by running `readPrincipal(memberVault)` of the hook implementation in each reserve vault through
its `UniversalReader`. The reserve vault needs no registration for that.

### Solvent member vault

With other holders (`O > 0`) every reserve vault gets

```
T   = ceil((O + k + N) * A1 / E)
t_i = ceil(P_i * T / A1)            // target shares of reserve vault i
```

At the settlement boundary (right after the hook, before the body of the call) this gives:

- every reserve vault's shares are worth at least its principal `P_i`, and at most
  `P_i + floor((N + 2) * E / (O + k)) + 2` (`ReserveVaultSettlementMathLibTest`, fuzz);
- a reserve vault with `P_i = 0` gets `t_i = 0`: shares given to such a vault, and the shares left after a full exit,
  are burned and their value goes to the other holders;
- the result depends only on `(O, G, P_i)`, not on the current shares, so a second settlement on an unchanged state
  changes nothing;
- shares above the target are burned (a gain of A), shares below it are minted (a loss of A). No assets move: the
  surplus stays in A as a higher share price of the other holders.

Figures in USDC, pinned by `ReserveVaultLossFullExitTest` and `ReserveVaultProfitExitTest` (X holds 1 011.111111, C
enters 100, shares at a price of 1 USDC for 100 shares):

| Case                                      | Before the settlement                                  | After the settlement                                                                                        |
| ----------------------------------------- | ------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------- |
| A loses 111.111111 (A holds 1 000)        | C's 10 000 000 000 shares are worth 90 in the views    | C holds 11 234 567 899 shares; C exits 100 with one `withdraw`; other holders end with 900 (price 0.890109) |
| A gains 111.111111 (A holds 1 222.222222) | C's shares are worth 109.999999, A's price is 1.099999 | C holds 9 009 900 992 shares (worth 100); no USDC is sent to C; A's price rises to 1.109890                 |

**Rounding after an operation.** The settlement is exact at its boundary. `PlasmaVault.withdraw` rounds the burned
shares up, so right after a **partial** exit C's remaining shares may be worth less than the remaining principal, by at
most the price of one share rounded up. Example (`ReserveVaultLossPartialExitTest`): after the loss above, C exits 40;
its shares are worth 59.999999 against a principal of 60. The next settlement mints the missing share (the preview
shows `currentShares + 1`), and the second exit of 60 completes without dust. Ten equal exits of 10 stay within one
share of rounding each.

### No other holders

When C is the only holder (`O = 0`) the rule above would divide by the equity of nobody. The rule is:

1. `P = 0`: nothing changes (burning every share would empty the supply and raise the share price).
2. **Clean state**, nothing changes: no reserve vault without principal holds shares, and while solvent every reserve
   vault with principal is covered. This is the normal state of a reserve vault that is the only holder after its own
   `enter`.
3. Otherwise the shares of reserve vaults without principal move to those with principal and the share count never
   shrinks. After that the state is clean.

**Orphaned surplus.** With `O = 0` a gain of A belongs to nobody, and it passes to the **next depositor**: the deposit
itself sees no other holder and leaves C alone, and the settlement of the next call (one call after the first deposit)
cuts C's shares to its principal. Example (`ReserveVaultSettlementConfigTest`): C holds all 10 000 000 000 shares, A
gains 10 USDC, a third party deposits 1 USDC; the deposit leaves C's shares unchanged, and the next call cuts them to
826 447 116 and values the depositor's shares at 10.999988 USDC. The share count of A falls by an order of magnitude.
This is a trusted party only if the member vault keeps deposits role-gated, see the
[checklist](#member-vaults-a-b); it is the same class as the funds of an empty vault.

**Dust deposits after a full exit.** When C has fully exited (`P = 0`) and the member vault gained while it had no
other holders, the settlement burns C's leftover shares, so the share price can be very high. A later small deposit
then mints zero shares and the member vault refuses it with `NoSharesToDeposit` (from `PlasmaVault`); a deposit of
`assets` is refused when `assets × (O + k) < G + 1`. Example (`testShouldRefuseDustDepositAtSharePriceOfOrphanedSurplusInSequence`):
`G = 159 673 853`, `O = 7`, `k = 100`, so a deposit of 1 000 000 (1 USDC) mints 0 shares and is refused.
`ReserveVaultSupplyFuse.enter` documents the same refusal: there is no minimum of shares, and a deposit that mints zero
shares reverts with `NoSharesToDeposit`.

### Insolvent member vault

When `P >= G + 1` the other holders have nothing left to lose. The reserve vaults get all the assets. **Only withdrawals
of the other holders are blocked; deposits stay open.**

```
O > 0:   R* = O * A1                        // shares of all reserve vaults together
         weight_i = s_i if P_i > 0, else 0  // s_i = current balance; principals when no reserve vault holds shares
         t_i = floor(R* * weight_i / sum weights) for every vault but the last one with weight > 0
         t_last = R* - sum of the others    // rounding remainder
```

- After the settlement the other holders' shares are worth 0 (`S* = O * (G + 2)`, the value of `O` shares is
  `floor(O * A1 / (S* + k)) = 0`), and the reserve vaults hold the whole `G` up to a few wei. C's shares are worth the
  assets that exist, below its principal. C's ledger and C's share price do not change (there is no write-off): the
  shortfall is visible only as the value of C's shares below `P` and in the settlement event.
- `withdraw`, `redeem` and `redeemFromRequest` called by any account that is not a reserve vault revert
  `ReserveVaultSettlementPreHookMemberInsolvent(totalAssets, totalPrincipal)`. The reason: `redeem` of shares worth 0
  burns them without a revert, so the holder would lose the right to a recovery. Calls relayed by a context manager have
  the context manager as `msg.sender`, so they are blocked too.
- `deposit`, `mint` and `depositWithPermit` go through. The deposit is priced after the settlement:
  `shares = floor(a * (S* + k) / A1)`; the denominator is at least 1, also at `G = 0`, and a deposit mints at least `O`
  shares, so it never reverts for lack of shares.
- Two reserve vaults of 100 each at `G = 150` are worth 75 each when each holds the shares that its principal gave it.
  Whoever exits first does not take the other's part (`ReserveVaultTwoReservesTest`: each reserve vault gets 74.999999
  whatever the exit order, 2 wei stay in A). The split follows the **current balances** of the reserve vaults, see
  [Several reserve vaults](#several-reserve-vaults).
- The block lifts at the first settlement with `G + 1 > P`: after a deposit that covers the principal, after a rebound
  of the market, after a plain transfer of the asset to A. A new `enter` of C does not lift it, because `G` and `P` grow
  together.
- At `G = P` the member vault is still **solvent**: the other holders' shares are worth 0 and a `redeem` burns them for
  nothing. At `G = P - 1` the block applies.

Who bears what (X = old holder, the principal of C is 100, A fell to 80; `ReserveVaultInsolvencyTest`, values after the
next settlement, in USDC):

| Situation                               | Reserve vault C                   | Depositor in the insolvent state                                   | Old holders                                  |
| --------------------------------------- | --------------------------------- | ------------------------------------------------------------------ | -------------------------------------------- |
| Nobody deposits                         | all 80; the shortfall of 20 waits | n/a                                                                | shares worth 0; withdrawals blocked          |
| Deposit of 50 (more than the shortfall) | 100                               | covers the shortfall of 20, keeps 30; takes almost all later gains | 0; get a negligible part of a later recovery |
| Deposit of 10 (less than the shortfall) | 90; shortfall 10                  | the whole deposit goes to the shortfall; shares worth 0, blocked   | 0                                            |
| A rebounds to 150, no deposit           | 100                               | n/a                                                                | recover 50                                   |
| Deposit of 30, then A rebounds to 150   | 100                               | 49.999999                                                          | 1 wei                                        |

**Side effects** of keeping deposits open (all pinned by `ReserveVaultInsolvencyTest`):

- **The share count grows with every deposit made while insolvent.** A deposit of `a` wei mints about `a * O` shares, and
  they stay. The values stay consistent, only the scale grows.
- **A finite supply cap rejects recapitalising deposits.** The settlement mint bypasses the cap (like the fee mint), but
  a deposit does not: after the settlement the supply is far above any cap that was set near the old supply, so
  `deposit` and `mint` revert `ERC4626ExceededMaxDeposit` / `ERC4626ExceededMaxMint` with room 0. A member vault that
  must accept recapitalising deposits needs a cap that never binds, set to at most `2^256 - 1 - k` and not to
  `2^256 - 1` (see [Arithmetic limit](#arithmetic-limit)). For the same reason the cap is not a hard bound on the TVL of
  such a member vault.
- **Old holders lose the right to the recovery after somebody else's deposit** (table above). This holds only while
  deposits are role-gated; see the checklist.
- **A member vault with a votes plugin** stores checkpoints as `uint208` (`SafeCast.toUint208`), so a mint or burn of
  `2^208` shares or more reverts there. The growth above reaches this bound long before `2^256`. Do not combine the votes
  plugin with a member vault that has to accept deposits while insolvent, or accept that the vault has to be retired
  earlier.
- **Near the threshold** (solvent, but `G` only just above `P`) C's share count also rises by orders of magnitude and
  returns after a rebound; that holds for C's count only. The count of the other holders, grown by deposits made near
  the threshold, stays.

### Arithmetic limit

Every product, sum and rounded result is checked, and so is the final supply: `O + sum t_i + k` must fit in 256 bits,
because the vault prices every conversion on `supply + k`. The check returns a flag, never a panic. When the limit is
reached nothing is settled (no burn, no mint, no event) and:

- only `withdraw` and `redeem` called by a **reserve vault** pass, without settlement, on the shares of the last
  settlement. The hook does not see the amount, so the fuse keeps the exit at the recorded principal and the vault keeps
  it at the value of C's shares (`ERC4626ExceededMaxWithdraw` above it);
- every other call reverts `ReserveVaultSettlementPreHookShareCountLimit`: the **reserve vault's own deposits** (so also
  `enter`) and its `redeemFromRequest`, and all six selectors of the other holders.

C therefore recovers what it can on the last settlement, a deposit by another holder after that point does not raise it,
and the member vault has to be retired (the atomist removes C from the substrates of market 62 or moves the hooks once
C has left). In the test (`ReserveVaultInsolvencyTest`) exactly 10 deposits of 1 USDC each reach the limit in one insolvent period,
starting from assets of 80 and a principal of 100.

**The cap closes a second path to the limit.** A native `mint` is bounded only by the cap, so with the unlimited cap
`2^256 - 1` a whitelisted holder can mint the whole remaining room. The supply then equals `2^256 - 1`, every conversion
adds `k` to it and overflows, and C's exit at the limit panics (`0x11`) although the hook lets it through
(`ReserveVaultInsolvencyTest`). With a cap of at most `2^256 - 1 - k` the same exit pays. See the checklist. A deposit whose own mint would overflow the supply reverts inside the vault, because
the hook does not know the amount.

### Event and preview

```
ReserveVaultSettlementPreHookSettled(version, reserveVault, principal, sharesBefore, sharesAfter, totalAssets, insolvent)
```

is emitted by the member vault, once per reserve vault whose share count changed, in the order of the substrates, after
all burns and mints. The supply of the member vault changes without `Deposit` and `Withdraw` events of C: the traces are
`Transfer` events from and to the zero address and this event.

`previewSettlement()` returns `totalAssets`, `totalPrincipal`, `otherShares`, `shareScale`, the flags `insolvent` and
`limitReached`, and per reserve vault the address, the principal, the current and the target shares. It is read through
the member vault (`A.read(hook, abi.encodeCall(previewSettlement, ()))`), works on the cached market balances and
refreshes nothing. Called directly on the hook it reverts.

### Several reserve vaults

Each reserve vault is settled on its own principal, and the share targets add up on the same `T`. The solvent branch
gives each one at least its principal. In the insolvent branch the division goes by the **current balances** of the
reserve vaults at the time of the settlement, not by principals and not by the balances of an earlier settlement. When
every reserve vault holds the shares that its principal gave it, whoever exits first does not take the other's part. One
property remains: after a partial recapitalisation a reserve vault can be priced above its principal for a while
(`ReserveVaultTwoReservesTest`: 104.999999 at a principal of 100) while the other waits; the fuse never pays more than
the principal, and after its exit the rest passes to the other vault (5 USDC in the test) at the next settlement.

**Transfers of member vault shares count.** `transfer` and `transferFrom` are not among the six hooked selectors, so a
holder that may transfer can move shares from one reserve vault to another between two settlements, and the insolvent
split follows the new balances. Two reserve vaults of 100 each at `G = 150`, one holder moves its shares to C before the
insolvent settlement (`ReserveVaultTwoReservesTest`): C ends worth 100 and D worth 50 instead of 75 each, less 1 wei. The
shares that came in by a transfer are **not burned** in the insolvent branch; they are burned in the solvent branch,
where only the principal counts. This needs two or more reserve vaults, enabled transfers of the member vault share and
insolvency. The checklist has a rule for it.

## Stale views

The views of a member vault have no hook. Between two settlements `convertToAssets`, `previewRedeem`,
`previewWithdraw`, `maxWithdraw`, `maxRedeem`, `totalSupply` and `balanceOf(C)` show the state of the last settlement.

**NAV reported from views (`convertToAssets`, `previewRedeem`) between settlements is stale, also at parents and
dispatchers that price the member vault by its views.** While the member vault is solvent, the next deposit or
withdrawal aligns the views. There is no sync action: nothing realigns them in between.

**In insolvency the next call does not always align them.** The hook settles and then reverts every `withdraw`,
`redeem` and `redeemFromRequest` of an account that is not a reserve vault, and the revert undoes the settlement. Only a
deposit, a mint or a withdrawal of a reserve vault makes the settlement stick; at the arithmetic limit nothing is
settled at all. A parent or dispatcher that prices by `convertToAssets` keeps the split of the last settlement for as
long as nobody does one of these (`ReserveVaultStaleViewsTest`: X's `redeem` reverts `ReserveVaultSettlementPreHookMemberInsolvent`
and the views stay stale).

**Operator rule.** Parents and attesters value the member vault through `previewSettlement()`, not through the views. The
operator persists the settlement in one of two ways, no sync action exists:

1. A 1-wei exit of a reserve vault (`exit` of one wei), when the member vault has more than 11 wei idle: the exit needs
   `idle > amount + 10`, and it is refused at idle 11 with `ReserveVaultSupplyFuseInsufficientIdleLiquidity(vault, 11, 11)`.
   In the test the view of C then reads 79 999 999.
2. Otherwise a 1-wei deposit by a trusted party (a whitelisted account; in the test the view of C then reads 80 000 000).
   Its cost is the growth of the share count (see [Insolvent member vault](#insolvent-member-vault)), so it is the second
   choice. A member vault with no idle balance (the usual state of a vault whose assets sit in markets) has only this
   option.

At the arithmetic limit neither option works: nothing is settled there (see [Arithmetic limit](#arithmetic-limit)).

The error is only the drift since the last settlement. Pinned by `ReserveVaultStaleViewsTest` (X and Y hold 450 each,
C enters 100):

| After a loss of 100 that no call has settled yet                                       | Value                                                 |
| -------------------------------------------------------------------------------------- | ----------------------------------------------------- |
| `previewRedeem` and `maxWithdraw` of X in the views                                    | 405                                                   |
| `redeem` pays                                                                          | 400                                                   |
| `withdraw(maxWithdraw)` of X                                                           | reverts `ERC4626ExceededMaxWithdraw` (405 asked, 400) |
| the value of X's position read through `convertToAssets` by a parent, before and after | 405, then 400 after any deposit or withdrawal         |

After a gain of 100 the preview of X shows 494.999999 and `redeem` pays 499.999999 (execution is better than the
preview). A cross-chain dispatcher that prices its position with `convertToAssets` inherits the drift: on the fork
example below it reported 13.198424 USDC before the first settlement and 13.355766 after it. For the state that the next
settlement writes, read `previewSettlement()` instead of the views.

## enter

`enter(ReserveVaultSupplyFuseEnterData{vault, amount})`:

1. `amount == 0` returns with no event (before every other check).
2. Reverts `ReserveVaultSupplyFuseUnsupportedVault("enter", vault)` if the vault is not a granted substrate of market 61.
3. **Wiring gate.** All six share-priced selectors of the member vault must point to **one** hook that carries the
   settlement marker (`RESERVE_VAULT_SETTLEMENT_PRE_HOOK_ID()`, `keccak256("ipor.fusion.reserveVault.SettlementPreHook")`)
   and must have been built for market 62 (`MARKET_ID()` equals 62; a wrapper built for another market id prices C as an
   ordinary holder), otherwise `ReserveVaultSettlementPreHookNotWired(vault, selector, implementation)` for the first selector that breaks
   it. The hooks are read through the member vault's external getter `getPreHookImplementation(bytes4)`. A vault
   without that getter (a plain ERC-4626 vault), a reverting getter, an answer that is not one address word, a hook
   without code, a missing or wrong marker and a missing, malformed or different `MARKET_ID()` all count as not wired (a
   wrapper of another market is reported on `deposit`, the first selector). The gate is a guard against misconfiguration,
   not an access control, and it does not check that C is a substrate of market 62 of the member vault (without that
   substrate the member vault prices C as an ordinary holder). The getter belongs to the current pre-hook system: a
   member vault on the next hook system does not pass the gate until the settlement is ported to it.
4. Reads C's balance of the member vault's `asset()`, approves `amount`, and calls `IERC4626(vault).deposit(amount, C)`.
5. The principal grows by the **measured** decrease of C's balance, which the allowance caps at `amount`. Any allowance
   left is reset to zero.
6. Emits `ReserveVaultSupplyFuseEnter(version, vault, asset, amount, shares, principal)`.

The deposit runs the settlement of the member vault first, then mints C's shares at the share price. The shares are worth
the principal minus at most the rounding of one share at once, and the next settlement tops them up.

## exit

`exit(ReserveVaultSupplyFuseExitData{vault, amount})`:

1. `amount == 0` returns with no event. The vault must be a granted substrate. `amount > P` reverts with
   `ReserveVaultSupplyFuseAmountExceedsPrincipal` (no clamp, no "max" value). No shares at the start with principal
   recorded revert with `ReserveVaultSupplyFuseNoShares(vault, principal)`.
2. **Liquidity precondition.** The member vault's idle balance must be greater than `amount + 10`, otherwise
   `ReserveVaultSupplyFuseInsufficientIdleLiquidity(vault, idle, required)`. Nothing has changed up to here.
3. `withdraw(amount, C, C)` on the member vault. The settlement runs inside it before the vault prices the call, so
   exactly `amount` leaves A and the burned shares are the settled shares (`sharesBurned` of the event).
4. The principal decreases by `amount`.
5. **Post-conditions.** Principal above zero with no shares left reverts `ReserveVaultSupplyFuseNoShares`; the member
   vault's asset balance after the exit must equal `idle - amount`, otherwise `ReserveVaultSupplyFuseIdleBalanceMismatch`.
6. Emits `ReserveVaultSupplyFuseExit(version, vault, asset, amount, sharesBurned, principal)`.

C needs no market refresh, no `UPDATE_MARKETS_BALANCES_ROLE` on the member vault and no boost: the exit works in a loss,
at par and in a profit with the same call, and the settlement is the same in the whole path. `exit` is **never gated** on
the wiring, so C can leave a member vault from which the hook was removed. Without the hook, C is priced as an ordinary
holder, so in a loss `withdraw` reverts `ERC4626ExceededMaxWithdraw` above the value of C's shares (see the check in
`ReserveVaultSettlementConfigTest`).

### Liquidity rule

During C's exit the member vault must **not** pull from its markets. A pull would call C's own market through the member
vault's instant withdraw while C is inside `execute`, and could move funds the exit does not account for.

- **Precondition.** Idle balance `> amount + 10` wei. This mirrors `PlasmaVault`: without released request shares
  `withdraw(assets)` pulls from markets with `assets + 10` (`WITHDRAW_FROM_MARKETS_OFFSET`), and `_withdrawFromMarkets`
  pulls when that value is greater than or equal to the idle balance. There is **no second buffer**: the old 2% rule of
  the surplus `redeem` is gone together with that step.
- **Final check.** The member vault's asset balance after the exit equals `idle - amount`. A pull that moved funds
  changes this balance, so it reverts the exit. A pull _attempt_ that brought no funds, for example one that reverted and
  was caught inside the member vault, is **not visible** to this check. The precondition is read before the member vault's
  own pre-hooks run; a hook that moves the member vault's asset is caught by the final check only.

The 10 wei is a copy of a `PlasmaVault` constant of this code generation. If `withdraw` changes, the precondition stops
mirroring it and only the final check remains.

### Known properties of the exit

- **The last 11 wei.** The fuse needs `idle > amount + 10`. When the member vault's assets are all idle (`idle = G`),
  which is the case of an insolvent member vault that holds no market positions, C recovers at most `G - 11` wei through
  the fuse. The last 11 wei stay in A, and C can still take them by redeeming its shares directly on the member vault
  (in the insolvent test C withdraws the rest of the value of its shares directly). In `ReserveVaultExitOrderTest` both
  holders leave first, A holds 100, a full exit of 100 reverts (idle 100, required 100.000010), the largest exit that
  passes is 99.999989, and 11 wei of principal and of cash stay.
- **A holder can leave while C cannot.** C's exit uses only the idle balance. A holder's `redeem` can pull from A's
  instant-withdraw markets. With 50 idle and 950 in an ERC4626 market on A's instant-withdraw list, after that market lost
  100, X redeems about 400 from the market while C's exit of 100 reverts
  `ReserveVaultSupplyFuseInsufficientIdleLiquidity` (required 100.000010). C's shares stay worth its principal, and once
  the funds are released C gets 100.
- **`NoShares` at the start of an exit.** The start check runs before the `withdraw`, and the settlement runs inside that
  `withdraw`, so it can fire on a **wired** vault too: when C's shares left by another path (for example a `redeem` through
  the standard ERC4626 fuse, which settles and then burns all of them) and no flow call has run since, the check sees no
  shares and reverts. Any flow call (a deposit, a withdrawal) tops C's shares up again, then the exit works.
  `ReserveVaultNoSharesGuardTest` pulls C's shares out through the standard ERC4626 fuse on a vault whose hooks were
  removed. The post-condition can refuse a **partial** exit in a
  solvent state when one share of the member vault is worth a large part of the principal: in the test the principal is
  1 000 000, C holds one share, an exit of 999 999 would burn that share and leave principal 1, and it reverts
  `ReserveVaultSupplyFuseNoShares(vault, 1)`. A **full** exit is never refused for that reason: it passes in the same
  state. Use a full exit when one share is worth more than a small part of the principal.
- **Shares outside the fuse.** The settlement counts only the principal recorded by the fuse. Member vault shares that a
  reserve vault holds without recorded principal (received by a transfer, deposited through another fuse, left after a
  full exit) are **burned** by the settlement and the value goes to the other holders; the exception is the insolvent
  branch with two or more reserve vaults, where they count as weight (see [Several reserve vaults](#several-reserve-vaults)). **Configuration rule: a reserve
  vault holds member vault shares only through `ReserveVaultSupplyFuse`.** The reverse case is also settled: shares taken
  out of C by another path are minted back up to the principal (`ReserveVaultSettlementPreHookTest`).

## Configuration checklist

The fuses do not read fees, hooks (except the wiring gate), the withdraw manager, the dependency graph or the substrates
of other markets. The conditions below are assumptions, not checks. The fuses do not police substrate grants or fees; a
wrong configuration shows up as a revert or as a loss for holders, as described.

### Member vaults (A, B)

- **Zero fees:** performance and management, **including the DAO part**, plus withdraw and deposit fees. The DAO part is
  an immutable of `FeeManager`, so the member vault has to be created with a zero DAO fee package.
    - Performance fee: it mints fee shares inside the call that prices the shares, after the settlement sized C's
      shares. **A performance fee on A breaks the exactness**: in `ReserveVaultSettlementConfigTest` (fee 10 %, A gains
      20 % that no call has realised) a full exit of 100 reverts `ERC4626ExceededMaxWithdraw` (100 asked, 98.333333
      allowed); the same scenario with a zero fee pays exactly 100.
    - Management fee: accrued at the start of the call from a total that the settlement did not model.
    - Withdraw fee: burns extra shares, so a full exit in a loss reverts with `ERC4626ExceededMaxWithdraw`.
    - Deposit fee: C receives fewer shares than it paid for.
- **Instant withdraw only.** No withdraw-request flow, no released request shares. The liquidity rule assumes the branch of
  `withdraw` without request shares.
- C holds the **whitelist role** and is **exempt from the redemption delay** (`setRedemptionDelayExemption`). The hook's
  mint does not set a lock, but C's own `enter` does: without the exemption a deposit of C locks the position and an exit
  in the same block reverts `AccountIsLocked` (`ReserveVaultSettlementConfigTest`; after the delay the same exit pays the
  whole principal).
- C needs **no `UPDATE_MARKETS_BALANCES_ROLE`** on the member vault.
- **Market 62** lists the reserve vaults as clean address substrates, with **no balance fuse, no action fuse and no
  dependency graph edge**. Grant the full list in every call (see [Markets and Substrates](#markets-and-substrates)).
- **All six selectors on one wrapper**: the same hook address on `deposit`, `depositWithPermit`, `mint`, `withdraw`,
  `redeem` and `redeemFromRequest`, with empty substrate lists. The hook is not for `execute` or `updateMarketsBalances`.
- **Supported inner hooks.** The wrapper delegatecalls the inner hook with the selector and gives it no substrates (a
  pre-hook reads its substrates under the key of its own address, and the wrapper has none). Supported are inner hooks
  that need no substrates of their own: the HyperCore capital-flow hooks and `UpdateBalancesPreHook`. The gated and the
  full-refresh variants of the HyperCore hooks are supported **only with an empty exclusion list**: they read that list
  under the key of their own address, the wrapper has none, so the markets that the list excluded are refreshed again
  (for example a child vault or EulerSwap market). Not supported: `UpdateBalancesIgnoreDustPreHook` (reverts on the
  empty list), `UpdateBalancesExcludeMarketsPreHook` (the exclusion list is empty, so it excludes nothing),
  `CrosschainNavValidationPreHook` (its watched vaults are read under its own key, so the validation is silently
  dropped), `EIP7702DelegateValidationPreHook` (its whitelist is empty, so delegated accounts are rejected) and
  `ExchangeRateValidatorPreHook` together with the settlement. A vault that needs such a hook has to wait for a hook
  system that allows several hooks per selector. The wrapper forwards the HyperCore capital-flow marker of its inner hook,
  so a wrapper around a HyperCore hook is accepted where that marker is required (for example the setter of a vault with
  market 55) and a wrapper without one is rejected there.
- **Total supply cap.** A member vault that has to accept recapitalising deposits while insolvent needs a cap that never
  binds, but **at most `2^256 - 1 - k`**, not `2^256 - 1`: with the full range a mint of the remaining room leaves the
  supply at `2^256 - 1` and the exit of C at the arithmetic limit panics (see [Arithmetic limit](#arithmetic-limit)). With
  a finite cap those deposits revert (see [Insolvent member vault](#insolvent-member-vault)). The settlement mint ignores
  the cap. This is a rule for **new** configurations; it does not say that a live member vault was changed.
- **Deposits are never public.** `deposit`, `mint` and `depositWithPermit` of a member vault stay behind the whitelist
  role, and the role goes only to trusted parties. A public deposit lets an untrusted account multiply the share count
  while the vault is insolvent: 10 deposits of 1 USDC reach the arithmetic limit, and the vault has to be retired.
- **Instant-withdraw markets.** The guarantees of the settlement and of the order of leaving hold on the total assets that
  the call is priced on. A member vault with markets on its instant-withdraw list has to refresh them before C's exit
  and before a holder's exit (`updateMarketsBalances`, or a refreshing inner hook), or keep the list empty, see
  [Instant-withdraw markets](#instant-withdraw-markets-and-unbooked-losses).
- **Transfers of member vault shares** (rule for two or more reserve vaults): do not give the transfer role to a holder, or
  keep the shares of every reserve vault out of reach of a transfer, so that the insolvent split cannot be shifted (see
  [Several reserve vaults](#several-reserve-vaults)).
- **Votes plugin.** None, or accept the `2^208` bound described under insolvency.
- **Wiring in the migration.** Do not wrap a hook that reads its own substrates, see
  [Migration](#migration-from-the-boost-version).

### Reserve vault (C)

- Only member vaults are whitelisted, and they are **exempt from C's redemption delay**.
- Market 61 substrates = the member vaults.
- **C holds member vault shares only through `ReserveVaultSupplyFuse`** (see [Known properties of the exit](#known-properties-of-the-exit)).
- **A member vault in another asset needs wiring in C.** The balance fuse values the principal held in a non-underlying
  asset, but C's total assets count only its underlying idle balance plus the cached balances of its markets. Grant that
  asset as a substrate of C's ERC20 balance market (`ERC20_VAULT_BALANCE`, market 7) and add a dependency graph edge from
  market 61 to that market. Without them, C's NAV jumps on `enter` and drops on `exit`, or the principal is counted twice
  against a stale market.
- Member vaults are **not substrates of any other market of C** (ERC4626, ERC20, ...). That would count a position twice
  or let it leave through a path that does not touch the principal ledger.
- `ReserveVaultSupplyFuse` is **never on C's instant-withdraw list**. It does not implement `IFuseInstantWithdraw`; an
  entry there makes the instant-withdraw loop revert without data and breaks C's withdrawals. Market 61 is managed only by
  C's Alpha.
- **One reserve action per `execute`.** Two reserve actions in one batch are not supported. After the first reserve
  action C's idle balance has moved, but the stored balance of market 61 stays stale until the end of `execute`.
- **No removal of a substrate that still has principal.** The balance fuse stops valuing it: the market balance drops by
  its principal while the ledger keeps it. Granting the member vault again restores it.
- **A limit on market 61 also gates the recall of principal.** See
  [the market limit limitation](#known-limitation-the-limit-of-market-61-gates-the-recall-of-principal) and the
  [operator rules](#operator-rules-recalling-principal).

### Version assumption

The member vault must run the same `PlasmaVault` code generation as the one the threshold was taken from: the same pull
threshold in `withdraw` (10 wei) and the redemption delay exemption (`setRedemptionDelayExemption`). A member vault from
another generation can pull from its markets above the precondition; only the final check protects the exit then.

### Asset assumptions

- A member vault must be a `PlasmaVault`. A plain ERC4626 vault is a grant error that the fuse does not police.
- The asset transfers exact amounts: no fee-on-transfer token (C's NAV would drop silently, because `exit` lowers the
  principal by `amount` without measuring what C received) and no rebasing or stETH-style token with 1 to 2 wei transfer
  rounding (the final equality check of the exit would revert every exit).

## Accepted behaviour: order of leaving does not matter

The settlement runs before every deposit and withdrawal, so C's claim is settled before any holder is priced. This holds
for a member vault without instant-withdraw markets, or with refreshed ones (see
[Instant-withdraw markets](#instant-withdraw-markets-and-unbooked-losses)). Figures in
USDC, pinned by `ReserveVaultExitOrderTest` (X and Y hold 450 each in A, C enters 100, then A loses 100 and holds 900;
holder amounts are asserted within 2 wei, C's amounts exactly):

| Order                                                                | X ends with | Y ends with | C                                                                                     |
| -------------------------------------------------------------------- | ----------- | ----------- | ------------------------------------------------------------------------------------- |
| C exits first                                                        | 400         | 400         | receives 100                                                                          |
| X redeems, then C exits                                              | 400         | 400         | receives 100                                                                          |
| X and Y redeem, then C exits                                         | 400         | 400         | the full exit of 100 is refused by the liquidity rule; 99.999989 passes (11 wei stay) |
| a depositor of 1 000 joins in the loss window, then everybody leaves | 400         | 400         | receives 100; the depositor keeps 1 000                                               |

Gain: X holds 900, C 100, A gains 100 (A holds 1 100). A deposit of 1 000 before C's exit ends with 1 000 for the
depositor and 999.999999 for X, and C receives 100. A depositor does not take part of the surplus and does not pay for an
old loss.

What is still possible: a holder can leave while C cannot (liquidity, above), and a holder of a member vault in
insolvency is blocked while C is not.

### Instant-withdraw markets and unbooked losses

The table above holds on the total assets that the settlement used. `PlasmaVault.redeem` and `withdraw` pull from the
instant-withdraw markets first and refresh the pulled markets, and only then pay `convertToAssets`. A loss of such a
market that no call has booked is therefore booked **after** C was sized, at the pull of the leaving holder.
`ReserveVaultExitOrderTest` pins it: an unrefreshed loss of 100 on a market of the instant-withdraw list is booked at X's
pull; X is paid 405 where the fair value is 400, after the next settlement Y gets 395 and C 100, and the 11-wei
remainder is covered exactly. The other holders carry the difference, C is not hurt. With a loss above the other holders'
equity the leaving holder is paid out of C's principal.

So the guarantee "same total assets" and "order of leaving does not matter" apply to a member vault **without
instant-withdraw markets**, or whose instant-withdraw markets are refreshed before the call (the checklist rule). The
hook does not refresh, on purpose.

## Known limitation: the limit of market 61 gates the recall of principal

Market limits are an allocation rule of the vault, described in "Market limits and callbacks" and "Market limits and the
balance refresh" of the [vault README](../../vaults/README.md). When they are active on C (a market without a configured
limit then has a limit of 0%):

- **The check is an absolute ceiling.** After a batch that touches market 61, `C.execute` refreshes the market and
  reverts with `MarketLimitExceeded(61, balance, limit)` when its balance is above the limit share of C's total assets.
  The check does not compare with the balance before the batch and has no exemption for an `exit`, although an exit lowers
  the market. A balance equal to the limit passes.
- **Markets wired to market 61 are checked too.** When market 61 has a dependency graph edge (for example to market 7 for
  a member vault in another asset, see [Reserve vault (C)](#reserve-vault-c)), every batch that touches market 61 also
  refreshes that market and checks it against its own limit. A payout from C raises its share as well, and an exit from a
  member vault in another asset moves value from market 61 into it, so a recall can revert on that market while market 61
  is within its limit.
- **Market 61 rises above its limit without any reserve action.** On the current `PlasmaVault` generation, withdrawals
  and redemptions from C never check market limits and are never paid out of market 61 (the supply fuse is not an
  instant-withdraw fuse). Every payout lowers C's total assets while the principal stays, so the share of market 61 grows.
  A lower limit set by the atomist has the same effect. On an older generation a refresh checks the limits, so a C with a
  refreshing pre-hook on `withdraw` or `redeem` reverts those payouts while market 61 is above its limit (see "Market
  limits and the balance refresh" of the [vault README](../../vaults/README.md)).
- **Above the limit, an exit passes only when it ends at the limit or below.** With the principal in C's underlying asset
  and nothing else changing C's total assets in that `execute`, the smallest exit that passes is
  `balance of market 61 - limit * total assets`. A smaller exit reverts and changes nothing.
- **The member vault must hold more than that amount idle**: `idle > amount + 10` wei (see
  [Liquidity rule](#liquidity-rule)). When it does not, no exit passes: an amount of `idle - 10` wei or more fails the
  liquidity precondition, a smaller one fails the limit.
- **Do not combine exits to reach the limit.** Only one reserve action per `execute` is supported (see
  [Reserve vault (C)](#reserve-vault-c)), so each exit has to end at the limit or below by itself.

What lets a blocked recall through:

- one exit that ends at the limit or below, when the member vault holds enough idle for it;
- the atomist of C raises the limit of market 61 (`setupMarketsLimits`) or deactivates the limits
  (`deactivateMarketsLimits`; this lifts the limits of every market of C until they are activated again, raising the limit
  of market 61 is the narrower step), C's Alpha recalls, and the atomist restores the setting;
- more total assets in C: a deposit into C by another depositor (with the whitelist above, another member vault) raises
  the ceiling. A deposit by the member vault being recalled does not help while that vault is short of idle: it spends the
  idle the exit needs.

Figures in USDC, pinned by `ReserveVaultMarketLimitExitTest`. C holds 50 idle and 100 of principal in A (total assets 150) with a 60% limit on market 61, so the ceiling is 90. The state is reached by a payout of 50 from C's idle balance,
which does not revert.

| Exit                                                                                                | Result                                                                |
| --------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------- |
| 5, 9 or 9.999999                                                                                    | reverts: market 61 would be 95, 91 or 90.000001 against a limit of 90 |
| 10 (ends exactly at the limit) or 20                                                                | passes                                                                |
| 5, after the limit is raised to 70% or the limits are deactivated                                   | passes                                                                |
| 10 or 9.999990, when A holds exactly 10 idle                                                        | reverts with `ReserveVaultSupplyFuseInsufficientIdleLiquidity`        |
| 9.999989 or 1 wei, when A holds exactly 10 idle                                                     | reverts with `MarketLimitExceeded`                                    |
| 5, when A holds exactly 10 idle, after another depositor deposits 10 into C (total 160, ceiling 96) | passes                                                                |

A refused exit moves no funds. Waiting is not free of risk: while the principal stays in the member vault, a holder can
leave first on idle liquidity that C then lacks (see [Known properties of the exit](#known-properties-of-the-exit)).

Status: known limitation, no code guard (owner decision). The absolute check is the vault's rule for every market.

## Operator rules: recalling principal

The contracts do not enforce the coordination described here; that is the procedure of the parties that operate the
member vaults and C. What the contracts do enforce is described above: an `exit` reverts when the member vault's idle
balance is not above the liquidity threshold, and `C.execute` reverts when market 61 ends above its limit.

1. **Recall principal first, then pay out of C.** A payout from C raises the share of market 61. When a planned payout
   would take market 61 above its limit, recall principal first, while market 61 is still within its limit, and pay out
   afterwards.
2. **Keep headroom under the limit of market 61.** Market 61 is within its limit while its balance is at most
   `limit * C's total assets`. Size the working allocation so that the payouts C is expected to make keep this true, and
   watch `totalAssetsInMarket(61)` against `totalAssets()` and `getMarketLimit(61)`. Keep the same headroom on every
   market that market 61 has a dependency graph edge to.
3. **Make the member vault liquid before the exit.** Its idle balance must be above `amount + 10` wei: holding exactly the
   amount is not enough. A holder that redeems from instant-withdraw markets can leave while C cannot, so recall before
   the idle balance is spent.
4. **Above the limit, a partial recall needs the atomist first.** When market 61 is above its limit and the member vault
   cannot pay one exit that ends at the limit or below, the atomist of C raises the limit of market 61 or deactivates the
   limits (deactivating lifts the limits of every market of C) before C's Alpha recalls, and restores the setting
   afterwards. Plan for the time this takes: it depends on the execution delay configured for the atomist and on how the
   atomist signs (for example a multisig).
5. **One reserve action per `execute`**, as in [Reserve vault (C)](#reserve-vault-c).
6. **Before the first settlement, read `previewSettlement()`** and compare the target shares with the principal (see
   [Migration](#migration-from-the-boost-version)).

The old rule "C exits first" is gone: the order of leaving no longer changes what anybody receives.

## Trust and failure modes

- **A trusts C's fuse set and governance for the principal.** The hook takes the principal from whatever
  `readPrincipal` returns when run in the reserve vault. There is no cap and no check against C's position. A compromised
  or wrongly configured reserve vault that is a substrate of market 62 can claim any principal and, through the
  settlement, the whole member vault, and block the other holders. Granting C on market 62 trusts C's atomist, fuse
  manager and Alpha as much as A's own. Grant only reserve vaults whose governance is trusted as much as A's atomist and
  fuse manager. The reserve vault no longer needs any role on A.
- **Fail-closed reads.** The settlement catches nothing. A substrate that cannot answer the principal read, a zero
  address, a contract without a `UniversalReader` or a reverting read, **stops all six flow selectors** of the member
  vault until the substrate is removed, and `previewSettlement()` reverts too
  (`ReserveVaultSettlementPreHookTest`: all six selectors revert and all work again after the substrate is removed; a
  zero-address substrate reverts with `FailedInnerCall`). The emergency exit is the atomist of A: grant market 62 again
  without the faulty substrate, or move the hooks. With no substrates in market 62 the hook settles nothing and applies no
  rule of its own.
- **Principal that C reports is not checked against assets.** C's ledger and C's share price do not change in
  insolvency; the shortfall is visible in the settlement event and in the value of C's shares below `P`.
- **C stays 1:1 even when a member vault cannot repay.** There is no write-off. C's depositors carry the credit risk of the
  member vaults without seeing it in C's share price.
- **Not a user-triggered path.** C's exit from A is done by C's Alpha.
- **Settlement is safe to trigger often.** Anybody who can make a successful call to one of the six selectors triggers
  it; the result depends only on `(G, principals, shares)` and a second run changes nothing, and a reverted call reverts
  its settlement too.

## Gas

Warm-state callee gas of the member vault (`vm.lastCallGas`, forge 1.10.1), with the wrapper and without any hook, on
clones with the real vault code; A gained 50 after the entries, so the settlement writes (`ReserveVaultSettlementGasTest`,
each reserve vault lends 100 USDC; measured calls: deposit of 1 USDC, withdraw of 1 USDC):

| Reserve vaults that write | Overhead on `deposit` | Overhead on `withdraw` | Ceiling pinned by the test |
| ------------------------- | --------------------- | ---------------------- | -------------------------- |
| 1                         | 36 390                | 36 342                 | 45 000                     |
| 2                         | 59 883                | 59 835                 | 75 000                     |
| 3                         | 83 528                | 83 480                 | 105 000                    |

- **One reserve vault costs about 36k gas on a deposit or a withdrawal** of the member vault, and **about 23k for each
  additional reserve vault whose shares change**. When the shares are already settled the overhead is 34 390 (N = 1) on
  `deposit`. The figures measured for N = 2 (55 883) and N = 3 (51 727) are **not** a clean settled state: they come from a
  state that still re-rounds by one share, so read them as an upper estimate, not as the cost of an idempotent run.
- The whole exit of C (one `execute` with one `withdraw` of A, with the hook) costs 250 854 for N = 1 when the settlement
  writes (ceiling 305 000).
- On the live-clone fork (simulated HyperCore precompiles, which are cheaper than the real ones) the overhead is 22 520 on
  the first settlement, 24 876 on a second deposit and 20 925 on a partial and on a full exit (ceiling 30 000 each); every
  measured call stays below 3 000 000, the small block of HyperEVM.
- The tests pin ceilings, not exact values, because forge 1.9.0 and 1.10.1 price cold reads differently. The hook does not
  refresh markets, so its overhead does not depend on the number of markets of the member vault.

## Migration from the boost version

The migration moves each member vault and C to the new set one configuration call at a time. It contains no addresses
and no names on purpose; the live values come from the deployment records. The principal ledger of C is the same
storage before and after (`ReserveVaultStorageLib`), so C's recorded principal carries over.

Order:

1. **Deploy** the new `ReserveVaultSupplyFuse` (market 61) and one `ReserveVaultSettlementPreHook(62, innerHook)` per
   distinct current hook of the member vaults (the current hook of the vault becomes the inner hook). **Before that, read
   the current substrates of each hook selector** (`getPreHookSubstrates`): a hook that has any (an exclusion list, watched
   vaults, a whitelist) loses them behind the wrapper, see [Configuration checklist](#member-vaults-a-b). Do not wrap such
   a hook.
2. **Repoint the six selectors** of each member vault to the wrapper with one `setPreHookImplementations` call, with empty
   substrate lists. Repointing deletes the substrates stored under the old hook; the step above is the only place where
   they are read. On a vault with the HyperCore market the setter checks the wiring after the whole batch and accepts the
   wrapper because it forwards the marker of its inner hook.
3. **In C** add the new supply fuse and remove the old one.
4. **On each member vault** remove the market 62 balance fuse and revoke C's `UPDATE_MARKETS_BALANCES_ROLE` (the substrate
   of market 62 stays: it is what the settlement reads). Removing both leaves total assets unchanged and the settlement
   keeps running.
5. **First settlement** happens at the first deposit or withdrawal of each member vault. Before it, read
   `previewSettlement()` and check the target shares: no asset moves and C's ledger does not change, only C's share count
   falls (or rises). Example from the fork check at a pinned state: C's shares of one member vault fall from 157 165 586
   to 138 077 767 (19 087 819 burned, about 12 %), the value of C's shares falls from 1.417781 (stale view) to 1.260440,
   which is the principal to the unit, and a dispatcher that prices the member vault by its views moves from 13.198424 to
   13.355766 USDC. The numbers of a live migration will differ.
6. **Supply cap.** For a member vault that accepts recapitalising deposits while insolvent, set the cap to at most
   `2^256 - 1 - k` when the configuration is new or changed. This is a rule for new configurations: it does not say
   that any live member vault was changed.
7. **Rollback** of each step is the reverse configuration call. The settlement is not reverted by unwiring: the shares stay
   as settled, and without the hook C is priced as an ordinary holder (see [exit](#exit)).

**Coexistence** (what works while the set is half switched):

| C's supply fuse | Hooks on the member vault           | `enter`                                         | `exit`                                                                                                                                |
| --------------- | ----------------------------------- | ----------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------- |
| old (boost)     | old hooks only                      | as before                                       | as before (boost in a loss)                                                                                                           |
| old (boost)     | settlement wrapper on six selectors | works (the old fuse has no gate)                | **works, full and partial**: the withdraw burns exactly the settled shares, so the surplus step has nothing to redeem                 |
| new             | old hooks only                      | reverts `ReserveVaultSettlementPreHookNotWired` | works as a plain `withdraw`; priced as an ordinary holder, so in a loss it reverts `ERC4626ExceededMaxWithdraw` above the share value |
| new             | settlement wrapper on six selectors | works                                           | works, one `withdraw`                                                                                                                 |

The row "old fuse + wrapper" is **observed behaviour, not a code guarantee**, and it holds for **one reserve vault per
member vault** (the committed fork test has one). On the live clone state of the fork check (committed test), the old
fuse with the wrapper exited fully and partially at Core losses of 0, 10 and 36 percent, and in every run the surplus
step had nothing to redeem. A member vault with two or more reserve vaults is not covered by that evidence: pause the
reserve exits of such a vault for the migration, or switch C's fuse before the hooks.

## Rounding and the precision domain

The vault converts the USD value of a balance fuse back to the asset with floor divisions. A floor in the fuse would book
one wei less than the amount, so `ReserveVaultBalanceFuse` converts **rounded up** with
`ReserveVaultBoostLib.convertToUsdWadRoundUp`:
`ceil(amount * price * 10^18 / 10^(d + pd))`, where `d` = asset decimals and `pd` = price decimals.

- **Principal.** The balance fuse converts the summed principal held in C's underlying asset once. Regression case: a
  principal of `100 000 001` of a 6-decimal asset at a price of `0.999873211457913207` is booked as `100 000 001`; a floor
  would give `100 000 000` and C would lose 1 wei of NAV with no loss behind it. With a second member vault (`33 333 333`)
  the sum is `133 333 334`.
- **Exactness domain (assets with 18 decimals or fewer).** The conversion is exact, booked == amount, when 1 asset wei is
  worth at least 1 USD-WAD unit: `price * 10^(18 - d) >= 10^pd`. A 6-decimal asset such as USDC is inside the domain at
  any price above `1e-12` USD. The result is never below the amount.
- **Outside the domain** no exact representation exists. The booking can exceed the amount by less than the asset value of
  one USD-WAD unit. Counterexample: 18 decimals, 1 wei at 0.1 USD books 10 wei; for the principal it raises C's market 61
  balance by that excess.
- **More than 18 decimals.** The vault books only multiples of `10^(d - 18)` wei. The amount is first rounded up to that
  step, so the exactness is only to the 18-decimal step.
- **Sums.** The principal held in C's underlying asset is added first and converted once. A principal in another asset is
  converted per member vault, valued at that asset's price, so rounding adds less than one USD-WAD unit per member vault.
- A zero amount returns 0 without checking the price. A non-zero amount with a zero price reverts with
  `ReserveVaultUsdConversionZeroPrice`.

Integration tests use a 6-decimal asset only. Other decimals, and the path above 18 decimals, are covered by unit tests of
the conversion.

## Events and errors

### `ReserveVaultSupplyFuse`

| Event                                                                                | Meaning                                                                                                                                                      |
| ------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `ReserveVaultSupplyFuseEnter(version, vault, asset, amount, shares, principal)`      | C deposited into a member vault. `amount` is the measured decrease of C's balance, `shares` the shares received, `principal` the principal after the deposit |
| `ReserveVaultSupplyFuseExit(version, vault, asset, amount, sharesBurned, principal)` | C took back `amount` with one `withdraw`. `sharesBurned` is the shares burned by it, `principal` the principal after the exit                                |

| Error                                                                    | Thrown when                                                                                                                         |
| ------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------- |
| `ReserveVaultSupplyFuseUnsupportedVault(action, vault)`                  | the vault is not a granted substrate of the market; `action` is `"enter"` or `"exit"`                                               |
| `ReserveVaultSupplyFuseAmountExceedsPrincipal(vault, amount, principal)` | an exit asks for more than the recorded principal                                                                                   |
| `ReserveVaultSupplyFuseNoShares(vault, principal)`                       | C holds no member vault shares at the start of an exit while principal is recorded, or an exit would leave principal without shares |
| `ReserveVaultSupplyFuseInsufficientIdleLiquidity(vault, idle, required)` | the member vault's idle assets are not above `amount + 10`                                                                          |
| `ReserveVaultSupplyFuseIdleBalanceMismatch(vault, expected, actual)`     | the member vault's asset balance after the exit is not its balance before minus `amount`                                            |

### `ReserveVaultSettlementPreHook` and `ReserveVaultHookWiringLib`

| Event                                                                                                                       | Meaning                                                                                 |
| --------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| `ReserveVaultSettlementPreHookSettled(version, reserveVault, principal, sharesBefore, sharesAfter, totalAssets, insolvent)` | the settlement changed the share count of a reserve vault (emitted by the member vault) |

| Error                                                                          | Thrown when                                                                                                                            |
| ------------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------- |
| `ReserveVaultSettlementPreHookWrongSelector(selector)`                         | the hook runs under a selector other than the six                                                                                      |
| `ReserveVaultSettlementPreHookMemberInsolvent(totalAssets, totalPrincipal)`    | `withdraw`, `redeem` or `redeemFromRequest` by an account that is not a reserve vault while `P >= G + 1`                               |
| `ReserveVaultSettlementPreHookShareCountLimit()`                               | the settlement would not fit the arithmetic bound and the call is not a `withdraw` or `redeem` of a reserve vault                      |
| `ReserveVaultSettlementPreHookNoCapitalFlowMarker()`                           | the HyperCore marker is read on a wrapper without an inner hook, with a reverting inner hook, or with an answer of other than one word |
| `ReserveVaultSettlementPreHookZeroMarketId()`                                  | the market id given to the constructor is zero                                                                                         |
| `ReserveVaultSettlementPreHookInnerNotContract(innerPreHook)`                  | the inner hook given to the constructor is not zero and has no code                                                                    |
| `ReserveVaultSettlementPreHookNotWired(memberVault, selector, implementation)` | `enter` found a share-priced selector of the member vault without the settlement hook (`ReserveVaultHookWiringLib`)                    |

### Libraries

| Error                                                                                        | Thrown when                                                                                                                                                  |
| -------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `ReserveVaultPrincipalUnderflow(vault, amount, principal)` (`ReserveVaultStorageLib`)        | a decrease would take the principal below zero; the ledger never clamps. The supply fuse checks the amount earlier, so this is a guard against other callers |
| `ReserveVaultUsdConversionZeroPrice()` (`ReserveVaultBoostLib`)                              | a non-zero amount is converted with a zero price                                                                                                             |
| `ReserveVaultSettlementMathLibLengthMismatch`, `...ZeroShareScale`, `...TotalAssetsTooLarge` | input outside the domain of the math library (not reachable from a well-formed vault)                                                                        |

Reverts of the member vault, of the reserve vault's reader or of the oracle propagate unchanged.

## Tests

All tests are in `test/fuses/reserve_vault/`. The integration tests use real clones of `PlasmaVault` for A, B and C with
the real access manager, withdraw manager and fee manager, the real settlement hook and a 6-decimal `MockERC20` as the
asset. Loss and gain of A are a real change of A's asset balance. The fuses are called only through `C.execute`.

| File                                                | What it proves                                                                                                                                                                                                                                    |
| --------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ReserveVaultTestBase.sol`                          | Shared setup: vault clones with the wrapper on six selectors, roles, markets 61 and 62, helpers                                                                                                                                                   |
| `ReserveVaultSettlementMathLibTest.t.sol`           | Targets against an independent model (fuzz and an exhaustive small grid), solvent coverage and upper bound, insolvent split, no other holders, limit boundaries, input domain                                                                     |
| `ReserveVaultSettlementPreHookTest.t.sol`           | The six selectors, inner hook order and revert, markers, principal read in C, fail-closed reads, de-duplication, burns and mints of shares outside the ledger, idempotence, events, preview, supply cap bypass                                    |
| `ReserveVaultSettlementHyperCoreTest.t.sol`         | Setter of a vault with market 55 accepts the wrapper around a HyperCore hook and rejects the others; HyperCore gates revert before the settlement; a Core loss is settled in the call that refreshes it                                           |
| `ReserveVaultEnterWiringGateTest.t.sol`             | The `enter` gate: no hooks, five of six selectors, two hooks, no or wrong marker, plain ERC-4626, reverting getter; `exit` works on a vault whose hooks were removed                                                                              |
| `ReserveVaultEnterAndBalanceTest.t.sol`             | Principal adds up and is separate per member vault; C's price stays 1:1; the `100 000 001` regression; ungranted vault, amount above the principal, zero amount; another asset                                                                    |
| `ReserveVaultLossFullExitTest.t.sol`                | Full exit in a loss with one `withdraw`: numbers of the table, event, other holders cover the shortfall, other member vault untouched                                                                                                             |
| `ReserveVaultLossPartialExitTest.t.sol`             | 40 + 60 without dust, the rounding after a partial exit and its repair at the next settlement, ten equal exits, a partial exit in a profit followed by a loss                                                                                     |
| `ReserveVaultProfitExitTest.t.sol`                  | Gain: shares above the principal are burned at the settlement, no USDC sent to C, exit in one or two steps, exits above the principal revert                                                                                                      |
| `ReserveVaultExitOrderTest.t.sol`                   | Order of leaving does not matter (loss, gain, deposit in the window), the liquidity rule with the 11 wei, a holder leaving through an instant-withdraw market                                                                                     |
| `ReserveVaultInsolvencyTest.t.sol`                  | Who-bears-what table, block of the three withdrawing selectors, deposit formula, thresholds `G = P` and `G = P - 1`, zero assets, finite cap, the arithmetic limit                                                                                |
| `ReserveVaultTwoReservesTest.t.sol`                 | Two reserve vaults: coverage at different entry prices, split and exit order when insolvent, rest passes to the other vault, burns before mints at the maximum supply                                                                             |
| `ReserveVaultStaleViewsTest.t.sol`                  | Views are stale between settlements and aligned by the next flow call; supply changes without `Deposit` and `Withdraw` events; preview shows the next state                                                                                       |
| `ReserveVaultSettlementConfigTest.t.sol`            | Redemption delay exemption, performance fee negative control, no update role needed, market 62 without C, refreshing inner hook, orphaned surplus                                                                                                 |
| `ReserveVaultNoSharesGuardTest.t.sol`               | `ReserveVaultSupplyFuseNoShares` at both sites; market ids 61 and 62 pinned                                                                                                                                                                       |
| `ReserveVaultOffGridEntryTest.t.sol`                | Enter at an off-grid share price leaves the position one wei below the principal and the next settlement tops it up; a flat full exit works                                                                                                       |
| `ReserveVaultLiquidityGuardTest.t.sol`              | Boundary `amount + 10` reverts and `amount + 11` passes; the final check fires when a hook moves A's asset or A pulls for released request shares                                                                                                 |
| `ReserveVaultMarketLimitExitTest.t.sol`             | Market 61 above its limit after a payout from C's idle balance: refused exits, exits that pass, the atomist's options, the total block                                                                                                            |
| `ReserveVaultInvariantFuzzTest.t.sol`               | Random sequences of deposits, enters, exits, losses and gains: C never takes out more than it put in, the ledger equals deposited minus withdrawn, C's assets equal idle plus principal, the payout of a holder does not depend on the exit order |
| `ReserveVaultSettlementGasTest.t.sol`               | Hook overhead and exit cost for one, two and three reserve vaults, pinned by ceilings                                                                                                                                                             |
| `ReserveVaultLibsTest.t.sol`                        | Principal slot formula, ledger never below zero, USD conversion bounds and exactness domain                                                                                                                                                       |
| `fork/ReserveVaultSettlementHyperEvmForkTest.t.sol` | HyperEVM fork on a live member vault, reserve vault and hook: wrapper through the live setter, first settlement against the model, old fuse with the wrapper, fuse swap, exits, gas                                                               |

## Out of scope

- Porting the settlement to the next hook system (a separate ticket); a member vault on that system does not pass the
  `enter` gate until then.
- A sync action that realigns the views between settlements.
- A write-off path for principal that a member vault cannot repay.
- An instant withdraw of C that triggers an exit from a member vault.
- Non-zero fees and withdraw-request queues on member vaults.
- Hooks that read their own substrates as inner hooks.
- Guards in the fuses for configuration (fees, hooks, graph edges, grants): they are documented here instead.
- Changes to `PlasmaVault` and its libraries; configuration of live vaults, deployment scripts and registry entries.
- Integration tests for assets other than a 6-decimal asset.

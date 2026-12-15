# Vendored: hyper-evm-lib offline HyperCore simulator

- **Source**: https://github.com/hyperliquid-dev/hyper-evm-lib
- **Commit**: `4eb7ab044d0a368e0c01ec5b38d5ea48a3e3b427` (2026-06-24)
- **License**: MIT (Copyright (c) 2025 Obsidian Audits) — see `LICENSE-hyper-evm-lib`

Vendored so `test/fuses/hypercore/HyperCoreFlowSimulationTest.t.sol` can exercise the HyperCore
fuses end-to-end against an offline, in-process HyperCore precompile/CoreWriter simulator instead
of a live RPC fork.

## Files copied (path in this dir ← upstream path)

- `CoreSimulatorLib.sol` ← `test/simulation/CoreSimulatorLib.sol`
- `HyperCore.sol` ← `test/simulation/HyperCore.sol` (**modified**)
- `PrecompileSim.sol` ← `test/simulation/PrecompileSim.sol` (**modified**, see below)
- `CoreWriterSim.sol` ← `test/simulation/CoreWriterSim.sol` (**modified**, see below)
- `hyper-core/CoreExecution.sol` ← `test/simulation/hyper-core/CoreExecution.sol` (**modified**)
- `hyper-core/CoreView.sol` ← `test/simulation/hyper-core/CoreView.sol` (**modified**)
- `hyper-core/CoreState.sol` ← `test/simulation/hyper-core/CoreState.sol` (**modified**)
- `src/PrecompileLib.sol` ← `src/PrecompileLib.sol`
- `src/CoreWriterLib.sol` ← `src/CoreWriterLib.sol`
- `src/common/HLConstants.sol` ← `src/common/HLConstants.sol`
- `src/common/HLConversions.sol` ← `src/common/HLConversions.sol`
- `src/registry/TokenRegistry.sol` ← `src/registry/TokenRegistry.sol`
- `src/interfaces/ITokenRegistry.sol` ← `src/interfaces/ITokenRegistry.sol`
- `src/interfaces/ICoreWriter.sol` ← `src/interfaces/ICoreWriter.sol`
- `src/interfaces/ICoreDepositWallet.sol` ← `src/interfaces/ICoreDepositWallet.sol`
- `utils/RealL1Read.sol` ← `test/utils/RealL1Read.sol` (**modified**; kept for compilation only — its RPC-backed
  functions are fork-only and are not exercised by the offline flow test; see below)

Not vendored: `test/utils/L1Read.sol`, `test/utils/PrecompileSimulator.sol`,
`test/utils/HypeTradingContract.sol`, `src/examples/*`, `src/registry/README.md`, and the upstream
`test/unit-tests/*`, `test/BaseSimulatorTest.sol`, `test/PrecompileLibTests.t.sol` — none are
needed by the offline path this repo's fuses exercise.

## Local modifications (not upstream)

1. **Import path rewrites only** — all `"../../src/..."` / `"../../../src/..."` / `"../../utils/..."`
   relative imports were rewritten to match this directory's flatter layout
   (`simulation/`, `simulation/hyper-core/`, `simulation/src/**`, `simulation/utils/`). No logic
   changed.

2. **`PrecompileSim.sol` — offline L1 block number precompile (0x809).** Upstream falls through to
   `_makeRpcCall` (a live `vm.rpc` call) for the L1 block number precompile, because at this
   snapshot offline mode has no local handler for it. `HyperCorePendingLib.sol`'s TIMING
   settlement mode (`contracts/fuses/hypercore/lib/HyperCorePendingLib.sol:85,88,121,170`) reads this
   precompile via `HyperCoreLib.l1BlockNumber()` to gate settlement on "strictly after the L1 block
   the action was enqueued in" — this must resolve without an RPC for the offline test to run.
   Added a local branch returning `abi.encode(uint64(block.number))`, since
   `CoreSimulatorLib.nextBlock()` already does `vm.roll(block.number + 1)` on every simulated block,
   giving the same "strictly increasing per block" semantics a real L1 block number would.

3. **`PrecompileSim.sol` — removed the empty `receive()`.** Upstream declares
   `receive() external payable {}` alongside `fallback(bytes calldata)`. Every call into this contract
   is a `staticcall` (value is always 0; see `HyperCoreLib._staticRead`), but Solidity's call dispatch
   routes an EMPTY-calldata call to `receive()` when one is declared, regardless of value --
   and `HyperCoreLib.l1BlockNumber()` staticcalls 0x809 with empty calldata
   (`_staticRead(L1_BLOCK_NUMBER_PRECOMPILE, bytes(""))`). With `receive()` present that call never
   reached the `fallback` branch (including the local L1-block-number handler from modification 2
   above) and returned empty data, reverting with `HyperCorePrecompileFailed`. Removed the `receive()`
   since nothing ever sends value to these precompile addresses.

4. **`hyper-core/CoreExecution.sol` — activate-on-first-deposit now sets `_initializedAccounts` /
   `_initializedDexBalance[DEFAULT_PERP_DEX]`.** `executeTokenTransfer`'s first-deposit activation
   branch (for a quote token, e.g. USDC) sets `_accounts[from].activated = true` and
   `_initializedSpotBalance[from][token] = true` directly, without going through
   `_initializeAccount(from, true)`. That left `_initializedAccounts[from]` and
   `_initializedDexBalance[from][HLConstants.DEFAULT_PERP_DEX]` false even though the account was
   already funded and activated. The vault's *next* touch of the default perp dex -- either
   `executePerpLimitOrder`'s `initAccountWithPerp` modifier (which calls `_initializeAccount(from)`,
   force=false) or its own `_initializeDex(sender, dex)` call -- would then see "not yet initialized"
   and unconditionally overwrite `perpBalance[DEFAULT_PERP_DEX]` from a freshly computed
   `withdrawable()` (backed by an unrefreshed, still-zero `marginSummary`), silently discarding any
   margin already moved in by a prior `executeUsdClassTransfer`. Symptom in this test: the IOC short
   was dropped with `HyperCore.executeRawAction` reverting "insufficient perp balance for fee" (visible
   once `CoreSimulatorLib.setRevertOnFailure(true)` is set in the test; `CoreWriterSim` otherwise drops
   a reverted queued action silently). Fixed by setting both flags in that activation branch, matching
   what `_initializeAccount(force=true)` does.

5. **`Heap.Uint256Heap` — local minimal replacement (`oz-ext/Heap.sol`).** `CoreWriterSim.sol`,
   `hyper-core/CoreState.sol` and `hyper-core/CoreExecution.sol` import
   `@openzeppelin/contracts/utils/structs/Heap.sol`, added in OpenZeppelin Contracts v5.1. This
   repo pins `@openzeppelin/contracts@5.0.2` (`node_modules/@openzeppelin/contracts`), which does
   not have that file, and per repo convention `foundry.toml` remappings were not touched. Only
   `CoreWriterSim.sol` actually calls heap methods (`insert`, `length`, `peek`, `pop`, used to order
   queued CoreWriter actions); `CoreState.sol`/`CoreExecution.sol` declare
   `using Heap for Heap.Uint256Heap;` but never instantiate a heap variable. Added
   `oz-ext/Heap.sol`, a ~50-line local library implementing just that subset as a plain
   array-backed binary min-heap, and repointed the three imports at it instead of vendoring the
   rest of the OZ 5.1 dependency graph (`Comparators`, `Panic`, `Arrays`, `SlotDerivation`, ...).
   Behavior (a min-heap ordered by the queued action's `uint256` key) is equivalent for this
   subset.

6. **`hyper-core/CoreExecution.sol` / `hyper-core/CoreView.sol` / `CoreSimulatorLib.sol` — oracle price control
   (IL-8534).** Added `setOraclePx(perp, px)` (and the `CoreSimulatorLib.setOraclePx` wrapper) so tests can pin the
   Core oracle price independently of the mark price. Offline, an oracle price that was never pinned reads as the
   current mark price (upstream returned 0), so tests that only move the mark keep a zero mark/oracle deviation
   for the valuation band `HyperCoreValuationLib` enforces.

7. **`hyper-core/CoreExecution.sol` — reduce-only perp orders (IL-9778).** `executePerpLimitOrder` now reads
   `LimitOrderAction.reduceOnly` (upstream ignores it), following a live check on HyperCore mainnet on 2026-12-03
   (test vault on HyperEVM; no RPC URLs or keys recorded here). Measured: a reduce-only order with no position is
   rejected (no fill) for both buy and sell; a reduce-only order on the position's own side is rejected; a
   reduce-only order on the opposite side larger than the position fills only the position size (0.40 buy against a
   0.20 short filled 0.20, position to 0, never flipped); a non-reduce-only order is unchanged; the spot USDC
   balance is unchanged by a perp fill. The simulator mirrors this by returning without a fill or trimming `sz` to
   `|position|`. Pinned by `test/fuses/hypercore/HyperCoreSimulatorReduceOnlyTest.t.sol`.

8. **`hyper-core/CoreExecution.sol` — unmatched IOC spot orders are dropped (IL-9771).** `executeSpotLimitOrder`
   no longer pushes a non-executable order with `encodedTif == 3` (IOC) into `_pendingOrders`; GTC and ALO still rest
   and fill later when the spot price crosses the limit. Source: the HyperCore IOC definition;
   for spot this is **confirmed on HyperEVM mainnet on 2026-12-07** (IL-9771 live check, market 55). The perp path is
   unchanged. Pinned by `test/fuses/hypercore/HyperCoreSimulatorSpotOrderTest.t.sol`.

9. **`hyper-core/CoreExecution.sol` — spot buy fee is taken in the received base token (IL-9771).** `_executeSpotBuy`
   debits the quote token (USDC) without a fee and reduces the credited base token by `spotMakerFee` (upstream added the
   fee to the USDC debit). `_executeSpotSell` is unchanged (fee in USDC). Source: the fee currency measured in IL-8416
   (HyperCore fees are charged in the received asset), **confirmed on HyperEVM mainnet on 2026-12-07** (IL-9771 live
   check). The simulator still executes at the spot price without book depth. Pinned by
   `HyperCoreSimulatorSpotOrderTest`.

10. **`HyperCore.sol` / `hyper-core/CoreState.sol` / `hyper-core/CoreExecution.sol` / `hyper-core/CoreView.sol` — account
    mode and CoreWriter action 16 (IL-9862).** Upstream ignores action 16 (`SET_ABSTRACTION_ACTION`). The simulator now
    keeps a mode per address (`0` never set = `default`, `1` disabled, `2` unifiedAccount, `3` portfolioMargin),
    `executeRawAction` decodes `(address user, uint8 mode)`, and `CoreExecution.executeSetAbstraction` applies it only
    when `user` is the sender and the value is 1, 2 or 3 (other values and another account are ignored; sub-accounts
    are not modelled). The "only the sender's own account" rule is assumed from the documentation: no mainnet run
    sent action 16 for another account. `CoreView.readAccountMode(address)` is a plain view for tests, not a precompile.
    - **Measured on HyperEVM mainnet on 2026-12-08** (live check with raw action 16, no fuse): the action is accepted
      from an EOA and from a contract account; the mode reads back about 1.3 to 1.8 s after the EVM block; a mode
      change has no fee and no ledger entry; switching `default` to `unifiedAccount` moved the account's perp USDC
      onto spot (precompile `0x801` reads it), the total value did not change; switching back to `disabled` did NOT
      move it back. The simulator mirrors this: moving to mode 2 or 3 from mode 0 or 1 moves the whole default-dex perp
      balance to spot (6 to 8 decimals), margin backing open positions included; moving to mode 1 moves nothing.
      Measured only with no open position, so the open-position case is modelled, not measured; a
      contract account in `default` going to `disabled` kept all fields unchanged (its perp balance was 0).
    - **Modelled from the Hyperliquid documentation, not measured:** mode 3 (portfolioMargin) behaves like mode 2; the
      application delay of the action is the existing CoreWriter queue (next block), not the measured 0.5 to 0.7 s.
    Pinned by `test/fuses/hypercore/HyperCoreSimulatorAccountModeTest.t.sol`.

11. **`hyper-core/CoreExecution.sol` — shared-balance branch for realized perp results (IL-9862).** The four places
    that book a realized result when a perp position is closed or reduced now go through one helper,
    `_bookRealizedPnl`. In the default and disabled modes it does what upstream did (profit and loss on the perp
    balance). In modes 2 and 3 a **positive** result is credited to spot USDC (6 to 8 decimals) and the perp balance
    gets nothing; a loss and every fee stay on the perp balance as before. The switch to mode 2 or 3 empties that balance, so a
    test must restore a perp balance by hand before trading in those modes (a loss would otherwise underflow and a
    fee check would fail); with `revertOnFailure` false a failing order is then dropped silently. **This branch is a model from the
    documentation ("Account abstraction modes": in unified mode balances are reported on spot), not a measurement
    under trading.** What the live check recorded is only the reporting side: in `unifiedAccount` the perp dex 0 read
    0 and the whole USDC balance read on spot. The branch is used only by the test that shows the harm of a unified
    account (profit from a close landing on spot USDC); the modes 0 and 1 path is unchanged and the existing
    simulator suites run without edits. Pinned by `HyperCoreSimulatorAccountModeTest`.

12. **`utils/RealL1Read.sol` — no import of `HyperCore.sol` (IL-9914).** Upstream imports `HyperCore.sol` only to type
   the file-level constant `hyperCore` (address `0x9999...9999`), whose single use is `hyperCore.useRealL1Read()`. That
   import closed an import cycle with inheritance (`HyperCore` is `CoreExecution` is `CoreView` is `CoreState`, and
   `CoreState` imports `RealL1Read`), which makes forge 1.10 fall back from its parallel compile to one whole-input
   compile. The constant is now typed through the one-function interface `utils/IHyperCoreSimulatorFlags.sol`
   (`useRealL1Read()`, same selector as the public getter in `CoreState.sol`). No logic change.

13. **`hyper-core/CoreExecution.sol` — HYPE bridge delivery budget and fees (HYPE bridge ticket).**
    - **Delivery gas.** `executeSpotSend` to the HYPE system address delivers native HYPE with
      `call{value, gas: 6700}`. A call with value adds a 2 300 gas stipend, so the receiver gets 9 000 gas in total
      (upstream gave 30 000 + 2 300 = 32 300). Source: on mainnet the delivery is a system transaction from
      `0x2222…2222` with gas limit 30 000 and gas price 0, measured on 2026-12-09; the 9 000 total is the design budget
      (30 000 minus the 21 000 base cost), not a measured receiver limit.
    - **Fees, measured on HyperEVM mainnet on 2026-12-09 from EOA accounts.** HYPE Core to Core transfer: fee 0. HYPE
      Core to EVM delivery: fee 0 in every token, delivered amount exactly `wei x 1e10`, delivered in the next EVM
      block. Activating a new Core account costs 1 USDC charged to the sender in USDC (unchanged, `_chargeUSDCFee`).
      The EVM to Core credit is floor(value / 1e10) (dust below 1e10 wei is not credited).
    - **Test-only fee setter.** `setHypeBridgeOutFee(feeWei)` sets a sender-side fee for a HYPE bridge-out, charged in
      HYPE on top of the amount; default 0 (the measured value). A send whose amount plus fee exceeds the balance is
      dropped like any insufficient-balance action. It exists so tests can cover a fee below, equal to and above a
      transfer amount; no such fee was observed for HYPE.
    - **Not measured, assumptions.** The activation fee when the first credit of a new account comes from HyperEVM; who
      pays the activation fee when the sender holds no USDC (the simulator reverts "insufficient USDC balance for fee");
      the simulator executes a delivery in the same block as the action and does not model the one-block delay or a
      delivery that never arrives; a rejected action is dropped silently by the queue as before. Pinned by
      `test/fuses/hypercore/HyperCoreSimulatorHypeBridgeTest.t.sol`.

## Known gaps / not exercised offline

- `utils/RealL1Read.sol` is fork/RPC-only. It is imported by `CoreState.sol` (`registerTokenInfo(uint64)`
  single-arg override, `RealL1Read.accountMarginSummary` in account (re)loading) and by
  `CoreExecution.sol`/`CoreView.sol`, but those RPC-backed paths only fire for **unregistered**
  tokens/accounts. `CoreSimulatorLib.init()` in offline mode (`isForkActive() == false`) seeds
  USDC (0), HYPE (150) and USDT0 (268) directly via `registerTokenInfo(index, TokenInfo)`
  (2-arg), so `registerTokenInfo(uint64)` (1-arg, which calls `RealL1Read.tokenInfo`) short-circuits
  and returns early for those tokens without ever calling out. The offline flow test only touches
  USDC (0) and one perp, so `RealL1Read`'s RPC path is never invoked; it is vendored solely to
  satisfy the compiler.
- `CoreSimulatorLib._deployTokenRegistryAndCoreTokens()` seeds USDC (token 0) with
  `evmContract: address(0)` (no linked EVM ERC20) by default, since upstream expects
  `TokenRegistry`/on-chain metadata to supply the real HyperEVM USDC address on a fork. The
  offline flow test re-registers token 0 via `HyperCore.registerTokenInfo(0, TokenInfo)` after
  `CoreSimulatorLib.init()`, pointing `evmContract` at a local `SimCoreDepositWallet` shim (see
  "Local additions" below) wrapping the vault's own underlying test USDC ERC20, matching
  `HyperCoreDepositFuse`'s CoreDepositWallet routing for token 0 (the fuse calls `depositFor` on
  `tokenInfo(0).evmContract` directly; it no longer transfers USDC to the token's system address,
  so the old `Transfer`-log-scan detection in `CoreSimulatorLib.nextBlock()` does not fire for
  token 0 and is bypassed entirely by the shim crediting Core spot directly).

## Local additions (not vendored, not upstream)

- **`SimCoreDepositWallet.sol`** — a local test double for Hyperliquid/Circle's real
  `CoreDepositWallet` (the contract `tokenInfo(0).evmContract` points at on networks where USDC is
  CCTP-native), added because the vendored simulator has no built-in model of it. Implements
  `token()`/`paused()`/`deposit()`/`depositFor()` per `contracts/fuses/hypercore/ICoreDepositWallet.sol`
  and `HyperCoreFlowSimulationTest.setUp()` registers it as `tokenInfo(0).evmContract`.
  - **Deposit (EVM → Core) leg**: `depositFor(recipient, amount, destinationDex)` pulls `amount` of
    the real underlying USDC via `transferFrom(msg.sender, address(this), amount)` (mirroring the
    real wallet), then calls `HyperCore.executeTokenTransfer(address(0), tokenIndex, recipient,
    amount)` directly — the exact same entrypoint `CoreSimulatorLib.nextBlock()`'s Transfer-log scan
    uses for the generic (non-wallet) token path — so activation-fee handling and wei-decimal
    conversion for the wallet path stay bit-for-bit identical to every other granted token's deposit.
  - **Withdrawal (Core → EVM) leg, unforeseen interaction found while wiring this in**: the vendored
    `hyper-core/CoreExecution.sol`'s `executeSpotSend` (used by `HyperCoreSendFuse`'s Core→EVM
    `sendAsset` step, exercised by this flow test's final phase) treats `tokenInfo(token).evmContract`
    as a plain ERC20 for the *return* leg: `deal(evmContract, systemAddress,
    IERC20(evmContract).balanceOf(systemAddress) + transferAmount)` then
    `IERC20(evmContract).safeTransfer(sender, transferAmount)` (lines ~423-431). Once
    `tokenInfo(0).evmContract` became this wallet instead of the real USDC contract, that call
    reverted with `unrecognized function selector 0x70a08231` (`balanceOf`) against the wallet.
    Rather than modify the vendored `CoreExecution.sol` (production-adjacent, shared code) to special
    -case token 0, `SimCoreDepositWallet` itself now also exposes a minimal, self-contained
    `balanceOf(address)`/`transfer(address,uint256)` pair backed by its own storage mapping
    (`_withdrawBalances`, unrelated to the real USDC it holds from deposits): `deal()` locates and
    writes that mapping's slot as usual, and `transfer()` then mints the equivalent amount of real
    `token()` USDC to the recipient via the mock USDC's open `mint(address,uint256)` (see
    `test/fuses/hypercore/HyperCoreTestHelper.sol`'s `HyperCoreMockUsdc`), so the vault still ends up
    with real, spendable USDC after the round trip. This is purely a simulator-side shim; it has no
    bearing on `HyperCoreDepositFuse`/`HyperCoreSendFuse`, which never call `balanceOf`/`transfer` on
    the CoreDepositWallet — only `token()`, `paused()`, `deposit()`, `depositFor()` per
    `ICoreDepositWallet.sol`.

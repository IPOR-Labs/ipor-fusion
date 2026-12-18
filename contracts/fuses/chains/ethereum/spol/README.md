# sPOL Unstake Fuses

Integration with Polygon [sPOL](https://github.com/0xPolygon/sPOL-contracts) for unstaking sPOL back into POL on Ethereum mainnet in an IPOR Fusion PlasmaVault. The vault keeps valuing the POL while it waits out the unstaking cooldown.

## Overview

**POL** is Polygon's native token. **sPOL** is Polygon's liquid staking token for POL: holders earn staking rewards, and sPOL's value in POL grows over time. Both tokens are managed by the **sPOLController**, which mints and burns sPOL.

Turning sPOL back into POL is not instant. It takes two steps on the controller:

1. **`sellSPOL(amount)`** burns the sPOL and queues the matching amount of POL. The amount is fixed at that moment's exchange rate (`convertSPOLtoPOL`).
2. **`withdrawPOL()`** pays out the queued POL once the Polygon StakeManager's withdrawal delay has passed (80 checkpoints, about 3 days). Claims are FIFO and stop at the first request that hasn't matured yet.

A vault holding sPOL needs to start an unstake, keep counting the pending POL in `totalAssets` during the cooldown, and claim it once it matures. These fuses cover all three.

### Architecture

```text
┌─────────────────┐     ┌──────────────────────┐     ┌──────────────────────┐     ┌───────────────────────┐
│   PlasmaVault   │────>│  SPOLUnstakeFuse     │────>│ SPOLUnstakeExecutor  │────>│    sPOLController     │
│  (delegatecall) │     │ (validation, routing)│     │ (one per vault,      │     │ 0xEaadA411F260...     │
└─────────────────┘     └──────────────────────┘     │  owns the queue)     │     └───────────────────────┘
                                                     └──────────────────────┘        sellSPOL   (sPOL -> queued POL)
                                                                │                    withdrawPOL (matured POL -> executor)
                                                                v
                                                     POL forwarded to the vault
```

## Why the Unstake Goes Through an Executor

The executor exists because of how the sPOLController handles unstake requests:

- **The queue always belongs to `msg.sender`.** `sellSPOL` burns the caller's sPOL and records the queued POL under the caller's address. There is no variant that takes a recipient or an `onBehalf` address.
- **The permit variant needs a signature.** `sellSPOLPermit` can queue for another address, but it needs an ECDSA permit signed by that address. sPOL is a standard OpenZeppelin `ERC20PermitUpgradeable` without ERC-1271 support, so a contract such as a PlasmaVault cannot sign one.
- **Anyone can claim for anyone.** `withdrawPOL(address user)` is permissionless and always pays `user`. Whoever owns a queue cannot control when its matured POL is paid out.

Taken together, whoever calls `sellSPOL` owns the queue, and anyone can pay that queue out at any time. If the vault called the controller itself, a third party could push matured POL into the vault's wallet outside `execute()`. PlasmaVault market balances are snapshots refreshed during execution, so until the next refresh that POL would be counted twice: once by `ERC20_VAULT_BALANCE` in the vault's wallet and once by this market as still pending. That would overstate `totalAssets` and the share price.

The only thing the vault controls is who calls `sellSPOL`. So the vault never calls the controller directly. A dedicated per-vault `SPOLUnstakeExecutor` does, and owns the queue. `SPOLBalanceFuse` counts both the executor's queue and any POL sitting on the executor. Queue amounts are in POL, so a third party claiming for the executor only moves value from the queue to the executor's balance, and `totalAssets` stays the same. POL reaches the vault's wallet only inside `execute()`, through `exit` or `sweep`, where the dependency graph refreshes both markets together.

## Balance & Accounting Dependency

**This is critical for correct vault accounting.**

`enter` moves sPOL out of the vault's wallet and into the unstake queue. `exit` and `sweep` move POL from the executor into the vault's wallet. Each action changes two markets at once: this one and `ERC20_VAULT_BALANCE`. Both must be refreshed in the same execution.

### Required Configuration

```text
┌─────────────────────────────────────────────────────────────┐
│                         PlasmaVault                         │
│                                                             │
│  Market SPOL_UNSTAKE (424_243):                             │
│    ├── Fuse:        SPOLUnstakeFuse                         │
│    ├── BalanceFuse: SPOLBalanceFuse                         │
│    └── Substrate:   sPOLController (exactly one)            │
│                                                             │
│  Market ERC20_VAULT_BALANCE (7):                            │
│    └── Substrates:  sPOL, POL                               │
│                                                             │
│  Dependency Graph: SPOL_UNSTAKE ──depends on──> ERC20 (7)   │
│                                                             │
│  PriceOracleMiddleware: POL and sPOL price sources          │
└─────────────────────────────────────────────────────────────┘
```

- **`SPOL_UNSTAKE`**: `SPOLBalanceFuse` values the executor's open unstake requests plus the POL held by the executor. Grant the sPOLController as the market's only substrate. The balance fuse reverts if more than one is granted.
- **`ERC20_VAULT_BALANCE`**: grant sPOL (held before unstaking) and POL (received after claiming) so the vault's wallet balances are counted.
- **Dependency graph**: `SPOL_UNSTAKE` must depend on `ERC20_VAULT_BALANCE`, so every enter, exit and sweep refreshes both markets.
- **Price oracle**: POL is needed for `SPOLBalanceFuse`, and sPOL for the wallet balance.

## Contracts

| Contract                                        | Description                                                                        |
| ----------------------------------------------- | ---------------------------------------------------------------------------------- |
| `SPOLUnstakeFuse.sol`                           | Main fuse with `enter`, `exit` and `sweep` (executed via delegatecall)             |
| `SPOLUnstakeExecutor.sol`                       | Per-vault contract that calls the controller and owns the vault's unstake queue    |
| `SPOLBalanceFuse.sol`                           | Balance fuse valuing the executor's pending POL plus the POL it holds, in USD      |
| `lib/SPOLUnstakeExecutorStorageLib.sol`         | ERC-7201 storage for the vault's executor address (`io.ipor.spolUnstake.Executor`) |
| `ext/ISPOLController.sol`                       | Minimal interface for the sPOLController                                           |
| `contracts/readers/ReadSPOLUnstakeExecutor.sol` | Returns a vault's executor address through `UniversalReader`, for keepers          |

## Key Features

- **Per-vault executor**: deployed by the fuse on the vault's first `enter`. Its address is written once to vault-local ERC-7201 storage and never changes. Only its vault can call it (`onlyPlasmaVault`), and it only ever pays the vault.
- **Accounting unaffected by third-party claims**: a permissionless `withdrawPOL(executor)` doesn't change this market's balance or `totalAssets`.
- **Rate guard**: `minPolAmountOut` on `enter` reverts if the current exchange rate would queue less POL than expected.
- **Claims measured, not assumed**: `exit` forwards the balance change from the claim, not the queued amount. If validator slashing pays out less than was queued, the vault receives and reports the actual amount.
- **Clear failures**: when nothing can be claimed, the controller's `NoOpenNonces` / `NoNoncesReady` errors are passed through unchanged.
- **Sweep**: moves POL claimed by a third party, donated tokens or any stranded token from the executor into the vault.
- **Transient storage**: alternative `enterTransient` / `exitTransient` entry points for composability.

## Data Structures

### Enter Data

```solidity
struct SPOLUnstakeFuseEnterData {
    address controller;       // sPOLController, must be granted as a substrate of MARKET_ID
    uint256 spolAmount;       // sPOL to unstake (18 decimals), capped at the vault's sPOL balance
    uint256 minPolAmountOut;  // Min POL to be queued (18 decimals), reverts if the current rate gives less
    uint256 timestamp;        // Echoed in the event for off-chain correlation, 0 = block.timestamp
}
```

### Exit Data

```solidity
struct SPOLUnstakeFuseExitData {
    address controller;       // sPOLController, must be granted as a substrate of MARKET_ID
    uint256 timestamp;        // Echoed in the event for off-chain correlation, 0 = block.timestamp
}
```

### Sweep Data

```solidity
struct SPOLUnstakeFuseSweepData {
    address token;            // Token to move from the executor to the vault (POL, sPOL or any other token)
    uint256 timestamp;        // Echoed in the event for off-chain correlation, 0 = block.timestamp
}
```

## Execution Flow

### Enter (sPOL -> queued POL)

```text
1. Alpha calls PlasmaVault.execute() with SPOLUnstakeFuseEnterData
2. PlasmaVault delegatecalls SPOLUnstakeFuse.enter()
3. Fuse returns 0 if spolAmount is 0
4. Fuse checks the controller is a granted substrate (reverts if not)
5. Fuse caps the amount to the vault's sPOL balance (returns 0 if nothing to unstake)
6. Fuse computes polAmount = convertSPOLtoPOL(amount), checks polAmount >= minPolAmountOut (reverts if not)
7. On the vault's first enter, fuse deploys the executor and emits SPOLUnstakeFuseExecutorCreated
8. Fuse transfers the sPOL to the executor and calls executor.unstake(controller, amount)
9. Executor calls sellSPOL(amount): sPOL is burned and the POL is queued under the executor
10. Fuse emits SPOLUnstakeFuseEnter
```

`sellSPOL` cannot partially fill: it reverts if the validators can't cover the amount, so no sPOL is left on the executor.

### Exit (claim matured POL)

```text
1. Alpha calls PlasmaVault.execute() with SPOLUnstakeFuseExitData
2. PlasmaVault delegatecalls SPOLUnstakeFuse.exit()
3. Fuse checks the controller is a granted substrate and the executor exists (reverts if not)
4. Executor calls withdrawPOL() and measures how much POL it received
5. Executor forwards exactly that amount to the vault (POL already resting on it is left for sweep)
6. Fuse emits SPOLUnstakeFuseExit with the amount actually delivered
```

Call `exit` only when a claim is known to be withdrawable. Use the controller's `getUserOpenNonces(executor)` to check.

### Sweep (move executor-held tokens to the vault)

```text
1. Alpha calls PlasmaVault.execute() with SPOLUnstakeFuseSweepData
2. PlasmaVault delegatecalls SPOLUnstakeFuse.sweep()
3. Fuse checks the executor exists (reverts if not)
4. Executor transfers its full balance of the token to the vault (0 is fine, no revert)
5. Fuse emits SPOLUnstakeFuseSweep
```

### Keeper Flow

Keepers can use the permissionless `withdrawPOL(executor)` to claim matured POL without a vault transaction:

```text
1. Resolve the executor: ReadSPOLUnstakeExecutor.getSPOLUnstakeExecutorAddress(vault)
2. Check for matured requests: sPOLController.getUserOpenNonces(executor)
3. Call sPOLController.withdrawPOL(executor): POL lands on the executor, totalAssets is unchanged
4. Alpha runs sweep(POL) in a later execute() to move it into the vault
```

### Instant Withdraw

Not supported. Unstaked POL is only available after the cooldown, so this fuse cannot serve instant withdrawals and must not be added to the instant withdrawal list.

## Events

| Event                                                                                                                 | Description                                           |
| --------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------- |
| `SPOLUnstakeFuseEnter(address version, address controller, uint256 spolAmount, uint256 polAmount, uint256 timestamp)` | Emitted on enter; `polAmount` is the queued POL       |
| `SPOLUnstakeFuseExit(address version, address controller, uint256 polAmount, uint256 timestamp)`                      | Emitted on exit; `polAmount` is the POL delivered     |
| `SPOLUnstakeFuseSweep(address version, address token, uint256 amount, uint256 timestamp)`                             | Emitted on sweep                                      |
| `SPOLUnstakeFuseExecutorCreated(address version, address executor)`                                                   | Emitted once per vault, when its executor is deployed |

## Errors

| Error                                                                           | Raised by             | Description                                               |
| ------------------------------------------------------------------------------- | --------------------- | --------------------------------------------------------- |
| `SPOLUnstakeFuseUnsupportedController(address controller)`                      | `SPOLUnstakeFuse`     | Controller is not granted as a substrate of the market    |
| `SPOLUnstakeFuseInsufficientPolOut(uint256 polAmount, uint256 minPolAmountOut)` | `SPOLUnstakeFuse`     | Queued POL would be below `minPolAmountOut`               |
| `SPOLUnstakeFuseExecutorNotDeployed()`                                          | `SPOLUnstakeFuse`     | `exit` or `sweep` called before the vault's first `enter` |
| `SPOLUnstakeExecutorUnauthorizedCaller()`                                       | `SPOLUnstakeExecutor` | Caller is not the executor's vault                        |
| `SPOLUnstakeExecutorInvalidPlasmaVaultAddress()`                                | `SPOLUnstakeExecutor` | Executor constructed with a zero vault address            |
| `SPOLBalanceFuseInvalidMarketId()`                                              | `SPOLBalanceFuse`     | Balance fuse constructed with market id 0                 |
| `SPOLBalanceFuseMultipleSubstratesNotSupported()`                               | `SPOLBalanceFuse`     | More than one controller granted on the market            |
| `SPOLBalanceFusePriceOracleNotSet()`                                            | `SPOLBalanceFuse`     | The vault has no `PriceOracleMiddleware`                  |
| `SPOLBalanceFusePolPriceIsZero(address polToken)`                               | `SPOLBalanceFuse`     | The oracle returned a zero POL price                      |
| `NoOpenNonces(address user)` (`0x210f50a4`)                                     | sPOLController        | `exit` with an empty queue                                |
| `NoNoncesReady(address user)` (`0x29b22615`)                                    | sPOLController        | `exit` while no request has matured yet                   |

## Market ID

These fuses operate on market `SPOL_UNSTAKE = 424_243` (defined in `IporFusionMarkets.sol`). The id is out of sequence because the mainnet fuses were deployed with it as an immutable.

## Constants

| Constant            | Value                                        | Description                                        |
| ------------------- | -------------------------------------------- | -------------------------------------------------- |
| `SPOL_UNSTAKE`      | `424243`                                     | Market ID in `IporFusionMarkets`                   |
| `sPOLController`    | `0xEaadA411F2600570796c341552b9869DA708a28B` | sPOL controller, the market's substrate (Ethereum) |
| `sPOL`              | `0x3B790d651e950497c7723D47B24E6f61534f7969` | sPOL token (Ethereum)                              |
| `POL`               | `0x455e53CBB86018Ac2B8092FdCd39d8444aFFC3F6` | POL token (Ethereum)                               |
| `StakeManagerProxy` | `0x5e3Ef299fDDf15eAa0432E6e66473ace8c13D908` | Polygon StakeManager, sets the withdrawal delay    |

## Mainnet Deployments

| Contract                  | Address                                      |
| ------------------------- | -------------------------------------------- |
| `SPOLUnstakeFuse`         | `0x1faffa606D0674728Cf20763b94F99A1156C61cc` |
| `SPOLBalanceFuse`         | `0x2170717E80999f8D2F8168282c419bB1D8Bc7faa` |
| `ReadSPOLUnstakeExecutor` | `0x830Fcaf08fA48D9270355Ddc836A4CCf20900916` |

## Security Considerations

1. **Stateless fuses**: `SPOLUnstakeFuse` and `SPOLBalanceFuse` have no storage of their own. The executor address lives in the vault's ERC-7201 slot.
2. **Locked-down executor**: only its vault can call it, it only ever pays the vault, and its address can't be changed after deployment.
3. **No double counting**: third-party claims land on the executor, where `SPOLBalanceFuse` already counts them. POL reaches the vault's wallet only inside `execute()`.
4. **Slashing risk**: the pending balance uses queued amounts. If a validator is slashed during the cooldown, the claim can pay out less. `exit` reports what was actually received.
5. **Exchange rate guard**: `minPolAmountOut` protects `enter` against an unfavorable sPOL/POL rate.
6. **SafeERC20**: all token transfers use OpenZeppelin SafeERC20.
7. **Single controller**: the balance fuse reverts if more than one controller is granted, so a misconfiguration fails loudly instead of being mispriced.

## Testing

All tests run against an Ethereum mainnet fork.

```bash
# Run all sPOL fuse tests
forge test --match-path "test/fuses/spol/*" -vv

# Run a specific test
forge test --match-test "testShouldKeepVaultBalanceInvariantUnderThirdPartyClaim" -vvv
```

Claims can't be fully tested on a fork: maturity depends on Polygon checkpoints, which `vm.warp` cannot advance. The tests check the real controller's error paths (`NoOpenNonces`, `NoNoncesReady`), and use a stub controller (`test/fuses/spol/mocks/StubSPOLController.sol`) to test successful claims, including `exitTransient`.

## References

- [sPOL contracts (0xPolygon/sPOL-contracts)](https://github.com/0xPolygon/sPOL-contracts)
- [IPOR Fusion Documentation](https://docs.ipor.io)

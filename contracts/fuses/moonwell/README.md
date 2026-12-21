# Moonwell Integration (also used for the Venus core pool on BNB Chain)

## Overview

The Moonwell fuse family lets an IPOR Fusion Plasma Vault supply and withdraw assets, enable and disable
supplied assets as collateral, borrow and repay, and value the net position for the vault NAV. It targets
**Compound V2 style** lending markets: one comptroller, one `mToken` per underlying asset, `mint` /
`redeemUnderlying` / `borrow` / `repayBorrow` on the token, and `enterMarkets` / `exitMarket` on the comptroller.

The same four fuses run on two venues, each deployed with its own constructor arguments and its own market id. The
code in this repository is the version of PR #83; the fuses already deployed on Moonwell Base are an
older build with a different ABI and different failure behaviour (see _Differences from the fuses already deployed on
Base_):

- **Moonwell on Base**, market id 21 (`IporFusionMarkets.MOONWELL`).
- **Venus core pool on BNB Chain**, market id 64 (`IporFusionMarkets.VENUS_CORE`). The same Moonwell code runs
  there, with no Venus-specific variant; only the market id and the comptroller differ. Contract, event and error names therefore keep
  the `Moonwell` prefix on BNB Chain (see _Venus core pool on BNB Chain_).

All fuses are stateless (immutables only), run via `delegatecall` from `PlasmaVault.execute` and act for the vault
itself: tokens are supplied from and withdrawn or borrowed to the vault address. The README states facts about
Moonwell on Base only as far as the code or the existing tests under `test/fuses/moonwell/` show; everything
measured against a live venue in this document is Venus on BNB Chain.

## Contracts

| Contract                                                                           | Constructor                                | Purpose                                                                                                                                                                                                                                        |
| ---------------------------------------------------------------------------------- | ------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `MoonwellSupplyFuse`                                                               | `(marketId, comptroller, minHealthFactor)` | `enter` = `mint` with a minimum mToken output, `exit` = `redeemUnderlying`; `instantWithdraw` path (`IFuseInstantWithdraw`)                                                                                                                    |
| `MoonwellBorrowFuse`                                                               | `(marketId, comptroller, minHealthFactor)` | `enter` = `borrow`, `exit` = `repayBorrow`; the vault approves the mToken for the repay and revokes the approval right after                                                                                                                   |
| `MoonwellEnableMarketFuse`                                                         | `(marketId, comptroller, minHealthFactor)` | `enter` = `enterMarkets`, `exit` = `exitMarket` per token; a refused token reverts the whole call; holds the comptroller                                                                                                                       |
| `MoonwellBalanceFuse`                                                              | `(marketId)`                               | NAV: `max(0, Σ deposit × price − Σ debt × price)` in USD (WAD), prices from the vault's `PriceOracleMiddleware`; runs the health factor check deferred to the end of `execute` and answers its marker, see _When the health factor is checked_ |
| `MoonwellPositionLib`                                                              |                                            | minimum health factor of the vault account (position read, before/after rule, deferred check, instant withdraw cap, constructor validation; IL-9860), see _Minimum health factor_                                                              |
| `MoonwellHelperLib`                                                                |                                            | `findMToken` (zero address when none matches) and `getMToken` (reverts with `MoonwellSupplyFuseUnsupportedAsset`): the first granted mToken whose `underlying()` equals `asset`                                                                |
| `ext/MErc20`, `ext/MComptroller`, `ext/MPriceOracle`, `ext/MultiRewardDistributor` |                                            | trimmed interfaces                                                                                                                                                                                                                             |
| `ext/IMoonwellHealthCheckBalanceFuse`                                              |                                            | marker `supportsHealthFactorCheckAfterExecute()` that the balance fuse answers with `true`                                                                                                                                                     |
| `MoonwellClaimFuse` (`contracts/rewards_fuses/moonwell/`)                          | `(marketId, comptroller)`                  | claims Moonwell rewards through the comptroller's `rewardDistributor()`; **Moonwell only**, not deployed for Venus                                                                                                                             |

Entry points:

| Fuse                       | `enter` / `exit` input                                                                                            | Transient variants                                                                                 |
| -------------------------- | ----------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- |
| `MoonwellSupplyFuse`       | `enter`: `(address asset, uint256 amount, uint256 minMTokenAmountOut)`; `exit`: `(address asset, uint256 amount)` | `enterTransient`: inputs `[asset, amount, minMTokenAmountOut]`; `exitTransient`: `[asset, amount]` |
| `MoonwellBorrowFuse`       | `(address asset, uint256 amount)`                                                                                 | `enterTransient` / `exitTransient`: inputs `[asset, amount]`                                       |
| `MoonwellEnableMarketFuse` | `(address[] mTokens)` (the field is named `mTokens`)                                                              | inputs `[length, mToken0, mToken1, ...]`                                                           |

- Substrates of the market are **mToken (vToken) addresses encoded as `bytes32`**. The fuses take the
  **underlying asset** as the action input and look up the granted mToken with `MoonwellHelperLib.getMToken`; the
  enable-market fuse takes the mToken addresses directly. A token that is not granted is rejected (supply,
  withdraw, borrow, repay, enable and disable; tests `testSupplyAndWithdrawRejectTokenOutsideSubstrates`,
  `testBorrowAndRepayRejectTokenOutsideSubstrates`, `testEnableAndDisableRejectVTokenOutsideSubstratesAndEmptyArray`).
- The supply fuse clamps: a supply above the vault balance supplies the balance, a withdrawal above the position
  withdraws the position (`MoonwellSupplyFuse.sol:145-146` and `:233-234`; tests `testSupplyAboveVaultBalanceIsClamped`,
  `testWithdrawAbovePositionIsClamped`). A non-zero error code from `mint` reverts
  (`MoonwellSupplyFuseMintFailed`); from the ALPHA `redeemUnderlying` it reverts
  (`MoonwellSupplyFuseRedeemFailed(code)`); from `borrow` and `repayBorrow` it reverts
  (`MoonwellBorrowFuseBorrowFailed`, `MoonwellBorrowFuseRepayFailed`); from `enterMarkets` and `exitMarket` it reverts with
  the vendor code (see _Behaviour of the current code_). On Moonwell Base the real vendor codes are measured: a `borrow`
  without entered collateral returns 3 (`MoonwellVendorCodesForkTest.testBorrowRefusedWithCodeRevertsWithBorrowFailed`);
  the `repayBorrow` and `enterMarkets` code paths use a mocked code (`testRepayBorrowMockedCodeRevertsWithRepayFailedAndLeavesNoAllowance`,
  `testEnterMarketMockedCodeRevertsWithEnterMarketFailed`). On Venus the `mint`, `redeemUnderlying` and `borrow` refusals
  that the tests produced are reverts with a text, not return codes (see _Venus refusals_), while `exitMarket` returns
  codes (12 and 14, measured). Venus still returns codes for interest-accrual failures and for `repayBorrow` (research
  read, no test), so the `...RepayFailed` path is not ruled out on Venus.
- **Instant withdraw** parameters: `[amount, asset]` (`params[0]` is overwritten by the vault with the amount still
  needed; `params[1]` is the underlying asset address and **must be the vault's base asset (`asset()`)**: the vault asks for the
  shortfall in base-asset units and measures progress by its base-asset balance, so any other token is redeemed by an
  amount sized in the wrong unit and serves no user; code only, `PlasmaVaultMarketsLib.sol:208`, `:224`, `:242-248`).
  See _Instant withdraw_ below.

## Behaviour of the current code

These rules describe the code in this repository. They apply to market 64 and to any new deployment, and not to the
fuses already deployed on Base (next section).

- **Supply with a minimum output.** `MoonwellSupplyFuseEnterData` is `{asset, amount, minMTokenAmountOut}` and the
  selector is `enter((address,uint256,uint256))` (`0x41b11ae7`; the two-field `enter((address,uint256))` is
  `0xd5ee7916`). The fuse measures the increase of the vault's mToken balance around the `mint`
  (`MoonwellSupplyFuse.sol:155`, `:166`) and reverts with
  `MoonwellSupplyFuseInsufficientMTokenAmount(mToken, mTokenAmountReceived, minMTokenAmountOut)` when it is below the
  minimum (`:167-169`). The minimum is **absolute, in mToken units**, and `0` means no minimum. It is checked against
  the amount that is really supplied, which is clamped to the vault balance, so a minimum computed for the requested
  amount can fail when the vault holds less. A supply of `0` or of a zero balance returns before the check. Tests:
  `MoonwellSupplyFuseMinOutForkTest` (Base) and `VenusSupplyMinOutForkTest` (Venus): `testEnterMinimumEqualToIncreasePasses`,
  `testEnterMinimumOneAboveIncreaseRevertsFromSameSnapshot`, `testClampedSupplyKeepsMinimumAbsolute`,
  `testZeroBalanceSupplyWithMinimumSkipsCheckAndEvent`, `testZeroAmountSupplyWithMinimumSkipsCheck`.
  **How to compute the minimum.** The check compares the vault's mToken increase (`:166-169`) with the minimum, and the
  vendor mints `floor(amount × 1e18 / exchangeRate)` mTokens, where `amount` is the amount really supplied
  (`min(amount, vault balance)`, `:145-146`) and the exchange rate is the vendor's 1e18-scaled underlying-per-mToken
  rate. Use `minMTokenAmountOut = floor(min(amount, vault balance) × 1e18 / exchangeRate) × (1 − tolerance)`. The
  exchange rate only grows with interest, and `mint` accrues interest before it prices the mint, so a rate read earlier
  (for example `exchangeRateStored`) is lower than the rate at execution and an exact quote from it is too high: the
  call then reverts with `MoonwellSupplyFuseInsufficientMTokenAmount` on a valid supply (it fails closed, nothing is
  lost). The tolerance covers the interest that accrues between the read and the execution; choose it for your delay.
  A minimum of `0` skips the protection.
- **`enterTransient` needs three inputs** (`MoonwellSupplyFuse.sol:342-345`). A chain that still sets two inputs reverts
  with `Panic(0x32)` (`testEnterTransientWithTwoInputsPanics`, both suites). A minimum is not optional there: set the
  third input to `0` for no minimum.
- **Allowance reset.** The fuse approves the mToken for the amount, mints and then sets the allowance to `0`
  (`MoonwellSupplyFuse.sol:157`, `:164`), as the repay path already did (`MoonwellBorrowFuse.sol:184`, `:190`). The reset
  is `forceApprove(mToken, 0)`, which sends a zero approval, so a token that rejects a zero approval cannot be supplied through this fuse. Tests:
  `testEnterResetsAllowanceWhenMintPullsNothing`, `testEnterTransientResetsAllowanceWhenMintPullsNothing`,
  `testEnterResetsAllowanceOnRealMint` (both suites).
- **Enter and exit market revert on a vendor code.** If the comptroller returns a non-zero code for a token,
  `enter` reverts with `MoonwellEnableMarketFuseEnterMarketFailed(mToken, code)` (the first failing token in array order,
  `MoonwellEnableMarketFuse.sol:113-120`) and `exit` reverts with `MoonwellEnableMarketFuseExitMarketFailed(mToken, code)`
  (`:157-161`), also through `enterTransient` / `exitTransient`. A batch is **all or nothing**: one refused token undoes
  the whole `execute`, so tokens that came earlier in the batch keep their membership. To disable only the tokens that
  can be disabled, send them in a separate call. Measured codes: Venus 12 (`NONZERO_BORROW_BALANCE`, own debt in that
  market) and 14 (`REJECTION`, the collateral is needed for the debt); Moonwell Base `exitMarket` with open debt 14.
  Tests: `VenusEnableMarketForkTest` (`testEnterMarketsCodeRevertsWithMTokenAndCode`,
  `testEnterBatchNamesTheFailingMToken`, `testEnterBatchReportsTheFirstFailureInArrayOrder`,
  `testExitBatchIsAllOrNothingOnRealState`, `testExitTransientRefusalRevertsWithMTokenAndCode`),
  `VenusSoftSpotsForkTest.testExitMarketRefusalRevertsWithVenusCode`, `MoonwellVendorCodesForkTest`
  (`testExitMarketWithOpenDebtRevertsWithMeasuredCode`, `testExitMarketMixedBatchRevertsAsAWhole`,
  `testEnterMarketBatchWithSecondCodeNamesSecondMToken`).
- **Removed events.** `MoonwellMarketEnableFailed` and `MoonwellMarketDisableFailed` no longer exist; a refusal is the
  revert above. `MoonwellMarketEnabled` and `MoonwellMarketDisabled` remain. `MoonwellSupplyExitFailed` (instant
  withdraw only) is unchanged.
- **Borrow error name.** The borrow fuse rejects a token without a granted mToken on `enter` and on `exit` with
  `MoonwellBorrowFuseUnsupportedAsset(asset)` (`MoonwellBorrowFuse.sol:121`, `:179`, `:196-201`). The supply fuse keeps
  `MoonwellSupplyFuseUnsupportedAsset(asset)` (raised by `MoonwellHelperLib.getMToken`). `MoonwellBorrowFuseNoAssetsFound`
  is removed. Tests: `VenusBorrowForkTest.testBorrowAndRepayRejectTokenOutsideSubstrates`,
  `MoonwellVendorCodesForkTest.testBorrowUnsupportedAssetRevertsWithBorrowError`, `testRepayUnsupportedAssetRevertsWithBorrowError`.
- **Balance fuse.** The supply leg converts the price with `toInt256()` (SafeCast, `MoonwellBalanceFuse.sol:166`): a price
  above `int256` max reverts with `SafeCastOverflowedUintToInt` instead of wrapping into a negative value that the zero
  floor would hide (`MoonwellBalanceFuseTest.testShouldRevertWhenPriceExceedsInt256MaxOnSupplyLeg`). This is a boundary
  of the arithmetic, not an event expected in production. The two-argument `balanceOf(substrates, vault)`
  (`MoonwellBalanceFuse.sol:113`) is meant to run through `delegatecall` of the vault, where it values the vault passed
  in (`testShouldValueTheVaultPassedToTheOverloadViaDelegatecall`); a direct call is a test convenience and is not
  supported (out of scope).

### Differences from the fuses already deployed on Base

The Moonwell fuses already deployed on Base (market 21) are an earlier build and keep their old behaviour. New
deployments (market 64 and any redeploy on Base) get the current code. Nothing is changed on chain by this repository.

| Area                    | Fuses deployed on Base (old build)                                                                        | Current code                                                                                                                                                                                   |
| ----------------------- | --------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Supply `enter` input    | `(asset, amount)`, selector `0xd5ee7916`                                                                  | `(asset, amount, minMTokenAmountOut)`, selector `0x41b11ae7`                                                                                                                                   |
| `enterTransient` inputs | `[asset, amount]`                                                                                         | `[asset, amount, minMTokenAmountOut]`; two inputs revert with `Panic(0x32)`                                                                                                                    |
| Allowance after `mint`  | not reset                                                                                                 | reset to `0`                                                                                                                                                                                   |
| `enterMarkets` refusal  | event `MoonwellMarketEnableFailed`, the call goes on                                                      | revert `...EnterMarketFailed(mToken, code)`, all or nothing                                                                                                                                    |
| `exitMarket` refusal    | event `MoonwellMarketDisableFailed`, the call goes on                                                     | revert `...ExitMarketFailed(mToken, code)`, all or nothing                                                                                                                                     |
| Borrow path, no mToken  | `MoonwellSupplyFuseUnsupportedAsset` (supply error on the borrow path)                                    | `MoonwellBorrowFuseUnsupportedAsset`                                                                                                                                                           |
| Price conversion        | unchecked `int256` cast                                                                                   | `toInt256()` SafeCast on the supply leg                                                                                                                                                        |
| Vault underlying mToken | supply counted again on top of the idle balance (NAV doubles)                                             | supply skipped, debt still subtracted (IL-9739); cannot be enabled as collateral or borrowed, and no borrow while the vault is a member of that market                                         |
| Constructors            | supply and borrow `(marketId)`, enable-market `(marketId, comptroller)`                                   | supply, borrow and enable-market `(marketId, comptroller, minHealthFactor)`; market id 0, a comptroller that is zero, has no code or has no oracle, and a minimum outside 1e18 to 10e18 revert |
| Health factor           | none                                                                                                      | minimum health factor of the vault account, checked at the end of `execute` (IL-9860), see _Minimum health factor_                                                                             |
| Balance fuse            | `balanceOf()` values the market                                                                           | `balanceOf()` also runs the deferred health factor check and `supportsHealthFactorCheckAfterExecute()` answers `true`                                                                          |
| Errors                  | the errors listed in the table _Moonwell names on a Venus market_ up to `MoonwellBalanceFuseInvalidPrice` | eleven more, see _New errors for the SDK_                                                                                                                                                      |

A client that encodes calls for a fuse must pick the layout per deployment. The selectors differ, so calldata built
for one layout does not reach the supply function of a fuse with the other. Monitoring that relies on the two removed failure
events sees them only on the old Base set. The Python SDK encoder and warnings for this are follow-up IL-9858;
the SDK instant-withdraw warning there should say that the venue may refuse redemption (soft spot 10 below).

## Markets

| Market id | Constant                       | Venue                                                                | Chain     | Fuse constructor arguments |
| --------- | ------------------------------ | -------------------------------------------------------------------- | --------- | -------------------------- |
| 21        | `IporFusionMarkets.MOONWELL`   | Moonwell                                                             | Base      | see below                  |
| 64        | `IporFusionMarkets.VENUS_CORE` | Venus core pool (Compound V2 fork, 55 markets at the research block) | BNB Chain | see below                  |

Constructor arguments per fuse, **Moonwell on Base** (market 21, `MOONWELL_COMPTROLLER` is the Moonwell comptroller of
Base; the code is the one of this repository, not the build deployed on Base):

| Contract                   | Arguments                                       |
| -------------------------- | ----------------------------------------------- |
| `MoonwellSupplyFuse`       | `(21, MOONWELL_COMPTROLLER, MIN_HEALTH_FACTOR)` |
| `MoonwellBorrowFuse`       | `(21, MOONWELL_COMPTROLLER, MIN_HEALTH_FACTOR)` |
| `MoonwellEnableMarketFuse` | `(21, MOONWELL_COMPTROLLER, MIN_HEALTH_FACTOR)` |
| `MoonwellBalanceFuse`      | `(21)`                                          |
| `MoonwellClaimFuse`        | `(21, MOONWELL_COMPTROLLER)`                    |

Constructor arguments for **BNB Chain** (market 64, Venus core pool comptroller
`0xfD36E2c2a6789Db23113685031d7F16329158384`):

| Contract                   | Arguments                                                             |
| -------------------------- | --------------------------------------------------------------------- |
| `MoonwellSupplyFuse`       | `(64, 0xfD36E2c2a6789Db23113685031d7F16329158384, MIN_HEALTH_FACTOR)` |
| `MoonwellBorrowFuse`       | `(64, 0xfD36E2c2a6789Db23113685031d7F16329158384, MIN_HEALTH_FACTOR)` |
| `MoonwellEnableMarketFuse` | `(64, 0xfD36E2c2a6789Db23113685031d7F16329158384, MIN_HEALTH_FACTOR)` |
| `MoonwellBalanceFuse`      | `(64)`                                                                |

`MIN_HEALTH_FACTOR` is the minimum health factor in WAD, from 1e18 to 10e18 (see _Minimum health factor_); its value is
chosen with the deployment (IL-9844). The Venus suites use 1.15, the Base health factor suite 1.15 and the suites that
pin the venue's own limit 1e18. The three fuses must get the same value. The constructors reject a zero market id, a
comptroller that is zero, has no code or returns a zero `oracle()`, and a minimum outside the range. `MoonwellClaimFuse` is not deployed for Venus. The wiring is
asserted by `VenusForkSmokeTest.testMarketIdAndFuseWiring` and `testAllThreeFusesShareComptrollerAndMinimum`.

## Valuation

`MoonwellBalanceFuse.balanceOf()` walks every granted substrate and sums, in USD with 18 decimals:

```
balance = max(0, Σ_i balanceOfUnderlying_i × price_i  −  Σ_i borrowBalanceStored_i × price_i)
```

- **Prices come from the vault's `PriceOracleMiddleware`**, never from the venue's own oracle
  (`MoonwellBalanceFuse.sol:154-169`). The conversion is done by `IporMath.convertToWadInt`; the fork tests accept
  2e10 wei of USDT as rounding tolerance (`VALUE_TOLERANCE` in `VenusForkTestBase`). One vToken unit is about 2.7e8 wei of
  the stablecoins and about 1e10 wei of WBNB, but one vWBNB unit is worth far more than 2e10 wei of USDT: the tolerance
  holds because the independent judge and the fuse floor the same per-vToken product, not because 2e10 wei covers one
  vWBNB unit.
- **Every granted token is priced, also with a zero position**: the loop reads the price of each substrate before
  it reads the position (code, `MoonwellBalanceFuse.sol:154-162`), and a zero price reverts with
  `MoonwellBalanceFuseInvalidPrice`. A granted token without a price source in the middleware therefore blocks the
  refresh of the whole market (test `VenusBalanceForkTest.testGrantedVTokenWithoutPriceSourceBlocksRefresh`: the
  refresh reverts with `UnsupportedAsset()`). The vault runs that refresh after every `execute` and after every
  instant-withdraw pull that touched market 64 (code, `PlasmaVault.sol:442` and `:1885-1899`), so while such a token is
  granted **every ALPHA action on market 64 reverts with `UnsupportedAsset()`, a repay and an exit included**
  (the same test asserts it for an exit of BTCB through `execute`). User exits that go through Venus are blocked too
  (code, same refresh). The health factor check at the end of `execute` runs inside this refresh, so it is blocked as
  well while a granted token has no price. **`removeBalanceFuse` is blocked as well (soft spot 11):** its dust check calls the balance fuse's
  `balanceOf()` (`FusesLib.sol:481-499`, code only, no test), which reverts on the unpriced token. **Operator rule:**
  restore the price source first, then remove the fuse. Removing the token from the substrates instead drops its
  deposit and debt from the valuation (soft spot 4, `testRevokedDebtSubstrateOverstatesValue`), so do it only after
  the supply and the debt of that token are shown to be zero independently of the vault valuation (for example with
  `balanceOfUnderlying` and `borrowBalanceStored` read from the venue). Grant only the vTokens that are in use, and put the price
  source in place first.
- **Interest order.** For each substrate the fuse calls `balanceOfUnderlying` (which accrues interest on the
  token) before it reads `borrowBalanceStored`, so the debt read is current (code; the skipped mToken of the vault's own
  underlying is the exception, see below; on Venus the value follows
  the venue over time in `VenusSupplyAccrualForkTest.testSuppliedBalanceAccruesOverBlocks` and
  `VenusBorrowAccrualForkTest.testDebtAccruesOverBlocksAndFullRepayClearsIt`, where the vault refresh is the first caller
  after the blocks pass, so a stale debt read would fail the value check).
- **Floor, not revert.** A negative net value returns 0 (`MoonwellBalanceFuse.sol:184`; test
  `VenusBalanceForkTest.testUnderwaterAccountIsValuedAtZeroWithoutRevert`). The floor is applied once over all
  substrates of the market, see _Valuation on Venus_ for what that means on a cross-collateral account.
- Other markets of the vault and idle assets are not touched by a negative Venus position (test
  `testUnderwaterVenusAccountDoesNotReduceOtherMarketsOrIdle`).
- **The vault's own underlying is not counted twice (IL-9739).** When a granted mToken is the vault's own underlying
  `asset()` (for example a vault denominated in mUSDC or vUSDT), the vault already counts those tokens as idle, so the
  fuse skips the supply leg of that mToken and still subtracts its debt (code, `MoonwellBalanceFuse.sol:150-152`, `:164`; tests
  `MoonwellBalanceFuseTest.testShouldSkipSupplyOfMTokenThatIsTheVaultUnderlying`,
  `testShouldKeepOtherSuppliesAndDebtOfUnderlyingMToken`). The debt of that mToken is read with `borrowBalanceCurrent`
  (`:171-178`), which accrues interest first: with the supply skipped, nothing else accrues the market before the
  stored debt would be read (`MoonwellBalanceFuseTest.testShouldAccrueDebtOfSkippedUnderlyingMToken` with a stub that
  accrues, `VenusVaultAssetDebtAccrualForkTest.testDebtOfVaultAssetMarketAccruesBeforeValuation` on the fork). Without the skip the market held a second copy of the idle
  balance and NAV doubled. The skip applies only when the valued vault is the calling vault; the two-argument overload
  for another vault counts everything (`testShouldNotSkipWhenOverloadValuesAnotherVault`).
- **The fuses never make the vault's own underlying mToken collateral.** With its supply skipped, a debt against those
  idle mTokens would be the only entry of the market, the zero floor would hide it and the NAV would be overstated by the
  debt. Measured on the fork before this rule, with a vault whose asset is vUSDT: a borrow of 60,000 USDC against
  100,000 USD of idle vUSDT raised the NAV 1.60 times while the market was valued at 0. Three refusals close it:
    - `MoonwellEnableMarketFuse.enter` reverts with `MoonwellEnableMarketFuseVaultUnderlyingMToken(mToken)` for that
      mToken, also inside a batch;
    - `MoonwellBorrowFuse.enter` reverts with `MoonwellBorrowFuseVaultUnderlyingMToken(mToken)` for a borrow from its
      market, because a borrow enters the borrowed market;
    - `MoonwellBorrowFuse.enter` reverts with `MoonwellBorrowFuseVaultUnderlyingMTokenIsCollateral(vaultUnderlying)` for
      a borrow of any asset while the vault is already a member of the market of its underlying mToken
      (`checkMembership`, one read; `MoonwellBorrowFuse.sol:141-143`).

    A disable of that mToken stays allowed. Other collateral of such a vault works as usual and its debt is visible
    (`VenusVaultAssetVTokenForkTest`, 10 tests plus the accrual test of `VenusVaultAssetDebtAccrualForkTest`; Base:
    `MoonwellVaultAssetMTokenBaseForkTest`, 3 tests). A vault whose asset is not an mToken is not affected.
    The statement is narrower than "can never be collateral": a membership that was created outside these fuses (an
    older fuse build, or an address that may enter a market for an account) is not removed by them. The borrow fuse
    refuses while it lasts, and a vault that already has debt together with such a membership must resolve it before
    the swap of fuses (see _Migration runbook_). On the instant withdraw path the fuse returns without redeeming when
    the mToken is the vault's own underlying, because those mTokens are the idle balance; the ALPHA exit of that mToken
    (an unwrap) stays allowed (`VenusVaultAssetVTokenForkTest.testInstantWithdrawOfVaultAssetIsNotRedeemed`,
    `testAlphaExitOfVaultAssetIsAllowed`).

## Minimum health factor

The supply, borrow and enable-market fuses keep the vault account from ending an `execute` worse off below a minimum
health factor, `MIN_HEALTH_FACTOR` (constructor, WAD, from `1e18` to `10e18`, `MoonwellInvalidMinHealthFactor` otherwise),
IL-9860. The venue itself accepts an action up to the point where the account can be liquidated: on the Venus core pool
the collateral factor of the main markets equals the liquidation threshold. Without the check, interest accrual or a
small price move then lets anyone liquidate the account at the 1.10 incentive, paid by the holders. The security review
of this PR measured 2,446 USDT lost after a user instant withdrawal and 3,995 USDT after an ALPHA borrow to the limit,
on a 100k vault; those are review results reproduced outside this tree, and no test in this repository runs a
liquidation. The tests here pin the behaviour that the review exploited (the venue accepts the action, the account is
left at the edge) and the refusal of the fuses.

- **Rule.** The account is _below the minimum_ when `W × 1e18 < MIN_HEALTH_FACTOR × D` (W weighted collateral, D debt).
  A health-lowering action reverts with `MoonwellHealthFactorTooLow(debtUsd, liquidityUsd, minHealthFactor)` only when
  the account ends **below the minimum and with a lower health factor or a higher USD debt than before the action**
  (`W1 × D0 < W0 × D1` or `D1 > D0`; with no debt before, any debt after counts as lower;
  `MoonwellPositionLib.requireNotWorse`). An account that ends at or above the minimum passes, and so does one that
  ends below it with a health factor that is not lower and a debt that is not higher than at the start. The debt leg is
  strict, with no tolerance: below the minimum the debt may not grow at all, so collateral added and borrowed against
  at an unchanged ratio is refused (`VenusGrowthBelowMinimumForkTest`), and a debt swap that raises the USD debt by
  even 1 wei is refused. Every deleverage and every repay-only transaction passes. Where the starting point is taken and when the rule runs is in _When the health factor is checked_.
    - D is the debt of the account in USD at the prices of the venue's oracle, over every market the account has entered
      (`getAssetsIn`), rounded up. A market with debt accrues interest first (`borrowBalanceCurrent`).
    - W = D + L − S, saturating at 0, where L and S are the liquidity and the shortfall the venue reports for the account
      (`getAccountLiquidity`): collateral weighted by the weights `getAccountLiquidity` uses, minus debt. On the Venus
      core pool markets the tests use, these weights equal the collateral factors, which equal the liquidation
      thresholds (vUSDC 0.825, vUSDT, vBTC and vWBNB 0.80 at the pinned block;
      `VenusHealthFactorForkTest.testAccountLiquidityWeightsMatchLiquidationThresholdsOfTestedMarkets` pins it). The
      README does not claim more than that: `getAccountLiquidity` is the one liquidity read both venues have, and if
      Venus ever splits the collateral factor from the liquidation threshold, the weights must be checked again (see
      _Migration runbook_).
    - Without debt the check returns before it reads a price or the liquidity.
    - Errors of the read: an error code from `getAccountLiquidity` reverts with `MoonwellPositionLibLiquidityFailed(code)`
      and a zero venue price of a market with debt with `MoonwellPositionLibInvalidPrice(mToken)`.
- **Why the venue's numbers.** Both values come from the venue, so the buffer holds for every mix of collateral
  (`testLowCollateralFactorCollateralKeepsTheBuffer`: USDT 0.80 next to CAKE 0.50 / 0.55), follows a threshold changed
  by the venue's governance, uses the prices a liquidation uses, and sees debt on a vToken that is no longer granted
  (`testDebtOnRevokedVTokenStillCounts`). The vault's own prices and the granted list are not used. The first version
  of this check compared debt with the full value of the granted collateral at vault prices; it did not bind when a
  collateral factor was at or below the cap and did not see debt on a revoked vToken.
- **Which actions lower the health factor.** A borrow; a withdrawal of supply that is entered as collateral (ALPHA exit
  and instant withdraw); a disable of collateral (once per batch). **Never checked:** a repay, a supply and an enable,
  so an account below the minimum can always be repaired and a repay is never blocked by a failing position read; and
  a withdrawal of supply that is not entered as collateral, which the venue does not count in the liquidity.
- **Disables and exits that do not change the health factor** pass below the minimum, because the rule compares
  before and after: a disable of an empty market (`testDisableOfEmptyMarketBelowTheMinimumPasses`), a disable of a
  market that is not entered (`testDisableOfUnenteredMarketBelowTheMinimumPasses`) and an ALPHA exit from entered
  collateral with weight zero (`testAlphaExitFromZeroWeightCollateralBelowTheMinimumPasses`, vDOT at the pinned block).
  A disable or exit that does change it (`testDisableOfCollateralBelowTheMinimumReverts`) reverts below the minimum.
- **Instant withdraw.** The instant path always checks immediately, never at the end of an `execute`, because the
  vault pulls from the markets outside `execute`. With a minimum above 1e18 and debt, the request is **capped at the
  headroom above the minimum**: `(L − (MIN_HEALTH_FACTOR − 1) × D) / venue price`, counting the withdrawn collateral at
  100% weight, so the cap is safe for any weights the venue uses (`MoonwellPositionLib.maxWithdrawKeepingMinimum`). The
  entry pays what the cap allows and the next entry pays the rest
  (`testInstantWithdrawIsClampedToTheHeadroomAndNextEntryPaysTheRest`; Base:
  `MoonwellHealthFactorBaseForkTest.testShouldClampInstantWithdrawAndUseNextEntry`).
    - **No headroom:** the fuse emits `MoonwellSupplyExitFailed` and returns normally without redeeming. It does not
      revert, so the vault still registers and refreshes the market, and prices the withdrawal on the refreshed value;
      the vault then asks the next entry (`testInstantWithdrawWithoutHeadroomRefreshesVenusAndNextEntryPays`; Base:
      `testShouldSkipInstantWithdrawWithoutHeadroomAndUseNextEntry`). With the Venus entry alone the user withdrawal
      reverts (`testInstantWithdrawBelowTheMinimumWithVenusEntryAloneReverts`), which is the intended result.
    - **100% weight:** a collateral that the venue weights below 100% is capped lower than the check alone would need,
      and entered collateral with weight zero is capped too on this path, although its ALPHA exit passes. A request
      for supply that is not entered as collateral is not capped.
    - **After the redeem** the same rule runs as a backstop. A revert of the backstop or of a position read carries
      error data, so the vault skips the entry (`InstantWithdrawalFuseFailed`) and asks the next one, and the redeem of
      the skipped entry is undone.
    - **Minimum `1e18`:** no cap, only the backstop, which then only enforces the venue's own limit
      (`testInstantWithdrawAboveTheMinimumIsPaidByVenus`).
- **Choosing `MIN_HEALTH_FACTOR`.** With a minimum `m` the account keeps `W ≥ m × D`, so the weighted collateral exceeds
  the debt by at least `(m − 1) × D`: a buffer of `m − 1` of the debt, which is `(m − 1) / m` of the weighted
  collateral. With 1.15 and a threshold of 0.80 the debt may reach 0.80 / 1.15 = 0.6957 of the collateral, the buffer is
  0.15 of the debt (13.0% of the weighted collateral), and the collateral may lose about 13% of its value before the
  account can be liquidated. `1e18` adds nothing to the venue limit (`MoonwellHelper` on Base and
  `VenusInstantWithdrawForkTest`, which pins the venue's own edge, use it). The upper bound 10e18 catches scale mistakes
  such as 115e18 or 1e27 and keeps the multiplication far from overflow. The three fuses must get the same value.
- **Depends on the venue's oracle.** If it fails, the check reverts; the venue refuses a borrow and a redeem of
  collateral in the same state.
- **Interest between refreshes.** Both snapshots of the rule are taken on the same interest state. The starting
  position is read when the first health-lowering action runs, and `MoonwellPositionLib.readPosition` accrues every
  market the account has entered first (`exchangeRateCurrent` on each `getAssetsIn` market, `borrowBalanceCurrent` on
  those with debt), so collateral-only markets are priced at their current exchange rate, as the final position is after
  the market refresh of the balance fuse. After a long gap without any refresh, the supply interest earned during the gap
  therefore does not count as health gained by the action, and a small borrow cannot pass below the minimum on it
  (`VenusHealthFactorAccrualForkTest.testHealthFactorWithTwoDebtMarketsAfterTimePasses`: after 30 million blocks on a
  100k account, which earns about 33 USD of weighted supply interest, a borrow of 1,000 USDC and a borrow of 1 USDC are both
  refused with the accrued debt of both markets in the revert data). Keeping markets refreshed is still good practice,
  but the check does not depend on it.
- **Accrual that fails.** An account with **no stored borrow** in any entered market is read without accruing: an
  entered market whose accrual reverts does not block the exits of a debt-free vault
  (`VenusAccrualFailureExitForkTest.testDebtFreeVaultExitsCollateralWhileAnEnteredMarketCannotAccrue`). An account with
  debt still needs every entered market to accrue, because the position must be read on one interest state. If a market
  cannot accrue, **repay first, then exit**: a repay is never checked, and once the debt is gone the account is read
  without accruing (`testIndebtedVaultRepaysThenExitsWhileAnEnteredMarketCannotAccrue`). The market that cannot accrue
  cannot itself be disabled meanwhile: while it is granted, the market refresh reverts, and once it is revoked the
  enable fuse refuses it.

Tests: `VenusHealthFactorForkTest` (22 tests) and `VenusHealthFactorAccrualForkTest` (1), `VenusDeleverageForkTest` (5),
`VenusGrowthBelowMinimumForkTest` (1), `VenusAccrualFailureExitForkTest` (2), `MoonwellPositionLibTest` (34, unit tests of the library on a mock venue), `MoonwellHealthFactorBaseForkTest` (6, Base,
minimum 1.15), `MoonwellPreCallbackMarketsVaultForkTest` (2, Base block 45,000,000, a vault build without
`takeCallbackMarkets`), `MoonwellHealthFactorConstructorTest` (9), `MoonwellBalanceFuseTest` (14).

### When the health factor is checked

1. **The rule** is the one above: revert only when the account ends below the minimum and lower than before.
2. **Start.** Inside `PlasmaVault.execute`, the **first health-lowering action of the market** (a borrow, a withdrawal of
   entered collateral, a disable) stores the position at that moment, debt and weighted collateral, in transient
   storage keyed by the market id, together with the comptroller and the minimum
   (`MoonwellPositionLib.beforeHealthLoweringAction`). Later actions do not overwrite it. A repay or a supply that runs
   before the first lowering action counts as part of the starting position: "repay, then withdraw" is measured from
   after the repay (`testRepayBeforeWithdrawIsMeasuredFromTheFirstLoweringAction`).
3. **End of `execute`.** The check runs once, when the vault refreshes the market after `executeFinished()`
   (`PlasmaVault.sol:436-442`), through the balance fuse of the market: `MoonwellBalanceFuse.balanceOf()` calls
   `MoonwellPositionLib.finishDeferredCheck`. Refreshes in the middle of an `execute` skip it while the execute is running.
   **Actions inside a flash-loan callback are not deferred:** when the vault calls the fuse on itself (`msg.sender ==
address(this)`), the action is checked right after it runs, with the same rule, on every vault build
   (`testCallbackWithdrawalIsCheckedRightAfterItRuns`; `MoonwellPositionLibTest.testShouldCheckImmediatelyInsideCallback`;
   a borrow inside a callback: `testBorrowInsideFlashLoanCallbackIsChecked`). The reason is the build: vault builds from
   before 2026-11-04 (without `takeCallbackMarkets`) refresh a callback market only inside the callback, so a deferred
   record would be skipped there and never read. Deferral applies to top-level actions only; no vault-build
   requirement remains for callbacks (`MoonwellPreCallbackMarketsVaultForkTest`, Base, a build without
   `takeCallbackMarkets`). The account may therefore dip below the minimum inside
   one `execute` (`testAccountMayDipBelowTheMinimumInsideOneExecute`) and the execute that ends below the minimum and
   lower than it started reverts, with the position of that moment in the error data
   (`testExecuteThatEndsBelowTheMinimumAndLowerReverts`); one that ends below the minimum but higher passes
   (`testExecuteThatEndsBelowTheMinimumButHigherPasses`). The check uses the **highest minimum armed in that
   `execute`** (fuses of one market with different minimums are a configuration error, see the runbook) and the record
   is cleared after the check.
4. **Fallback to the immediate check.** The fuses defer only when the balance fuse registered for their market answers
   the marker `supportsHealthFactorCheckAfterExecute()` with true. With any other balance fuse (an older one, none, one
   that reverts or answers with a malformed value) they check right after the action with the same rule, the starting
   position read just before the action (`testFallsBackToTheImmediateCheckWithoutTheMoonwellBalanceFuse`;
   `MoonwellPositionLibTest.testShouldCheckImmediatelyWhenBalanceFuseHasNoMarker`). The same happens outside `execute`.
   The fallback is safe but stricter: a withdraw, sell, repay sequence then fails at its first action when it starts
   below the minimum.
5. **Constructors reject market id 0**: the vault does not refresh market 0 after an `execute`, so a check deferred
   there would never run. Two comptrollers for one market in one `execute` revert with
   `MoonwellHealthCheckComptrollerMismatch(marketId, recorded, comptroller)`.
6. **Instant withdraw clamp.** The instant path is immediate; it caps the request at the headroom and counts the
   collateral at 100% weight (see _Instant withdraw_ above). It returns without redeeming when there is no headroom.
7. **Minimum `1e18`.** There is no clamp (the venue's own limit is the minimum) and the rule only fires when an action
   ends below 1e18 and lower than before, which the venue itself refuses; the deferred check and the fallback still run.

### Below the minimum: what is refused and how to unwind

The usual rescue is "withdraw collateral, sell it, repay". Every step but the last lowers or keeps the health factor, so a
check after each action would refuse the first one. The check at the end of `execute` accepts the whole sequence when
the account ends no worse than it started. Cases, all for an account with debt:

| State of the account                                                              | Borrow                                                                                                                       | Withdraw or disable collateral                                                                                                                                           | Repay, supply, enable | Instant withdraw of collateral                                                             |
| --------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | --------------------- | ------------------------------------------------------------------------------------------ |
| Health factor above the minimum                                                   | allowed while the `execute` ends at or above the minimum                                                                     | allowed while the `execute` ends at or above the minimum                                                                                                                 | always allowed        | paid by the venue up to the headroom above the minimum, the next entry pays the rest       |
| Just above the minimum                                                            | only small amounts                                                                                                           | only small amounts: the room is the distance to the minimum                                                                                                              | always allowed        | the cap is small or zero; at zero the entry returns without redeeming                      |
| Below the minimum (after a price move or accrued interest), above the venue limit | refused when the `execute` ends lower, or with more USD debt, than it started; allowed when it ends higher with no more debt | allowed when the `execute` ends no lower than at its first lowering action (collateral first, then sell and repay); alone refused at the end of `execute` for any amount | always allowed        | no headroom: returns without redeeming, the next entry pays or the user withdrawal reverts |
| At the venue limit                                                                | refused by the venue                                                                                                         | refused by the venue                                                                                                                                                     | always allowed        | redeem refused by the venue, the next entry pays                                           |

Example (`VenusDeleverageForkTest`): BTCB collateral worth 250,000 USD, USDT debt 150,000, health factor 1.33, no idle
USDT. BTCB loses 15%: health factor 1.13, below the minimum 1.15, far from the liquidation point 1.00.

- **The usual unwind works.** "Withdraw BTCB, sell, repay" in one `execute` passes: the amount is within what Venus
  permits (the test asserts Venus liquidity on the price path Venus uses and that a direct venue redeem of the amount is
  accepted), the account ends with a higher health factor than it started with, and it is still below the minimum
  (`testWithdrawSwapRepayInOneExecuteRaisesTheHealthFactorBelowTheMinimum`). The same withdrawal alone is accepted by
  Venus and reverts at the end of `execute`, for any amount, with the position of that moment in the error data
  (`testWithdrawAloneBelowTheMinimumRevertsAtTheEndOfExecute`). If nothing is done and the price keeps falling, the
  account reaches the venue limit and is liquidated at the 1.10 incentive.
- **Collateral first.** A sequence that **repays first** and withdraws after must end at or above the minimum, or not lower
  than the position after the repay, because the starting point is the first lowering action
  (`testRepayBeforeWithdrawIsMeasuredFromTheFirstLoweringAction`). Put the withdrawal of collateral before the repay.
- **Ways out, in the order to try them:**
    1. repay from idle assets of the vault;
    2. repay with assets pulled from another market (the place where the borrowed funds were put);
    3. withdraw, sell, repay in one `execute` as above;
    4. a flash loan of the debt asset with the actions in its callback: repay the venue, withdraw the collateral, sell it,
       in this order; the callback actions are checked right after each runs, so the withdrawal must leave the account
       at or above the minimum after the in-callback repay, and "withdraw in the callback, repay after it" is refused;
       the flash loan is then pulled back from the proceeds. Proven on the fork with `ListaLendingFlashLoanFuse` (market
       66, Lista Lending on BNB Chain): `testFlashLoanDeleverageRestoresTheHealthFactor` repays 40,000 USDT, brings the
       health factor to 1.25 and lowers the NAV by the cost of the swap only. The flash loan has a minimum size: the
       withdrawal of the collateral that funds it must still leave the account at the minimum right after it runs. In the example about 16,100 USDT are needed to withdraw 20,000 USD of BTCB and end at the minimum
       (`testFlashLoanSmallerThanNeededIsRefused`: 5,000 is refused, 17,000 passes).
- **What the flash-loan route needs in the vault:** the flash-loan fuse with the debt asset granted in its market, its
  callback handler registered, a swap fuse for collateral into the debt asset, and enough of the debt asset in the
  flash-loan venue. That venue can pause flash loans or blacklist a token (see the Lista Lending README), so it is a
  second dependency; check it before a strategy relies on it.
- **Operating rule.** Run three levels, not one: a working health factor well above the minimum, an alert between the
  two, and the minimum in the fuses as the hard floor. The keeper must act on the alert, before the account falls below
  the minimum.
- **Strategies this does not concern:** those whose borrowed funds sit in another market. They repay from there and
  never need to withdraw collateral first.

Why the check stays: without it a single user withdrawal or a single ALPHA borrow can leave the account at the venue
limit in a calm market (both shown on the fork in the review, 2,446 and 3,995 USDT lost on a 100k vault). With it, the
account can get below the minimum only through a price move, accrued interest, or an `execute` that leaves it at least
as healthy as it started, and it always keeps at least `MIN_HEALTH_FACTOR − 1` of the debt as buffer at the end of any
`execute` that lowers its health. A zone where collateral cannot be withdrawn exists either way (at the venue limit the
venue refuses it); the minimum moves that zone earlier and leaves time to repay.

`MIN_HEALTH_FACTOR = 1e18` switches the buffer off (the venue limit only). It is a deployment choice per fuse instance,
not a recommendation: it reopens both losses above.

Not covered here: the Aave V3 fuses, which IL-9860 also names, have no minimum health factor and no end-of-`execute` check
in this PR; the Hyperlend fuses have the same gap.

### Migration runbook

For a vault that already runs older Moonwell or Venus fuses on the market (a new deployment of market 64 has no
old fuses):

1. **Replace the fuses in one transaction.** The old supply, borrow, enable-market and balance fuses and the old
   instant-withdraw entries of the market are swapped for the new ones in one governance transaction (add and remove
   the fuses, `configureInstantWithdrawalFuses`). The balance fuse is replaced **in place**: as `FUSE_MANAGER` call
   `addBalanceFuse(64, newMoonwellBalanceFuse)`, which replaces the fuse registered for the market. Do **not** call
   `removeBalanceFuse` first: it runs the old fuse's `balanceOf()` as a dust check and reverts with
   `BalanceFuseNotReadyToRemove` while the market holds a position above dust, which every vault this runbook is for
   does (`VenusBalanceForkTest.testRemoveBalanceFuseRevertsWithActivePosition`). The `MARKET_ID()` of the new balance
   fuse must equal the market, else `addBalanceFuse` reverts with `BalanceFuseMarketIdMismatch`. Then run
   `updateMarketsBalances([64])`: the value of the market and the NAV stay the same, and the end-of-`execute` check of the
   new balance fuse runs from the next `execute`
   (`VenusBalanceForkTest.testInPlaceBalanceFuseReplacementKeepsValueAndRunsFinalCheck`). The in-place replacement
   needs the `addBalanceFuse` path of the vault's deployed `FusesLib` that keeps the one `marketIds` entry; check that the
   implementation of each target vault has it, older implementations were not verified. A vault
   that holds old and new fuses side by side has an old instant-withdraw entry that redeems without the cap and the
   health check, and an old balance fuse without the marker, which makes the new fuses check immediately.
2. **One minimum for the three fuses, checked by script.** Before the swap read `MIN_HEALTH_FACTOR()`, `COMPTROLLER()` and
   `MARKET_ID()` of the new supply, borrow and enable-market fuses and `MARKET_ID()` of the new balance fuse, and
   require that the three minimums are equal, the comptrollers are equal and the market ids are equal. The deferred check
   uses the highest minimum armed in an `execute`, and the instant path uses the minimum of the supply fuse.
3. **Read the health factor of each indebted account before the swap**, from the venue (`getAccountLiquidity` and the debt
   of every entered market), and compare it with the new minimum. An account that is already below it keeps working
   under the rule (no action that makes it worse), and the keeper should repair it first.
4. **Vault whose asset is an mToken: membership precondition.** The vault must not be a member of the market of its own
   underlying mToken when the new borrow fuse starts: the borrow is refused while `checkMembership(vault, underlying
mToken)` is true. Read it before the swap. A membership created outside the fuses with debt that needs it as
   collateral cannot be exited (the venue refuses with code 14 on Venus): repay first, then disable.
5. **Keeper items.** Alert on the health factor between the working level and the minimum; alert on
   `MoonwellSupplyExitFailed` (an instant withdraw that had no headroom or was refused) and on `InstantWithdrawalFuseFailed`;
   keep the markets refreshed (see _Interest between refreshes_); re-check that the weights of `getAccountLiquidity`
   still equal the liquidation thresholds (`markets()` of the comptroller) whenever the venue changes its parameters, in
   particular if Venus splits the collateral factor from the liquidation threshold; prefer the order collateral first
   in an unwind; read the revert data of `MoonwellHealthFactorTooLow` (debt, liquidity, minimum) before retrying.
6. **Vault build.** Adding the new fuses to an older vault build (before 2026-11-04, without `takeCallbackMarkets`) is
   safe for callbacks: actions inside a flash-loan callback are checked immediately, so nothing depends on how the build
   refreshes callback markets.
7. **Rollback** is the same swap in the other direction, and it goes back to a vault with no health check at all.

### New errors for the SDK

IL-9858 must know these errors. The compiled ABIs of the fuses contain the library errors each fuse can raise: the
supply and borrow fuses list `MoonwellHealthFactorTooLow`, `MoonwellPositionLibInvalidPrice`,
`MoonwellPositionLibLiquidityFailed`, `MoonwellInvalidMinHealthFactor`, `MoonwellInvalidComptroller`,
`MoonwellInvalidMarketId` and `MoonwellHealthCheckComptrollerMismatch`; the enable-market fuse lists the same seven; the
balance fuse lists `MoonwellHealthFactorTooLow`, `MoonwellPositionLibInvalidPrice` and `MoonwellPositionLibLiquidityFailed`.
A simulation of a whole `execute` can still carry a library error that the called fuse does not list, so a decoder
should know all of them. At the end of `execute` the health factor error comes out of the market refresh, not out of the
action, so a simulation has to run the whole `execute`.

| Error                                                                                                          | Raised by                               | Meaning                                                                     |
| -------------------------------------------------------------------------------------------------------------- | --------------------------------------- | --------------------------------------------------------------------------- |
| `MoonwellInvalidComptroller(address comptroller)`                                                              | constructors of the three fuses         | the comptroller is zero, has no code or returns a zero `oracle()`           |
| `MoonwellInvalidMarketId(uint256 marketId)`                                                                    | constructors of the three fuses         | the market id is zero                                                       |
| `MoonwellHealthCheckComptrollerMismatch(uint256 marketId, address recordedComptroller, address comptroller)`   | the fuses, at the first lowering action | a second comptroller deferred a check of the same market in one `execute`   |
| `MoonwellBorrowFuseMTokenOfAnotherComptroller(address mToken, address mTokenComptroller, address comptroller)` | `MoonwellBorrowFuse.enter`              | the mToken of the borrowed asset belongs to another comptroller             |
| `MoonwellBorrowFuseVaultUnderlyingMTokenIsCollateral(address vaultUnderlying)`                                 | `MoonwellBorrowFuse.enter`              | a borrow while the vault is a member of the market of its underlying mToken |

Already part of the PR before and listed with the others in _Moonwell names on a Venus market_:
`MoonwellEnableMarketFuseVaultUnderlyingMToken(address)`, `MoonwellBorrowFuseVaultUnderlyingMToken(address)`,
`MoonwellHealthFactorTooLow(uint256 debtUsd, uint256 liquidityUsd, uint256 minHealthFactor)`,
`MoonwellPositionLibInvalidPrice(address)`, `MoonwellPositionLibLiquidityFailed(uint256)` and
`MoonwellInvalidMinHealthFactor(uint256)`. The balance fuse has one new function, `supportsHealthFactorCheckAfterExecute()`
(returns `true`), and `ext/IMoonwellHealthCheckBalanceFuse` is a new interface.

## Venus core pool on BNB Chain

### Substrates and configuration

First set of substrates (core pool vTokens, from `VenusForkConstants`):

| vToken | Address                                      | Underlying (18 decimals) |
| ------ | -------------------------------------------- | ------------------------ |
| vUSDT  | `0xfD5840Cd36d94D7229439859C0112a4185BC0255` | USDT                     |
| vUSDC  | `0xecA88125a5ADbe82614ffC12D0DB554E2e2867C8` | USDC                     |
| vBTC   | `0x882C173bC7Ff3b7786CA16dfeD3DFFfb9Ee7847B` | BTCB                     |
| vWBNB  | `0x6bCa74586218dB34cdB402295796b79663d816e9` | WBNB                     |

(`VenusForkSmokeTest.testVTokenUnderlyingsAndDecimalsMatchConstants`.) The fuse picks the **first** granted vToken
whose underlying matches. On the research block no two of the 55 core pool markets share an underlying, so the match is
unambiguous (read from the chain, see _Venus facts_; `VenusForkSmokeTest.testCorePoolUnderlyingsAreUnique` repeats the
check on the fork). Grant only one vToken per underlying anyway.

### `vBNB` is never a substrate; use `vWBNB`

`vBNB` (`0xA07c5b74C9B40447a954e1466938b865b6BBea36`) is the native BNB market. It has no `underlying()` and its payable
fallback mints, so a `STATICCALL` to `underlying()` ends in an empty revert. Granting it, in any position of the
substrate list, makes the market unusable (`VenusVBnbForkTest`):

- `testVBnbGrantedBeforeOtherVTokensBreaksLookup`: `vBNB` listed before the others breaks the vToken lookup
  (`MoonwellHelperLib.sol:19`, in `findMToken`), so supply and borrow of other tokens fail with `FailedInnerCall()` before any vToken is
  touched (the test counts the `mint` and `borrow` calls on vUSDT: 0), and `updateMarketsBalances` fails with the same
  error.
- `testVBnbGrantedAfterOtherVTokensBreaksValuation`: `vBNB` listed after the others is not reached by the lookup,
  but the valuation reads it (`MoonwellBalanceFuse.sol:156`), so `execute` and `updateMarketsBalances` fail with
  `FailedInnerCall()`. Here the lookup succeeds, `mint` is called once, and the refresh after the action reverts the
  whole `execute`: the test counts that one `mint` call, which is what tells this failure from the lookup failure above
  (both end with the same revert data). The tests run these calls with a 10 million gas limit and run the passing
  control calls under the same limit, and assert the revert data and that the state did not change. The gas burned is only logged, not asserted: on the
  research run the failing calls used 9.54M of 10M (vBNB first) and 9.41M and 9.40M (vBNB last), because the
  failed `STATICCALL` consumes almost all the gas that was passed to it. A failure of this kind therefore also
  makes the transaction expensive.
- Both tests end by removing `vBNB` from the substrates, after which supply and refresh pass again under the same
  gas limit. The lookup test also asserts the failing `updateMarketsBalances` call.
- `testVaultCannotReceiveNativeBnb`: the vault cannot receive native BNB. A BNB transfer, `WBNB.withdraw` and
  `vBNB.redeemUnderlying` from the vault all fail with empty revert data: `PlasmaVault` has no `receive` function and its
  `fallback` is not payable (code, `PlasmaVault.sol:326`; the test comment says the same). So even a fuse that handled `vBNB` could not take a withdrawal out of it.

BNB exposure goes through **`vWBNB`** (underlying WBNB): same collateral factor (0.80 at the research block) and
supply and withdrawal of WBNB work through the same fuses (`VenusSupplyForkTest.testSupplyAndWithdrawWbnbThroughVWbnb`);
WBNB as collateral for a USDT borrow works too (`VenusBorrowForkTest.testWbnbCollateralBorrowUsdtAndFullRepay`). A
borrow of WBNB itself is not tested. The fuses do not police grants (house rule: such
risks are documented, not guarded in the fuse), so keeping `vBNB` out is an operator rule.

### Configuration checklist

1. **Price before grant.** Each vToken that is granted needs a price source for its underlying in the vault's
   `PriceOracleMiddleware` before it is granted (see _Valuation_; test `testGrantedVTokenWithoutPriceSourceBlocksRefresh`).
2. **Dependency edge 64 → 7 and the tokens in market 7.** A token that leaves Venus (withdrawn collateral, borrowed
   asset) lands in the vault as a plain token. Grant the dependency edge `VENUS_CORE (64) → ERC20_VAULT_BALANCE (7)` and
   grant every token other than the vault's base asset in market 7 (the suites use USDC, BTCB and WBNB with USDT as base
   asset), otherwise the token disappears from NAV. The tests check the independently computed value of market 7 and
   of total assets after each supply and withdrawal of such a token, without a manual refresh (for example
   `testSupplyAndWithdrawUsdcAndBtcb`, `testBtcbCollateralBorrowUsdtPartialAndFullRepay`). The only borrows of a token other
   than the base asset are the USDC borrows in `VenusInstantWithdrawForkTest`; the vault totals are checked after the one in
   `testInstantWithdrawOfCollateralSecuringDebtIsRefusedAndNextEntryPays` (`_assertVaultTotalsMatch`, "with debt"). Every
   other borrow in the suites is a USDT borrow.
   `VenusForkSmokeTest.testMarketIdAndFuseWiring` asserts the edge.
3. **Instant withdraw** (if the base asset is supplied to Venus): parameters `[amount, asset]`, as on Base, with `asset`
   the vault's base asset. Read _Instant withdraw_ below before listing the entry: configure a **second** entry after
   it (a non-zero Venus treasury fee makes a single entry fail the user `withdraw`). A withdrawal of entered collateral
   is capped at the headroom above `MIN_HEALTH_FACTOR`, or the entry returns without redeeming when there is none
   (see _Minimum health factor_), so the second entry also pays the rest.
4. **One vToken per underlying** in the substrates, and `vBNB` never.
5. **Enable collateral explicitly.** `mint` does not enter the market: supply alone does not enable it as collateral
   (tests `VenusSupplyForkTest.testSupplyAndWithdrawUsdtPartialAndFull`, `VenusBorrowForkTest.testBtcbCollateralBorrowUsdtPartialAndFullRepay`).
   Use `MoonwellEnableMarketFuse.enter`. A **borrow enters the borrowed market by itself** (same borrow test): from then on a
   deposit of that token is collateral too.

### Moonwell names on a Venus market

The contracts are deployed from the Moonwell code, so BscScan, events, errors and the app show Moonwell names. Venus is
recognised by **market id 64**, not by the contract name. Monitoring and indexers must listen to the Moonwell events
emitted by the fuses of market 64.

| Moonwell name                                                                                                                              | Meaning on Venus                                                                                                                                                                                                              |
| ------------------------------------------------------------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `MoonwellSupplyFuse`, `MoonwellBorrowFuse`, `MoonwellEnableMarketFuse`, `MoonwellBalanceFuse`                                              | the Venus supply, borrow, collateral and balance fuses of market 64                                                                                                                                                           |
| `mToken`, field `mTokens`, event field `market`                                                                                            | a Venus vToken (for example vUSDT)                                                                                                                                                                                            |
| `MoonwellSupplyEnterFuse(version, asset, market, amount)`                                                                                  | `mint` on the vToken                                                                                                                                                                                                          |
| `MoonwellSupplyExitFuse`                                                                                                                   | `redeemUnderlying` succeeded; `amount` is the requested amount, see _Known soft spots_ for the treasury fee                                                                                                                   |
| `MoonwellSupplyExitFailed`                                                                                                                 | instant withdraw only: the redeem was refused or reverted (paused redeem, collateral securing debt), or there was no headroom above the minimum health factor; nothing moved                                                  |
| `MoonwellBorrowEntered` / `MoonwellBorrowExited`                                                                                           | `borrow` / `repayBorrow`; `amount` of the exit event is the requested amount, not the repaid one                                                                                                                              |
| `MoonwellMarketEnabled` / `MoonwellMarketDisabled`                                                                                         | `enterMarkets` / `exitMarket` accepted. A refusal is a revert (`...EnterMarketFailed`, `...ExitMarketFailed`, below); the old failure events no longer exist                                                                  |
| `MoonwellEnableMarketFuseEnterMarketFailed(address,uint256)`, `...ExitMarketFailed(address,uint256)`                                       | the vToken and the vendor code of the first refusal; the whole call reverts                                                                                                                                                   |
| `MoonwellSupplyFuseInsufficientMTokenAmount(address,uint256,uint256)`                                                                      | the `mint` gave fewer vTokens than `minMTokenAmountOut` (vToken, received, minimum)                                                                                                                                           |
| `MoonwellSupplyFuseUnsupportedAsset(address)`                                                                                              | the token has no granted vToken; raised by the supply fuse (`MoonwellHelperLib.getMToken`). The borrow fuse raises `MoonwellBorrowFuseUnsupportedAsset(address)`, the enable fuse `MoonwellEnableMarketFuseUnsupportedMToken` |
| `MoonwellSupplyFuseMintFailed()`, `MoonwellSupplyFuseRedeemFailed(uint256)`                                                                | non-zero code from `mint` / from the ALPHA `redeemUnderlying`; Venus reverts with text instead (below)                                                                                                                        |
| `MoonwellBorrowFuseBorrowFailed()`, `MoonwellBorrowFuseRepayFailed()`                                                                      | non-zero code from `borrow` / `repayBorrow`; code only, not observed on Venus                                                                                                                                                 |
| `MoonwellEnableMarketFuseUnsupportedMToken(address)`, `MoonwellEnableMarketFuseEmptyArray()`                                               | the vToken is not granted / the array is empty                                                                                                                                                                                |
| `MoonwellBalanceFuseInvalidPrice()`                                                                                                        | the middleware returned a zero price                                                                                                                                                                                          |
| `MoonwellHealthFactorTooLow(uint256,uint256,uint256)`                                                                                      | the account ends below the minimum health factor and lower than before (debt USD, liquidity USD, minimum), see _Minimum health factor_                                                                                        |
| `MoonwellPositionLibInvalidPrice(address)`, `MoonwellPositionLibLiquidityFailed(uint256)`                                                  | a zero venue price of a market with debt / an error code from `getAccountLiquidity`; the position read failed                                                                                                                 |
| `MoonwellInvalidMinHealthFactor(uint256)`, `MoonwellInvalidComptroller(address)`, `MoonwellInvalidMarketId(uint256)`                       | constructor arguments refused: minimum outside 1e18 to 10e18, comptroller zero or without code or oracle, market id 0                                                                                                         |
| `MoonwellEnableMarketFuseVaultUnderlyingMToken(address)`, `MoonwellBorrowFuseVaultUnderlyingMToken(address)`                               | the vault's own underlying mToken cannot be enabled / borrowed                                                                                                                                                                |
| `MoonwellBorrowFuseVaultUnderlyingMTokenIsCollateral(address)`                                                                             | a borrow while the vault is a member of the market of its underlying mToken                                                                                                                                                   |
| `MoonwellBorrowFuseMTokenOfAnotherComptroller(address,address,address)`, `MoonwellHealthCheckComptrollerMismatch(uint256,address,address)` | the mToken of the borrowed asset belongs to another comptroller / two comptrollers in one `execute` for one market                                                                                                            |

### Venus refusals: revert text, not error codes

The Venus vToken reverts with a text where Compound V2 returned a code for `mint`, `redeemUnderlying` and `borrow`, so
the `...MintFailed`, `...BorrowFailed` and `...RedeemFailed` paths of the fuses did not fire in any test. Venus still
returns codes for interest-accrual failures and `repayBorrow` (research read, no test), so the `...RepayFailed` path
remains possible. `exitMarket` is the one refusal measured as a code (12 and 14): it reverts with
`MoonwellEnableMarketFuseExitMarketFailed(vToken, code)`. In every case the whole `execute` reverts and the position is left untouched.
Observed (each asserted on the full revert data by its test):

| Venus revert text                                     | Case                                                                                            | Test                                                                   |
| ----------------------------------------------------- | ----------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| `math error`                                          | borrow without collateral, borrow with the deposit not entered, borrow above the limit          | `VenusRefusalsForkTest.testBorrowWithoutCollateralOrAboveLimitReverts` |
| `math error`                                          | withdrawal of collateral that secures debt                                                      | `testWithdrawalOfCollateralSecuringDebtReverts`                        |
| `math error`                                          | ALPHA exit above the market cash                                                                | `testAlphaExitAboveMarketCashReverts`                                  |
| `market supply cap reached`, `market supply cap is 0` | supply above the cap, supply with cap set to 0                                                  | `testSupplyCapReverts`                                                 |
| `market borrow cap reached`                           | borrow above the cap                                                                            | `testBorrowCapReverts`                                                 |
| `action is paused`                                    | mint, redeem, borrow or repay paused (reads and the market refresh keep working)                | `testPausedActionsRevertAndReadsKeepWorking`                           |
| `action is paused`                                    | `enterMarkets` while the ENTER_MARKET action is paused: Venus reverts with the text, not a code | `VenusSoftSpotsForkTest.testEnterMarketsRefusalByVenusIsPinned`        |
| `BEP20: transfer amount exceeds balance`              | repay with `type(uint256).max` when the vault holds less than the debt (the USDT token reverts) | `VenusBorrowForkTest.testRepayMaxWithoutFundsReverts`                  |

Caps, pauses and the treasury fee are set in the tests by mocking the Venus access control answer or by calling as the
comptroller admin; Venus governance can change them at any time.

### Instant withdraw

`PlasmaVault` walks the configured instant-withdraw fuses while some of the requested amount is still missing
(`left != 0`), skips removed fuses and calls each one by `delegatecall`
(`PlasmaVaultMarketsLib.sol:213`, `:217`, `:226-228`; the vault writes the missing amount into `params[0]`, `:224`).
The Moonwell supply fuse reads **before** its `try` block (`MoonwellSupplyFuse.sol:222-278`):
the substrate lookup (`:222-223`), the read of the vault's underlying `asset()` (`:229`), `balanceOfUnderlying` (`:233`),
`getCash` (`:241`), `checkMembership` (`:253`), the position read of the health factor (`getAssetsIn`, `borrowBalanceStored`
and, for a market with debt, `borrowBalanceCurrent`, the venue oracle price and `getAccountLiquidity`, `:260-265`) and the
price read of the cap (`:272-278`). Those reads are not caught by the fuse; the redeem itself is inside the `try`
(`:317`), and the health factor check after the redeem is outside it again (`:297-299`). What the vault does with a
failure is decided by the revert data: the vault **skips** an entry whose fuse reverted **with data** (it emits
`InstantWithdrawalFuseFailed` with the error selector and moves on to the next entry), and it **reverts the whole
withdrawal only on an empty revert** (`FailedInnerCall`). A `getCash` that reverts with data is covered by the Venus
suite: the vault skips the entry with `InstantWithdrawalFuseFailed`, the second entry pays, and with the Venus entry alone
the user withdrawal reverts (`VenusInstantWithdrawForkTest.testReadFailureBeforeTryIsSkippedByVaultAndNextEntryPays`,
`testReadFailureBeforeTryWithVenusEntryAloneRevertsUserWithdrawal`). The empty-revert case is code only.

What the Venus tests show of the redeem itself:

- The request is **clamped to the position and, on this path only, to the vToken cash**: a vToken redeems in full or not
  at all, so the fuse asks for at most `getCash()`. With 5,000 USDT of cash left in vUSDT, one entry pays exactly the
  market cash and a **second entry pays the rest**
  (`VenusInstantWithdrawForkTest.testInstantWithdrawTakesMarketCashAndNextEntryPaysTheRest`; the second entry is a
  test-only fuse). The ALPHA exit is not clamped to cash (`testAlphaExitAboveMarketCashReverts`).
- A refused or reverted redeem **inside** the `try` becomes `MoonwellSupplyExitFailed`: for a paused redeem
  (`testInstantWithdrawWithRedeemPausedIsReportedAndNextEntryPays`) and for collateral securing debt
  (`testInstantWithdrawOfCollateralSecuringDebtIsRefusedAndNextEntryPays`); the next entry then pays.
- With a **single** entry a paused redeem makes the user withdrawal revert: the fuse swallows the redeem, the vault is
  left without USDT and the USDT transfer to the user reverts with `BEP20: transfer amount exceeds balance`
  (`testInstantWithdrawWithRedeemPausedRevertsUserWithdrawal`). There is no silent zero.
- A plain instant withdraw pays from Venus (`testInstantWithdrawPaysFromVenus`).
- **Treasury fee (soft spot 3).** Venus pays `(1 − treasuryPercent)` of a redeem while the fuse reports the whole amount,
  and the vault re-reads its base balance after each entry. With a 1% fee, zero idle assets and the Venus entry alone,
  `withdraw(30_000e18)` reverts with `BEP20: transfer amount exceeds balance`
  (`testTreasuryFeeWithVenusEntryAloneRevertsUserWithdrawal`); with a second entry it succeeds and the second entry pays
  the gap (`testTreasuryFeeIsCoveredByNextEntry`). The fee lowers the vault value for every holder. `redeem` and `withdraw`
  with a released-request reserve are not affected by the revert (code only). **Operator rules:** always configure a
  second entry (or keep idle assets), monitor `treasuryPercent` (alert on `NewTreasuryPercent`) and remember that a change
  takes effect at once.
- **Health on the instant path (soft spot 8, narrowed by the minimum health factor).** With the minimum at `1e18` (this suite) the
  behaviour of the venue alone shows: Venus refuses only a redeem that would leave a shortfall at the collateral factor,
  and on the core pool that factor equals the liquidation threshold. A user `withdraw` sized from `getAccountLiquidity`
  was paid by one exit and left the account with about 40 USD of liquidity, from about 39,954 USD (0.1% of it; the test asserts below 0.2%), without a
  revert or a failure event (`testInstantWithdrawOfEnteredCollateralDownToTheBorrowLimit`). Interest accrual over time or a
  small price move can then make the account liquidatable at a 10% incentive paid by the remaining holders (the liquidation
  was not run). With a real `MIN_HEALTH_FACTOR` the same withdrawal is capped at the headroom above the minimum and the next entry
  pays the rest, or the entry returns without redeeming when there is no headroom (see _Minimum health factor_). The same
  class exists in other lending supply fuses (Aave V3: IL-9860, not changed by this PR).

## Valuation on Venus

The isolated position in the Venus core pool is the **whole vault account**: one account, shared collateral, and a
liquidator may seize any deposit that is enabled as collateral against any debt. The vault stays in the core pool
(pool id 0) because no fuse calls `enterPool` (code; the research note lists 16 further e-mode pools).

The fuse values the account as **`max(0, C + F − D)`**: `C` is deposit that is enabled as collateral, `F` is deposit that
is not enabled, `D` is debt, all at vault middleware prices. It is a plain floor over the market, which satisfies the
rule that an underwater account is worth 0, never less, and never reverts. This formula was chosen and kept; no
separate Venus balance fuse exists.

- A solvent account with free deposit next to debt is valued at supply minus debt
  (`VenusBalanceForkTest.testSolventAccountWithFreeSupplyIsValuedAtSupplyMinusDebt`).
- **Example.** C = 1 BTCB priced at 1,000 USD, D = 20,000 USDT, F = 15,000 USDC. Then `C + F − D` is negative and the market
  is valued at **0** (`testUnderwaterAccountWithFreeSupplyIsValuedAtZero`). The alternative `F + max(0, C − D)` would give
  the free deposit, about **15,022 USDT** for 15,000 USDC, because the middleware prices USDC about 0.15% above USDT in the
  test (figures from one run of `VenusBalanceForkTest` at fork offset +47, not a bound). A deposit that is not enabled as collateral cannot be seized by Venus, so the real value of that account is higher
  than the NAV; the error is always downward. **Operator advice: do not keep free (not enabled) deposit next to debt.**
  The two formulas agree while the account is solvent.
- The underwater state in the test is produced by replacing the BTCB price source of the vault middleware, while Venus
  keeps its own prices; no real Venus liquidation was run.
- **Price difference.** Venus liquidates by its own oracle (ResilientOracle) and the vault values by its middleware.
  Research read at the block below: the two prices differed by 0.005% (USDT), 0.001% (USDC), 0.06% (BTC) and below 0.001%
  (BNB). Monitor the health off-chain with Venus's own numbers.
- **Bad debt** is not written into the vToken exchange rate (read in Venus source), so the value of a deposit does not
  show it.

## Known soft spots

The points below are described instead of fixed. Each has an operator rule and
something to monitor.

| #   | Behaviour                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          | Effect                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          | Operator rule / monitoring                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          | Proof                                                                                                                                                                                                                                                         |
| --- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | **A refused `exitMarket` or `enterMarkets` reverts the whole call** (`MoonwellEnableMarketFuse.sol:157-161` and `:113-120`) with the vendor code, so one refused token in a batch undoes the others (all or nothing). On Venus the tested `enterMarkets` refusal is a revert with a text (a paused action), not a code                                                                                                                                                                             | a batch that mixes a refusable token with others changes the membership of none of them; the memberships stay as they were (the cautious direction). An `exitMarket` that Venus refuses by a revert text, for example while its action is paused, also reverts the fuse call (Venus source reasoning, research read, no test)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   | send tokens that may be refused in their own call; after a change check `checkMembership` on the comptroller                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | `VenusSoftSpotsForkTest.testExitMarketRefusalRevertsWithVenusCode` (two refusals with codes 12 and 14, memberships unchanged); `VenusEnableMarketForkTest.testExitBatchIsAllOrNothingOnRealState`                                                             |
| 2   | **Repay above the debt**: Venus takes only the debt, but event and return value carry the requested amount (`MoonwellBorrowFuse.sol:182`, `:192`)                                                                                                                                                                                                                                                                                                                                                  | funds are safe and the allowance returns to 0, but indexers and `exitTransient` chains see a wrong amount                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | take the real amount from Venus's `RepayBorrow` event                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | `testOverpaidRepayReportsRequestedAmount`; transient output `VenusBorrowForkTest.testBorrowEnterAndExitTransient`                                                                                                                                             |
| 3   | **Treasury fee** (`treasuryPercent` of the comptroller, 0 at the research block). A redeem pays only `(1 − fee)` of the requested amount, and the fuse reports the requested amount                                                                                                                                                                                                                                                                                                                | at 1% a withdrawal of 10,000 USDT delivers 9,900 while the event says 10,000; the rest of the deposit is valued without any fee. **A user `withdraw` with the Venus entry alone reverts**: the vault pulls once, for the amount plus 10 wei, Venus pays 99% of it and the transfer to the user fails with `BEP20: transfer amount exceeds balance` (with zero idle assets and a 1% fee, `withdraw(30_000e18)`; it fails whenever the fee on the pulled amount is above the 10 wei margin). A second entry covers the gap (30,000e18 + 10 pulled, 29,700e18 + 9 paid by Venus, 300e18 paid by the second entry); the fee is then lost to the vault and lowers the share price for every holder. `redeem` pulls 2% more and retries, and `withdraw` with a released-request reserve is handled by the same pull rules, so both succeed and spread the fee over all holders (code, `PlasmaVault.sol:812-842`, `:1630-1642`, `:1876-1879`; no test) | **always configure a second instant-withdraw entry** (or keep idle assets) behind the Venus entry; monitor `treasuryPercent` and alert on the comptroller event `NewTreasuryPercent`: the fee takes effect immediately, for the next redeem; fixing the reporting would need Venus-only code. Who may set the fee, and after what delay, was not established                                                                                                                                                                                                                        | `testTreasuryFeeIsNotReflectedInEventOrValuation` (ALPHA path); `VenusInstantWithdrawForkTest.testTreasuryFeeWithVenusEntryAloneRevertsUserWithdrawal`, `testTreasuryFeeIsCoveredByNextEntry`                                                                 |
| 4   | **Revoking a vToken substrate that still has debt**                                                                                                                                                                                                                                                                                                                                                                                                                                                | the debt vanishes from the valuation and the market is overstated by exactly the debt (in the test, USDT debt of 20,000 = +20,000 in market 64); a re-grant restores it                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | repay first, then revoke; do not rely on a guard (there is none, by the no-grant-validation rule)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   | `testRevokedDebtSubstrateOverstatesValue`                                                                                                                                                                                                                     |
| 5   | **Stale Venus oracle**                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | with the Venus feeds 7 days stale only the withdrawal of enabled collateral reverts (`invalid resilient oracle price`); the refresh, the withdrawal of deposit that is not enabled and a repay work. The result concerns a middleware with **direct Chainlink feeds**; with a freshness-checking feed (`ChainlinkGuardedPriceFeed`) the refresh after an action would revert with `StalePrice()`, and a repay or withdrawal could revert together with it (reasoned from the feed, not run)                                                                                                                                                                                                                                                                                                                                                                                                                                                     | nothing to fix on our side for the Venus oracle; know which price path the vault uses                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | `VenusStaleOracleForkTest.testStaleVenusOracleBlocksOnlyCollateralWithdrawal`                                                                                                                                                                                 |
| 6   | **Dust after a full exit**                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | a full exit with `type(uint256).max` leaves dust of at most one vToken unit (asserted, `assertLe(dust, 1)`; about 1.6e8 wei of BTCB per 1e18 in the test); a second full ALPHA exit on the dust reverts with `redeemTokens zero`. On the instant path the same refusal would be caught as `MoonwellSupplyExitFailed` (code only, no test).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      | do not repeat a full ALPHA exit on a closed position                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | `VenusDustExitForkTest.testSecondFullExitOnDustRevertsForAlpha`; `VenusBorrowForkTest.testBtcbCollateralBorrowUsdtPartialAndFullRepay`                                                                                                                        |
| 7   | **`borrow` enters the borrowed market by itself**                                                                                                                                                                                                                                                                                                                                                                                                                                                  | a deposit of the borrowed token becomes collateral                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | expect it; check memberships                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | `VenusBorrowForkTest.testBtcbCollateralBorrowUsdtPartialAndFullRepay`                                                                                                                                                                                         |
| 8   | **Instant withdraw of collateral securing debt.** (a) Venus refuses a redeem that would leave a shortfall. (b) Nothing else checks health: the fuse caps the redeem only by the position and the cash, the vault only by its base balance. On the core pool the collateral factor equals the liquidation threshold, so a user withdrawal that Venus accepts can leave the account with almost no liquidity                                                                                         | (a) the fuse reports `MoonwellSupplyExitFailed`, and the user withdrawal reverts unless idle assets or another entry cover it; the reads before the `try` are outside it (see _Instant withdraw_). (b) In the test a withdrawal sized from `getAccountLiquidity` was paid by one exit with no failure event: the account liquidity fell from about 39,954 USD to about 40 USD (0.1%; the test asserts below 0.2%), so interest accrual over time or a small price move can make the account liquidatable (close factor 0.5, incentive 1.10) and the remaining holders pay for it. The liquidation itself was not run                                                                                                                                                                                                                                                                                                                            | (a) keep idle assets or a second entry; alert on `MoonwellSupplyExitFailed`. (b) while the vault has debt, list the Venus supply fuse for instant withdraw only for supply that is **not** entered as collateral, or keep idle assets or another entry ahead of it, and keep a health buffer that user exits may consume; narrowed by the minimum health factor (IL-9860): with a minimum above 1e18 the entry is capped at the headroom above the minimum and the next entry pays the rest, or it returns without redeeming when there is no headroom, see _Minimum health factor_ | (a) `VenusInstantWithdrawForkTest.testInstantWithdrawOfCollateralSecuringDebtIsRefusedAndNextEntryPays`; (b) `testInstantWithdrawOfEnteredCollateralDownToTheBorrowLimit`                                                                                     |
| 9   | **XVS rewards**: anyone can call `claimVenus` for the vault (research note, Venus source)                                                                                                                                                                                                                                                                                                                                                                                                          | the XVS token lands in the vault with no price; at the research block the XVS supply and borrow speeds were 0 on vUSDT, vUSDC, vBTC, vWBNB and vBNB                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             | monitor XVS balances of the vault; claiming is out of scope                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         | research read, no test                                                                                                                                                                                                                                        |
| 10  | **A venue that refuses redemption blocks exits.** If the venue refuses `redeemUnderlying` (a pause of the redeem action, too little cash, collateral that secures debt), the ALPHA exit reverts (`MoonwellSupplyFuseRedeemFailed(code)` for a code, the venue text for a revert), and an instant-withdraw entry catches the refusal, emits `MoonwellSupplyExitFailed` and pays nothing (`MoonwellSupplyFuse.sol:309-340`). Both follow from the code of the fuse, which is the same on both venues | **Venus:** the pause of the redeem action is proven on the fork. **Moonwell on Base:** whether the deployment has a redeem pause, and who may set it, was **not verified**; nothing here is a statement about that pause. A user withdrawal that depends on the entry then needs another source (a second entry or idle assets); with the entry alone it reverts                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | configure a second instant-withdraw entry or keep idle assets on both markets; alert on `MoonwellSupplyExitFailed`                                                                                                                                                                                                                                                                                                                                                                                                                                                                  | Venus: `VenusRefusalsForkTest.testPausedActionsRevertAndReadsKeepWorking`, `VenusInstantWithdrawForkTest.testInstantWithdrawWithRedeemPausedIsReportedAndNextEntryPays`, `testInstantWithdrawWithRedeemPausedRevertsUserWithdrawal`. Base: no test of a pause |
| 11  | **A substrate without a price source blocks `removeBalanceFuse`.** The balance fuse prices every granted token, also with a zero position, and the vault's dust check inside `removeBalanceFuse` calls `balanceOf()` (`FusesLib.sol:481-499`; the valuation is `MoonwellBalanceFuse.sol:154-162`)                                                                                                                                                                                                  | the removal reverts as long as one granted token has no price, in the same way as every refresh (see _Valuation_)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               | **restore the price source first**, then remove the fuse. Remove the token from the substrates only after its supply and its debt are independently shown to be zero (soft spot 4 shows that removing it hides the position)                                                                                                                                                                                                                                                                                                                                                        | refresh: `VenusBalanceForkTest.testGrantedVTokenWithoutPriceSourceBlocksRefresh`; removal path: code reference only, no test                                                                                                                                  |

## Risks

- **Venus governance** can change supply and borrow caps, pauses, collateral factors and the treasury fee at any time. Caps
  and pauses make the fuse calls revert (tests above); a collateral-factor change closes nothing, it moves the liquidation
  point of the account, and the treasury fee reduces what a redeem pays (soft spot 3). Who holds which lever (timelocks,
  guardian) and whether the Venus contracts can be upgraded was not established here, so treat every one of them as
  possible. An authorised address can also enable a market as
  collateral for an account (`enterMarketForAccount`, Venus source); the ordinary timelock does not hold that permission
  at the research block, who does was not established.
- **Forced liquidation.** Venus can switch on forced liquidation per market (or per user), which lets a liquidator close a
  debt without a shortfall. At the research block it was on for vBUSD only among the 55 markets (research read, chain read,
  no test); none of the four granted vTokens had it. Watch `IsForcedLiquidationEnabledUpdated` and the `...ForUserUpdated`
  event.
- **Pauses.** A pause of a vToken action stops the matching fuse call (tested for mint, redeem, borrow, repay and
  `enterMarkets`); the tests pause by mocking the access control answer, so who may pause in production was not
  established.
- **Bounded oracle.** Next to the ResilientOracle, Venus uses a DeviationBoundedOracle: a borrow and a redeem of entered
  collateral are checked with bounded prices and can be refused while the protection is active (research read of the
  code, no test). A user exit of entered collateral can therefore fail at a moment of price stress.
- **Liquidation** (Venus parameters read at the research block): close factor 0.5 (up to half of a debt per call),
  liquidation incentive 1.10, threshold equal to the collateral factor (0.80 for BTCB, WBNB and USDT, 0.825 for USDC).
  The health of the position must be watched off-chain; the Python SDK has no health reader for Venus. A real liquidation
  was not run, and the loss figures of the security review named above are review results, not reproduced by a test in
  this tree. The check relies on `getAccountLiquidity` weights; if Venus gives the collateral factor and the liquidation
  threshold different values, the weights have to be checked again.
- **Unchecked** (research): vTokens other than USDT, USDC, BTC and WBNB, tokens with a transfer fee, the Venus Liquidator
  contract and the implementation of the Venus oracle. For the second set of assets (ETH, wBETH, SolvBTC, xSolvBTC, U,
  FDUSD) the vToken implementation is the same, but each one needs a price source before it is granted.
- **Code on BNB Chain** is the current code of this repository, including the instant-withdraw cash cap and the health
  factor check; the tests compile the current source and do not use the bytecode that is deployed on Base.
- **Gas.** A refresh of market 64 with four vTokens plus market 7 measured about 203k gas on a warm fork (research); it
  was not measured again after the health factor check, which adds the position read to the refresh of an `execute` that lowered
  the health factor. Contract sizes of the final build (default profile, limit 24,576 bytes): `MoonwellSupplyFuse`
  9,623 bytes (14,953 spare), `MoonwellBorrowFuse` 7,443 (17,133), `MoonwellEnableMarketFuse` 7,385 (17,191),
  `MoonwellBalanceFuse` 5,519 (19,057).

## Venus facts at block 137,008,884

Read with `cast` on 2026-12-02 (label: chain read, research). The Venus facets are verified code.

| Market | Supplied | Supply cap | Borrowed | Borrow cap | Cash    | Collateral factor = liquidation threshold |
| ------ | -------- | ---------- | -------- | ---------- | ------- | ----------------------------------------- |
| vUSDT  | 156.4M   | 600M       | 126.8M   | 450M       | 29.6M   | 0.80                                      |
| vUSDC  | 33.6M    | 180M       | 22.3M    | 324M       | 11.3M   | 0.825                                     |
| vBTC   | 4,801    | 12,000     | 777      | 3,531      | 4,024   | 0.80                                      |
| vWBNB  | 104,520  | 1.4M       | 10,619   | 2.008M     | 93,902  | 0.80                                      |
| vBNB   | 551,323  | 1.4M       | 49,670   | 2.008M     | 501,653 | 0.80                                      |

All nine Venus actions were unpaused on these five markets; close factor 0.5, liquidation incentive 1.10,
`treasuryPercent` 0. Accrual is per block (`block.number`), measured block time 0.45 s. The test base checks the
treasury fee and the cash and cap headroom it relies on in `setUp`, so a drifted Venus state fails a precondition and not
an unrelated test.

## Out of scope

- Native BNB through `vBNB` (a mapping in the fuses or an adapter), isolated pools, e-mode pools (`enterPool`), Venus Flux,
  ERC-4626 wrappers (the ERC-4626 fuses serve those), XVS claiming, VAI, Prime.
- Any change to the Moonwell or Compound V2 code and a redeployment on Base.
- **Deployment** (migrations, deploy, BscScan verification, ipor-abi, the fuse whitelist and its type names) and the
  production price registration are separate tickets.
- **SDK**: encoders for the Moonwell fuses (with an explicit choice between the two supply layouts, a helper for the
  minimum mToken output and the new errors), market 64 in the SDK tables, a warning that the venue may refuse redemption
  and a Venus health reader are follow-up ticket IL-9858; BNB Chain (56) in the SDK is IL-9857. Behaviour that
  an SDK client must know: the health factor error of an `execute` comes from the market refresh at its end, not from
  the action, so a simulation has to run the whole `execute`; an instant withdraw can return without redeeming
  (`MoonwellSupplyExitFailed`) and pay less than requested; the constructors take a third argument and the supply
  `enter` takes a third field; and the errors in _New errors for the SDK_ are declared partly in `MoonwellPositionLib`.
- **Aave V3 and Hyperlend**: IL-9860 names the Aave V3 fuses too; their minimum health factor is not part of this PR.
- VaultValidator: market 64 in the market catalogue and a warning for `vBNB` in the substrates.

## Tests

Fork suites in `test/fuses/venus/` run the real `PlasmaVault` (base asset USDT), its own `PriceOracleMiddleware` with
Chainlink feeds, the four Moonwell fuses (current code, not modified for Venus) on market 64 and the dependency edge to
market 7. They use test-only interfaces and mocks of their own. The Moonwell Base suites in `test/fuses/moonwell/` are
separate; they were adapted to the three-field supply struct and the new errors and extended with the suites listed
under _Moonwell Base suites_.
Expected values are computed from Venus views (`accrueInterest`, then `getAccountSnapshot`) and the vault prices, never
through the fuse, and are checked after each step. Refusals are asserted on the full revert data; the one bare
`expectRevert` is the comptroller-without-code case of `MoonwellBalanceFuseTest`, where the point is that the final check
ran. In the health factor suites the expected revert data is computed by replaying the venue calls in a snapshot.

The last run of `test/fuses/venus` and `test/fuses/moonwell` on the pinned blocks: 220 tests in 31 suites, all passing
(111 in `test/fuses/venus`, 109 in `test/fuses/moonwell`, one of which is an unrelated Fluid claim test).

| Suite                                         | Offset   | Tests | Covers                                                                                                                                            |
| --------------------------------------------- | -------- | ----- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| `VenusForkSmokeTest`                          | +40      | 5     | wiring of all three fuses (market id, comptroller, minimum), health check marker, vToken underlyings, unique underlyings                          |
| `VenusSupplyForkTest`                         | +41      | 7     | supply and withdraw (USDT, USDC, BTCB, WBNB via vWBNB), clamps, transient                                                                         |
| `VenusSupplyAccrualForkTest`                  | +42      | 1     | interest over blocks (uses `vm.roll`, single test)                                                                                                |
| `VenusInstantWithdrawForkTest` (minimum 1e18) | +43      | 10    | instant withdraw path, cash cap, pauses, collateral, treasury fee, borrow limit, failing read before the `try`                                    |
| `VenusBorrowForkTest`                         | +44      | 8     | collateral, borrow, repay, rejects, transient, the borrow fuse's own refusal of an mToken of another comptroller (direct and transient)           |
| `VenusBorrowAccrualForkTest`                  | +45      | 1     | debt over blocks, the vault refresh runs before any helper accrues (single test)                                                                  |
| `VenusRefusalsForkTest`                       | +46      | 6     | Venus refusals                                                                                                                                    |
| `VenusBalanceForkTest`                        | +47      | 7     | floor and the formula, vToken without a price source (also blocks `execute`), in-place balance fuse migration and the refused `removeBalanceFuse` |
| `VenusSoftSpotsForkTest`                      | +48      | 5     | soft spots 1 to 4 (the `exitMarket` refusal as a revert with a code)                                                                              |
| `VenusStaleOracleForkTest`                    | +49      | 1     | stale Venus oracle (uses `vm.warp`, single test)                                                                                                  |
| `VenusDustExitForkTest`                       | +50      | 1     | dust (uses `vm.roll`, single test)                                                                                                                |
| `VenusVBnbForkTest`                           | +51      | 3     | `vBNB`                                                                                                                                            |
| `VenusSupplyMinOutForkTest`                   | +52      | 11    | minimum mToken output, allowance reset, transient inputs, clamp                                                                                   |
| `VenusEnableMarketForkTest`                   | +53      | 7     | enter and exit market codes, all-or-nothing batches, transient variants                                                                           |
| `VenusHealthFactorForkTest`                   | +54      | 22    | health factor: end of `execute`, borrow, ALPHA exit, disable, health-neutral disables and exits, instant withdraw cap, fallback, weights          |
| `VenusDeleverageForkTest`                     | +55      | 5     | below the minimum: withdraw, sell, repay in one `execute`, collateral exit alone refused, flash loan unwind and its size, callback                |
| `VenusVaultAssetVTokenForkTest`               | +56      | 10    | vault whose asset is vUSDT: idle not counted twice, enable and borrow of the vault asset refused, membership guard, instant skip                  |
| `VenusVaultAssetDebtAccrualForkTest`          | +57      | 1     | debt of the vault-asset market accrues before the valuation (uses `vm.roll`, single test)                                                         |
| `VenusHealthFactorAccrualForkTest`            | +58      | 1     | two debt markets after time passes (uses `vm.roll`, single test)                                                                                  |
| `VenusGrowthBelowMinimumForkTest`             | +59      | 1     | below the minimum the debt may not grow at an unchanged health factor                                                                             |
| `VenusAccrualFailureExitForkTest`             | +60, +61 | 2     | an entered market that cannot accrue: debt-free exit passes, indebted vault repays first and then exits                                           |

- **`BSC_PROVIDER_URL`** must be an **archive** BNB Chain endpoint; the suites read it with `vm.envString`, so a missing
  variable fails every suite. The repository holds no endpoint address.
- **Fork block:** `BSC_FORK_BLOCK_BASE` (default: the pinned block 137,008,884, the research block) plus the offset of the
  suite. Offsets +40 to +61 are in use; the Lista suites use 0 to 39 on the same variable. Every
  suite has its own block because suites with the same endpoint and block share one fork backend and a time move
  leaks between them when they run in parallel.
- **`BSC_FORK_BLOCK_BASE` is a local override only.** A public BNB Chain node serves state for about the last 75 minutes
  (10,000 blocks), so without an archive the pinned block is unreachable and a suite can be run on a fresh block
  (`BSC_FORK_BLOCK_BASE` set to a recent block). Such a run is a working check, not the proof; CI never sets the variable
  and runs on the pinned block. Wiring `BSC_PROVIDER_URL` into CI is a separate change.
- Run: `BSC_PROVIDER_URL=<archive endpoint> forge test --match-path 'test/fuses/venus/*.t.sol' -j 1`.

### Moonwell Base suites

The suites in `test/fuses/moonwell/` fork Base with `BASE_PROVIDER_URL`. Suites with the same endpoint and block share
one fork backend, so the suites that warp or roll time each have their own block.

| Suite                                           | Block / kind  | Tests | Covers                                                                                                                                                             |
| ----------------------------------------------- | ------------- | ----- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `MoonwellSupplyFuseMinOutForkTest`              | 22136993      | 13    | minimum mToken output, `Panic(0x32)` on two transient inputs, allowance reset, clamp, mint code                                                                    |
| `MoonwellVendorCodesForkTest`                   | 22136994      | 12    | measured and mocked vendor codes for borrow, repay, enter and exit market (batches), borrow error name                                                             |
| `MoonwellHealthFactorBaseForkTest`              | 22136995      | 6     | minimum 1.15: borrow and collateral exit refused below it, withdraw and repay in one `execute`, instant withdraw cap and no headroom                               |
| `MoonwellVaultAssetMTokenBaseForkTest`          | 22136996      | 3     | vault whose asset is an mToken: enable, borrow and borrow-while-entered refusals                                                                                   |
| `MoonwellSupplyFuseInstantWithdrawCashForkTest` | 52588000      | 6     | instant withdraw cash cap                                                                                                                                          |
| `MoonwellPreCallbackMarketsVaultForkTest`       | 45000000      | 2     | vault build without `takeCallbackMarkets`: callback actions are checked immediately, borrow inside a callback                                                      |
| `MoonwellPositionLibTest`                       | unit, no fork | 34    | the library on a mock venue: before/after rule, deferral and fallback, record per market, highest minimum, cap, every error branch                                 |
| `MoonwellHealthFactorConstructorTest`           | unit, no fork | 9     | constructor validation: minimum range, comptroller zero, without code, without oracle, market id 0, stored values                                                  |
| `MoonwellBalanceFuseTest`                       | unit, no fork | 14    | SafeCast on the price, zero price, floor, the two-argument overload through `delegatecall`, skip of the vault underlying, accrual of its debt, marker, final check |
| supply, borrow flow and claim suites            | 22136992      | 14    | existing suites, adapted to the new ABI (`MoonwellSupplyFuseBaseTest` 7, `MoonwellBorowFlowBaseTest` 6, `MoonwellClaimFuseBaseTest` 1)                             |

Run: `BASE_PROVIDER_URL=<archive endpoint> forge test --match-path 'test/fuses/moonwell/*.t.sol' -j 1`.

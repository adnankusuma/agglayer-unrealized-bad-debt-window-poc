# PoC — Unrealized bad debt defeats VaultBridgeToken solvency gate and yield accounting

Cantina Agglayer bounty (Smart Contracts). Finding YS-1 (Medium ask).

## Bug

`VaultBridgeToken` prices everything off the yield vault's reported
`convertToAssets`: `stakedAssets()` is a raw conversion read,
`backingDifference()` and `yield()` derive from it, the solvency gate in
`_withdrawFromYieldVault` / `_simulateWithdraw` checks the exchange rate of
the actual withdrawal, and `collectYield()` mints the reported excess to
the yield recipient.

The live yield vaults are MetaMorpho V1.1 lending vaults. A lending vault
counts loans at face value plus accrued interest; bad debt enters the
share price only when a liquidation realizes it. Between a borrower's
insolvency and its liquidation there is a window where reported NAV
exceeds recoverable value, and during that window every vbToken solvency
view reads whole:

- `backingDifference()` reports a surplus (the deficit is not readable
  from any vbToken view),
- `yield()` includes interest accrued on the insolvent loan, and the
  collector bot mints it to the recipient,
- the solvency gate passes par exits (it reads the same overstated
  exchange rate it is meant to guard against),
- new deposits mint at par against impaired backing.

When liquidation realizes the bad debt, the gate flips: remaining holders
are frozen (`ExcessiveYieldVaultSharesBurned`) even though the vault still
holds recoverable liquidity, and they bear the full bad debt instead of a
pro-rata share. The same impairment realized one block earlier freezes
everyone immediately and preserves the pro-rata outcome (control test).
The gate's verdict depends on liquidation timing, not on solvency.

The contract's own documentation states the yield vault share price
"MUST NOT decrease (e.g., no bad debt realization)" and that solvency
checks are implemented "for protection" — but the checks read the
face-value price, so they protect only after realization. A direct
MetaMorpho holder loses pro-rata at realization; vbToken's par pricing
plus gate converts that into a first-come-first-served transfer to early
exiters and the yield recipient, plus an exit freeze for the tail.
`VaultBridgeToken` has no unrealized-loss assessment on exit (compare
Yearn v3's `_assess_share_of_unrealised_losses`) and no haircut on
reported NAV.

## Proof

Production-shaped deployment (Part1+Part2+Initializer behind
TransparentUpgradeableProxies), MetaMorpho-shaped vault mock with
two-state accounting (reported face value vs recoverable value,
liquidity-capped withdrawals, fee-accrual semantics). Supply
10,000,000 (alice 5M, bob 5M), vault lends 9M, accrues 100k interest,
500k of the loan book is unrealized bad debt: reported 10,100,000,
recoverable 9,600,000.

- Window: `backingDifference() = (true, 100,000)`, `yield() = 100,000`,
  `maxWithdraw(alice) = 5,000,000`. `collectYield` mints 100,000
  (including interest on the insolvent loan); recipient and alice exit
  at par (100,000 + 5,000,000).
- Realization: backing falls to 4,500,000 against bob's 5,000,000 claim.
  Bob's withdrawal reverts `ExcessiveYieldVaultSharesBurned` although
  the vault holds 4,500,000 of liquidity. Bob bears the full 500,000
  bad debt; the pro-rata control loss is 200,000. Transfer: alice
  +200,000, recipient +100,000, bob −300,000 vs control.
- Control (realize first): `backingDifference() = (false, 400,000)`,
  `collectYield` reverts `NoYield`, par exits revert at the gate.
  Pro-rata outcome preserved.
- Liquidity-capped variant (3M withdrawable): exits drain liquidity at
  par; bob's claim falls to 4,647,887 (loss 352,113 vs 200,000 control).
- Deposit during window: carol deposits 1,000,000 at par while views
  show a surplus; after realization her claim is 963,636 — 36,364
  transferred to incumbents.
- Mint-only: recipient collects but does not exit; the mint alone moves
  95,049 from holders to the recipient.
- Small bad debt (50k): the 1% gate tolerance delays the freeze (exits
  proceed until staked falls to 5,000,000) but the full 50,000 still
  lands on the tail.

Companion cells in the same suite price the surrounding mechanics:
repeat-collect rounding (exact, no drift), donation gate-flip
(donor-negative: boundary donation 304,000, donor net loss 304,000 vs
200,000 pro-rata), migration with uncollected yield (admin-trust;
5-action recovery), fee-accrual timing (MetaMorpho fee netting is exact;
a naive vault would over-mint the full 10,000 pending fee), and drain
with uncollected yield (invariant).

## Run

```
forge test --match-contract StrategyPassTest -vv
```

12/12 pass. The crux cells are `test_Y1b_window_gateDefeated_fullGapToTail`
and `test_Y1control_visibleDeficit_gateFreezes`.

## Honest caveats

No unrealized bad debt exists in the live vaults today (checked
2026-12-07, block 26,579,368: top-200 borrowers across the two funded
vbUSDC markets show worst collateral/borrow ratio 1.189, zero bad debt).
The window opens when collateral falls faster than liquidations realize
it — liquidation is permissionless and incentivized, so the window is
keeper-latency priced (minutes to hours in a crash). Value at stake:
vbUSDC staked 9,527,245 of a 9,647,180 vault (98.8%), vbUSDT 2,428,118
(98.7%), vbWBTC 131.838 (99.99%), vbETH 2,723.51 ETH (39.5%). A 5%
bad-debt event in the vbUSDC vault is a ~482k gap transferable to the
tail. Morpho bad-debt socialization itself is documented for Morpho
suppliers; the defect reported here is vbToken's conversion of pro-rata
socialization into an FCFS transfer plus tail freeze, with solvency
views reporting a surplus throughout. Severity: Medium.

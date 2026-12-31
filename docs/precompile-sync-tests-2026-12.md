# Staking / distribution precompile — EVM ⇄ Cosmos state-sync tests (December 2026)

**Why:** public review of the testnet announcement on r/solidity pointed at the staking precompile
(`0x…0800`) as the first thing to attack. It lets contracts delegate and undelegate from inside the
EVM, and most bugs in such precompiles come from the EVM state and the Cosmos state getting out of
sync. The reviewer proposed three cases:
1. a contract that delegates through the precompile and then reverts,
2. two delegations through it in one transaction,
3. undelegate and redelegate in the same transaction, checking that rewards are not paid twice.

Our chain adds one more reason to test this path. The precompile does not call the staking module
directly. It goes through our own wrapper, `CapEnforcingStakingMsgServer` in
`chain/x/valgate/keeper/staking_msgserver.go`. That wrapper **writes** the §6 daily bond-increase
counter (cap: 50 GMB per validator per day) before every delegate and redelegate. So every case also
has to prove two things about that counter:
- it is charged exactly once;
- it is rolled back together with the EVM revert.

**Code:**
- [`precompile-sync/PrecompileProbe.sol`](../precompile-sync/PrecompileProbe.sol) — the probe contract. It is the delegator, because the precompile accepts only `delegatorAddress == msg.sender`.
- [`run.sh`](../precompile-sync/run.sh) — throwaway local devnet. It drives validators to the cap (54 checks).
- [`run-live.sh`](../precompile-sync/run-live.sh) — live network. It never fills a cap. It **measures** the counter instead: the exact remaining room, to the wei, is found by binary search with `eth_call`. Charged = room before − room after.

## The cases

| # | What the contract does | Must hold |
|---|---|---|
| T1 | delegate, then revert the whole tx | no delegation; balance unchanged; §6 counter **not** charged (the full cap still fits afterwards) |
| T2 | delegate inside a sub-call that reverts, caught with try/catch; the outer tx succeeds | same as T1: the EVM snapshot revert also rolls back the Cosmos delegation **and** the valgate write |
| T3 | two delegates in one tx | counted **cumulatively**; if the second exceeds the cap, the whole tx is refused and the first is rolled back too |
| T4 | first delegate kept, second (over cap) caught | exactly the first is bonded and charged |
| T5 | undelegate + redelegate + claimRewards in one tx | rewards paid **once**: balance increase == pending rewards read in the same tx; undelegate charges nothing; redelegate charges the **destination** once |
| T6 | delegate, then send the whole own balance in the same tx | the EVM already sees the bank debit, so no coins appear from nowhere |
| all | after every tx | EVM balance == bank balance; at the end, total supply unchanged (fixed 100,000,000 GMB) |

## Results

### Local 4-validator devnet — 30.12.2026
- Binary `3fec8e2` built with `chain/gembad/build-gembad.sh`. Its chain code is identical to the live testnet's `85a9adc`.
- cosmos/evm v0.7.4, cap 50 GMB/day.

| Run | Result |
|---|---|
| `run.sh` (drives each validator to the cap) | **54 / 54 PASS** |
| `run-live.sh` (measures the counter) | **51 / 51 PASS** |
| both again with **a6d6849** (Validator Vault patch; run by the GembaPay session, 30.12 23:16 UTC) | **54 / 54** and **51 / 51 PASS** |

Measured values (`run.sh`):
- T5 pending rewards = paid = 196,440,298,509,400 agmb.
- T1: after a reverted 40 GMB, exactly 50 GMB still fit.
- T2: after a reverted-and-caught 40 GMB, exactly 45 still fit (5 had been charged by T5).
- T3: 30 + 30 refused as a whole; 19 + 30 = 49 accepted; +1 refused.
- Total supply 100,000,000 GMB before and after.

### Live testnet 821207 — 30.12.2026, 16:55 UTC (pre-check run)

All four validators had **already used today's full 50 GMB**. Their own auto-compound reinvests up to the cap
every day. So every precompile delegation was
refused with:

> `validator … would add … to its stake today, exceeding the 50000000000000000000/day max bond increase`

This is itself a live confirmation that the §6 cap is enforced on the precompile path (CapEnforcingStakingMsgServer wraps the staking precompile).

The checks that do not need room passed:
- T1 delegate-then-revert: no delegation, balance unchanged.
- T2 caught inner revert: no delegation, balance unchanged in-tx and after.
- T3 over-cap pair refused as a whole.
- EVM == bank after every tx.
- Supply unchanged.

The probe was swept back. `run-live.sh` now aborts up front when a validator has no room. The live
run is scheduled for the window 00:00–03:15 UTC.

### Live testnet 821207 — full run, 31.12.2026 01:12 UTC, binary **a6d6849** — **51 / 51 PASS**

Run at 01:12 UTC, inside the 00:00–03:15 UTC window. This was right after the testnet was upgraded to
`a6d6849` (Validator Vault patch) at height 6,975,420; the same suite had passed 54/54 + 51/51 on a
devnet with that binary first.

- Probe [`0xd116…7f74`](https://testnet.gembascan.io/address/0xd116D3A15B6264fedbb9F49725020c7CB4A67f74)
  (deploy [`0x672e…58e2`](https://testnet.gembascan.io/tx/0x672ea8b08868f499405f817efa02a77486c4519d2b3507049c0be4f40bc558e2)).
- Caller: a throwaway account funded from the founder with test GMB.
- Delegations: 0.01–0.5 GMB. The validators' daily cap is measured, never filled.
- Full transcript: [`precompile-sync-live-2026-12-31.txt`](precompile-sync-live-2026-12-31.txt).

| Test | What happened | Transaction |
|---|---|---|
| T1a | delegateThenRevert(0.4): reverted, nothing bonded, §6 room unchanged (49.50) | [0xa3220936…](https://testnet.gembascan.io/tx/0xa3220936a0a1a2d37d1bfa1a5d36e5ff0e477378051bcc3a87b81564b3cd4244) |
| T1b | delegateTo(0.5): bonded 0.5, §6 charged exactly 0.5 | [0x7061916a…](https://testnet.gembascan.io/tx/0x7061916a95471248227962271d676a7eac04bfbb1c0037fb201847970d0d1a8a) |
| T5 | undelegate 0.05 + redelegate 0.05 + claimRewards in one tx: pending = paid = 6,256,145,563,466 agmb; src not charged; dst charged 0.05 once | [0xa5d734ac…](https://testnet.gembascan.io/tx/0xa5d734ac250aa85152820ce3d45055becaeb8b901d551c96931029bcbd7a948d) |
| T2 | delegate 0.4 in a reverted sub-call, caught: outer tx ok, nothing bonded, balance and §6 room unchanged | [0x73240dfb…](https://testnet.gembascan.io/tx/0x73240dfb15a6c82a6b0c761e91b7f598a7a173e6be8625788db5a1ca258aab42) |
| T3a | delegateTwice(0.2, full room): second over cap → whole tx refused, first rolled back, §6 unchanged | [0xef5ef630…](https://testnet.gembascan.io/tx/0xef5ef6300478482a41a4ba1f66243f6bd186977dcf69fd879c174ea00f55f184) |
| T3b | delegateTwice(0.2, 0.3): bonded 0.5 (read back 1 wei low, see below), §6 charged 0.5 | [0x14ee53e8…](https://testnet.gembascan.io/tx/0x14ee53e889eba19a0dac2c06b6b456c78d8d2cb210029e9eabc88a6e375aae8c) |
| T4 | firstOkSecondCaught(0.3, full room): 0.3 bonded and charged, second refused and caught | [0xe15b3a72…](https://testnet.gembascan.io/tx/0xe15b3a72dc2e3b51b1c3cf450a37063a9870a3111ffe0541b16bcaf5483e5f46) |
| T6 | delegate 0.01 then send the whole balance: in-tx balance already debited, probe empty after (EVM and bank) | [0x184418f0…](https://testnet.gembascan.io/tx/0x184418f0c510902d6063c3d0842d6d7ae8bb32fb6c7678767b464130c5288447) |

After every tx, EVM balance == bank balance. Total supply was 100,000,000 GMB before and after. All
probe delegations were then undelegated (21-day unbonding).

**The 1-wei detail.** The first live pass (01:05 UTC, transcript
[`…-pass1.txt`](precompile-sync-live-2026-12-31-pass1.txt)) scored 47/51 under a strict checker. All 4
misses were the same thing: a delegation read back **1 wei low**:
- T3b on `…u6zhx`: 499999999999999999 instead of 5e17;
- T4 on `…vayp`: 299999999999999999 instead of 3e17.

Every testnet validator has a tokens/shares rate ≠ 1 from past slashing. Cosmos-sdk converts
amount → shares → tokens with truncating integer division, in the pool's favour. The full amount still
left the balance (EVM == bank) and §6 charged the full amount. This is standard SDK rounding, not an
EVM⇄Cosmos desync. The checker now accepts exactly expected−1 wei and labels it.

## Round 2 — the reviewer's next cases (31.12.2026)

The reviewer asked for two more cases:
1. a validator jailed or slashed in the same block you delegate;
2. hitting the daily cap exactly at the boundary.

Both were run against `a6d6849`, the binary the live testnet runs.

### Jail / slash while delegating — [`jail-slash.sh`](../precompile-sync/jail-slash.sh) — devnet, **18 / 18 PASS**

This is destructive (a validator gets jailed and slashed), so it runs on the devnet only.

Setup:
1. The probe holds a 10 GMB delegation to node3's validator.
2. node3 is stopped.
3. From then on the probe sends a 0.5 GMB delegation through the precompile in every block, until the validator is jailed and slashed, and for 5 blocks after.

Result:
- 22 delegations were sent: 16 landed before the slash block, **1 in the slash block (height 32)** and 5 after.
- All 22 executed.
- The validator was jailed and the 1% downtime slash applied. Its tokens/shares rate went from 1.000 to 0.990.

Checks that held:
- The §6 counter was charged exactly the sum: room 40 → 29 GMB for 22 × 0.5.
- EVM balance == bank balance.
- The probe's balance dropped by exactly the delegated sum, apart from dust rewards auto-withdrawn on re-delegation.
- The delegation reads the same in EVM and Cosmos, and equals shares × the post-slash rate (truncated). The pre-slash part lost value; nothing was gained.
- Total supply was unchanged. The slashed stake is redirected to the faucet (x/slashfunds), not minted or burned.
- Undelegating the whole slashed delegation through the precompile works. The unbonding entry holds exactly its value.
- `claimRewards` called by someone else for the probe is refused (delegator must be msg.sender).

### The cap boundary

- **Exact amount boundary:** already covered in round 1, on the devnet and live.
  - The full remaining room fits.
  - +1 wei is refused.
  - 19 + 30 = 49 fits, then +1 is refused.
  - On the live testnet the counter was measured to the wei before and after every tx.
- **Time boundary:** [`chain/x/valgate/daybound_test.go`](../src/chain/x/valgate/daybound_test.go) pins down when the counter rolls over. It is keyed on the block time's **UTC** day (`unix / 86400`):
  - 30 GMB spent at 21:00 UTC still counts at 22:30 UTC (local midnight in Bulgaria resets nothing).
  - The last 20 fit at 23:59:59 UTC, and 1 wei more in that second is refused.
  - At exactly 00:00:00 UTC the full 50 is back.
  - A late charge on day N never leaks into day N+1.
  - The precompile wrapper calls the same `CheckAndRecordDailyBond`, so this covers both paths.
  - `go test ./x/valgate/...`: all daily-cap tests pass.

### All suites against a6d6849 (devnet, 31.12.2026 15:50–15:55 UTC)

| Suite | Result |
|---|---|
| `run.sh` | 54 / 54 |
| `run-live.sh` | 51 / 51 |
| `jail-slash.sh` | 18 / 18 |
| `go test ./x/valgate/...` (incl. `TestDailyBondUTCDayBoundary`) | PASS |

## A footgun worth knowing (not a chain bug)

The distribution precompile's `DecCoin` already returns `amount` as the **truncated integer in base
units** (`NewDecCoinsResponse`: `Amount = coin.Amount.TruncateInt()`). It still carries
`precision: 18`. Dividing by `10**precision`, which is what the field invites, reads every reward as
0. Our first probe made exactly this mistake.

A second trap: `delegationRewards` **reverts** with `no delegation for (address, validator) tuple` when
there is no delegation yet. It does not return an empty array. Wrap it in try/catch.

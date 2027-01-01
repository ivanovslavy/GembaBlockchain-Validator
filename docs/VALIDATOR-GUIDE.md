# Become a GembaChain validator — developer guide

**Network:** gemba-testnet-1 (EVM chain id 821207). Testnet GMB has no market price.
**App:** https://validator.gembachain.io · **Explorer:** https://testnet.gembascan.io
**Status (2027-01-01):** the Validator Vault contracts and the chain support (gembad `a6d6849`) are live on
the testnet; the wizard, automatic unjail, payouts, e-mail alerts and automatic upgrades are live. Addresses: [`contracts/deployments/validator-vault-gemba-testnet-1.json`](../contracts/deployments/).

GEMBA runs the four genesis validators. Anybody else can run one too: you bring the node, and GEMBA lends you
the GMB stake. The stake stays locked in a contract, the **Validator Vault**, that you control. It can only
ever be used for your validator. Whatever the validator earns is yours.

**In short — 6 steps, about 30 minutes, no investment:**
1. MetaMask with the testnet (one click on [gembachain.io](https://gembachain.io)).
2. 10 GMB of gas from the faucet at [gembachain.io/#faucet](https://gembachain.io/#faucet) (sign in with Google or GitHub; once every 24 h).
3. Apply in the wizard at [validator.gembachain.io](https://validator.gembachain.io) → **Launch application** (optional checks raise the stake from 1 000 up to 10 000 GMB).
4. GEMBA opens and funds your Validator Vault.
5. Install the node: `git clone https://github.com/ivanovslavy/GembaBlockchain-Validator.git && cd GembaBlockchain-Validator && ./install.sh` (§3).
6. Paste the node's key into the wizard and sign: the validator is created. Optional: automatic unjail, payouts, updates and alerts (§6).

---

## 1. How it works in one page

```
 GEMBA reserve ──► TreasuryFunder ──► ValidatorTreasury ──(allowance)──► ValidatorVaultFactory ──► ValidatorVault ──► your validator
                                         ▲                                     │                    (operator = the vault)
                                         └──────── GEMBA's share on exit ◄─────┘
 rewards + commission ──────────────────────────────────────────────────────────────────────────► your payout address
```

1. **Apply** at validator.gembachain.io with your wallet. You can start **right away with the minimum
   1 000 GMB**. Optional checks add points: your node measured for 72 hours, a Gemba Verify check of who you
   are (a person or a company), a short knowledge test, a watchdog.
2. **Score → amount.** The app computes points from objective criteria (§4), and the amount of GMB GEMBA lends
   follows from them: 1 000–10 000 GMB.
3. **Vault.** The factory opens a vault for your wallet, funded from the treasury.
4. **Create the validator.** You sign the terms (gas-free, EIP-712). Your wallet then calls
   `createValidator` on the vault with your node's consensus public key. The vault becomes the validator
   operator, and the whole lent amount becomes its self-bond.
5. **Run it.** Rewards and commission go straight to your payout address. You may add your own GMB to the
   stake. GEMBA may add loyalty bonuses.
6. **Leave whenever you want.** `requestExit` starts the 21-day unbonding. After that, `reclaim` sends GEMBA's
   share back to the treasury and keeps your share in the vault for you to withdraw. Your rewards were
   always yours and stay yours.

The chain allows this only for contracts registered in the **ValidatorVaultRegistry**. gembad's staking
precompile refuses `createValidator`/`editValidator` from every other contract, which is upstream cosmos/evm
behaviour. Every other address keeps working exactly as before.

## 2. Requirements

| | minimum | recommended |
|---|---|---|
| computer | Raspberry Pi 5, 4 GB RAM — or any Linux box with 4 cores (x86_64 or arm64) | Raspberry Pi 5, 8 GB RAM, or a 4-core server |
| storage | 64 GB fast microSD (A2, V30/U3 — the class sold for 4K video) | 256 GB NVMe SSD |
| network | stable home broadband; outgoing connections are enough | wired, always on |
| OS | Linux with systemd (Raspberry Pi OS 64-bit, Ubuntu 24.04+, Debian 12+) | |

GEMBA's aim is that anyone can run a validator without an investment: the stake is lent, and the minimum hardware
is a Raspberry Pi. The light profile (§3) keeps the disk use around 10–15 GB.

Questions: the contact form at https://gembachain.io/#contact.

## 3. Install the node

The installer builds gembad from source on your machine (so it matches your libc), installs the bundled
genesis (its sha256 is checked), wires the seeds and the **light profile**, and installs a systemd service:

```bash
git clone https://github.com/ivanovslavy/GembaBlockchain-Validator.git && cd GembaBlockchain-Validator
MONIKER="my-validator" ./install.sh
```

**Light profile** (the defaults in `network.env`). It is what keeps a validator small and out of jail:
- `pruning = custom`, `pruning-keep-recent = 100000`, `pruning-interval = 10`: about 3 days of state;
- `min-retain-blocks = 100000`: about 3 days of blocks, so peers can catch up from you after an outage;
- `tx_index = null`: the explorer indexes transactions, validators don't have to;
- `gemba-disk-guard`: alerts before the disk fills up;
- the JSON-RPC, REST and gRPC servers stay local (127.0.0.1) or off.

**Fast start — automatic.** A new node doesn't replay the chain from block 1, and with the current binary it
couldn't: the network has had coordinated upgrades. The installer starts it from a recent, verified state instead:
1. it reads `https://statesync.gembachain.io/snapshots/latest.json`;
2. downloads the snapshot archive and checks its sha256 and chain id;
3. loads and restores it;
4. checks the block header at that height with a light client against the public RPC (`/rpc`);
5. starts the node, which continues from the backbone.

There is nothing to do by hand. `SNAPSHOT=off ./install.sh` skips it, if you bring your own data. The snapshots
are made by a separate provider node and refreshed every few hours.

**Upgrades — automatic.** The installer runs the node under **cosmovisor** and installs the **upgrade agent**.
Nothing to switch on, and nothing to do at upgrade time:
1. a new node version is announced **on chain**: a software-upgrade proposal (name, block height, commit of this
   public repository), voted by the validators;
2. every 10 minutes the agent on your machine checks for a scheduled upgrade. When there is one, it takes exactly
   that commit, checks that it is on the `main` branch of this repository, **builds gembad from source on your
   machine** (no downloaded binaries) and puts it where cosmovisor expects it;
3. at the upgrade height every node stops at the same block with `UPGRADE NEEDED` (old and new versions must not
   mix); cosmovisor switches to the prepared binary and starts it again, and the chain goes on.

The upgrade height is set well ahead (at least 48 hours on the testnet), so the agent has time to build. Its log:
`~/.cache/gemba-upgrade/agent.log`. An existing node gets it by `git pull && ./install.sh` (same version: no
rebuild, a restart of about 10 seconds). Tested end to end on a 4-validator devnet: governance plan → agent → switch,
same app hash on every node, nobody jailed ([result](../devnet/RESULT-2026-12-31-auto-upgrade.txt)).

Never change `pruning` on a node that is already a validator. Set it before the node becomes one.

**Your node's consensus key** is `config/priv_validator_key.json`. Back it up offline and keep it on
exactly one running machine. Two machines signing with the same key is a **double sign**: 5% of the stake is
burned and the validator is removed for ever (tombstoned).

## 4. Points and the amount GEMBA lends

`amount = 1 000 + 90 × points`, rounded to the nearest 500 GMB, kept within 1 000–10 000.

| criterion | how it is measured | points |
|---|---|---|
| Who you are (optional, recommended) | Gemba Verify: verified person / verified company; not checked = 0 | 10 / 20 |
| Company age | from the company register via Verify: < 1 year / 1–3 years / > 3 years | 0 / 5 / 10 |
| Node stable for 72 h (optional) | the app polls your node's RPC (26657, opened only to the app's IP) every 5 min: in sync > 99% of the time with the same validator key | 25 |
| Watchdog and alerts | your watchdog sends signed heartbeats > 99% of the 72 h, and you confirm a test alert within 12 h | 10 |
| Knowledge test | 20 questions; ≥ 90% passes; you can retake it after 24 h | 10 |
| History as a GembaChain validator | proven with a signature by that validator's operator key, measured on the archive node: > 99% signed over 6 continuous months / 1 year within the last 24 months; a double sign gives 0 | 10 / 25 |

Maximum: company 100 points → 10 000 GMB; person 80 points → 8 000 GMB.

**Required:** only your EIP-712 signature accepting the current terms (validator agreement, GembaChain terms,
privacy policy), given when you create the validator. A new wallet, or a new version of the terms, needs a new
signature. Every check above is optional: with none of them you start at the minimum 1 000 GMB. An applicant
whom Gemba Verify blocks (for example a sanctions match) is refused. To keep the treasury's weekly allowance
for real operators, the app opens at most two vaults per network address per day.

## 5. The Validator Vault — every function

The vault is not upgradeable, and nobody can change its code. Roles:

| who | can | cannot |
|---|---|---|
| **you** (`operator`) | create/edit the validator, unjail, add your own stake, claim rewards, change the payout address (3-day delay), set the unjailer, hand over to another wallet, leave | move GEMBA's stake anywhere but your validator |
| **unjailer** (a key on your node server) | `unjail()` only | anything else |
| **factory** (GEMBA) | add a loyalty bonus; force an exit (agreement breach, long downtime) | touch your rewards or your own stake |
| anyone | `claimRewards()`, `reclaim()`. Both only send coins to where they belong | — |

| function | caller | what it does |
|---|---|---|
| `createValidator(description, commission, consensusPubkey, acceptanceSig)` | operator | checks your EIP-712 acceptance of the current terms. Creates the validator with the lent amount as self-bond (min self-delegation 1 000 GMB), and points the rewards at your payout address. |
| `editValidator(description, commissionRate)` | operator | name, website, contact, details; commission (`-1` keeps it; the chain limits daily changes to `maxChangeRate`) |
| `unjail()` | operator or unjailer | brings the validator back after a downtime jail (10 min minimum on the testnet) |
| `addOwnStake()` payable | operator | adds your GMB. The chain allows +50 GMB per validator per day, shared with bonuses and delegations. |
| `claimRewards()` | anyone | pays pending rewards and commission to the payout address |
| `setUnjailer(address)` | operator | sets the unjail-only key (`0x0` disables it) |
| `schedulePayoutChange(address)` / `applyPayoutChange()` / `cancelPayoutChange()` | operator | the new address takes effect after 3 days. Pending rewards go to the old one first. |
| `proposeOperator(address)` / `acceptOperator(sig)` | operator / new wallet | 2-step handover. The new wallet must sign the terms. |
| `requestExit()` | operator | withdraws the commission, then undelegates everything. Pending rewards go to the payout address. The 21-day unbonding starts. |
| `reclaim()` | anyone, after unbonding | splits what came back pro rata: GEMBA's share → factory → treasury (same tx), your share stays for you |
| `withdrawOwnShare()` | operator | sends your share to you |
| views | | `status()` 0 Funded · 1 Active · 2 Exiting · 3 Closed; `gembaPrincipal()`, `ownPrincipal()`, `currentStake()`, `payout()`, `validatorAddress()`, `acceptanceDigest(signer, docsHash)` |

**Slashing** (downtime 1%, double sign 5%) hits the whole stake. At `reclaim` the loss is shared pro rata
between GEMBA's and your own principal.

**Plain transfers to the vault revert.** GMB enters only through the functions above. A Cosmos bank send
can't be refused by any contract. Coins sent that way are not staked and are split at reclaim like the rest.

### Signing the terms (EIP-712)

```js
const domain = { name: "GembaValidatorVault", version: "1", chainId: 821207, verifyingContract: VAULT };
const types  = { Acceptance: [{ name: "docsHash", type: "bytes32" }, { name: "operator", type: "address" }] };
const sig = await signer.signTypedData(domain, types, { docsHash: await factory.docsHash(), operator: myAddress });
```

`docsHash` is `keccak256` of the terms manifest published at `factory.docsUri()`, which lists every document
with its sha256. Smart-contract wallets sign through ERC-1271.

The contracts are verified on GembaScan (solc 0.8.39, `evm_version osaka`; they contain no Osaka-only opcode).

### Create the validator (ethers v6)

```js
// consensus pubkey: base64 "key" from `gembad comet show-validator --home <node home>`
await vault.createValidator(
  { moniker: "my-validator", identity: "", website: "https://example.org", securityContact: "ops@example.org", details: "" },
  { rate: 10n ** 17n, maxRate: 2n * 10n ** 17n, maxChangeRate: 10n ** 16n },   // 10% / 20% / 1% per day
  "xPBJtwKdv3wBB/eyrMyQh0onreSASsauyyaVYOozS/E=",
  sig,
  { gasLimit: 3_000_000n });
```

## 6. Staying out of jail

The testnet jails a validator that signs fewer than 50 of the last 100 blocks (about 4 minutes down).
The penalty is a 1% slash and a 10-minute jail. Without automation you bring it back yourself: start the node,
wait until it has synced, then **Unjail** in the app (operator wallet). The dashboard shows when it is in jail.

**Automatic unjail (optional, one command).** The app's step "Automatic unjail" (right after creating the
validator, or later from "My validator") gives you the command ready to copy. On the node machine:

```bash
cd ~/GembaBlockchain-Validator && git pull
./setup-watchdog.sh 0xYourVault va_yourApplication
```

It builds the small unjail helper, **creates the unjailer key on that machine** (`/etc/gemba/unjailer.key`,
0600, never printed, never leaves the machine), installs the watchdog and shows only the key's **address**.
Then, in the app: allow that address in your vault (one transaction) and send it 0.5 GMB for gas (one click,
about 50 unjails). The watchdog, every 5 minutes:
- detects a stuck node (no peers, height not moving) → restarts it → waits for sync;
- if the validator is jailed, it calls `vault.unjail()` with the unjailer key. That key can't do anything
  else, so a compromised server can't touch your stake;
- sends a signed heartbeat to the app (off chain, no gas), so the app shows that the automation is alive;
- **pays your rewards out once a day** (`claimRewards()`, at a time fixed per machine) when at least 10 GMB is
  pending. The contract sends them only to your payout address, so the automation cannot redirect them. It
  keeps 0.1 GMB on the key for unjails and skips otherwise. One payout costs about 0.001 GMB of gas.
  `AUTO_CLAIM=off` or `CLAIM_MIN_GMB=25` in front of the command changes it;
- **takes care of the machine:** automatic security updates of the system (unattended-upgrades; never an automatic
  reboot), the system log capped at 300 MB so it can never fill the disk, and the heartbeat reports disk use and a
  pending reboot, so the app warns you by e-mail at 90 % disk or when a security update needs a reboot.

**Statistics in the dashboard** (for every vault, from the chain): signed blocks over the last 24 hours and 7 days,
jails in the last 7 days, the rewards waiting to be paid out, and the recent events (jail, back, payouts, with links).

**E-mail alerts — from our server, nothing to install.** With a confirmed e-mail in your application, the app
watches your vault every minute and writes only when something changes: jailed and back, missing blocks (before a
jail), a payout change was scheduled (3 days to cancel it if it was not you), the automatic unjail is running out
of gas, the watchdog has gone quiet, the node machine's disk is almost full or it needs a reboot, the validator is
leaving (and, if you switch it on, every payout). On by default; each kind can be switched off in
the dashboard ("E-mail alerts") or with the link in every mail.

Re-running the command is safe (same key, same address). To stop it:
`sudo systemctl disable --now gemba-auto-unjail.timer gemba-heartbeat.timer`.

Never run a second copy of the validator "for safety". That is the double sign from §3.

## 7. Leaving, and being removed

- **You leave:** "Stop the validator" (`requestExit()`) — it leaves the set at once and your pending rewards and
  commission are paid out in the same transaction. After the 21-day unbonding **the app settles the vault by
  itself** (`reclaim()`, which anyone may call): GEMBA's share goes back to the treasury, your own stake waits in the
  vault and you get an e-mail. Then "Withdraw my share" (`withdrawOwnShare()`) with your operator wallet.
- **GEMBA removes you** (a breach of the validator agreement, or downtime longer than the agreement allows):
  a 2-of-3 multisig calls `factory.forceExit(vault, reason)`. The money path is identical. Your rewards and
  your own stake are never affected.
- After the vault closes you may apply again.

## 8. Security model

- Vault: immutable, `nonReentrant` on every function that calls out, custom errors and an event on every
  state change. Self-bond = GEMBA's principal, never the balance.
- Treasury: accepts GMB only from the factory and its funder. Pays only the factory, within an allowance per
  period. Its governor is a 2-of-3 multisig with a 48-hour delay.
- Factory: holds no GMB between transactions. Roles are separate: APPROVER (opens vaults), REWARDER (bonuses
  ≤ 50 GMB), ENFORCER (force exit, its own 2-of-3), GUARDIAN (pause only; a pause never blocks an exit), ADMIN
  (2-of-3 + 48 h).
- Chain: one fixed registry address (`0xe22F5c43b43eeAE96Ca037Fc8c8Bb7482117Cfb0`) read from EVM state. Its
  storage slot 0 is the only switch.
- Tests: Foundry unit + fuzz (28), devnet E2E on the real precompiles (32: revert and nested-revert
  rollback, valgate limits, jail/unjail, exit/force exit), Slither, Mythril, precompile-sync 54 + 51.
  An external audit is scheduled for January 2027.

## 9. Reference

Public repository: **https://github.com/ivanovslavy/GembaBlockchain-Validator**. It holds the installer and node
source, the watchdog, the Validator Vault contracts with their tests, the devnet E2E and precompile-sync with
their results, and this guide. The paths below are as in the main (private) repository.


- Contracts: `contracts/src/validators/` · tests: `contracts/test/validators/` · E2E: `security/devnet/vault-e2e/`
- Chain patch: `chain/gembad/gembad-vault-registry.patch` · upgrade plan: `docs/runbooks/validator-vault-upgrade-2026-12.md`
- Design and decisions: `docs/VALIDATOR-VAULT-PLAN.md`
- Chain parameters (testnet): max 150 validators · min self-bond at creation 1 000 GMB · max 10 000 GMB ·
  +50 GMB per validator per day · unbonding 21 days · slashing window 100 blocks, min 50% signed, jail 10 min,
  downtime 1%, double sign 5% · block ≈ 2.4 s

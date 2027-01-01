# GembaChain — run a validator

**GembaChain** (GembaBlockchain) is Bulgaria's first Cosmos EVM L1: CometBFT proof of stake with instant finality
and a full EVM (Solidity, MetaMask, Foundry, ethers/viem). This repository is the public way to run a node and
become a validator on the **testnet** (`gemba-testnet-1`, EVM chain id `821207`). Testnet GMB has no market price.

## Become a validator in 6 steps — no investment (recommended)

You bring the node; GEMBA lends the stake (1 000–10 000 testnet GMB) through a **Validator Vault**, a contract only
you control. The rewards are yours. Everything is guided by the web wizard at
**[validator.gembachain.io](https://validator.gembachain.io)**. About 30 minutes.

1. **Wallet** — MetaMask with the GembaChain testnet (chain id `821207`, RPC `https://rpc1.gembascan.io`); one click on
   [gembachain.io](https://gembachain.io).
2. **Gas** — the faucet at **[gembachain.io/#faucet](https://gembachain.io/#faucet)**: sign in with Google or GitHub and it
   sends **10 GMB** free (once every 24 hours). About 0.1 GMB covers all your transactions.
3. **Apply** — [validator.gembachain.io](https://validator.gembachain.io) → **Launch application**. Apply as a person or a
   company. Optional checks add points (Gemba Verify, a short test, 72 h of node uptime, a watchdog); none is required.
   Everyone starts with **1 000 GMB**; points raise it up to **10 000 GMB**.
4. **Vault** — GEMBA's treasury opens and funds a Validator Vault for your wallet. The stake can only back your
   validator and returns to the treasury when you leave.
5. **Node** — on your Linux machine (a Raspberry Pi 5 with 4 GB is enough):
   ```bash
   git clone https://github.com/ivanovslavy/GembaBlockchain-Validator.git && cd GembaBlockchain-Validator && ./install.sh
   ```
   It builds the node from source, starts it from a verified snapshot and upgrades it automatically (details in §1).
6. **Validator** — paste your node's key (`gembad comet show-validator`) into the wizard and sign. The wizard creates
   the validator from your vault.

Optional, one command shown by the wizard: automatic unjail, a daily payout of the rewards, security updates and
e-mail alerts ([`setup-watchdog.sh`](setup-watchdog.sh), §3). Leaving: "Stop the validator" in the dashboard pays your
rewards out at once; after the 21-day unbonding the vault is settled automatically and your own stake waits for you to
withdraw. Questions: https://gembachain.io/#contact.

## The two ways, side by side

| | **A. With your own GMB** | **B. With GMB lent by GEMBA — Validator Vault** |
|---|---|---|
| stake | your own ≥ 1 000 GMB | GEMBA lends 1 000–10 000 GMB, held in a contract that you control |
| how | `create-validator` from your key | apply at **[validator.gembachain.io](https://validator.gembachain.io)**, then `vault.createValidator` |
| approval | none (permissionless) | none needed for the minimum 1 000 GMB; optional checks (node 72 h, Gemba Verify, test, watchdog) add points, up to 10 000 GMB |
| rewards | yours | yours (paid straight to your payout address) |

Both ways use the same node, installed the same way.

## 1. Install the node

```bash
git clone https://github.com/ivanovslavy/GembaBlockchain-Validator.git && cd GembaBlockchain-Validator
MONIKER=my-validator ./install.sh
```

The installer builds `gembad` **from the bundled source** (`src/chain`, cosmos/evm v0.7.4 + the GembaChain modules
+ four tracked patches), so the binary matches your libc. It installs the sha256-checked `genesis.json` and
dials the backbone as persistent peers. It sets the **light profile**:

- about 3 days of state (`pruning = custom`) and about 3 days of blocks;
- no transaction index;
- `mempool.type = "app"` (required by the EVM mempool);
- a systemd service.

Requirements: minimum a Raspberry Pi 5 with 4 GB RAM and a fast 64 GB microSD (A2, V30/U3), or any 4-core
Linux box; recommended 8 GB RAM and a 256 GB NVMe. Outgoing connections are enough; nothing has to be forwarded.
Questions: the contact form at https://gembachain.io/#contact.

```bash
journalctl -u gembad -f
curl -s localhost:26657/status | jq .result.sync_info        # wait for catching_up=false
```

Fast start is automatic: the installer downloads the latest verified snapshot from
https://statesync.gembachain.io (sha256 + light-client check of the header) and the node continues from there.
`SNAPSHOT=off` skips it.

Set everything before the node becomes a validator. Never change `pruning` on a running validator. Keep
`config/priv_validator_key.json` on **one** machine only, with an offline backup. Two machines signing with the
same key means a double sign: 5% slashed and the validator is removed for ever.

## 2A. Validator with your own GMB

```bash
gembad keys add validator --home ~/.gembad                     # back up the mnemonic offline
gembad tx staking create-validator \
  --amount 1000000000000000000000agmb \
  --pubkey "$(gembad comet show-validator --home ~/.gembad)" \
  --moniker my-validator \
  --commission-rate 0.10 --commission-max-rate 0.20 --commission-max-change-rate 0.01 \
  --min-self-delegation 1000000000000000000000 \
  --chain-id gemba-testnet-1 --from validator --home ~/.gembad \
  --gas auto --gas-adjustment 1.3 --gas-prices 1000000000agmb
```

The chain enforces (`x/valgate`):
- a self-bond between 1 000 and 10 000 GMB at creation;
- `min-self-delegation` ≥ 1 000 GMB;
- at most +50 GMB of new stake per validator per day.

## 2B. Validator through a Validator Vault

Apply at [validator.gembachain.io](https://validator.gembachain.io). GEMBA's factory opens a **Validator Vault** for
your wallet, and the vault itself becomes the validator operator. Its stake can only back your validator, and
goes back to GEMBA's treasury when you stop. Rewards and commission are paid to your payout address. You can add
your own GMB, change the payout address (3-day delay), set an unjail-only key for your watchdog, and leave
whenever you want.

Full guide: [`docs/VALIDATOR-GUIDE.md`](docs/VALIDATOR-GUIDE.md).

| live on gemba-testnet-1 | address |
|---|---|
| ValidatorVaultRegistry (fixed address the node reads) | [`0xe22F5c43b43eeAE96Ca037Fc8c8Bb7482117Cfb0`](https://testnet.gembascan.io/address/0xe22F5c43b43eeAE96Ca037Fc8c8Bb7482117Cfb0) |
| ValidatorVaultFactory | [`0x0580fb89DA05ff6E093905322cF432E191167852`](https://testnet.gembascan.io/address/0x0580fb89DA05ff6E093905322cF432E191167852) |
| ValidatorTreasury | [`0x1D40abBE0e7dc5660FC39b50589d6eD4015616DA`](https://testnet.gembascan.io/address/0x1D40abBE0e7dc5660FC39b50589d6eD4015616DA) |

All addresses: [`contracts/deployments/`](contracts/deployments/).

**Why the node needed a patch.** cosmos/evm refuses `createValidator`/`editValidator` from any caller that has code.
[`src/chain/gembad/gembad-vault-registry.patch`](src/chain/gembad/gembad-vault-registry.patch) allows exactly one more
kind of caller: a contract marked in the registry's storage slot 0, read from the EVM state. Without the registry
the node behaves exactly like upstream. The testnet runs this build (`a6d6849`) since block 6 975 420
(2026-12-31, coordinated halt-height upgrade, about 96 s of downtime).

## 3. Keep it running — automatic upgrades, watchdog, alerts

**Automatic upgrades (always on).** `install.sh` runs the node under cosmovisor and installs the upgrade agent
([`auto/upgrade-agent.sh`](auto/upgrade-agent.sh)). A new version is announced on chain (a software-upgrade proposal
with the commit of this repository); the agent builds exactly that commit from source on your machine, and at the
upgrade height cosmovisor switches to it. The node patch that makes this work,
[`src/chain/gembad/gembad-upgrade-handler.patch`](src/chain/gembad/gembad-upgrade-handler.patch), is inert in every
ordinary build. Rehearsed on a 4-validator devnet: [`devnet/auto-upgrade-rehearsal.sh`](devnet/auto-upgrade-rehearsal.sh).
A node installed some other way (own service, user and directories) moves onto it with
[`auto/migrate-to-cosmovisor.sh <service>`](auto/migrate-to-cosmovisor.sh): one restart, the unit's hardening kept,
automatic rollback if the node does not come back.

**Automatic unjail (optional, one command):** [`setup-watchdog.sh`](setup-watchdog.sh) — the app's wizard gives it
ready to copy. It creates an unjail-only key on your machine (only its address is shown), and the watchdog
restarts a stuck node, waits for sync and calls `vault.unjail()` with that key, which can do nothing else
([`auto/vault-unjail`](auto/vault-unjail/)). Proven live: node stopped → jailed → restarted and unjailed by itself.
The same key pays the rewards out once a day when at least 10 GMB is pending; the contract sends them only to
the operator's payout address. The same command also turns on automatic security updates (no automatic reboot)
and caps the system log, and the heartbeat reports disk use and a pending reboot to the app.

**E-mail alerts** come from validator.gembachain.io (jail, missing blocks, a scheduled payout change, low gas for
the automation, a silent watchdog, a nearly full disk or a needed reboot) — nothing to install. The dashboard shows
statistics for every vault: signed blocks over 24 hours and 7 days, jails, pending rewards and recent events.

[`auto/`](auto/) also holds what the backbone validators run: the disk guard and the chain-halt monitor.

## 4. Tests — what is proven, and how to reproduce it

| suite | what it proves | result |
|---|---|---|
| [`contracts/test/validators`](contracts/test/validators/) (Foundry) | roles, every vault function, the treasury allowance and its closed inflow, the multisig delay and epoch, the pro-rata exit (fuzzed), reentrancy | **28/28** |
| [`devnet/vault-e2e`](devnet/vault-e2e/) — real precompiles, 4-validator devnet | the patch is inert without the registry; unregistered contracts are refused; a revert, or a caught nested revert, after `createValidator` rolls the validator back; valgate limits apply; jail → the unjail-only key unjails; exit and forced exit pay GEMBA's share to the treasury and the operator's share to the operator | **32/32** ([log](devnet/vault-e2e/RESULT-2026-12-30-devnet.txt)) |
| [`precompile-sync`](precompile-sync/) | see below | devnet **54/54** and **51/51**, live testnet **51/51** on `a6d6849` ([report](docs/precompile-sync-tests-2026-12.md), [live transcript](docs/precompile-sync-live-2026-12-31.txt)) |
| reviewer's round 2 | delegations through the precompile while a validator is jailed and slashed (22, one in the slash block); the daily cap's UTC day boundary | `jail-slash.sh` (devnet) **18/18**; day-boundary unit test ([`daybound_test.go`](src/chain/x/valgate/daybound_test.go)) **PASS** |
| static analysis | Slither (no real findings), Mythril (registry, multisig, factory, vault: clean) | |

**precompile-sync** proves that the staking (`0x…0800`) and distribution (`0x…0801`) precompiles keep EVM and
Cosmos state in sync. That includes the `x/valgate` daily bond-increase cap that wraps the staking precompile:
- a delegation reverted with the whole tx, or inside a caught sub-call, leaves no delegation and no cap charge;
- two delegations in one tx count cumulatively and roll back together;
- undelegate + redelegate + claim in one tx pays rewards exactly once;
- the EVM balance always equals the bank balance, and total supply never changes.

`run-live.sh` measures the cap counter to the wei with `eth_call` instead of filling it. Every live check links
its testnet.gembascan.io transaction.

```bash
# unit tests (Foundry; OpenZeppelin v5.1.0)
cd contracts && forge install --no-git OpenZeppelin/openzeppelin-contracts@v5.1.0 foundry-rs/forge-std && forge test
# a throwaway local devnet with the bundled node (build: src/chain/gembad/build-gembad.sh)
PORT_OFFSET=1000 UNBONDING=120s BASE=~/.gembad-vault EVMD=/path/to/gembad bash devnet/up.sh
bash precompile-sync/run.sh                       # see the header of the script for the variables
```

The vault E2E deploys the registry at its fixed address, which requires the registry deployer's key (GEMBA
holds it). Anyone else can run the unit tests and precompile-sync in full, and read the E2E log.

**Verified source.** All seven live contracts are verified on GembaScan (solc 0.8.39, `evm_version = osaka`,
optimizer 200 runs; `contracts/foundry.toml` reproduces the bytecode). None of them contains an Osaka-only
opcode (no `CLZ`; the chain runs Prague).

## Network

| | |
|---|---|
| chain id | `gemba-testnet-1` · EVM `821207` |
| explorer | https://testnet.gembascan.io |
| EVM RPC | https://rpc1.gembascan.io |
| validators | max 150 · self-bond 1 000–10 000 GMB at creation · +50 GMB per validator per day |
| slashing | window 100 blocks · ≥ 50% signed · jail 10 min · downtime 1% · double sign 5% |
| unbonding | 21 days |

License: see [LICENSE](LICENSE). © GEMBA LTD.

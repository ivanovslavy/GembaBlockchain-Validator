# gemba-vault-unjail

The watchdog's unjail for a validator run through a **Validator Vault** (`docs/validators/README.md`).
The validator's operator is the vault contract, so no Cosmos `MsgUnjail` can be signed for it. Instead the
vault's UNJAILER key calls `vault.unjail()`. That key can do nothing else, so a compromised node server cannot
touch the stake.

```bash
go build -trimpath -ldflags "-s -w" -o /usr/local/bin/gemba-vault-unjail .     # Go 1.25.9
install -m 600 -o root /dev/stdin /etc/gemba/unjailer.key <<< "0x…"           # the unjailer private key
gemba-vault-unjail -rpc http://127.0.0.1:8545 -vault 0xYourVault -key-file /etc/gemba/unjailer.key -dry-run
```

Normally `../../setup-watchdog.sh` does all of this: it builds the tool, creates the key with
`-new-key -key-file /etc/gemba/unjailer.key` (prints only the address) and installs the watchdog and the heartbeat
(`-heartbeat -application va_… -height N`, a signed off-chain "alive" message for the app).

`auto-unjail.sh` uses it when `VAULT_ADDRESS` (and optionally `UNJAILER_KEY_FILE`, `EVM_RPC`) is set in
`validator-auto.env`. The node needs JSON-RPC on 127.0.0.1 only (`[json-rpc] enable = true`,
`address = "127.0.0.1:8545"`). It refuses a key file readable by group/others. Exit codes: 0 ok, 1 config,
2 RPC/simulation (not jailed / jail not over / wrong key), 3 mined but reverted.
Tested on the devnet E2E (security/devnet/vault-e2e, `UNJAIL_TOOL=…`): 32/32.

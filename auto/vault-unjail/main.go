// gemba-vault-unjail — the watchdog's unjail for a validator run through a Validator Vault.
//
// A vault validator's operator is a contract, so the Cosmos MsgUnjail cannot be signed for it. The vault
// lets one extra key, the UNJAILER, call vault.unjail() and nothing else. This tool sends exactly that call:
//
//	gemba-vault-unjail -rpc http://127.0.0.1:8545 -vault 0x… -key-file /etc/gemba/unjailer.key [-dry-run]
//
// The key file holds one 0x-prefixed secp256k1 private key, mode 0600, owned by the watchdog's user.
// Exit codes: 0 sent and succeeded (or -dry-run passed), 1 usage/config, 2 RPC/simulation failure,
// 3 transaction mined but reverted.
//
// Two helper modes for setup-watchdog.sh:
//
//	gemba-vault-unjail -new-key -key-file /etc/gemba/unjailer.key   creates the key (0600) and prints ONLY its address;
//	                                                                 an existing file is kept and its address printed
//	gemba-vault-unjail -address -key-file /etc/gemba/unjailer.key    prints the address of an existing key
//	gemba-vault-unjail -heartbeat -api https://validator.gembachain.io -application va_… -height N -key-file …
//	    signs "gemba-validator-heartbeat:<application>:<unix time>:<height>" (EIP-191) and posts it: the app shows
//	    that the watchdog is alive. Nothing is sent on chain, it costs no gas.
//
//	gemba-vault-unjail -claim -vault 0x… -key-file … [-claim-min 10] [-gas-reserve 0.1]
//	    pays the vault's rewards out with claimRewards() — they always go to the operator's payout address, nobody
//	    else can receive them. Only when at least -claim-min GMB is pending, and only if the key keeps at least
//	    -gas-reserve GMB afterwards (unjailing matters more than paying out). Prints "skip: …" otherwise.
//
// The private key is never printed, in any mode.
package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"math/big"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"

	ethereum "github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/accounts/abi"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
)

// bytes4(keccak256("unjail()")), bytes4(keccak256("claimRewards()"))
var (
	unjailSelector = crypto.Keccak256([]byte("unjail()"))[:4]
	claimSelector  = crypto.Keccak256([]byte("claimRewards()"))[:4]
)

var distribution = common.HexToAddress("0x0000000000000000000000000000000000000801")

const readABI = `[
 {"type":"function","name":"validatorAddress","stateMutability":"view","inputs":[],"outputs":[{"name":"","type":"string"}]},
 {"type":"function","name":"delegationTotalRewards","stateMutability":"view","inputs":[{"name":"delegatorAddress","type":"address"}],
  "outputs":[{"name":"rewards","type":"tuple[]","components":[{"name":"validatorAddress","type":"string"},
    {"name":"reward","type":"tuple[]","components":[{"name":"denom","type":"string"},{"name":"amount","type":"uint256"},{"name":"precision","type":"uint8"}]}]},
   {"name":"total","type":"tuple[]","components":[{"name":"denom","type":"string"},{"name":"amount","type":"uint256"},{"name":"precision","type":"uint8"}]}]},
 {"type":"function","name":"validatorCommission","stateMutability":"view","inputs":[{"name":"validatorAddress","type":"string"}],
  "outputs":[{"name":"commission","type":"tuple[]","components":[{"name":"denom","type":"string"},{"name":"amount","type":"uint256"},{"name":"precision","type":"uint8"}]}]}
]`

type decCoin struct {
	Denom     string
	Amount    *big.Int
	Precision uint8
}

func agmb(coins []decCoin) *big.Int {
	t := new(big.Int)
	for _, c := range coins {
		if c.Denom == "agmb" && c.Amount != nil {
			t.Add(t, c.Amount) // the amount is already in agmb; precision only says how many fraction digits were cut
		}
	}
	return t
}

// pendingRewards: what claimRewards() would pay out now (the vault's delegation rewards + the validator's commission)
func pendingRewards(ctx context.Context, c *ethclient.Client, vault common.Address) (*big.Int, error) {
	a, err := abi.JSON(strings.NewReader(readABI))
	if err != nil {
		return nil, err
	}
	call := func(to common.Address, method string, args ...any) ([]byte, error) {
		data, err := a.Pack(method, args...)
		if err != nil {
			return nil, err
		}
		return c.CallContract(ctx, ethereum.CallMsg{To: &to, Data: data}, nil)
	}
	var out struct {
		Rewards []struct {
			ValidatorAddress string
			Reward           []decCoin
		}
		Total []decCoin
	}
	raw, err := call(distribution, "delegationTotalRewards", vault)
	if err != nil {
		return nil, fmt.Errorf("rewards: %w", err)
	}
	if err := a.UnpackIntoInterface(&out, "delegationTotalRewards", raw); err != nil {
		return nil, fmt.Errorf("rewards: %w", err)
	}
	total := agmb(out.Total)
	raw, err = call(vault, "validatorAddress")
	if err != nil {
		return nil, fmt.Errorf("validator address: %w", err)
	}
	var val string
	if err := a.UnpackIntoInterface(&val, "validatorAddress", raw); err != nil {
		return nil, err
	}
	if val != "" {
		var com struct{ Commission []decCoin }
		if raw, err = call(distribution, "validatorCommission", val); err == nil && a.UnpackIntoInterface(&com, "validatorCommission", raw) == nil {
			total.Add(total, agmb(com.Commission))
		}
	}
	return total, nil
}

func gmbToWei(s string) *big.Int {
	f, ok := new(big.Float).SetPrec(256).SetString(s)
	if !ok || f.Sign() < 0 {
		die(1, "bad GMB amount %q", s)
	}
	w, _ := new(big.Float).Mul(f, big.NewFloat(1e18)).Int(nil)
	return w
}

func fmtGMB(w *big.Int) string {
	return new(big.Float).Quo(new(big.Float).SetInt(w), big.NewFloat(1e18)).Text('f', 4)
}

func die(code int, f string, a ...any) {
	fmt.Fprintf(os.Stderr, "gemba-vault-unjail: "+f+"\n", a...)
	os.Exit(code)
}

func loadKey(path string) *ecdsa.PrivateKey {
	st, err := os.Stat(path)
	if err != nil {
		die(1, "key file: %v", err)
	}
	if st.Mode().Perm()&0o077 != 0 {
		die(1, "key file %s is readable by group/others (%v); chmod 600 it", path, st.Mode().Perm())
	}
	b, err := os.ReadFile(path)
	if err != nil {
		die(1, "key file: %v", err)
	}
	k, err := crypto.HexToECDSA(strings.TrimPrefix(strings.TrimSpace(string(b)), "0x"))
	if err != nil {
		die(1, "key file does not hold a valid private key")
	}
	return k
}

// newKey creates the unjailer key in a 0600 file without ever printing it; an existing file is kept.
func newKey(path string) *ecdsa.PrivateKey {
	if _, err := os.Stat(path); err == nil {
		return loadKey(path)
	} else if !errors.Is(err, fs.ErrNotExist) {
		die(1, "key file: %v", err)
	}
	k, err := crypto.GenerateKey()
	if err != nil {
		die(1, "generate key: %v", err)
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		die(1, "create key file: %v", err)
	}
	if _, err := fmt.Fprintf(f, "0x%x\n", crypto.FromECDSA(k)); err != nil {
		f.Close()
		os.Remove(path)
		die(1, "write key file: %v", err)
	}
	if err := f.Close(); err != nil {
		die(1, "write key file: %v", err)
	}
	return k
}

var appID = regexp.MustCompile(`^va_[0-9a-f]{24}$`)

// heartbeat posts one signed "the watchdog is alive" message to the validator app (off chain, no gas).
func heartbeat(api, application string, height uint64, disk int, reboot bool, key *ecdsa.PrivateKey) {
	if !appID.MatchString(application) {
		die(1, "bad -application (va_ followed by 24 hex characters)")
	}
	ts := time.Now().Unix()
	msg := fmt.Sprintf("gemba-validator-heartbeat:%s:%d:%d", application, ts, height)
	payload := map[string]any{"application": application, "ts": ts, "height": height}
	if disk >= 0 && disk <= 100 { // the machine: disk use in % and whether a security update waits for a reboot
		rb := 0
		if reboot {
			rb = 1
		}
		msg += fmt.Sprintf(":%d:%d", disk, rb)
		payload["disk"], payload["reboot"] = disk, rb
	}
	hash := crypto.Keccak256([]byte(fmt.Sprintf("\x19Ethereum Signed Message:\n%d%s", len(msg), msg)))
	sig, err := crypto.Sign(hash, key)
	if err != nil {
		die(1, "sign: %v", err)
	}
	sig[64] += 27
	payload["signature"] = fmt.Sprintf("0x%x", sig)
	body, _ := json.Marshal(payload)
	c := &http.Client{Timeout: 20 * time.Second}
	r, err := c.Post(strings.TrimRight(api, "/")+"/api/heartbeat", "application/json", bytes.NewReader(body))
	if err != nil {
		die(2, "heartbeat: %v", err)
	}
	defer r.Body.Close()
	out, _ := io.ReadAll(io.LimitReader(r.Body, 512))
	if r.StatusCode != 200 {
		die(2, "heartbeat refused (%d): %s", r.StatusCode, strings.TrimSpace(string(out)))
	}
	fmt.Println("heartbeat ok")
}

func main() {
	rpc := flag.String("rpc", "http://127.0.0.1:8545", "EVM JSON-RPC of the local node")
	mkKey := flag.Bool("new-key", false, "create the unjailer key in -key-file (kept if it exists) and print its address")
	showAddr := flag.Bool("address", false, "print the address of the key in -key-file")
	beat := flag.Bool("heartbeat", false, "send one signed heartbeat to -api for -application")
	api := flag.String("api", "https://validator.gembachain.io", "validator app, for -heartbeat")
	application := flag.String("application", "", "application id (va_…), for -heartbeat")
	height := flag.Uint64("height", 0, "the node's current block height, for -heartbeat")
	disk := flag.Int("disk", -1, "with -heartbeat: disk use of the node machine in % (-1 = not reported)")
	reboot := flag.Bool("reboot", false, "with -heartbeat: a security update waits for a reboot")
	claim := flag.Bool("claim", false, "pay the vault's rewards out (claimRewards) to the operator's payout address")
	claimMin := flag.String("claim-min", "10", "with -claim: only when at least this many GMB are pending")
	reserve := flag.String("gas-reserve", "0.1", "with -claim: keep at least this many GMB on the key for unjails")
	vaultHex := flag.String("vault", "", "ValidatorVault address")
	keyFile := flag.String("key-file", "", "file with the unjailer private key (0600)")
	dry := flag.Bool("dry-run", false, "only simulate (eth_call), send nothing")
	timeout := flag.Duration("timeout", 90*time.Second, "overall timeout")
	flag.Parse()
	switch {
	case *mkKey || *showAddr:
		if *keyFile == "" {
			die(1, "usage: -new-key|-address -key-file <file>")
		}
		var k *ecdsa.PrivateKey
		if *mkKey {
			k = newKey(*keyFile)
		} else {
			k = loadKey(*keyFile)
		}
		fmt.Println(crypto.PubkeyToAddress(k.PublicKey).Hex())
		return
	case *beat:
		if *keyFile == "" {
			die(1, "usage: -heartbeat -application va_… -key-file <file> [-api url] [-height n]")
		}
		heartbeat(*api, *application, *height, *disk, *reboot, loadKey(*keyFile))
		return
	}
	if !common.IsHexAddress(*vaultHex) || *keyFile == "" {
		die(1, "usage: -vault 0x… -key-file <file> [-rpc url] [-dry-run]")
	}
	vault := common.HexToAddress(*vaultHex)
	key := loadKey(*keyFile)
	from := crypto.PubkeyToAddress(key.PublicKey)

	ctx, cancel := context.WithTimeout(context.Background(), *timeout)
	defer cancel()
	c, err := ethclient.DialContext(ctx, *rpc)
	if err != nil {
		die(2, "rpc: %v", err)
	}
	chainID, err := c.ChainID(ctx)
	if err != nil {
		die(2, "chain id: %v", err)
	}
	data, what := unjailSelector, "unjail"
	var pending *big.Int
	if *claim {
		data, what = claimSelector, "claimRewards"
		p, err := pendingRewards(ctx, c, vault)
		if err != nil {
			die(2, "read pending rewards: %v", err)
		}
		pending = p
		if pending.Cmp(gmbToWei(*claimMin)) < 0 {
			fmt.Printf("skip: %s GMB pending, below %s GMB\n", fmtGMB(pending), *claimMin)
			return
		}
	}
	msg := ethereum.CallMsg{From: from, To: &vault, Data: data}
	if _, err := c.CallContract(ctx, msg, nil); err != nil {
		if *claim {
			die(2, "simulation refused (is the vault active?): %v", err)
		}
		die(2, "simulation refused (not jailed yet, jail time not over, or not the unjailer): %v", err)
	}
	if *dry {
		fmt.Printf("dry-run ok: %s() would succeed\n", what)
		return
	}
	gas, err := c.EstimateGas(ctx, msg)
	if err != nil {
		die(2, "estimate gas: %v", err)
	}
	nonce, err := c.PendingNonceAt(ctx, from)
	if err != nil {
		die(2, "nonce: %v", err)
	}
	tip, err := c.SuggestGasTipCap(ctx)
	if err != nil {
		tip = big.NewInt(1_000_000_000)
	}
	head, err := c.HeaderByNumber(ctx, nil)
	if err != nil || head.BaseFee == nil {
		die(2, "head: %v", err)
	}
	feeCap := new(big.Int).Add(new(big.Int).Mul(head.BaseFee, big.NewInt(2)), tip)
	if *claim { // unjailing matters more than paying out: keep the reserve on the key
		bal, err := c.BalanceAt(ctx, from, nil)
		if err != nil {
			die(2, "balance: %v", err)
		}
		maxCost := new(big.Int).Mul(new(big.Int).SetUint64(gas*13/10), feeCap)
		if new(big.Int).Sub(bal, maxCost).Cmp(gmbToWei(*reserve)) < 0 {
			fmt.Printf("skip: the key has %s GMB; paying out would leave less than the %s GMB kept for unjails — send it some GMB\n", fmtGMB(bal), *reserve)
			return
		}
	}
	tx := types.NewTx(&types.DynamicFeeTx{ChainID: chainID, Nonce: nonce, GasTipCap: tip, GasFeeCap: feeCap,
		Gas: gas * 13 / 10, To: &vault, Data: data})
	signed, err := types.SignTx(tx, types.LatestSignerForChainID(chainID), key)
	if err != nil {
		die(2, "sign: %v", err)
	}
	if err := c.SendTransaction(ctx, signed); err != nil {
		die(2, "send: %v", err)
	}
	for {
		r, err := c.TransactionReceipt(ctx, signed.Hash())
		if err == nil {
			if r.Status != types.ReceiptStatusSuccessful {
				die(3, "%s tx %s reverted", what, signed.Hash())
			}
			if *claim {
				fmt.Printf("paid out about %s GMB to the payout address: tx %s block %d\n", fmtGMB(pending), signed.Hash(), r.BlockNumber)
			} else {
				fmt.Printf("unjailed: tx %s block %d\n", signed.Hash(), r.BlockNumber)
			}
			return
		}
		select {
		case <-ctx.Done():
			die(2, "no receipt for %s within %v", signed.Hash(), *timeout)
		case <-time.After(2 * time.Second):
		}
	}
}

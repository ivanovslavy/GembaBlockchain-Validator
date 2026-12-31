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
package main

import (
	"context"
	"crypto/ecdsa"
	"flag"
	"fmt"
	"math/big"
	"os"
	"strings"
	"time"

	ethereum "github.com/ethereum/go-ethereum"
	"github.com/ethereum/go-ethereum/common"
	"github.com/ethereum/go-ethereum/core/types"
	"github.com/ethereum/go-ethereum/crypto"
	"github.com/ethereum/go-ethereum/ethclient"
)

// bytes4(keccak256("unjail()"))
var unjailSelector = crypto.Keccak256([]byte("unjail()"))[:4]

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

func main() {
	rpc := flag.String("rpc", "http://127.0.0.1:8545", "EVM JSON-RPC of the local node")
	vaultHex := flag.String("vault", "", "ValidatorVault address")
	keyFile := flag.String("key-file", "", "file with the unjailer private key (0600)")
	dry := flag.Bool("dry-run", false, "only simulate (eth_call), send nothing")
	timeout := flag.Duration("timeout", 90*time.Second, "overall timeout")
	flag.Parse()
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
	msg := ethereum.CallMsg{From: from, To: &vault, Data: unjailSelector}
	if _, err := c.CallContract(ctx, msg, nil); err != nil {
		die(2, "simulation refused (not jailed yet, jail time not over, or not the unjailer): %v", err)
	}
	if *dry {
		fmt.Println("dry-run ok: unjail() would succeed")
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
	tx := types.NewTx(&types.DynamicFeeTx{ChainID: chainID, Nonce: nonce, GasTipCap: tip, GasFeeCap: feeCap,
		Gas: gas * 13 / 10, To: &vault, Data: unjailSelector})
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
				die(3, "unjail tx %s reverted", signed.Hash())
			}
			fmt.Printf("unjailed: tx %s block %d\n", signed.Hash(), r.BlockNumber)
			return
		}
		select {
		case <-ctx.Done():
			die(2, "no receipt for %s within %v", signed.Hash(), *timeout)
		case <-time.After(2 * time.Second):
		}
	}
}

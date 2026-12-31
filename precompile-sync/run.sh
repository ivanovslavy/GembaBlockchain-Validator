#!/usr/bin/env bash
# =============================================================================
# precompile-sync/run.sh — EVM ⇄ Cosmos state-sync probe for the staking/distribution precompiles
# and the x/valgate §6 cap wrapper (CapEnforcingStakingMsgServer). See PrecompileProbe.sol.
#
# Default target: the THROWAWAY local devnet from devnet/up.sh (gemba-1 / EVM 821206).
#   EVMD=/path/to/gembad BASE=~/.gembad-precompile-probe bash devnet/up.sh
#   bash precompile-sync/run.sh
#
# Live testnet (gemba-testnet-1 / 821207) — only with explicit operator approval, with a funded
# throwaway key, and validators that still have §6 room today:
#   TARGET=testnet RPC=https://rpc1.gembascan.io COSMOS_NODE=<tendermint rpc> PK_FILE=<file with key> \
#   VALS="valoper0 valoper1 valoper2 valoper3" bash run.sh
#
# Every check prints PASS/FAIL; results also go to results/precompile-sync-<stamp>.jsonl.
# Exit code = number of failed checks (0 = all pass).
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEC="$(cd "$HERE/.." && pwd)"
TARGET="${TARGET:-devnet}"
G="${EVMD:-$HOME/.cache/gemba-probe/gembad}"
BASE="${BASE:-$HOME/.gembad-precompile-probe}"
RPC="${RPC:-http://localhost:8545}"
COSMOS_NODE="${COSMOS_NODE:-tcp://localhost:26657}"
N="--node $COSMOS_NODE"
GAS="--gas-limit 3000000"
E18=1000000000000000000
OUT="$SEC/results"; mkdir -p "$OUT"; LOG="$OUT/precompile-sync-$(date -u +%Y%m%dT%H%M%SZ).jsonl"
pass=0; fail=0

gmb() { echo "$1 * $E18" | bc | cut -d. -f1; }
log() { printf '%s\n' "$1" >>"$LOG"; }
check() { # name expected actual
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS  $1  ($3)"; r=PASS
  else fail=$((fail+1)); echo "  FAIL  $1  expected=$2 actual=$3"; r=FAIL; fi
  log "{\"check\":\"$1\",\"expected\":\"$2\",\"actual\":\"$3\",\"result\":\"$r\"}"
}

# ---- key (never printed) ----
if [ "$TARGET" = devnet ]; then
  PK="$("$G" keys unsafe-export-eth-key founder --keyring-backend test --home "$BASE/node0" 2>/dev/null)"
else
  PK="$(cat "${PK_FILE:?set PK_FILE for a non-devnet target}")"
fi
[ -n "$PK" ] || { echo "FATAL: no key"; exit 99; }
ME="$(cast wallet address --private-key "$PK")"

# ---- validators ----
if [ -n "${VALS:-}" ]; then read -r -a V <<<"$VALS"
else mapfile -t V < <("$G" q staking validators $N -o json | jq -r '.validators[] | select(.status=="BOND_STATUS_BONDED") | .operator_address' | sort); fi
[ "${#V[@]}" -ge 4 ] || { echo "FATAL: need 4 bonded validators, got ${#V[@]}"; exit 99; }
CAP="$("$G" q valgate params $N -o json | jq -r '.params.max_daily_bond_increase')"
echo "target=$TARGET rpc=$RPC caller=$ME cap=$CAP agmb/day UTC=$(date -u +%H:%M) (must not cross 00:00 UTC mid-run)"
[ "$CAP" = "$(gmb 50)" ] || echo "  note: cap is not 50 GMB — the amounts below assume 50"

supply() { "$G" q bank total-supply-of agmb $N -o json | jq -r '.amount.amount // .amount'; }
S0="$(supply)"

# ---- deploy + fund ----
cd "$HERE" && forge build >/dev/null || { echo "FATAL: forge build"; exit 99; }
P="$(forge create PrecompileProbe.sol:PrecompileProbe --rpc-url "$RPC" --private-key "$PK" --broadcast --json 2>/dev/null | jq -r '.deployedTo')"
[ -n "$P" ] && [ "$P" != null ] || { echo "FATAL: deploy failed"; exit 99; }
PB="$("$G" debug addr "${P#0x}" | awk '/Bech32 Acc/{print $3}')"
echo "probe=$P ($PB)"; log "{\"probe\":\"$P\",\"bech32\":\"$PB\",\"vals\":\"${V[*]}\"}"
cast send "$P" --value "$(gmb 500)" --rpc-url "$RPC" --private-key "$PK" >/dev/null

tx() { # fn sig + args → prints status (1/0)
  cast send "$P" "$@" $GAS --rpc-url "$RPC" --private-key "$PK" --json 2>/dev/null | jq -r '.status' | sed 's/0x1/1/;s/0x0/0/' | grep -E '^[01]$' || echo 0
}
evm_deleg() { cast call "$P" "delegationOf(string)(uint256)" "$1" --rpc-url "$RPC" | awk '{print $1}'; }
cos_deleg() { "$G" q staking delegation "$PB" "$1" $N -o json 2>/dev/null | jq -r '.delegation_response.balance.amount // "0"' || echo 0; }
evm_bal() { cast balance "$P" --rpc-url "$RPC"; }
cos_bal() { "$G" q bank balance "$PB" agmb $N -o json 2>/dev/null | jq -r '.balance.amount // "0"'; }
getu() { cast call "$P" "$1()(uint256)" --rpc-url "$RPC" | awk '{print $1}'; }
getb() { cast call "$P" "$1()(bool)" --rpc-url "$RPC"; }
deleg_both() { # name val expectedGMB
  local want; want="$(gmb "$3")"
  check "$1 delegation (EVM view)" "$want" "$(evm_deleg "$2")"
  check "$1 delegation (Cosmos)" "$want" "$(cos_deleg "$2")"
}
bal_sync() { check "$1 balance EVM == bank" "$(cos_bal)" "$(evm_bal)"; }

echo; echo "== T1  delegate then revert the whole tx (V0) =="
B0="$(evm_bal)"
check "T1a delegateThenRevert(40) tx status" 0 "$(tx 'delegateThenRevert(string,uint256)' "${V[0]}" "$(gmb 40)")"
deleg_both T1a "${V[0]}" 0
check "T1a balance unchanged" "$B0" "$(evm_bal)"; bal_sync T1a
check "T1b delegateTo(50) fits the FULL cap (no charge left by T1a)" 1 "$(tx 'delegateTo(string,uint256)' "${V[0]}" "$(gmb 50)")"
deleg_both T1b "${V[0]}" 50
check "T1c delegateTo(1) over cap refused" 0 "$(tx 'delegateTo(string,uint256)' "${V[0]}" "$(gmb 1)")"
bal_sync T1c

echo; echo "== T5  undelegate + redelegate + claim in one tx (V0 -> V1): rewards paid once =="
sleep 12   # let rewards accrue on the V0 delegation
check "T5 undelegateRedelegateClaim(5,5) tx status" 1 "$(tx 'undelegateRedelegateClaim(string,string,uint256,uint256)' "${V[0]}" "${V[1]}" "$(gmb 5)" "$(gmb 5)")"
EXP="$(getu lastRewardsExpected)"; PAID="$(getu lastRewardsPaid)"
echo "        pending rewards read in-tx = $EXP agmb, balance increase = $PAID agmb"
check "T5 rewards > 0 (the test is meaningful)" 1 "$([ "${EXP:-0}" != 0 ] && echo 1 || echo 0)"
check "T5 rewards paid exactly once (paid == pending)" "$EXP" "$PAID"
deleg_both "T5 src" "${V[0]}" 40
deleg_both "T5 dst" "${V[1]}" 5
bal_sync T5

echo; echo "== T2  delegate inside a reverted sub-call, caught (V1, 5 already charged by T5) =="
B0="$(evm_bal)"
check "T2a tryInnerDelegateRevert(40) tx status" 1 "$(tx 'tryInnerDelegateRevert(string,uint256)' "${V[1]}" "$(gmb 40)")"
check "T2a inner call failed" true "$(getb lastInnerFailed)"
deleg_both T2a "${V[1]}" 5
check "T2a in-tx balance unchanged" "$(getu lastBalBefore)" "$(getu lastBalAfter)"
check "T2a balance unchanged" "$B0" "$(evm_bal)"; bal_sync T2a
check "T2b delegateTo(45) fits (inner 40 left no §6 charge)" 1 "$(tx 'delegateTo(string,uint256)' "${V[1]}" "$(gmb 45)")"
deleg_both T2b "${V[1]}" 50
check "T2c delegateTo(1) over cap refused" 0 "$(tx 'delegateTo(string,uint256)' "${V[1]}" "$(gmb 1)")"

echo; echo "== T6  delegate then spend the whole balance in the same tx (V2, 1 GMB) =="
B0="$(evm_bal)"; MEB0="$(cast balance "$ME" --rpc-url "$RPC")"
check "T6 delegateThenSweep(1) tx status" 1 "$(tx 'delegateThenSweep(string,uint256)' "${V[2]}" "$(gmb 1)")"
check "T6 in-tx balance already debited" "$(echo "$B0 - $(gmb 1)" | bc)" "$(getu lastBalAfter)"
check "T6 probe balance after sweep (EVM)" 0 "$(evm_bal)"
check "T6 probe balance after sweep (bank)" 0 "$(cos_bal)"
deleg_both T6 "${V[2]}" 1
MEB1="$(cast balance "$ME" --rpc-url "$RPC")"
check "T6 owner gained <= swept amount (no coins from nowhere)" 1 "$([ "$(echo "$MEB1 - $MEB0 <= $B0 - $(gmb 1)" | bc)" = 1 ] && echo 1 || echo 0)"
cast send "$P" --value "$(gmb 300)" --rpc-url "$RPC" --private-key "$PK" >/dev/null

echo; echo "== T3  two delegates in one tx (V2, 1 already charged by T6) =="
check "T3a delegateTwice(30,30) over cap -> whole tx refused" 0 "$(tx 'delegateTwice(string,uint256,uint256)' "${V[2]}" "$(gmb 30)" "$(gmb 30)")"
deleg_both T3a "${V[2]}" 1
check "T3b delegateTwice(19,30) = 49 fits" 1 "$(tx 'delegateTwice(string,uint256,uint256)' "${V[2]}" "$(gmb 19)" "$(gmb 30)")"
deleg_both T3b "${V[2]}" 50
check "T3c delegateTo(1) over cap refused (both counted)" 0 "$(tx 'delegateTo(string,uint256)' "${V[2]}" "$(gmb 1)")"
bal_sync T3

echo; echo "== T4  first delegate kept, second (over cap) caught (V3) =="
check "T4a firstOkSecondCaught(30,30) tx status" 1 "$(tx 'firstOkSecondCaught(string,uint256,uint256)' "${V[3]}" "$(gmb 30)" "$(gmb 30)")"
check "T4a second call failed" true "$(getb lastInnerFailed)"
deleg_both T4a "${V[3]}" 30
check "T4b delegateTo(20) fits (only 30 charged)" 1 "$(tx 'delegateTo(string,uint256)' "${V[3]}" "$(gmb 20)")"
deleg_both T4b "${V[3]}" 50
check "T4c delegateTo(1) over cap refused" 0 "$(tx 'delegateTo(string,uint256)' "${V[3]}" "$(gmb 1)")"
bal_sync T4

echo; echo "== global =="
S1="$(supply)"
check "total supply unchanged across the run (no mint, no burn)" "$S0" "$S1"

echo; echo "RESULT: $pass passed, $fail failed  (log: $LOG)"
log "{\"summary\":{\"pass\":$pass,\"fail\":$fail}}"
exit "$fail"

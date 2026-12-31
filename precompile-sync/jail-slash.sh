#!/usr/bin/env bash
# =============================================================================
# precompile-sync/jail-slash.sh — delegating through the staking precompile WHILE the validator is
# being jailed and slashed (asked in public review of the testnet, 12/2026). DEVNET ONLY: it stops a
# validator's node on purpose. Needs a fresh devnet from devnet/up.sh (its slashing is tightened:
# 30-block window, 1% downtime slash, 60 s jail).
#
#   EVMD=/path/to/gembad BASE=~/.gembad-precompile-probe bash devnet/up.sh
#   bash precompile-sync/jail-slash.sh
#
# What it does: the probe holds a delegation to node3's validator; node3 is stopped; from then on the probe
# sends a small delegation in (about) EVERY block until the validator is jailed+slashed and a few blocks
# after — so some land before, some IN, some after the slash block. Then it checks that EVM and Cosmos
# still agree, that the §6 counter was charged exactly the sum of the delegations, that the delegation is
# worth exactly shares × the post-slash rate, that the slashed stake left nothing out of thin air (supply
# unchanged — the slash goes to the faucet via x/slashfunds), and that undelegate + claimRewards from the
# jailed, slashed validator work through the precompile.
#
# NB: the node binary must be NAMED `gembad` (as in up.sh/down.sh): node3 is stopped with
# `pkill -f "gembad start --home $BASE/node3"`, which does not match e.g. `gembad-head start`.
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; SEC="$(cd "$HERE/.." && pwd)"
G="${EVMD:-$HOME/.cache/gemba-probe/gembad}"; BASE="${BASE:-$HOME/.gembad-precompile-probe}"
RPC="${RPC:-http://localhost:8545}"; CRPC="${CRPC:-http://localhost:26657}"; N="--node tcp://${CRPC#http://}"
GAS="--gas-limit 3000000"; E18=1000000000000000000
OUT="$SEC/results"; mkdir -p "$OUT"; LOG="$OUT/precompile-jail-slash-$(date -u +%Y%m%dT%H%M%SZ).jsonl"
pass=0; fail=0
gmb() { echo "$1 * $E18" | bc | cut -d. -f1; }
log() { printf '%s\n' "$1" >>"$LOG"; }
check() { if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS  $1  ($3)"; r=PASS; else fail=$((fail+1)); echo "  FAIL  $1  expected=$2 actual=$3"; r=FAIL; fi
  log "{\"check\":\"$1\",\"expected\":\"$2\",\"actual\":\"$3\",\"result\":\"$r\"}"; }
truth() { check "$1" 1 "$( [ "$2" = 1 ] && echo 1 || echo 0)"; }

PK="$("$G" keys unsafe-export-eth-key founder --keyring-backend test --home "$BASE/node0" 2>/dev/null)"; [ -n "$PK" ] || exit 99
ME="$(cast wallet address --private-key "$PK")"
V3="$("$G" q staking validators $N -o json | jq -r '.validators[]|select(.description.moniker=="gemba-val-3").operator_address')"
[ -n "$V3" ] || { echo "FATAL: no gemba-val-3"; exit 99; }
CAP="$("$G" q valgate params $N -o json | jq -r '.params.max_daily_bond_increase')"
supply() { "$G" q bank total-supply-of agmb $N -o json | jq -r '.amount.amount // .amount'; }
vinfo() { "$G" q staking validator "$V3" $N -o json | jq -r '.validator | "\(.tokens) \(.delegator_shares) \(.jailed // false) \(.status)"'; }

cd "$HERE" && forge build >/dev/null || exit 99
P="$(forge create PrecompileProbe.sol:PrecompileProbe --rpc-url "$RPC" --private-key "$PK" --broadcast --json 2>/dev/null | jq -r '.deployedTo')"
PB="$("$G" debug addr "${P#0x}" | awk '/Bech32 Acc/{print $3}')"
cast send "$P" --value "$(gmb 200)" --rpc-url "$RPC" --private-key "$PK" >/dev/null
echo "probe=$P ($PB)  victim=$V3 (node3)  cap=$CAP"; log "{\"probe\":\"$P\",\"victim\":\"$V3\"}"

evm_deleg() { cast call "$P" "delegationOf(string)(uint256)" "$V3" --rpc-url "$RPC" | awk '{print $1}'; }
cos_deleg() { "$G" q staking delegation "$PB" "$V3" $N -o json 2>/dev/null | jq -r '.delegation_response.balance.amount // "0"'; }
cos_shares() { "$G" q staking delegation "$PB" "$V3" $N -o json 2>/dev/null | jq -r '.delegation_response.delegation.shares // "0"'; }
evm_bal() { cast balance "$P" --rpc-url "$RPC"; }
cos_bal() { "$G" q bank balance "$PB" agmb $N -o json | jq -r '.balance.amount // "0"'; }
fits() { cast call "$P" "delegateTo(string,uint256)" "$V3" "$1" --from "$ME" --rpc-url "$RPC" >/dev/null 2>&1; }
remaining() { local lo=0 hi="$CAP"; fits "$hi" && { echo "$hi"; return; }
  while [ "$(echo "$hi - $lo > 1" | bc)" = 1 ]; do local m; m="$(echo "($lo+$hi)/2" | bc)"; if fits "$m"; then lo="$m"; else hi="$m"; fi; done; echo "$lo"; }

# ---- a delegation that will live THROUGH the slash ----
cast send "$P" "delegateTo(string,uint256)" "$V3" "$(gmb 10)" $GAS --rpc-url "$RPC" --private-key "$PK" >/dev/null
sleep 5
S0="$(supply)"; R0="$(remaining)"; B0="$(evm_bal)"; read -r T0 SH0 J0 ST0 <<<"$(vinfo)"
echo "before: room=$R0 probeBal=$B0 val tokens=$T0 shares=$SH0 jailed=$J0 $ST0"

# ---- stop node3, delegate ~every block until jailed+slashed and 5 blocks after ----
pkill -9 -f "gembad start --home $BASE/node3" 2>/dev/null
echo ">> node3 stopped; delegating 0.5 GMB per block through the precompile ..."
NONCE="$(cast nonce "$ME" --rpc-url "$RPC")"; HASHES=(); AMT="$(gmb 0.5)"; jailed_at=""; last_h=0
for i in $(seq 1 70); do
  h="$(cast block-number --rpc-url "$RPC")"
  if [ "$h" != "$last_h" ]; then
    hx="$(cast send "$P" "delegateTo(string,uint256)" "$V3" "$AMT" $GAS --nonce "$NONCE" --async --rpc-url "$RPC" --private-key "$PK" 2>/dev/null)"
    [ -n "$hx" ] && { HASHES+=("$hx"); NONCE=$((NONCE+1)); }
    last_h="$h"
  fi
  if [ -z "$jailed_at" ]; then read -r _ _ j _ <<<"$(vinfo)"; [ "$j" = true ] && { jailed_at="$h"; echo "   jailed seen at ~height $h after ${#HASHES[@]} txs"; }; fi
  [ -n "$jailed_at" ] && [ "$h" -ge $((jailed_at + 5)) ] && break
  [ "${#HASHES[@]}" -ge 70 ] && break
  sleep 0.5
done
sleep 6

# ---- where did each tx land relative to the slash block? ----
SLASH_H=""; for h in $(seq $((jailed_at - 20)) $((jailed_at + 2))); do
  if curl -s "$CRPC/block_results?height=$h" | jq -e '[.result.finalize_block_events[]? | select(.type=="slash")] | length > 0' >/dev/null 2>&1; then SLASH_H="$h"; break; fi
done
echo "slash event at height: ${SLASH_H:-not found}"
ok=0; bad=0; sum=0; before=0; same=0; after=0
for hx in "${HASHES[@]}"; do
  rc="$(cast receipt "$hx" --rpc-url "$RPC" --json 2>/dev/null)"; st="$(jq -r .status <<<"$rc")"; bn="$(jq -r .blockNumber <<<"$rc" | xargs printf '%d')"
  log "{\"tx\":\"$hx\",\"status\":\"$st\",\"block\":$bn}"
  if [ "$st" = 0x1 ]; then ok=$((ok+1)); sum="$(echo "$sum + $AMT" | bc)"; else bad=$((bad+1)); fi
  if [ -n "$SLASH_H" ]; then if [ "$bn" -lt "$SLASH_H" ]; then before=$((before+1)); elif [ "$bn" -eq "$SLASH_H" ]; then same=$((same+1)); else after=$((after+1)); fi; fi
done
echo "delegations sent=${#HASHES[@]} ok=$ok failed=$bad | before slash block=$before  IN slash block=$same  after=$after"

read -r T1 SH1 J1 ST1 <<<"$(vinfo)"; S1="$(supply)"; R1="$(remaining)"; B1="$(evm_bal)"
echo "after: val tokens=$T1 shares=$SH1 jailed=$J1 $ST1"
check "validator jailed" true "$J1"
truth "validator slashed (tokens/shares rate dropped)" "$(python3 -c "from decimal import Decimal as D,getcontext;getcontext().prec=80;print(1 if D('$T1')/D('$SH1') < D('$T0')/D('$SH0') else 0)")"
truth "a slash event was found and txs landed on both sides of it" "$([ -n "$SLASH_H" ] && [ "$before" -gt 0 ] && [ "$after" -gt 0 ] && echo 1)"
check "every delegation to the jailing/jailed validator executed" "${#HASHES[@]}" "$ok"
check "§6 counter charged exactly the sum of the delegations (10 before + per-block)" "$(echo "$R0 - $sum" | bc)" "$R1"
check "probe balance EVM == bank" "$(cos_bal)" "$B1"
truth "probe balance dropped by the delegated sum (minus only auto-withdrawn dust rewards < 0.001 GMB)" \
  "$(python3 -c "d=$B0-$B1; s=$sum; print(1 if s-10**15 <= d <= s else 0)")"
EV="$(evm_deleg)"; CO="$(cos_deleg)"
check "delegation EVM view == Cosmos" "$CO" "$EV"
truth "delegation == shares × post-slash rate (truncated, ±1 wei)" \
  "$(python3 -c "from decimal import Decimal as D,getcontext;getcontext().prec=80;import math;e=int((D('$(cos_shares)')*D('$T1')/D('$SH1')).to_integral_value(rounding='ROUND_FLOOR'));print(1 if abs(e-int('$EV'))<=1 else 0)")"
truth "delegation < 10 + sum (the pre-slash part lost value; nothing gained)" "$(python3 -c "print(1 if int('$EV') < 10*10**18 + $sum else 0)")"
check "total supply unchanged (slash redirected, not minted/burned)" "$S0" "$S1"

echo ">> undelegate everything from the jailed, slashed validator via the precompile"
D="$(evm_deleg)"
st="$(cast send "$P" "undelegateFrom(string,uint256)" "$V3" "$D" $GAS --rpc-url "$RPC" --private-key "$PK" --json 2>/dev/null | jq -r .status)"
check "undelegate the whole slashed delegation tx status" 0x1 "$st"
check "delegation now 0 (EVM view)" 0 "$(evm_deleg)"; check "delegation now 0 (Cosmos)" 0 "$(cos_deleg)"
UB="$("$G" q staking unbonding-delegation "$PB" "$V3" $N -o json 2>/dev/null | python3 -c "import json,sys;d=json.load(sys.stdin);print(sum(int(e['balance']) for e in d.get('unbond',d).get('entries',[])))" 2>/dev/null)"
truth "unbonding entry holds the slashed delegation's value (±1 wei)" "$(python3 -c "print(1 if abs(int('${UB:-0}') - int('$D')) <= 1 else 0)")"
st="$(cast send 0x0000000000000000000000000000000000000801 "claimRewards(address,uint32)" "$P" 10 $GAS --rpc-url "$RPC" --private-key "$PK" --json 2>/dev/null | jq -r .status)"
log "{\"note\":\"claimRewards called by EOA for the probe must be refused (delegator != msg.sender)\",\"status\":\"$st\"}"
check "claimRewards for someone else refused (delegator must be msg.sender)" 0x0 "$st"
check "probe balance EVM == bank (end)" "$(cos_bal)" "$(evm_bal)"
check "total supply unchanged (end)" "$S0" "$(supply)"
echo; echo "RESULT: $pass passed, $fail failed   (log: $LOG)"
log "{\"summary\":{\"pass\":$pass,\"fail\":$fail,\"slashHeight\":\"${SLASH_H}\",\"before\":$before,\"same\":$same,\"after\":$after}}"
exit "$fail"

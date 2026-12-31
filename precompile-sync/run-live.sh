#!/usr/bin/env bash
# =============================================================================
# precompile-sync/run-live.sh — the same questions as run.sh, on a LIVE network, WITHOUT filling any
# validator's §6 daily cap.
#
# Instead of driving a validator to its cap, it MEASURES the x/valgate counter: "how much can this
# validator still take today" is found exactly (to the wei) by binary search with eth_call on
# delegateTo (a simulation: costs nothing, changes nothing). Charged = remaining_before - remaining_after.
# Real delegations are tiny (0.01–0.5 GMB). The probe needs a balance >= the cap for the simulations
# (otherwise "insufficient funds" would look like "over the cap").
#
#   RPC=https://rpc1.gembascan.io COSMOS_NODE=tcp://localhost:36657 PK_FILE=<throwaway key file> \
#   VALS="valoper0 valoper1 valoper2 valoper3" bash run-live.sh
#
# Caveat: if somebody else delegates to the same validator during the run, that validator's delta is off
# (the run prints every measured value, so such noise is visible). Exit code = failed checks.
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SEC="$(cd "$HERE/.." && pwd)"
G="${EVMD:-$HOME/.cache/gemba-probe/gembad}"
RPC="${RPC:?set RPC}"; COSMOS_NODE="${COSMOS_NODE:?set COSMOS_NODE}"; N="--node $COSMOS_NODE"
PK="$(cat "${PK_FILE:?set PK_FILE}")"; ME="$(cast wallet address --private-key "$PK")"
read -r -a V <<<"${VALS:?set VALS (4 valopers)}"
GAS="--gas-limit 3000000"
E18=1000000000000000000
OUT="$SEC/results"; mkdir -p "$OUT"; STAMP="$(date -u +%Y%m%dT%H%M%SZ)"; LOG="$OUT/precompile-sync-live-$STAMP.jsonl"
pass=0; fail=0
gmb() { echo "$1 * $E18" | bc | cut -d. -f1; }
add() { echo "$1 + $2" | bc; }; sub() { echo "$1 - $2" | bc; }
log() { printf '%s\n' "$1" >>"$LOG"; }
check() {
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS  $1  ($3)"; r=PASS
  else fail=$((fail+1)); echo "  FAIL  $1  expected=$2 actual=$3"; r=FAIL; fi
  log "{\"check\":\"$1\",\"expected\":\"$2\",\"actual\":\"$3\",\"result\":\"$r\"}"
}
txh() { # fn args → "status txhash"
  local j; j="$(cast send "$P" "$@" $GAS --rpc-url "$RPC" --private-key "$PK" --json 2>/dev/null)"
  local s h; s="$(jq -r '.status' <<<"$j" 2>/dev/null | sed 's/0x1/1/;s/0x0/0/')"; h="$(jq -r '.transactionHash' <<<"$j" 2>/dev/null)"
  [ "$s" = 1 ] || [ "$s" = 0 ] || s=0
  echo "$s ${h:-none}"; log "{\"tx\":\"$1\",\"status\":\"$s\",\"hash\":\"${h:-none}\"}"
}
evm_deleg() { cast call "$P" "delegationOf(string)(uint256)" "$1" --rpc-url "$RPC" | awk '{print $1}'; }
cos_deleg() { "$G" q staking delegation "$PB" "$1" $N -o json 2>/dev/null | jq -r '.delegation_response.balance.amount // "0"' || echo 0; }
evm_bal() { cast balance "$P" --rpc-url "$RPC"; }
cos_bal() { "$G" q bank balance "$PB" agmb $N -o json 2>/dev/null | jq -r '.balance.amount // "0"'; }
getu() { cast call "$P" "$1()(uint256)" --rpc-url "$RPC" | awk '{print $1}'; }
getb() { cast call "$P" "$1()(bool)" --rpc-url "$RPC"; }
fits() { cast call "$P" "delegateTo(string,uint256)" "$1" "$2" --from "$ME" --rpc-url "$RPC" >/dev/null 2>&1; }
remaining() { # exact §6 room left today for validator $1 (binary search, to the wei)
  local v="$1" lo=0 hi; hi="$(cast balance "$P" --rpc-url "$RPC")"
  [ "$(echo "$hi > $CAP" | bc)" = 1 ] && hi="$CAP"
  if fits "$v" "$hi"; then echo "$hi"; return; fi
  while [ "$(echo "$hi - $lo > 1" | bc)" = 1 ]; do
    local mid; mid="$(echo "($lo + $hi) / 2" | bc)"
    if [ "$mid" = 0 ] || fits "$v" "$mid"; then lo="$mid"; else hi="$mid"; fi
  done
  echo "$lo"
}
# A delegation reads back up to 1 wei LOW when the validator's tokens/shares rate is not 1 (any validator that
# was ever slashed): the SDK converts amount -> shares -> tokens with truncating integer division, in the
# pool's favour. That is standard cosmos-sdk rounding, not an EVM<->Cosmos desync (the full amount still
# leaves the balance, which the EVM==bank and §6 checks verify). So: exact, or exactly 1 wei below.
dcheck() { # name expected actual
  if [ "$2" != "$3" ] && [ "$(echo "$2 - $3" | bc)" = 1 ]; then
    pass=$((pass+1)); echo "  PASS  $1  ($3 = expected-1 wei: shares->tokens truncation)"
    log "{\"check\":\"$1\",\"expected\":\"$2\",\"actual\":\"$3\",\"result\":\"PASS\",\"note\":\"-1 wei shares rounding\"}"
  else check "$1" "$2" "$3"; fi
}
both() { local w; w="$3"; dcheck "$1 delegation (EVM view)" "$w" "$(evm_deleg "$2")"; dcheck "$1 delegation (Cosmos)" "$w" "$(cos_deleg "$2")"; }
sync() { check "$1 balance EVM == bank" "$(cos_bal)" "$(evm_bal)"; }

CAP="$("$G" q valgate params $N -o json | jq -r '.params.max_daily_bond_increase')"
S0="$("$G" q bank total-supply-of agmb $N -o json | jq -r '.amount.amount')"
echo "live run  rpc=$RPC  caller=$ME  cap=$CAP  UTC=$(date -u +%H:%M)  supply=$S0"
cd "$HERE" && forge build >/dev/null || exit 99
DJ="$(forge create PrecompileProbe.sol:PrecompileProbe --rpc-url "$RPC" --private-key "$PK" --broadcast --json 2>/dev/null)"
P="$(jq -r '.deployedTo' <<<"$DJ")"; [ -n "$P" ] && [ "$P" != null ] || { echo "FATAL deploy"; exit 99; }
PB="$("$G" debug addr "${P#0x}" | awk '/Bech32 Acc/{print $3}')"
echo "probe=$P ($PB) deploy tx=$(jq -r '.transactionHash' <<<"$DJ")"; log "{\"probe\":\"$P\",\"deployTx\":\"$(jq -r '.transactionHash' <<<"$DJ")\",\"vals\":\"${V[*]}\"}"
cast send "$P" --value "$(gmb 58)" --rpc-url "$RPC" --private-key "$PK" >/dev/null
U="$(gmb 0.1)"

# Precondition: every validator needs §6 room today, or every delegation is (correctly) refused and the
# run proves nothing. On the testnet the validators' own auto-compound uses the whole 50 GMB
# every day; the counter rolls over at 00:00 UTC block time. So: run
# between 00:00 and ~03:15 UTC.
for i in 0 1 2 3; do
  if ! fits "${V[$i]}" "$(gmb 1)"; then
    echo "ABORT: validator ${V[$i]} has < 1 GMB of §6 room left today (auto-compound already used it)."
    echo "       Run between 00:00 and 03:15 UTC. Sweeping the probe back to $ME."
    cast send "$P" "sweep()" --rpc-url "$RPC" --private-key "$PK" >/dev/null
    log "{\"abort\":\"no §6 room on ${V[$i]}\"}"; exit 98
  fi
done

echo; echo "== T1  delegate then revert the whole tx (V0) =="
R="$(remaining "${V[0]}")"; echo "        room before: $R"; B0="$(evm_bal)"
read -r s h <<<"$(txh 'delegateThenRevert(string,uint256)' "${V[0]}" "$(gmb 0.4)")"; echo "        tx $h"
check "T1a delegateThenRevert(0.4) tx status" 0 "$s"
both T1a "${V[0]}" 0
check "T1a balance unchanged" "$B0" "$(evm_bal)"; sync T1a
check "T1a §6 counter NOT charged (room unchanged)" "$R" "$(remaining "${V[0]}")"
read -r s h <<<"$(txh 'delegateTo(string,uint256)' "${V[0]}" "$(gmb 0.5)")"; echo "        tx $h"
check "T1b delegateTo(0.5) tx status" 1 "$s"
both T1b "${V[0]}" "$(gmb 0.5)"
check "T1b §6 charged exactly 0.5" "$(sub "$R" "$(gmb 0.5)")" "$(remaining "${V[0]}")"; sync T1b

echo; echo "== T5  undelegate + redelegate + claim in one tx (V0 -> V1): rewards paid once =="
sleep 30
R0="$(remaining "${V[0]}")"; R1="$(remaining "${V[1]}")"; echo "        room before: V0 $R0  V1 $R1"
read -r s h <<<"$(txh 'undelegateRedelegateClaim(string,string,uint256,uint256)' "${V[0]}" "${V[1]}" "$(gmb 0.05)" "$(gmb 0.05)")"; echo "        tx $h"
check "T5 tx status" 1 "$s"
EXP="$(getu lastRewardsExpected)"; PAID="$(getu lastRewardsPaid)"; echo "        pending in-tx = $EXP agmb, paid = $PAID agmb"
check "T5 rewards > 0 (meaningful)" 1 "$([ "${EXP:-0}" != 0 ] && echo 1 || echo 0)"
check "T5 rewards paid exactly once (paid == pending)" "$EXP" "$PAID"
both "T5 src" "${V[0]}" "$(gmb 0.4)"; both "T5 dst" "${V[1]}" "$(gmb 0.05)"
check "T5 undelegate charges nothing on src" "$R0" "$(remaining "${V[0]}")"
check "T5 redelegate charges dst exactly once (0.05)" "$(sub "$R1" "$(gmb 0.05)")" "$(remaining "${V[1]}")"; sync T5

echo; echo "== T2  delegate in a reverted sub-call, caught; outer tx succeeds (V1) =="
R="$(remaining "${V[1]}")"; B0="$(evm_bal)"; echo "        room before: $R"
read -r s h <<<"$(txh 'tryInnerDelegateRevert(string,uint256)' "${V[1]}" "$(gmb 0.4)")"; echo "        tx $h"
check "T2 tx status" 1 "$s"; check "T2 inner call failed" true "$(getb lastInnerFailed)"
both T2 "${V[1]}" "$(gmb 0.05)"
check "T2 in-tx balance unchanged" "$(getu lastBalBefore)" "$(getu lastBalAfter)"
check "T2 balance unchanged" "$B0" "$(evm_bal)"; sync T2
check "T2 §6 counter rolled back with the sub-call" "$R" "$(remaining "${V[1]}")"

echo; echo "== T3  two delegates in one tx (V2) =="
R="$(remaining "${V[2]}")"; echo "        room before: $R"
read -r s h <<<"$(txh 'delegateTwice(string,uint256,uint256)' "${V[2]}" "$(gmb 0.2)" "$R")"; echo "        tx $h"
check "T3a delegateTwice(0.2, room) -> second over cap -> whole tx refused" 0 "$s"
both T3a "${V[2]}" 0
check "T3a §6 nothing charged (first rolled back too)" "$R" "$(remaining "${V[2]}")"
read -r s h <<<"$(txh 'delegateTwice(string,uint256,uint256)' "${V[2]}" "$(gmb 0.2)" "$(gmb 0.3)")"; echo "        tx $h"
check "T3b delegateTwice(0.2, 0.3) tx status" 1 "$s"
both T3b "${V[2]}" "$(gmb 0.5)"
check "T3b §6 both counted (0.5)" "$(sub "$R" "$(gmb 0.5)")" "$(remaining "${V[2]}")"; sync T3

echo; echo "== T4  first delegate kept, second (over cap) caught (V3) =="
R="$(remaining "${V[3]}")"; echo "        room before: $R"
read -r s h <<<"$(txh 'firstOkSecondCaught(string,uint256,uint256)' "${V[3]}" "$(gmb 0.3)" "$R")"; echo "        tx $h"
check "T4 tx status" 1 "$s"; check "T4 second call failed" true "$(getb lastInnerFailed)"
both T4 "${V[3]}" "$(gmb 0.3)"
check "T4 §6 only the first charged (0.3)" "$(sub "$R" "$(gmb 0.3)")" "$(remaining "${V[3]}")"; sync T4

echo; echo "== cleanup: unbond everything the probe delegated (returns to the probe after unbonding_time) =="
for i in 0 1 2 3; do d="$(evm_deleg "${V[$i]}")"; [ "$d" != 0 ] && { read -r s h <<<"$(txh 'undelegateFrom(string,uint256)' "${V[$i]}" "$d")"; echo "  undelegate V$i $d -> status $s tx $h"; }; done

echo; echo "== T6  delegate then spend the whole balance in the same tx (V2, 0.01) =="
B0="$(evm_bal)"
read -r s h <<<"$(txh 'delegateThenSweep(string,uint256)' "${V[2]}" "$(gmb 0.01)")"; echo "        tx $h"
check "T6 tx status" 1 "$s"
check "T6 in-tx balance already debited" "$(sub "$B0" "$(gmb 0.01)")" "$(getu lastBalAfter)"
check "T6 probe balance after sweep (EVM)" 0 "$(evm_bal)"; check "T6 probe balance after sweep (bank)" 0 "$(cos_bal)"
both T6 "${V[2]}" "$(gmb 0.01)"

echo; echo "== global =="
check "total supply unchanged (no mint, no burn)" "$S0" "$("$G" q bank total-supply-of agmb $N -o json | jq -r '.amount.amount')"
echo; echo "RESULT: $pass passed, $fail failed   probe=$P   log=$LOG"
log "{\"summary\":{\"pass\":$pass,\"fail\":$fail,\"probe\":\"$P\"}}"
exit "$fail"

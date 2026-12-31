#!/usr/bin/env bash
# =============================================================================
# auto-upgrade-rehearsal.sh — an AUTOMATIC on-chain upgrade, end to end, on a throwaway local 4-validator
# devnet: governance passes a software-upgrade plan, the upgrade agent on every node builds the new gembad
# from the published source by itself, and at the plan's height cosmovisor switches every node — nobody
# touches a binary.
#
#   OLD=<gembad the nodes run now> COSMOVISOR=<cosmovisor> REPO_URL=<git url of the validator package>
#   COMMIT=<40-hex commit in it> ./devnet/auto-upgrade-rehearsal.sh
#
# DEVNET ONLY: chain-id gemba-1 / EVM 821206 on localhost (devnet/up.sh); it never talks to the live
# testnet. Phases print PASS/FAIL with the raw value; exit code = number of FAILs.
# =============================================================================
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/src"
OLD=${OLD:?set OLD=<gembad binary the nodes start on>}
CV=${COSMOVISOR:?set COSMOVISOR=<cosmovisor binary>}
REPO_URL=${REPO_URL:?set REPO_URL=<git url of the validator package>}
COMMIT=${COMMIT:?set COMMIT=<40-hex commit>}
NAME=${UPGRADE_NAME:-gemba-auto-1}
BASE=${BASE:-$HOME/.gembad-autoupgrade}
CACHE=${AGENT_CACHE:-$HOME/.cache/gemba-upgrade-test/agent}
AGENT="$ROOT/../auto/upgrade-agent.sh"
OFFSET=${UPGRADE_OFFSET:-700}           # blocks from the proposal to the upgrade (~1 s blocks: time for one build)
. "$ROOT/chain/scripts/gemba.params.sh"
N=4; FAILS=0
pass(){ echo "PASS  $*"; }; fail(){ echo "FAIL  $*"; FAILS=$((FAILS+1)); }; info(){ echo "INFO  $*"; }
step(){ echo; echo "=== $* ==="; }
rpcp(){ echo $((26657+$1*100)); }
height(){ curl -s --max-time 3 "localhost:$(rpcp "$1")/status" 2>/dev/null | jq -r '.result.sync_info.latest_block_height // empty' 2>/dev/null; }
apphash(){ curl -s --max-time 3 "localhost:$(rpcp "$1")/block?height=$2" 2>/dev/null | jq -r '.result.block.header.app_hash // empty'; }
btime(){ curl -s --max-time 3 "localhost:$(rpcp "$1")/block?height=$2" 2>/dev/null | jq -r '.result.block.header.time // empty'; }
TX=(--keyring-backend test --chain-id "$COSMOS_CHAIN_ID" --node "tcp://localhost:$(rpcp 0)" --gas auto --gas-adjustment 1.6 --gas-prices "$MIN_GAS_PRICES_NODE" -y -o json)
stop_all(){ pkill -f "cosmovisor run start --home $BASE" 2>/dev/null; pkill -f "gembad start --home $BASE" 2>/dev/null; sleep 2; pkill -9 -f "start --home $BASE" 2>/dev/null; true; }

step "0  devnet on the OLD binary, every node under cosmovisor"
stop_all; rm -rf "$BASE"
EVMD="$OLD" BASE="$BASE" NO_START=1 GOV_FAST=1 bash "$ROOT/../devnet/up.sh" | tail -3
for i in $(seq 0 $((N-1))); do
  H="$BASE/node$i"; mkdir -p "$H/cosmovisor/genesis/bin"; cp "$OLD" "$H/cosmovisor/genesis/bin/gembad"; ln -sfn "$H/cosmovisor/genesis" "$H/cosmovisor/current"
  DAEMON_NAME=gembad DAEMON_HOME="$H" DAEMON_ALLOW_DOWNLOAD_BINARIES=false DAEMON_RESTART_AFTER_UPGRADE=true UNSAFE_SKIP_BACKUP=true \
    nohup "$CV" run start --home "$H" --chain-id "$COSMOS_CHAIN_ID" --evm.evm-chain-id "$EVM_CHAIN_ID" --minimum-gas-prices "$MIN_GAS_PRICES_NODE" \
    --rpc.laddr "tcp://127.0.0.1:$(rpcp "$i")" >"$BASE/node$i.log" 2>&1 &
done
for t in $(seq 1 60); do h=$(height 0); [ "${h:-0}" -ge 3 ] 2>/dev/null && break; sleep 2; done
[ "${h:-0}" -ge 3 ] && pass "devnet producing, height $h, version $("$OLD" version 2>&1 | head -1)" || { fail "devnet did not start"; tail -5 "$BASE/node0.log"; stop_all; exit 1; }

step "1  governance: a software-upgrade plan, all four validators vote yes"
H0=$(height 0); UH=$((H0 + OFFSET))
out=$("$OLD" tx upgrade software-upgrade "$NAME" --upgrade-height "$UH" --upgrade-info "{\"commit\":\"$COMMIT\"}" \
  --title "auto upgrade rehearsal" --summary "no-op upgrade prepared by the agent" --deposit 10000000agmb \
  --no-validate --from val0 --home "$BASE/node0" "${TX[@]}" 2>&1)
info "proposal tx: $(jq -r '.txhash // empty' <<<"$out" 2>/dev/null || echo "$out" | tail -2)"
sleep 4
pid=$("$OLD" query gov proposals --node "tcp://localhost:$(rpcp 0)" -o json 2>/dev/null | jq -r '.proposals[-1].id // empty')
[ -n "$pid" ] && pass "proposal $pid submitted (upgrade \"$NAME\" at height $UH)" || fail "no proposal ($out)"
for i in $(seq 0 $((N-1))); do "$OLD" tx gov vote "$pid" yes --from "val$i" --home "$BASE/node0" "${TX[@]}" >/dev/null 2>&1; done
sleep 26
st=$("$OLD" query gov proposal "$pid" --node "tcp://localhost:$(rpcp 0)" -o json 2>/dev/null | jq -r '(.proposal // .).status')
[ "$st" = "PROPOSAL_STATUS_PASSED" ] && pass "proposal passed" || fail "proposal status: $st"
plan=$("$OLD" query upgrade plan --node "tcp://localhost:$(rpcp 0)" -o json 2>/dev/null)
[ "$(jq -r '(.plan // .).name // empty' <<<"$plan")" = "$NAME" ] && pass "plan scheduled: $(jq -c '(.plan // .) | {name,height,info}' <<<"$plan")" || fail "no plan: $plan"

step "2  the upgrade agent on every node (it builds once from the published source; the others reuse it)"
for i in $(seq 0 $((N-1))); do
  E="$BASE/agent$i.env"; printf 'HOME_DIR=%s\nNODE=tcp://localhost:%s\nREPO_URL=%s\nCACHE=%s\n' "$BASE/node$i" "$(rpcp "$i")" "$REPO_URL" "$CACHE" >"$E"
  t0=$(date +%s); UPGRADE_AGENT_ENV="$E" bash "$AGENT"; rc=$?; el=$(( $(date +%s) - t0 ))
  b="$BASE/node$i/cosmovisor/upgrades/$NAME/bin/gembad"
  if [ "$rc" = 0 ] && [ -x "$b" ]; then pass "node$i prepared in ${el}s: $("$b" version 2>&1 | head -1)"; else fail "node$i not prepared (rc $rc) — tail of $CACHE/agent.log:"; tail -5 "$CACHE/agent.log"; fi
done
hn=$(height 0); [ "$hn" -lt "$UH" ] && pass "prepared before the upgrade height ($hn < $UH)" || fail "too late: height $hn >= $UH"

step "3  the upgrade height: every node stops, cosmovisor switches, the chain goes on"
for t in $(seq 1 1800); do h=$(height 0); [ -n "$h" ] && [ "$h" -ge $((UH + 15)) ] && break; sleep 1; done
for i in $(seq 0 $((N-1))); do
  h=$(height "$i"); cur=$(readlink "$BASE/node$i/cosmovisor/current")
  [ -n "$h" ] && [ "$h" -ge $((UH + 10)) ] && pass "node$i at height $h, cosmovisor current → ${cur##*/cosmovisor/}" || fail "node$i height '${h:-none}' (current → $cur)"
done
a0=$(apphash 0 $((UH + 5))); same=1; for i in 1 2 3; do [ "$(apphash "$i" $((UH + 5)))" = "$a0" ] || same=0; done
[ "$same" = 1 ] && [ -n "$a0" ] && pass "same app hash on all four at height $((UH + 5))" || fail "app hash differs at $((UH + 5))"
# the nodes stop while executing block UH, so the pause shows between the headers of UH and UH+1
t1=$(btime 0 "$UH"); t2=$(btime 0 $((UH + 1)))
[ -n "$t1" ] && [ -n "$t2" ] && info "pause at the upgrade: block $UH $t1 → block $((UH + 1)) $t2 ($(( $(date -d "$t2" +%s) - $(date -d "$t1" +%s) )) s)"
ap=$("$BASE/node0/cosmovisor/current/bin/gembad" query upgrade applied "$NAME" --node "tcp://localhost:$(rpcp 0)" -o json 2>/dev/null | jq -r '.height // empty')
[ "$ap" = "$UH" ] && pass "chain records upgrade \"$NAME\" applied at $ap" || fail "applied height '${ap:-none}'"
jl=$("$BASE/node0/cosmovisor/current/bin/gembad" query staking validators --node "tcp://localhost:$(rpcp 0)" -o json 2>/dev/null | jq '[.validators[] | select(.jailed == true)] | length')
[ "$jl" = 0 ] && pass "no validator jailed" || fail "jailed validators: $jl"
grep -h "UPGRADE \"$NAME\" NEEDED" "$BASE"/node*.log | head -1 | cut -c1-160 | sed 's/^/INFO  /'

step "result"
echo "FAILS=$FAILS"
[ "${KEEP:-0}" = 1 ] || stop_all
exit "$FAILS"

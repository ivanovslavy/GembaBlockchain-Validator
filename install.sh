#!/usr/bin/env bash
# =============================================================================
# install.sh — GembaBlockchain validator/node installer (self-contained).
#
# Two commands and you have a synced node:
#     git clone https://github.com/ivanovslavy/GembaBlockchain-Validator.git && cd GembaBlockchain-Validator
#     ./install.sh
#
# It installs dependencies + the pinned Go, BUILDS `gembad` from source (so the
# binary matches THIS machine's glibc — no portability traps), installs the
# bundled + sha256-verified genesis, wires the public seeds, installs a systemd
# SIBLING: scripts/install-validator.sh in the main repo is the ONLINE variant of
# this flow (fresh clone instead of the bundled src/chain snapshot). If you change
# deps/build/init/service logic here, mirror it there.
#
# service and starts it. Re-run to update (git pull + rebuild + restart). It never
# overwrites your keys or an existing genesis.
#
# Override anything via env, e.g.  MONIKER=my-validator ./install.sh
# Requirements: Linux (apt or dnf), sudo, ~4 GB RAM, a few minutes, inbound TCP 26656.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Network file selection: the package ships ONE network env as network.env (testnet
# today; the mainnet package ships network.mainnet.env as network.env at the cutover).
# Override with NETWORK_ENV=network.mainnet.env ./install.sh
NETWORK_ENV="${NETWORK_ENV:-network.env}"
# shellcheck disable=SC1091
source "$HERE/$NETWORK_ENV"
# Ceremony blanks guard (mainnet template ships GENESIS_SHA256/SEEDS empty until the
# genesis ceremony publishes them — refuse to install a node with unverifiable genesis
# or no peers rather than guess):
[ -n "${GENESIS_SHA256:-}" ] || { echo "FATAL: GENESIS_SHA256 is empty in $NETWORK_ENV — the genesis ceremony has not published it yet" >&2; exit 1; }
[ -n "${SEEDS:-}" ] || { echo "FATAL: SEEDS is empty in $NETWORK_ENV — the genesis ceremony has not published the validator node-ids yet" >&2; exit 1; }

MONIKER="${MONIKER:-gemba-node-$(hostname -s 2>/dev/null || echo node)}"
HOME_DIR="${HOME_DIR:-$HOME/.gembad}"
ENABLE_JSONRPC="${ENABLE_JSONRPC:-false}" # true only for RPC providers / explorers
SVC_USER="${SVC_USER:-$USER}"
SRC="$HERE/src/chain"                      # bundled node source (self-contained)
BIN=/usr/local/bin/gembad                  # a link to the binary cosmovisor runs now (CLI, watchdog)
CV="$HOME_DIR/cosmovisor"                  # cosmovisor layout: genesis/bin, upgrades/<plan>/bin, current -> the one in use
COSMOVISOR_VERSION="${COSMOVISOR_VERSION:-v1.7.3}"

log()  { printf '\033[1;32m>> %s\033[0m\n' "$*"; }
# ---- friendly progress: one line per step, overall %, elapsed time; everything else goes to $LOG -------------
LOG="${LOG:-$HOME/gembad-install.log}"
VERBOSE="${VERBOSE:-0}"          # VERBOSE=1 ./install.sh → the full output on screen, as before
DONE_PCT=0
export PATH="/usr/local/go/bin:$PATH"   # steps run in subshells: set what later steps need up front
step() { # step <weight %> <label> <usually …|""> <function>
  local w=$1 label=$2 typ=$3 fn=$4
  if [ "$VERBOSE" = "1" ]; then log "$label"; "$fn"; DONE_PCT=$((DONE_PCT + w)); return; fi
  local t0 el rc pid i=0 spin='|/-\'
  t0=$(date +%s)
  ( "$fn" ) >>"$LOG" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    el=$(( $(date +%s) - t0 ))
    printf '\r  [%3d%%] %-40s %s %2d:%02d%s\033[K' "$DONE_PCT" "$label" "${spin:i++%4:1}" $((el / 60)) $((el % 60)) "${typ:+  (usually $typ)}"
    sleep 1
  done
  wait "$pid"; rc=$?
  el=$(( $(date +%s) - t0 ))
  if [ "$rc" -ne 0 ]; then
    printf '\r  [%3d%%] %-40s \033[1;31m✗\033[0m %2d:%02d\033[K\n\n' "$DONE_PCT" "$label" $((el / 60)) $((el % 60))
    echo "---- last lines of $LOG ----"; tail -n 25 "$LOG"; echo "----"
    die "\"$label\" failed — the full log is $LOG (re-run with VERBOSE=1 to watch it live)"
  fi
  DONE_PCT=$((DONE_PCT + w))
  printf '\r  [%3d%%] %-40s \033[1;32m✓\033[0m %2d:%02d\033[K\n' "$DONE_PCT" "$label" $((el / 60)) $((el % 60))
}
sudo_upfront() {   # ask for the sudo password ONCE, visibly, then keep it fresh while the steps run
  [ -z "$SUDO" ] && return
  echo "  The installer needs sudo for system packages, the binary and the service."
  sudo -v || die "sudo is required"
  ( while true; do sudo -n true 2>/dev/null; sleep 50; kill -0 "$$" 2>/dev/null || exit; done ) &
}
warn() { printf '\033[1;33m!! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mFATAL: %s\033[0m\n' "$*" >&2; exit 1; }
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"

deps() {
  log "installing OS dependencies"
  # A system installed from an ISO keeps a "cdrom" apt source; once the disc is gone `apt-get update` fails.
  # Disable it (kept as *.disabled / commented, so it can be restored) — found on a fresh Ubuntu 26.04 VM.
  if command -v apt-get >/dev/null; then
    for f in /etc/apt/sources.list.d/cdrom.sources; do [ -f "$f" ] && $SUDO mv "$f" "$f.disabled" && log "disabled the install-disc apt source ($f)"; done
    [ -f /etc/apt/sources.list ] && grep -qE '^deb cdrom:' /etc/apt/sources.list && $SUDO sed -i 's|^deb cdrom:|# deb cdrom:|' /etc/apt/sources.list && log "disabled the install-disc line in /etc/apt/sources.list"
  fi
  if   command -v apt-get >/dev/null; then $SUDO apt-get update -qq && $SUDO apt-get install -y -qq git curl jq build-essential ca-certificates >/dev/null
  elif command -v dnf     >/dev/null; then $SUDO dnf install -y -q git curl jq gcc gcc-c++ make ca-certificates >/dev/null
  else warn "unknown package manager — ensure git, curl, jq, gcc/make are installed"; fi
}

go_toolchain() {
  local have=""; command -v go >/dev/null && have="$(go version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
  if [ -z "$have" ] || [ "$(printf '%s\n%s' "$GO_VERSION" "$have" | sort -V | head -1)" != "$GO_VERSION" ]; then
    local arch; case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) die "unsupported arch $(uname -m)";; esac
    log "installing Go $GO_VERSION ($arch)"
    mkdir -p "$HOME/.cache"
    curl -sSL "https://go.dev/dl/go${GO_VERSION}.linux-${arch}.tar.gz" -o "$HOME/.cache/go.tgz"
    $SUDO rm -rf /usr/local/go && $SUDO tar -C /usr/local -xzf "$HOME/.cache/go.tgz" && rm -f "$HOME/.cache/go.tgz"
    $SUDO ln -sf /usr/local/go/bin/go /usr/local/bin/go; $SUDO ln -sf /usr/local/go/bin/gofmt /usr/local/bin/gofmt
  else log "Go $have present ✓"; fi
  export PATH="/usr/local/go/bin:$PATH"
}

# where the built binary goes: the directory cosmovisor runs now (genesis/bin before the first on-chain upgrade).
# /usr/local/bin/gembad becomes a link to it, so `gembad …` always runs the version the node runs.
place_binary() { # place_binary <file>
  mkdir -p "$CV/genesis/bin"
  [ -e "$CV/current" ] || ln -sfn "$CV/genesis" "$CV/current"
  local d; d="$(readlink -f "$CV/current")/bin"; mkdir -p "$d"
  install -m 0755 "$1" "$d/gembad.new" && mv "$d/gembad.new" "$d/gembad"
  if [ -f "$BIN" ] && [ ! -L "$BIN" ]; then $SUDO mv "$BIN" "$BIN.before-cosmovisor"; fi   # an older install: keep its binary aside
  $SUDO ln -sfn "$CV/current/bin/gembad" "$BIN"
}

build() {
  # a re-run on the same version does not rebuild (FORCE_BUILD=1 does)
  if [ "${FORCE_BUILD:-0}" != "1" ] && [ -n "${NODE_SOURCE_COMMIT:-}" ]; then
    local cur=""
    if [ -x "$CV/current/bin/gembad" ]; then cur=$("$CV/current/bin/gembad" version 2>/dev/null || true)
    elif [ -x "$BIN" ]; then cur=$("$BIN" version 2>/dev/null || true); fi
    if [ "$cur" = "$NODE_SOURCE_COMMIT" ]; then
      [ -x "$CV/current/bin/gembad" ] || place_binary "$(readlink -f "$BIN")"
      log "gembad $cur already built ✓"; return
    fi
  fi
  log "building gembad from the BUNDLED node source (a few minutes the first time)…"
  [ -x "$SRC/gembad/build-gembad.sh" ] || die "bundled source missing at $SRC — is the package complete?"
  # build-gembad.sh fetches the pinned, PUBLIC cosmos/evm and wires in $SRC (the Gemba modules).
  # Build on DISK, not in /tmp: on Ubuntu 26.04 /tmp is a small RAM tmpfs with a quota and the Go build fails
  # with "disk quota exceeded" (found on a fresh 26.04 VM, 2026-12-31).
  local W="${BUILD_WORK:-$HOME/.cache/gemba-build}"
  mkdir -p "$W/tmp"
  GOTMPDIR="$W/tmp" BUILD_DIR="$W/evm" OUT="$W/gembad.new" \
    GEMBAD_VERSION="${NODE_SOURCE_COMMIT:-}" GEMBAD_COMMIT="${NODE_SOURCE_COMMIT:-}" bash "$SRC/gembad/build-gembad.sh"
  place_binary "$W/gembad.new" && rm -rf "$W/gembad.new" "$W/evm" "$W/tmp"
  log "installed $($BIN version 2>/dev/null || echo gembad)"
}

# cosmovisor runs gembad and, at the height of an on-chain software upgrade, switches to the binary the
# upgrade agent prepared (auto/upgrade-agent.sh) — automatic upgrades, on every node, by default.
cosmovisor_install() {
  if command -v cosmovisor >/dev/null && cosmovisor version --cosmovisor-only 2>&1 | grep -q "${COSMOVISOR_VERSION#v}"; then log "cosmovisor $COSMOVISOR_VERSION present ✓"; return; fi
  local W="${BUILD_WORK:-$HOME/.cache/gemba-build}"; mkdir -p "$W/tmp" "$W/bin"
  GOTMPDIR="$W/tmp" GOBIN="$W/bin" go install "cosmossdk.io/tools/cosmovisor/cmd/cosmovisor@$COSMOVISOR_VERSION"
  $SUDO install -m 0755 "$W/bin/cosmovisor" /usr/local/bin/cosmovisor && rm -rf "$W/bin" "$W/tmp"
  log "installed cosmovisor $COSMOVISOR_VERSION"
}

# the upgrade agent: every 10 minutes, as the node's user; prepares the binary for a scheduled upgrade
upgrade_agent() {
  $SUDO install -m 0755 "$HERE/auto/upgrade-agent.sh" /usr/local/bin/gemba-upgrade-agent
  $SUDO install -d -m 0755 /etc/gemba
  printf '# written by install.sh\nHOME_DIR=%s\nNODE=tcp://localhost:26657\n' "$HOME_DIR" | $SUDO tee /etc/gemba/upgrade-agent.env >/dev/null
  $SUDO tee /etc/systemd/system/gemba-upgrade-agent.service >/dev/null <<UNIT
[Unit]
Description=GembaBlockchain upgrade agent: prepares the binary for a scheduled on-chain upgrade
After=network-online.target gembad.service
[Service]
Type=oneshot
User=$SVC_USER
Environment=HOME=$HOME
ExecStart=/usr/local/bin/gemba-upgrade-agent
Nice=15
IOSchedulingClass=idle
UNIT
  $SUDO tee /etc/systemd/system/gemba-upgrade-agent.timer >/dev/null <<'UNIT'
[Unit]
Description=Check for a scheduled on-chain upgrade every 10 minutes
[Timer]
OnCalendar=*:0/10
RandomizedDelaySec=60
Persistent=true
[Install]
WantedBy=timers.target
UNIT
  $SUDO systemctl daemon-reload && $SUDO systemctl enable --now gemba-upgrade-agent.timer
}

init_node() {
  [ -f "$HOME_DIR/config/genesis.json" ] && { log "node already initialised (keeping genesis & keys)"; return; }
  log "initialising node ($MONIKER, $CHAIN_ID)"
  "$BIN" init "$MONIKER" --chain-id "$CHAIN_ID" --home "$HOME_DIR" >/dev/null 2>&1
}

genesis() {
  if [ -s "$HOME_DIR/config/genesis.json" ] && [ "$(jq -r .chain_id "$HOME_DIR/config/genesis.json" 2>/dev/null)" = "$CHAIN_ID" ]; then log "genesis present ✓"; return; fi
  log "installing bundled genesis + verifying sha256"
  local got; got="$(sha256sum "$HERE/genesis.json" | awk '{print $1}')"
  [ "$got" = "$GENESIS_SHA256" ] || die "bundled genesis sha256 MISMATCH (got $got want $GENESIS_SHA256)"
  cp "$HERE/genesis.json" "$HOME_DIR/config/genesis.json"; log "genesis verified ✓"
}

configure() {
  log "configuring seeds / gas / pruning"
  local C="$HOME_DIR/config/config.toml" A="$HOME_DIR/config/app.toml"
  sed -i "s|^seeds = .*|seeds = \"$SEEDS\"|" "$C"
  # A small network: a new node has no addresses, asks for more right away, and the backbone drops it with
  # "sent next PEX request too soon" — it ends with 0 peers (found on the Pi, 2026-12-31). Dial the backbone
  # as persistent peers and keep PEX off (PEX=true to re-enable once the network has many public nodes).
  sed -i "s|^persistent_peers = .*|persistent_peers = \"$SEEDS\"|" "$C"
  [ "${PEX:-false}" = "true" ] || sed -i "s|^pex = .*|pex = false|" "$C"
  sed -i "s|^minimum-gas-prices = .*|minimum-gas-prices = \"$MIN_GAS_PRICES\"|" "$A"
  sed -i "s|^pruning = .*|pruning = \"$PRUNING\"|" "$A"
  # I4 disk-fill hardening (root cause of the 2026-07-15 .82/.83 crash): a pruned validator
  # must BOUND what it retains, FROM FIRST START. keep-recent bounds STATE, min-retain-blocks
  # bounds BLOCKS, tx_index=null drops the (unbounded) CometBFT tx index. Only for pruned
  # profiles — the archive runs pruning="nothing" and keeps everything.
  if [ "$PRUNING" = "custom" ]; then
    sed -i "s|^pruning-keep-recent = .*|pruning-keep-recent = \"$PRUNING_KEEP_RECENT\"|" "$A"
    sed -i "s|^pruning-interval = .*|pruning-interval = \"$PRUNING_INTERVAL\"|" "$A"
    sed -i "s|^min-retain-blocks = .*|min-retain-blocks = $MIN_RETAIN_BLOCKS|" "$A"
  fi
  # CometBFT tx index off on validators/pruned nodes (archive + Blockscout Postgres own history)
  [ "${TX_INDEX:-}" = "null" ] && sed -i "s|^indexer = .*|indexer = \"null\"|" "$C"
  # cosmos/evm's EVM mempool REQUIRES the app-side mempool: with CometBFT's default "flood" gembad refuses to
  # start ("EVM mempool enabled, but comet-bft has invalid config.toml:mempool.type") — found on the Pi, 2026-12-31
  sed -i '/^\[mempool\]/,/^\[/ s|^type = .*|type = "app"|' "$C"
  # Optional fast sync: STATESYNC_RPC=<CometBFT RPC with snapshots> — trust a block 2000 below the tip
  if [ -n "${STATESYNC_RPC:-}" ]; then
    local h th hash
    h=$(curl -s --max-time 10 "$STATESYNC_RPC/block" | jq -r .result.block.header.height)
    th=$((h - 2000)); hash=$(curl -s --max-time 10 "$STATESYNC_RPC/block?height=$th" | jq -r .result.block_id.hash)
    [ -n "$hash" ] && [ "$hash" != "null" ] || die "state sync: cannot read block $th from $STATESYNC_RPC"
    sed -i "/^\[statesync\]/,/^\[/ { s|^enable = .*|enable = true|; s|^rpc_servers = .*|rpc_servers = \"$STATESYNC_RPC,$STATESYNC_RPC\"|; s|^trust_height = .*|trust_height = $th|; s|^trust_hash = .*|trust_hash = \"$hash\"|; s|^trust_period = .*|trust_period = \"168h0m0s\"| }" "$C"
    log "state sync on: trust height $th"
  fi
}

# Fast start from a published snapshot (default). A new node cannot replay the chain from block 1 with the current
# binary (the network had coordinated upgrades), so it starts from a recent, verified state instead:
#   latest.json → download the archive → sha256 check → snapshots load + restore → the light client checks the
#   header at that height against the public RPC (comet bootstrap-state) → the node then continues from the peers.
# SNAPSHOT=off skips it (e.g. when you bring your own data). SNAPSHOT_BASE overrides the provider.
SNAPSHOT="${SNAPSHOT:-auto}"
SNAPSHOT_BASE="${SNAPSHOT_BASE:-https://statesync.gembachain.io}"
snapshot() {
  [ "$SNAPSHOT" = "off" ] && { log "SNAPSHOT=off — the node will sync on its own"; return; }
  if [ -d "$HOME_DIR/data/application.db" ] && [ -n "$(ls -A "$HOME_DIR/data/application.db" 2>/dev/null)" ]; then
    log "node already has state — not touching it"; return
  fi
  log "fetching the latest snapshot manifest from $SNAPSHOT_BASE"
  local m; m="$(curl -fsSL --max-time 20 "$SNAPSHOT_BASE/snapshots/latest.json")" || die "cannot read $SNAPSHOT_BASE/snapshots/latest.json (SNAPSHOT=off to skip)"
  local chain h f url sha rpc th thash
  chain=$(jq -r .chain_id <<<"$m"); h=$(jq -r .height <<<"$m"); f=$(jq -r .format <<<"$m"); url=$(jq -r .url <<<"$m")
  sha=$(jq -r .sha256 <<<"$m"); rpc=$(jq -r .rpc <<<"$m"); th=$(jq -r .trust_height <<<"$m"); thash=$(jq -r .trust_hash <<<"$m")
  [ "$chain" = "$CHAIN_ID" ] || die "snapshot is for $chain, not $CHAIN_ID"
  [[ "$h" =~ ^[0-9]+$ && "$sha" =~ ^[0-9a-f]{64}$ && "$thash" =~ ^[0-9A-F]{64}$ ]] || die "malformed snapshot manifest"
  case "$url" in "$SNAPSHOT_BASE"/*) ;; *) die "snapshot URL outside $SNAPSHOT_BASE";; esac
  log "downloading snapshot at height $h"
  curl -fL --retry 3 --max-time 3600 -o "$HOME_DIR/snapshot.tar.gz" "$url" || die "download failed"
  echo "$sha  $HOME_DIR/snapshot.tar.gz" | sha256sum -c - >/dev/null || { rm -f "$HOME_DIR/snapshot.tar.gz"; die "snapshot sha256 MISMATCH"; }
  "$BIN" snapshots load "$HOME_DIR/snapshot.tar.gz" --home "$HOME_DIR" >/dev/null
  log "restoring the application state (a few minutes)"
  "$BIN" snapshots restore "$h" "$f" --home "$HOME_DIR"
  # light client: verify the block at $h against the public RPC, starting from the published trust point
  local C="$HOME_DIR/config/config.toml"
  sed -i "/^\[statesync\]/,/^\[/ { s|^rpc_servers = .*|rpc_servers = \"$rpc,$rpc\"|; s|^trust_height = .*|trust_height = $th|; s|^trust_hash = .*|trust_hash = \"$thash\"|; s|^trust_period = .*|trust_period = \"168h0m0s\"| }" "$C"
  "$BIN" comet bootstrap-state --height "$h" --home "$HOME_DIR"
  rm -f "$HOME_DIR/snapshot.tar.gz"
  "$BIN" snapshots delete "$h" "$f" --home "$HOME_DIR" >/dev/null 2>&1 || true
  log "state at height $h restored and verified — the node continues from the peers"
}

service() {
  log "installing + starting systemd service"
  local START="/usr/local/bin/cosmovisor run start --home $HOME_DIR --chain-id $CHAIN_ID --evm.evm-chain-id $EVM_CHAIN_ID --minimum-gas-prices $MIN_GAS_PRICES"
  [ "$ENABLE_JSONRPC" = "true" ] && START="$START --json-rpc.enable=true --json-rpc.address 0.0.0.0:8545 --json-rpc.ws-address 0.0.0.0:8546 --json-rpc.api eth,net,web3,txpool,debug"
  $SUDO tee /etc/systemd/system/gembad.service >/dev/null <<EOF
[Unit]
Description=GembaBlockchain node ($NETWORK)
After=network-online.target
Wants=network-online.target
[Service]
User=$SVC_USER
Type=simple
# gembad's root command builds a temporary app that reads upgrade info from a RELATIVE "data" dir: run it from
# the node home, otherwise it panics under a read-only working directory (found on the Pi, 2026-12-31)
WorkingDirectory=$HOME_DIR
# cosmovisor: switches to the prepared binary at an upgrade height and starts it again (no downloads, no backups)
Environment=DAEMON_NAME=gembad
Environment=DAEMON_HOME=$HOME_DIR
Environment=DAEMON_ALLOW_DOWNLOAD_BINARIES=false
Environment=DAEMON_RESTART_AFTER_UPGRADE=true
Environment=UNSAFE_SKIP_BACKUP=true
ExecStart=$START
Restart=always
RestartSec=5
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOF
  # restart, not only enable: a re-run (an update, or the switch to cosmovisor) must start the new service
  $SUDO systemctl daemon-reload && $SUDO systemctl enable gembad && $SUDO systemctl restart gembad
}

status() {
  local i h cu
  for i in $(seq 1 24); do
    h=$(curl -s localhost:26657/status 2>/dev/null | jq -r '.result.sync_info.latest_block_height' 2>/dev/null || true)
    [ -n "${h:-}" ] && [ "$h" != "null" ] && { cu=$(curl -s localhost:26657/status | jq -r '.result.sync_info.catching_up'); log "height=$h catching_up=$cu"; break; }
    sleep 5
  done
  cat <<EOF

============================================================================
 ✅ GembaBlockchain node running ($NETWORK)   binary: $($BIN version 2>/dev/null)
    logs:   journalctl -u gembad -f
    status: curl -s localhost:26657/status | jq .result.sync_info
    update: automatic — on-chain upgrades are prepared and applied by themselves
            (gemba-upgrade-agent + cosmovisor); re-run ./install.sh after git pull for installer changes

 When catching_up=false (fully synced), BECOME A VALIDATOR — no investment needed:
   1. gas: 10 GMB free from https://gembachain.io/#faucet (sign in with Google or GitHub)
   2. open https://validator.gembachain.io → "Launch application": GEMBA lends 1 000–10 000 GMB
      through a Validator Vault you control; the wizard guides every step
   3. your node's key for the wizard:   gembad comet show-validator

 Or with at least $MIN_SELF_BOND_GMB GMB of YOUR OWN (the faucet gives only 10 GMB a day):
   gembad keys add validator                 # or import an existing key, then fund it and:
   gembad tx staking create-validator \\
     --amount ${MIN_SELF_BOND_GMB}000000000000000000agmb \\
     --pubkey "\$(gembad comet show-validator)" \\
     --moniker "$MONIKER" --commission-rate 0.10 --commission-max-rate 0.20 \\
     --commission-max-change-rate 0.01 --min-self-delegation ${MIN_SELF_BOND_GMB}000000000000000000 \\
     --chain-id $CHAIN_ID --from validator \\
     --gas auto --gas-adjustment 1.3 --gas-prices $MIN_GAS_PRICES
============================================================================
EOF
}

echo
printf '\033[1mGembaChain node installer\033[0m — %s · moniker %s · log %s\n\n' "$NETWORK" "$MONIKER" "$LOG"
: > "$LOG"
sudo_upfront
step 5  "Installing system packages"            "1–2 min"   deps
step 5  "Installing Go $GO_VERSION"              "1 min"     go_toolchain
step 50 "Building the node from source"         "10–15 min" build
step 5  "Installing cosmovisor (auto upgrades)"  "1 min"     cosmovisor_install
step 2  "Initialising the node"                 ""          init_node
step 2  "Installing the genesis (sha256 check)" ""          genesis
step 1  "Configuring (light profile)"           ""          configure
step 25 "Fast start from the latest snapshot"   "2–5 min"   snapshot
step 4  "Starting the service"                  ""          service
step 1  "Automatic upgrades"                    ""          upgrade_agent
echo
status

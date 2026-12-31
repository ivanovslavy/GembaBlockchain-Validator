#!/usr/bin/env bash
# =============================================================================
# setup-watchdog.sh — automatic unjail for a Validator Vault validator, in one command.
#
#     cd ~/GembaBlockchain-Validator && git pull && ./setup-watchdog.sh 0xYourVault [va_yourApplication]
#
# Run it on the machine where your node runs (after ./install.sh). It:
#   1. checks that the node runs and is synced;
#   2. builds the small unjail helper (auto/vault-unjail) from source;
#   3. creates the UNJAILER key on this machine, in /etc/gemba/unjailer.key (0600, root). The key never
#      leaves the machine and is never printed: only its ADDRESS is shown;
#   4. installs the watchdog (auto/auto-unjail.sh): every 5 minutes it checks the node, restarts it if it is
#      stuck, waits until it is synced and, if the validator is jailed, sends vault.unjail() with that key;
#   5. with an application id, also sends a signed heartbeat every 5 minutes to validator.gembachain.io, so the
#      app can show that the automation is alive (off chain, no gas);
#   6. pays your rewards out once a day (claimRewards — they always go to YOUR payout address) when at least
#      CLAIM_MIN_GMB (default 10) is pending, keeping CLAIM_RESERVE_GMB (default 0.1) on the key for unjails.
#      AUTO_CLAIM=off ./setup-watchdog.sh … switches it off; CLAIM_MIN_GMB=25 ./setup-watchdog.sh … changes it;
#   7. takes care of the machine: automatic SECURITY updates of the system (unattended-upgrades, never an
#      automatic reboot — the app tells you when one is needed), the system log capped at 300 MB so it can never
#      fill the disk, and the heartbeat reports disk use, so the app e-mails you before the disk is full.
#
# Then, in the app: paste the address, allow it in your vault, and send it a little GMB for gas (0.5 GMB is
# about 50 unjails). That address can do NOTHING except unjail your validator.
#
# Re-running is safe: the key is kept (same address), the services are updated.
# Remove: sudo systemctl disable --now gemba-auto-unjail.timer gemba-heartbeat.timer gemba-auto-claim.timer
# Requirements: the node installed with ./install.sh (gembad + Go present), sudo.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$HERE/${NETWORK_ENV:-network.env}"

VAULT="${1:-}"; APPLICATION="${2:-}"
HOME_DIR="${HOME_DIR:-$HOME/.gembad}"
BIN=/usr/local/bin/gembad
KEY_FILE=/etc/gemba/unjailer.key
API="${VALIDATOR_APP:-https://validator.gembachain.io}"
# the unjail transaction is sent through the public EVM RPC (the node keeps its JSON-RPC off)
PUBLIC_EVM_RPCS="${PUBLIC_EVM_RPCS:-https://rpc1.gembascan.io https://rpc2.gembascan.io https://rpc3.gembascan.io}"
EVM_RPC="${EVM_RPC:-${PUBLIC_EVM_RPCS%% *}}"
AUTO_CLAIM="${AUTO_CLAIM:-on}"; CLAIM_MIN_GMB="${CLAIM_MIN_GMB:-10}"; CLAIM_RESERVE_GMB="${CLAIM_RESERVE_GMB:-0.1}"
[[ "$AUTO_CLAIM" =~ ^(on|off)$ ]] || { echo "AUTO_CLAIM must be on or off" >&2; exit 1; }
[[ "$CLAIM_MIN_GMB" =~ ^[0-9]+([.][0-9]+)?$ && "$CLAIM_RESERVE_GMB" =~ ^[0-9]+([.][0-9]+)?$ ]] || { echo "CLAIM_MIN_GMB / CLAIM_RESERVE_GMB must be numbers" >&2; exit 1; }

LOG="${LOG:-$HOME/gemba-watchdog-setup.log}"
VERBOSE="${VERBOSE:-0}"
DONE_PCT=0
export PATH="/usr/local/go/bin:$PATH"
log()  { printf '\033[1;32m>> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mFATAL: %s\033[0m\n' "$*" >&2; exit 1; }
SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"
step() { # step <weight %> <label> <usually …|""> <function>   (same look as install.sh)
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

# ---- arguments ----------------------------------------------------------------------------------------------
[[ "$VAULT" =~ ^0x[0-9a-fA-F]{40}$ ]] || die "usage: ./setup-watchdog.sh 0xYourVault [va_yourApplication]  (the app shows this command ready to copy)"
[ -z "$APPLICATION" ] || [[ "$APPLICATION" =~ ^va_[0-9a-f]{24}$ ]] || die "the application id looks wrong (va_ followed by 24 characters)"
[ -x "$BIN" ] || die "gembad not found — install the node first with ./install.sh"
command -v go >/dev/null || die "Go not found — install the node first with ./install.sh"

# ---- steps ----------------------------------------------------------------------------------------------------
check_node() {
  local st net cu h
  systemctl is-active --quiet gembad || { echo "the gembad service is not running (sudo systemctl start gembad)"; return 1; }
  st=$(curl -s --max-time 5 localhost:26657/status) || { echo "the node's local RPC (26657) does not answer"; return 1; }
  net=$(jq -r .result.node_info.network <<<"$st"); cu=$(jq -r .result.sync_info.catching_up <<<"$st"); h=$(jq -r .result.sync_info.latest_block_height <<<"$st")
  echo "network=$net height=$h catching_up=$cu"
  [ "$net" = "$CHAIN_ID" ] || { echo "this node is on '$net', not $CHAIN_ID"; return 1; }
  [ "$cu" = "false" ] || { echo "the node is still catching up — run this again when it has synced"; return 1; }
  local valoper; valoper=$("$BIN" debug addr "${VAULT#0x}" 2>/dev/null | awk '/Bech32 Val/ {print $NF}')
  echo "validator of this vault: $valoper"
  "$BIN" query staking validator "$valoper" --node tcp://localhost:26657 -o json >/dev/null 2>&1 \
    || echo "NOTE: no validator exists for this vault yet — create it in the app; the watchdog waits for it"
}

build_helper() {
  local W="$HOME/.cache/gemba-build/vault-unjail"
  mkdir -p "$W/tmp"
  ( cd "$HERE/auto/vault-unjail" && GOTMPDIR="$W/tmp" go build -trimpath -ldflags "-s -w" -o "$W/gemba-vault-unjail" . )
  $SUDO install -m 0755 "$W/gemba-vault-unjail" /usr/local/bin/gemba-vault-unjail
  rm -rf "$W"
}

make_key() {
  $SUDO install -d -m 0755 /etc/gemba /var/lib/gemba
  # created here, as root, mode 0600; an existing key is kept. Only the address is printed.
  $SUDO /usr/local/bin/gemba-vault-unjail -new-key -key-file "$KEY_FILE" | $SUDO tee /var/lib/gemba/unjailer.address >/dev/null
  $SUDO chmod 600 "$KEY_FILE"
}

install_watchdog() {
  $SUDO install -m 0755 "$HERE/auto/auto-unjail.sh" /usr/local/bin/gemba-auto-unjail.sh
  $SUDO install -D -m 0644 "$HERE/auto/watchdog-lib.sh" /usr/local/lib/gemba/watchdog-lib.sh
  if [ -f /etc/gemba/validator-auto.env ] && ! grep -q '^# written by setup-watchdog.sh' /etc/gemba/validator-auto.env; then
    $SUDO cp /etc/gemba/validator-auto.env "/etc/gemba/validator-auto.env.before-setup-watchdog.$(date +%Y%m%d%H%M%S)"
  fi
  $SUDO tee /etc/gemba/validator-auto.env >/dev/null <<EOF
# written by setup-watchdog.sh — re-run it to change; values only, no secrets (the key is in $KEY_FILE)
GEMBAD=$BIN
GEMBAD_HOME=$HOME_DIR
CHAIN_ID=$CHAIN_ID
NODE=tcp://localhost:26657
RPC_HTTP=http://localhost:26657
VAULT_ADDRESS=$VAULT
UNJAILER_KEY_FILE=$KEY_FILE
EVM_RPC=$EVM_RPC
VAULT_UNJAIL=/usr/local/bin/gemba-vault-unjail
ENABLE_AUTO_RESTART=true
RESTART_CMD="systemctl restart gembad"
TIP_EVM_RPCS="$PUBLIC_EVM_RPCS"
LOCAL_EVM_RPC=
STUCK_BEHIND_BLOCKS=100
SYNC_MARGIN_BLOCKS=25
RESTART_COOLDOWN_SEC=900
MAX_CONSECUTIVE_RESTARTS=4
STATE_FILE=/var/lib/gemba/auto-unjail.state
NOTIFY_CMD=
LOG_FILE=/var/log/gemba-validator-auto.log
APPLICATION=$APPLICATION
VALIDATOR_APP=$API
AUTO_CLAIM=$AUTO_CLAIM
CLAIM_MIN_GMB=$CLAIM_MIN_GMB
CLAIM_RESERVE_GMB=$CLAIM_RESERVE_GMB
EOF
  $SUDO chmod 644 /etc/gemba/validator-auto.env
  $SUDO install -m 0644 "$HERE/auto/systemd/gemba-auto-unjail.service" "$HERE/auto/systemd/gemba-auto-unjail.timer" /etc/systemd/system/
  # the heartbeat: "the watchdog is alive", for the app (off chain). 30 s into every 5-minute slot.
  $SUDO tee /usr/local/bin/gemba-watchdog-heartbeat >/dev/null <<'EOF'
#!/usr/bin/env bash
# signed "the watchdog is alive" message to the validator app — off chain, no gas (written by setup-watchdog.sh)
set -euo pipefail
. /etc/gemba/validator-auto.env
[ -n "${APPLICATION:-}" ] || exit 0
h=$(curl -s --max-time 5 localhost:26657/status | jq -r .result.sync_info.latest_block_height 2>/dev/null || echo 0)
[[ "$h" =~ ^[0-9]+$ ]] || h=0
# the machine: the fuller of / and the node's data disk, and whether a security update waits for a reboot
d=$(df --output=pcent / "${GEMBAD_HOME:-/}" 2>/dev/null | tail -n +2 | tr -dc '0-9\n' | sort -n | tail -1)
[[ "$d" =~ ^[0-9]+$ ]] || d=-1
rb=false; [ -f /var/run/reboot-required ] && rb=true
exec /usr/local/bin/gemba-vault-unjail -heartbeat -api "$VALIDATOR_APP" -application "$APPLICATION" -height "$h" -disk "$d" -reboot="$rb" -key-file "$UNJAILER_KEY_FILE"
EOF
  $SUDO chmod 755 /usr/local/bin/gemba-watchdog-heartbeat
  $SUDO tee /etc/systemd/system/gemba-heartbeat.service >/dev/null <<'EOF'
[Unit]
Description=GembaBlockchain watchdog heartbeat to validator.gembachain.io (off chain)
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/gemba-watchdog-heartbeat
Nice=10
EOF
  $SUDO tee /etc/systemd/system/gemba-heartbeat.timer >/dev/null <<'EOF'
[Unit]
Description=Send the watchdog heartbeat every 5 minutes
[Timer]
OnCalendar=*:0/5:30
AccuracySec=5s
Persistent=true
[Install]
WantedBy=timers.target
EOF
  # the daily payout of the rewards (to the operator's payout address; the contract allows no other)
  $SUDO tee /usr/local/bin/gemba-auto-claim >/dev/null <<'EOF'
#!/usr/bin/env bash
# pays the vault's rewards out to the operator's payout address once a day (written by setup-watchdog.sh)
set -uo pipefail
. /etc/gemba/validator-auto.env
[ "${AUTO_CLAIM:-on}" = "on" ] || exit 0
out=$(/usr/local/bin/gemba-vault-unjail -claim -rpc "$EVM_RPC" -vault "$VAULT_ADDRESS" -key-file "$UNJAILER_KEY_FILE" \
      -claim-min "${CLAIM_MIN_GMB:-10}" -gas-reserve "${CLAIM_RESERVE_GMB:-0.1}" 2>&1); rc=$?
echo "[$(date -Is)] auto-claim: $out" >>"${LOG_FILE:-/var/log/gemba-validator-auto.log}"
exit $rc
EOF
  $SUDO chmod 755 /usr/local/bin/gemba-auto-claim
  $SUDO tee /etc/systemd/system/gemba-auto-claim.service >/dev/null <<'EOF'
[Unit]
Description=GembaBlockchain: pay the vault's rewards out to the payout address (daily)
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/gemba-auto-claim
Nice=10
EOF
  # once a day at a time fixed per machine (not every validator in the same minute)
  $SUDO tee /etc/systemd/system/gemba-auto-claim.timer >/dev/null <<'EOF'
[Unit]
Description=Pay the vault's rewards out once a day
[Timer]
OnCalendar=*-*-* 00:00:00
RandomizedDelaySec=23h
FixedRandomDelay=true
Persistent=true
[Install]
WantedBy=timers.target
EOF
  $SUDO systemctl daemon-reload
  $SUDO systemctl enable --now gemba-auto-unjail.timer
  if [ "$AUTO_CLAIM" = "on" ]; then $SUDO systemctl enable --now gemba-auto-claim.timer; else $SUDO systemctl disable --now gemba-auto-claim.timer 2>/dev/null || true; fi
  if [ -n "$APPLICATION" ]; then $SUDO systemctl enable --now gemba-heartbeat.timer; else $SUDO systemctl disable --now gemba-heartbeat.timer 2>/dev/null || true; fi
}

# automatic security updates (no automatic reboot) and a cap on the system log
machine_care() {
  if command -v apt-get >/dev/null; then
    dpkg -s unattended-upgrades >/dev/null 2>&1 || $SUDO apt-get install -y -qq unattended-upgrades >/dev/null
    printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' | $SUDO tee /etc/apt/apt.conf.d/20auto-upgrades >/dev/null
    # security updates only (the Ubuntu default origins); never reboot by itself — a reboot is the operator's call
    printf '// written by setup-watchdog.sh\nUnattended-Upgrade::Automatic-Reboot "false";\n' | $SUDO tee /etc/apt/apt.conf.d/52gemba-no-auto-reboot >/dev/null
    $SUDO systemctl enable --now unattended-upgrades apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
    echo "unattended-upgrades: on (security, no automatic reboot)"
  else
    echo "not an apt system: set up automatic security updates with your distribution's tool (e.g. dnf-automatic)"
  fi
  $SUDO install -d -m 0755 /etc/systemd/journald.conf.d
  printf '# written by setup-watchdog.sh: the system log can never fill the disk\n[Journal]\nSystemMaxUse=300M\n' | $SUDO tee /etc/systemd/journald.conf.d/50-gemba.conf >/dev/null
  $SUDO systemctl restart systemd-journald
  echo "journald capped at 300M"
}

first_run() {
  $SUDO systemctl start gemba-auto-unjail.service
  $SUDO tail -n 3 /var/log/gemba-validator-auto.log 2>/dev/null || true
}

echo
echo "  GembaBlockchain — automatic unjail for vault $VAULT"
echo "  (log: $LOG)"
[ -z "$SUDO" ] || { echo "  It needs sudo for the key file and the services."; sudo -v || die "sudo is required"; }
step 15 "Checking the node"               ""          check_node
step 45 "Building the unjail helper"      "1–3 min"   build_helper
step 10 "Creating the key on this machine" ""         make_key
step 20 "Installing the watchdog"         ""          install_watchdog
step  5 "Security updates, log limit"     ""          machine_care
step  5 "First check"                     ""          first_run

ADDR=$(cat /var/lib/gemba/unjailer.address)
HB="not used (no application id given)"
if [ -n "$APPLICATION" ]; then
  if $SUDO /usr/local/bin/gemba-watchdog-heartbeat >>"$LOG" 2>&1; then HB="sent ✓"; else HB="starts by itself once you allow the address in the app"; fi
fi
cat <<EOF

  ┌──────────────────────────────────────────────────────────────────────────┐
  │  ✅ The watchdog runs on this machine                                      │
  └──────────────────────────────────────────────────────────────────────────┘
   Address of the watchdog (copy it into the app):

       $ADDR

   Next, in the app (validator.gembachain.io):
     1. paste this address and allow it in your vault (one transaction);
     2. send it a little GMB for gas — the app does it with one click.
   This address can do nothing except unjail your validator. Its key stays only
   on this machine ($KEY_FILE), it is never shown.

   heartbeat: $HB
   machine:   automatic security updates (no automatic reboot); the app warns you about a full disk or a needed reboot
   rewards:   $( [ "$AUTO_CLAIM" = "on" ] && echo "paid out once a day to your payout address when at least $CLAIM_MIN_GMB GMB is pending" || echo "automatic payout off (AUTO_CLAIM=off)")
   watchdog log:  sudo tail -f /var/log/gemba-validator-auto.log
   show the address again:  cat /var/lib/gemba/unjailer.address
EOF

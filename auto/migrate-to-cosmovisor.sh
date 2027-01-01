#!/usr/bin/env bash
# =============================================================================
# migrate-to-cosmovisor.sh — put an EXISTING node (not installed with install.sh) on automatic upgrades.
#
#     sudo ./auto/migrate-to-cosmovisor.sh gembad-val          # the systemd service that runs gembad
#
# For the backbone boxes (gembad-val, gembad-archive …: own user, /var/lib/gembad…, a hardened unit). It does NOT
# change the version. It:
#   1. checks the service, its user, home, RPC port and the binary (and that there is room on the disk);
#   2. installs cosmovisor (built from source with a temporary Go, removed afterwards);
#   3. lays out $HOME/cosmovisor/genesis/bin/gembad = the current binary, current -> genesis;
#   4. changes ONE line of the unit (ExecStart: gembad start → cosmovisor run start, same flags) and adds the
#      cosmovisor environment — every other line, the hardening included, stays as it is (backup next to it);
#   5. installs the upgrade agent (timer, every 10 minutes, as the node's user; cache in /var/cache/gemba-upgrade);
#   6. restarts the service ONCE and checks it is back and the height moves. If anything fails after the switch it
#      puts the old unit and binary back and restarts the node as it was.
# Re-running on a migrated node says so and changes nothing. One machine at a time.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SVC="${1:?usage: sudo $0 <systemd service of gembad, e.g. gembad-val>}"
SVC="${SVC%.service}"
COSMOVISOR_VERSION="${COSMOVISOR_VERSION:-v1.7.3}"
# shellcheck disable=SC1091
GO_VERSION="$(. "$HERE/network.env" && echo "$GO_VERSION")"
TS=$(date +%Y%m%d-%H%M%S)
say()  { printf '\033[1;32m>> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mFATAL: %s\033[0m\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root (sudo)"

# ---------------------------------------------------------------- 1. what is there
UNIT=$(systemctl show -p FragmentPath --value "$SVC.service")
[ -n "$UNIT" ] && [ -f "$UNIT" ] || die "no unit file for $SVC.service"
EXEC=$(grep -E '^ExecStart=' "$UNIT" | head -1)
if grep -q 'cosmovisor run start' <<<"$EXEC"; then say "$SVC already runs under cosmovisor — nothing to do"; exit 0; fi
BIN=$(sed -E 's#^ExecStart=([^ ]+) start .*#\1#' <<<"$EXEC")
[[ "$BIN" == /*/gembad* ]] && grep -qE "^ExecStart=$BIN start " <<<"$EXEC" || die "ExecStart is not '<path>/gembad start …': $EXEC"
HOME_DIR=$(grep -oE -- '--home [^ ]+' <<<"$EXEC" | awk '{print $2}')
[ -d "$HOME_DIR/config" ] || die "cannot find the node home (--home) in: $EXEC"
NUSER=$(grep -E '^User=' "$UNIT" | head -1 | cut -d= -f2); NUSER=${NUSER:-root}
NGROUP=$(id -gn "$NUSER")
RPC=$(awk '/^\[rpc\]/{f=1;next} /^\[/{f=0} f && /^laddr/{gsub(/"/,"",$3); print $3; exit}' "$HOME_DIR/config/config.toml")
RPC=${RPC/0.0.0.0/127.0.0.1}
[ -f "$BIN" ] && [ ! -L "$BIN" ] || die "$BIN is not a plain file (already migrated by hand?)"
AGENT_UNIT="${AGENT_UNIT:-gemba-upgrade-agent}"; AGENT_ENV="${AGENT_ENV:-/etc/gemba/upgrade-agent.env}"   # one node per box
VER=$("$BIN" version 2>&1 | head -1)
FREE_G=$(df -BG --output=avail "$HOME_DIR" | tail -1 | tr -dc 0-9)
systemctl is-active --quiet "$SVC" || die "$SVC is not running — migrate a running node only"
H0=$(curl -s --max-time 5 "${RPC/tcp:/http:}/status" | jq -r .result.sync_info.latest_block_height)
say "service $SVC · user $NUSER · home $HOME_DIR · rpc $RPC · gembad $VER · height $H0 · ${FREE_G} GB free"
[ "$FREE_G" -ge 6 ] || die "only ${FREE_G} GB free: the agent needs ~5 GB while it builds an upgrade — free some space first"
for c in git jq curl tar; do command -v $c >/dev/null || die "missing: $c"; done

# ---------------------------------------------------------------- 2. cosmovisor (temporary Go, removed afterwards)
if ! { command -v cosmovisor >/dev/null && cosmovisor version --cosmovisor-only 2>&1 | grep -q "${COSMOVISOR_VERSION#v}"; }; then
  W=/var/cache/gemba-migrate; { chmod -R u+w "$W" 2>/dev/null || true; }; rm -rf "$W"; mkdir -p "$W"
  case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) die "unsupported arch";; esac
  say "building cosmovisor $COSMOVISOR_VERSION (temporary Go $GO_VERSION)"
  curl -sSfL "https://go.dev/dl/go${GO_VERSION}.linux-${arch}.tar.gz" | tar -C "$W" -xz
  # up to 3 tries: the module download can stall on a flaky IPv6 route (seen on a Contabo box, 2027-01-01)
  for try in 1 2 3; do
    GOPATH="$W/gopath" GOCACHE="$W/gocache" GOTMPDIR="$W" GOBIN="$W/bin" nice -n 10 "$W/go/bin/go" install "cosmossdk.io/tools/cosmovisor/cmd/cosmovisor@$COSMOVISOR_VERSION" && break
    [ "$try" = 3 ] && { { chmod -R u+w "$W" 2>/dev/null || true; }; rm -rf "$W"; die "could not build cosmovisor (network) — nothing was changed; try again later"; }
    warn "cosmovisor build failed (try $try of 3) — retrying in 20 s"; sleep 20
  done
  install -m 0755 "$W/bin/cosmovisor" /usr/local/bin/cosmovisor
  { chmod -R u+w "$W" 2>/dev/null || true; }; rm -rf "$W"
fi
say "cosmovisor: $(cosmovisor version --cosmovisor-only 2>&1 | head -1)"

# ---------------------------------------------------------------- 3. layout
CV="$HOME_DIR/cosmovisor"
mkdir -p "$CV/genesis/bin" "$CV/upgrades"
install -m 0755 "$BIN" "$CV/genesis/bin/gembad"
ln -sfn "$CV/genesis" "$CV/current"
chown -R "$NUSER:$NGROUP" "$CV"
cmp -s "$BIN" "$CV/genesis/bin/gembad" || die "copy of the binary differs"

# ---------------------------------------------------------------- 4. the unit: one line + the environment
cp -p "$UNIT" "$UNIT.before-cosmovisor-$TS"
sed -i "s#^ExecStart=$BIN start #ExecStart=/usr/local/bin/cosmovisor run start #" "$UNIT"
# gembad's root command reads a RELATIVE "data" dir: under a read-only root (ProtectSystem=strict) it must run from
# the node home (found on the Pi, 2026-12-31) — add it if the unit has none
grep -q '^WorkingDirectory=' "$UNIT" || sed -i "/^\[Service\]/a WorkingDirectory=$HOME_DIR" "$UNIT"
sed -i '/^\[Service\]/a # cosmovisor (migrate-to-cosmovisor.sh): switches to the binary the upgrade agent prepared, at the upgrade height\nEnvironment=DAEMON_NAME=gembad\nEnvironment=DAEMON_HOME='"$HOME_DIR"'\nEnvironment=DAEMON_ALLOW_DOWNLOAD_BINARIES=false\nEnvironment=DAEMON_RESTART_AFTER_UPGRADE=true\nEnvironment=UNSAFE_SKIP_BACKUP=true' "$UNIT"

rollback() {
  warn "rolling back: the old unit and binary, restart as before"
  cp -p "$UNIT.before-cosmovisor-$TS" "$UNIT"
  [ -L "$BIN" ] && [ -f "$BIN.before-cosmovisor-$TS" ] && { rm -f "$BIN"; mv "$BIN.before-cosmovisor-$TS" "$BIN"; }
  systemctl daemon-reload; systemctl restart "$SVC"
  die "migration of $SVC failed — rolled back (the unit backup stays: $UNIT.before-cosmovisor-$TS)"
}

[ "${TEST_FAIL_AFTER_SWITCH:-0}" = 1 ] && { systemctl daemon-reload; rollback; }   # test hook: prove the rollback
# the binary path → the binary cosmovisor runs now (only if the node home can be traversed by others)
LINKED=0
if su -s /bin/sh nobody -c "test -x '$CV/current/bin/gembad'" 2>/dev/null; then
  mv "$BIN" "$BIN.before-cosmovisor-$TS"; ln -s "$CV/current/bin/gembad" "$BIN"; LINKED=1
else
  warn "$HOME_DIR is not readable by other users: $BIN stays a plain copy (CLI only; the node runs the cosmovisor one)"
fi

# ---------------------------------------------------------------- 5. the upgrade agent
install -m 0755 "$HERE/auto/upgrade-agent.sh" /usr/local/bin/gemba-upgrade-agent
install -d -m 0755 /etc/gemba
install -d -m 0750 -o "$NUSER" -g "$NGROUP" /var/cache/gemba-upgrade
printf '# written by migrate-to-cosmovisor.sh\nHOME_DIR=%s\nNODE=%s\nCACHE=/var/cache/gemba-upgrade\n' "$HOME_DIR" "$RPC" >"$AGENT_ENV"
cat >"/etc/systemd/system/$AGENT_UNIT.service" <<UNITEOF
[Unit]
Description=GembaBlockchain upgrade agent: prepares the binary for a scheduled on-chain upgrade ($SVC)
After=network-online.target $SVC.service
[Service]
Type=oneshot
User=$NUSER
Environment=HOME=/var/cache/gemba-upgrade
Environment=UPGRADE_AGENT_ENV=$AGENT_ENV
ExecStart=/usr/local/bin/gemba-upgrade-agent
Nice=15
IOSchedulingClass=idle
UNITEOF
cat >"/etc/systemd/system/$AGENT_UNIT.timer" <<'UNITEOF'
[Unit]
Description=Check for a scheduled on-chain upgrade every 10 minutes
[Timer]
OnCalendar=*:0/10
RandomizedDelaySec=60
Persistent=true
[Install]
WantedBy=timers.target
UNITEOF

# ---------------------------------------------------------------- 6. the one restart, and the check
systemctl daemon-reload
say "restarting $SVC under cosmovisor"
systemctl restart "$SVC" || rollback
ok=0
for i in $(seq 1 30); do
  sleep 3
  h=$(curl -s --max-time 3 "${RPC/tcp:/http:}/status" | jq -r '.result.sync_info.latest_block_height // empty' 2>/dev/null || true)
  if systemctl is-active --quiet "$SVC" && [ -n "$h" ] && [ "$h" -gt "$H0" ]; then ok=1; break; fi
done
[ "$ok" = 1 ] || rollback
pgrep -u "$NUSER" -x cosmovisor >/dev/null || rollback
systemctl enable --now "$AGENT_UNIT.timer" >/dev/null 2>&1
su -s /bin/bash "$NUSER" -c "HOME=/var/cache/gemba-upgrade UPGRADE_AGENT_ENV=$AGENT_ENV /usr/local/bin/gemba-upgrade-agent" || warn "the agent's first run reported a problem (see /var/cache/gemba-upgrade/agent.log)"
say "DONE: $SVC runs under cosmovisor at height $h (was $H0), gembad $VER unchanged; agent timer on"
say "unit backup: $UNIT.before-cosmovisor-$TS$( [ $LINKED = 1 ] && echo " · binary backup: $BIN.before-cosmovisor-$TS")"

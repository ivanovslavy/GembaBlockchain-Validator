#!/usr/bin/env bash
# gemba-snapshot-publish — turn the provider node's newest state-sync snapshot into a downloadable archive.
# Runs from a systemd timer on the provider box. For each NEW snapshot in the node's store it:
#   1. copies the snapshot store (the running node keeps its metadata DB locked) into a scratch home,
#   2. `gembad snapshots dump <height> <format>` → a portable .tar.gz,
#   3. writes <file>.sha256 and latest.json (chain id, height, format, file, sha256, size, the trust point and the
#      public RPC the light client checks against), atomically,
#   4. keeps the newest KEEP archives.
# New nodes use it through install.sh (SNAPSHOT=auto, the default). Read-only towards the chain.
set -euo pipefail
NODE_HOME=${NODE_HOME:-/var/lib/gembad-snap}
NODE_USER=${NODE_USER:-gembad-snap}
NODE_RPC=${NODE_RPC:-http://127.0.0.1:36657}
OUT=${OUT:-/var/www/statesync/snapshots}
PUBLIC_BASE=${PUBLIC_BASE:-https://statesync.gembachain.io}
CHAIN_ID=${CHAIN_ID:-gemba-testnet-1}
KEEP=${KEEP:-2}
BIN=${BIN:-$NODE_HOME/cosmovisor/current/bin/gembad}   # the version the provider node runs now (cosmovisor); after an upgrade it matches its data
[ -x "$BIN" ] || BIN=/usr/local/bin/gembad
log() { logger -t gemba-snapshot-publish -- "$*"; echo "$*"; }

mkdir -p "$OUT"
STORE="$NODE_HOME/data/snapshots"
[ -d "$STORE" ] || { log "no snapshot store yet"; exit 0; }
# newest <height>/<format> directory that has chunk files
latest=$(find "$STORE" -mindepth 2 -maxdepth 2 -type d -regex '.*/[0-9]+/[0-9]+' 2>/dev/null | awk -F/ '{print $(NF-1), $NF}' | sort -n | tail -1)
[ -n "$latest" ] || { log "no snapshot yet"; exit 0; }
read -r H F <<<"$latest"
FILE="gemba-testnet-1-snapshot-$H-$F.tar.gz"
if [ -f "$OUT/$FILE" ] && [ -f "$OUT/latest.json" ] && grep -q "\"height\": $H," "$OUT/latest.json"; then exit 0; fi
# a snapshot is complete when the node lists it (it is written to the metadata DB last)
WORK=$(mktemp -d /var/tmp/gemba-snap-XXXX); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home/data" "$WORK/home/config"
cp -a "$STORE" "$WORK/home/data/snapshots"
cp "$NODE_HOME/config/app.toml" "$NODE_HOME/config/config.toml" "$WORK/home/config/" 2>/dev/null || true
chown -R "$NODE_USER:$NODE_USER" "$WORK"
cd "$WORK"   # gembad's root command reads a RELATIVE data dir: run it where the node user can read
# (capture first: `| grep -q` would SIGPIPE gembad and pipefail would call a listed snapshot "incomplete")
LISTED=$(sudo -u "$NODE_USER" HOME="$WORK" "$BIN" snapshots list --home "$WORK/home" 2>/dev/null || true)
if ! grep -q "height: $H " <<<"$LISTED"; then
  log "snapshot $H not complete yet"; exit 0
fi
( cd "$WORK" && sudo -u "$NODE_USER" HOME="$WORK" "$BIN" snapshots dump "$H" "$F" --home "$WORK/home" -o "$WORK/$FILE" >/dev/null 2>&1 )
[ -s "$WORK/$FILE" ] || { log "dump of $H failed"; exit 1; }
SHA=$(sha256sum "$WORK/$FILE" | awk '{print $1}'); SIZE=$(stat -c %s "$WORK/$FILE")
# trust point = the snapshot height itself (the light client verifies forward from it)
HASH=$(curl -s --max-time 10 "$NODE_RPC/block?height=$H" | grep -oE '"block_id":\{"hash":"[0-9A-F]{64}' | head -1 | grep -oE '[0-9A-F]{64}')
[ -n "$HASH" ] || { log "cannot read block $H from the node"; exit 1; }
install -m 644 "$WORK/$FILE" "$OUT/$FILE.part" && mv "$OUT/$FILE.part" "$OUT/$FILE"
echo "$SHA  $FILE" > "$OUT/$FILE.sha256"
cat > "$OUT/latest.json.part" <<J
{
  "chain_id": "$CHAIN_ID",
  "height": $H,
  "format": $F,
  "file": "$FILE",
  "url": "$PUBLIC_BASE/snapshots/$FILE",
  "sha256": "$SHA",
  "size": $SIZE,
  "trust_height": $H,
  "trust_hash": "$HASH",
  "rpc": "$PUBLIC_BASE/rpc",
  "created": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
J
chmod 644 "$OUT/latest.json.part" && mv "$OUT/latest.json.part" "$OUT/latest.json"
# keep the newest $KEEP archives
ls -1t "$OUT"/gemba-testnet-1-snapshot-*.tar.gz 2>/dev/null | tail -n +$((KEEP + 1)) | while read -r old; do rm -f "$old" "$old.sha256"; done
log "published snapshot $H ($SIZE bytes, sha256 $SHA)"

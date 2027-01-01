#!/usr/bin/env bash
# =============================================================================
# upgrade-agent.sh — prepares the node for an on-chain software upgrade, by itself.
#
# Installed by install.sh on every node (timer, every 10 minutes, as the node's user). It:
#   1. asks the node whether a software-upgrade plan is scheduled (x/upgrade; passed by governance);
#   2. reads the commit from the plan's info ({"commit":"<40 hex>"}) and checks that this commit is on the
#      main branch of the PUBLIC repository — nothing else is ever built;
#   3. builds gembad from that commit's source ON THIS MACHINE (no downloaded binaries), with the plan's
#      name stamped in, so the new binary applies exactly that plan;
#   4. puts it where cosmovisor looks for it: $HOME_DIR/cosmovisor/upgrades/<plan>/bin/gembad.
# At the plan's height the running gembad stops with "UPGRADE NEEDED" and cosmovisor switches to the
# prepared binary and starts it again — a few seconds, with no person involved.
#
# State and the build cache: ~/.cache/gemba-upgrade (the log is agent.log there). Re-running is safe.
# =============================================================================
set -euo pipefail
for _f in /etc/gemba/upgrade-agent.env "${UPGRADE_AGENT_ENV:-}"; do [ -n "$_f" ] && [ -f "$_f" ] && . "$_f"; done
HOME_DIR="${HOME_DIR:-$HOME/.gembad}"
NODE="${NODE:-tcp://localhost:26657}"
REPO_URL="${REPO_URL:-https://github.com/ivanovslavy/GembaBlockchain-Validator.git}"
REPO_BRANCH="${REPO_BRANCH:-main}"
CACHE="${CACHE:-$HOME/.cache/gemba-upgrade}"
GEMBAD="${GEMBAD:-$HOME_DIR/cosmovisor/current/bin/gembad}"
[ -x "$GEMBAD" ] || GEMBAD=/usr/local/bin/gembad
mkdir -p "$CACHE"
LOG="$CACHE/agent.log"
log() { echo "[$(date -Is)] $*" >>"$LOG"; [ -t 1 ] && echo "$*"; return 0; }
exec 9>"$CACHE/.lock"; flock -n 9 || exit 0            # one run at a time
# gembad's root command reads a RELATIVE "data" dir: from a timer the working directory is / (not writable), and
# every query would panic — which used to look like "no upgrade scheduled". Run from our own writable cache.
cd "$CACHE"
# Go keeps its module and build caches inside our cache (never in the user's own ~/go or ~/.cache)
export GOPATH="$CACHE/gopath" GOCACHE="$CACHE/gocache"
clean_cache() { # clean_cache [build dir to keep]: everything a finished build no longer needs (~4-5 GB)
  [ -d "$GOPATH" ] && chmod -R u+w "$GOPATH" 2>/dev/null; rm -rf "$GOPATH" "$GOCACHE" "$CACHE"/src-* "$CACHE"/go-* "$CACHE"/evm-* "$CACHE/tmp"
  [ -d "$CACHE/builds" ] && find "$CACHE/builds" -mindepth 1 -maxdepth 1 -type d ! -name "${1:-__none__}" -exec rm -rf {} + 2>/dev/null
  return 0
}

# a failed query is an error, never "nothing scheduled"
if ! plan=$("$GEMBAD" query upgrade plan --node "$NODE" -o json 2>"$CACHE/query.err"); then
  log "cannot ask the node for a scheduled upgrade ($NODE): $(tail -c 300 "$CACHE/query.err" | tr '\n' ' ')"; exit 1
fi
[ -n "$plan" ] || plan='{}'
name=$(jq -r '(.plan // .).name // empty' <<<"$plan" 2>/dev/null || true)
if [ -z "$name" ]; then                                 # nothing scheduled: leftovers of a past upgrade can go
  [ -d "$GOPATH" ] || [ -n "$(ls -A "$CACHE/builds" 2>/dev/null)" ] && { clean_cache; log "no upgrade scheduled — cache cleaned"; }
  exit 0
fi
height=$(jq -r '(.plan // .).height // empty' <<<"$plan")
info=$(jq -r '(.plan // .).info // empty' <<<"$plan")
[[ "$name" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || { log "plan name '$name' refused (letters, digits . _ - only)"; exit 1; }
commit=$(jq -r '.commit // empty' <<<"$info" 2>/dev/null || true)
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || { log "plan $name: its info has no full commit ({\"commit\":\"<40 hex>\"}) — cannot prepare"; exit 1; }

dest="$HOME_DIR/cosmovisor/upgrades/$name/bin"
if [ -x "$dest/gembad" ] && [ "$(cat "$dest/.prepared-commit" 2>/dev/null)" = "$commit" ]; then exit 0; fi   # already prepared
log "plan $name at height $height, commit $commit — preparing"

# --- the source: exactly that commit, and only if it is on the public main branch ---
R="$CACHE/repo"
if [ -d "$R/.git" ]; then git -C "$R" fetch -q origin "$REPO_BRANCH"
else rm -rf "$R"; git clone -q --filter=blob:none --no-checkout "$REPO_URL" "$R"; git -C "$R" fetch -q origin "$REPO_BRANCH"; fi
git -C "$R" cat-file -e "$commit^{commit}" 2>/dev/null || { log "plan $name: commit $commit is not in $REPO_URL"; exit 1; }
git -C "$R" merge-base --is-ancestor "$commit" "origin/$REPO_BRANCH" || { log "plan $name: commit $commit is not on $REPO_BRANCH — refused"; exit 1; }
SRC="$CACHE/src-$commit"
if [ ! -d "$SRC" ]; then rm -rf "$SRC.tmp"; mkdir -p "$SRC.tmp"; git -C "$R" archive "$commit" | tar -x -C "$SRC.tmp"; mv "$SRC.tmp" "$SRC"; fi

# --- the Go toolchain that commit asks for (in the cache, no sudo) ---
GO_VERSION=$(sed -n 's/^GO_VERSION="\{0,1\}\([0-9.]*\)"\{0,1\}.*/\1/p' "$SRC/network.env" | head -1)
GO=$(command -v go || true); [ -z "$GO" ] && [ -x /usr/local/go/bin/go ] && GO=/usr/local/go/bin/go
have=$([ -n "$GO" ] && "$GO" version | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)
if [ -z "$have" ] || [ "$(printf '%s\n%s\n' "$GO_VERSION" "$have" | sort -V | head -1)" != "$GO_VERSION" ]; then
  case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) log "unsupported arch"; exit 1;; esac
  if [ ! -x "$CACHE/go-$GO_VERSION/bin/go" ]; then
    log "fetching Go $GO_VERSION"
    curl -sSfL "https://go.dev/dl/go${GO_VERSION}.linux-${arch}.tar.gz" -o "$CACHE/go.tgz"
    rm -rf "$CACHE/go-$GO_VERSION" "$CACHE/go"; tar -C "$CACHE" -xzf "$CACHE/go.tgz"; mv "$CACHE/go" "$CACHE/go-$GO_VERSION"; rm -f "$CACHE/go.tgz"
  fi
  GO="$CACHE/go-$GO_VERSION/bin/go"
fi
export PATH="$(dirname "$GO"):$PATH"

# --- build, with the plan's name stamped in (one build per plan+commit, reused) ---
short=${commit:0:7}
out="$CACHE/builds/$name-$short/gembad"
if [ ! -x "$out" ]; then
  log "building gembad $short for plan $name (a few minutes; Nice 15)"
  mkdir -p "$CACHE/builds/$name-$short" "$CACHE/tmp"
  if ! GOTMPDIR="$CACHE/tmp" BUILD_DIR="$CACHE/evm-$short" OUT="$out.new" GEMBAD_VERSION="$short" GEMBAD_COMMIT="$short" UPGRADE_NAME="$name" \
       nice -n 15 bash "$SRC/src/chain/gembad/build-gembad.sh" >>"$LOG" 2>&1; then
    log "plan $name: BUILD FAILED — see $LOG"; rm -f "$out.new"; exit 1
  fi
  mv "$out.new" "$out"; rm -rf "$CACHE/evm-$short" "$CACHE/tmp"
fi
ver=$("$out" version 2>&1 | head -1)
[ "$ver" = "$short" ] || { log "plan $name: the built binary reports '$ver', expected '$short' — refused"; exit 1; }

mkdir -p "$dest"
install -m 0755 "$out" "$dest/gembad.new" && mv "$dest/gembad.new" "$dest/gembad"
echo "$commit" >"$dest/.prepared-commit"
log "plan $name READY: $dest/gembad ($short) — cosmovisor switches to it at height $height"
# free the disk: the Go module and build caches, the extracted source and older builds (~4-5 GB) are not needed
# once the binary is in place (the next plan downloads what it needs again)
clean_cache "$name-$short"
log "cache cleaned: $(du -sh "$CACHE" 2>/dev/null | cut -f1) left"

#!/bin/bash
# Tests updating end to end, the way a released Hop updates: an old build
# checks a signed feed, downloads the new one, and is replaced by it when it
# quits. And that it refuses a tampered download or a feed without its
# signature.
#
#   Scripts/test-update.sh             Apple Development signing, then signed like dist
#   Scripts/test-update.sh plain       only the first
#   Scripts/test-update.sh hardened    only the second (Developer ID, hardened runtime)
#
# HOP_UPDATE_FROM=<folder> builds the old version from that checkout instead of
# this one: the last release's, to test that it updates to this (after moving
# to a new Sparkle, say).
#
# Debug builds ("Hop Debug") on throwaway data, with a throwaway key (never
# your Keychain's) and a feed served from this Mac. Hop windows open and
# close while it runs; it needs no focus.
set -uo pipefail
if [[ -n "${HOP_UPDATE_FROM:-}" ]]; then
  # A relative folder is relative to where this was run.
  HOP_UPDATE_FROM=$(cd "$HOP_UPDATE_FROM" && pwd) && [[ -x "$HOP_UPDATE_FROM/Scripts/build.sh" ]] \
    || { echo "HOP_UPDATE_FROM isn't a checkout of Hop" >&2; exit 2; }
fi
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
BIN=.build/artifacts/sparkle/Sparkle/bin
if (( $# )); then
  PASSES=("$@")
  for p in "${PASSES[@]}"; do
    case "$p" in
      plain|hardened) ;;
      *) echo "usage: Scripts/test-update.sh [plain|hardened ...]" >&2; exit 2 ;;
    esac
  done
else
  PASSES=(plain hardened)
fi

WORK=$(mktemp -d /tmp/hop-update-test.XXXXXX) || exit 1
SERVER=""

kill_work_hop() {
  local pid alive
  local -a pids=()
  while IFS= read -r pid; do
    [[ -n "$pid" ]] && pids+=("$pid")
  done < <(pgrep -f "$WORK/app/Hop.app/Contents/MacOS/Hop" 2>/dev/null || true)
  (( ${#pids[@]} > 0 )) || return 0
  kill "${pids[@]}" 2>/dev/null || true
  for _ in $(seq 1 10); do
    alive=false
    for pid in "${pids[@]}"; do
      kill -0 "$pid" 2>/dev/null && alive=true
    done
    [[ "$alive" == false ]] && return 0
    sleep 0.2
  done
  kill -9 "${pids[@]}" 2>/dev/null || true
}

cleanup() {
  [[ -n "$SERVER" ]] && { kill "$SERVER" 2>/dev/null || true; }
  kill_work_hop
  reset_sparkle
}
# build/Hop.app is left a test build with a dead feed; the next Scripts/build.sh makes a real one.
trap 'cleanup; rm -rf build/Hop.app' EXIT
trap 'exit 130' INT TERM
fail() { echo "  FAIL: $*"; echo "  (kept $WORK)"; trap - EXIT; cleanup; rm -rf build/Hop.app; exit 1; }

# Sparkle keeps its own state outside Hop's data folder: settings in the debug
# app's defaults, downloads in its cache, and launchd jobs while installing.
reset_sparkle() {
  local key
  while IFS= read -r key; do
    [[ -n "$key" ]] && defaults delete sh.amr.hop.debug "$key" 2>/dev/null
  done < <(defaults read sh.amr.hop.debug 2>/dev/null | sed -n 's/^ *"\{0,1\}\(SU[A-Za-z]*\)"\{0,1\} = .*/\1/p')
  rm -rf "$HOME/Library/Caches/sh.amr.hop.debug/org.sparkle-project.Sparkle"
  for job in sh.amr.hop.debug-sparkle-updater sh.amr.hop.debug-sparkle-progress; do
    launchctl remove "$job" 2>/dev/null
  done
}

swift package resolve >/dev/null || exit 1
[[ -x "$BIN/generate_appcast" ]] || { echo "no Sparkle tools in $BIN"; exit 1; }

# A throwaway Ed25519 key, in Sparkle's file format (the base64 seed).
cat > "$WORK/key.swift" <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
try! key.rawRepresentation.base64EncodedString().write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
PUBLIC=$(xcrun swift "$WORK/key.swift" "$WORK/key") || exit 1

cat > "$WORK/server.py" <<'PY'
import http.server
import os
import sys

directory, port_file = sys.argv[1], sys.argv[2]

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=directory, **kwargs)

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/legacy/appcast.xml":
            self.send_response(302)
            self.send_header("Location", "/releases/latest/download/appcast.xml")
            self.end_headers()
            return
        if path == "/releases/latest/download/appcast.xml":
            self.send_response(302)
            self.send_header("Location", "/releases/download/v0.0.2/appcast.xml")
            self.end_headers()
            return
        prefix = "/releases/download/v0.0.2/"
        if path.startswith(prefix):
            self.path = "/" + path[len(prefix):]
            return super().do_GET()
        self.send_error(404)

    def log_message(self, format, *args):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
tmp = port_file + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(str(server.server_address[1]))
os.replace(tmp, port_file)
server.serve_forever()
PY

# Start the feed server once on an ephemeral port (0) before building versions so
# the bound port is guaranteed free and ready before any build or Sparkle check.
mkdir -p "$WORK/feed"
PORT_FILE="$WORK/port"
python3 "$WORK/server.py" "$WORK/feed" "$PORT_FILE" >/dev/null 2>&1 &
SERVER=$!
for _ in $(seq 1 100); do [[ -s "$PORT_FILE" ]] && break; sleep 0.05; done
[[ -s "$PORT_FILE" ]] || fail "update feed HTTP server failed to start"
PORT=$(cat "$PORT_FILE")

# Mimics GitHub Releases (latest/download -> 302 -> releases/download/v0.0.2/)
# and the legacy amr.sh redirect (/legacy/appcast.xml -> 302 -> latest/download).
FEED="http://127.0.0.1:$PORT/releases/latest/download/appcast.xml"
LEGACY_FEED="http://127.0.0.1:$PORT/legacy/appcast.xml"

# Builds one version into $2 (a folder), with the given feed URL and key.
# The new build, when Sparkle reopens it after Restart to Update, runs this
# on throwaway data of its own and quits, saving.
RELAUNCH_DATA="$WORK/relaunch-data"
printf '%s\n' "wait 1" "quit" > "$WORK/relaunched.hop"

build_version() { # version build folder feed [relaunch [checkout]]
  local checkout="${6:-$ROOT}"
  local relaunch_data="" relaunch_script=""
  [[ "${5:-}" == relaunch ]] && { relaunch_data="$RELAUNCH_DATA"; relaunch_script="$WORK/relaunched.hop"; }
  HOP_VERSION="$1" HOP_BUILD="$2" HOP_UPDATE_FEED="$4" HOP_UPDATE_KEY="$PUBLIC" \
    HOP_HARDENED=$([[ "$PASS" == hardened ]] && echo 1 || echo 0) \
    HOP_RELAUNCH_DATA_DIR="$relaunch_data" HOP_RELAUNCH_SCRIPT="$relaunch_script" \
    "$checkout/Scripts/build.sh" >"$WORK/build.log" 2>&1 || { cat "$WORK/build.log"; fail "build $1"; }
  rm -rf "$3"; mkdir -p "$3"
  ditto "$checkout/build/Hop.app" "$3/Hop.app"
  [[ "$checkout" == "$ROOT" ]] || rm -rf "$checkout/build/Hop.app"
}

# The feed for the new version, signed, as release.sh makes it.
make_feed() {
  rm -rf "${WORK:?}/feed/"*
  ditto -c -k --sequesterRsrc --keepParent "$WORK/new/Hop.app" "$WORK/feed/Hop-0.0.2.zip"
  printf '# Test notes\n\nThe new one.\n' > "$WORK/feed/Hop-0.0.2.md"
  "$BIN/generate_appcast" --ed-key-file "$WORK/key" \
    --download-url-prefix "http://127.0.0.1:$PORT/releases/download/v0.0.2/" \
    --embed-release-notes --maximum-deltas 0 "$WORK/feed" >"$WORK/appcast.log" 2>&1 \
    || { cat "$WORK/appcast.log"; fail "generate_appcast"; }
  rm -rf "$WORK/feed/old_updates"
  "$BIN/sign_update" --verify --ed-key-file "$WORK/key" "$WORK/feed/appcast.xml" >/dev/null 2>&1 \
    || fail "the feed isn't signed"
}

installed_build() { /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$WORK/app/Hop.app/Contents/Info.plist" 2>/dev/null; }
installed_feed() { /usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$WORK/app/Hop.app/Contents/Info.plist" 2>/dev/null; }
running_from_app() { pgrep -f "$WORK/app/Hop.app/Contents/MacOS/Hop" | head -n 1; }

# Runs the old build with a driver script, on fresh data. Sparkle's own state
# is reset by the caller (reset_sparkle), which may then set some up.
run_old() { # name expect-in-log script-lines…
  local name="$1" expected="$2"; shift 2
  local data; data=$(mktemp -d "$WORK/data-$name.XXXX")
  cp -R Tests/Fixtures/. "$data/" || fail "$name: copy fixtures"
  python3 - "$data/state.json" <<'PY' || fail "$name: shift fixture timestamps"
import json, sys, time
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    state = json.load(f)
tabs = state.get("tabs") or []
if tabs:
    shift = time.time() - 978307200 - max(tab["lastActive"] for tab in tabs)
    for tab in tabs:
        tab["lastActive"] += shift
    with open(path, "w", encoding="utf-8") as f:
        json.dump(state, f, indent=1)
PY
  printf '%s\n' "$@" > "$WORK/$name.hop"
  rm -f "$WORK/$name.stdout.log" "$WORK/$name.stderr.log"
  open -n -W --env HOP_DATA_DIR="$data" --env HOP_SCRIPT="$WORK/$name.hop" --env HOP_UPDATE_TEST=1 \
    --stdout "$WORK/$name.stdout.log" --stderr "$WORK/$name.stderr.log" "$WORK/app/Hop.app" &
  local opener=$!
  for _ in $(seq 1 360); do kill -0 "$opener" 2>/dev/null || break; sleep 0.25; done
  if kill -0 "$opener" 2>/dev/null; then
    kill_work_hop
    kill "$opener" 2>/dev/null || true
    fail "$name: timed out"
  fi
  wait "$opener" 2>/dev/null || true
  touch "$WORK/$name.stdout.log"
  grep '\[drive\]' "$WORK/$name.stdout.log" | sed 's/^.*\[drive\] /    /'
  ! grep -q '\[drive\].*FAIL' "$WORK/$name.stdout.log" || fail "$name"
  # It ran the script to the point it should have: not a launch that failed.
  grep -q "\[drive\] $expected" "$WORK/$name.stdout.log" || fail "$name: the run never got to “$expected”"
}

fresh_old() { rm -rf "$WORK/app"; ditto "$WORK/old" "$WORK/app"; reset_sparkle; }

# Build numbers shaped like real ones (UTC time).
OLD_BUILD=20261120000001
NEW_BUILD=20261120000002

for PASS in "${PASSES[@]}"; do
  echo "▶ $PASS"
  build_version 0.0.2 "$NEW_BUILD" "$WORK/new" "$FEED" relaunch
  build_version 0.0.1 "$OLD_BUILD" "$WORK/old" "$LEGACY_FEED" "" "${HOP_UPDATE_FROM:-$ROOT}"
  make_feed

  # A download changed after it was signed is refused, and nothing changes.
  cp "$WORK/feed/Hop-0.0.2.zip" "$WORK/good.zip"
  python3 -c 'import sys; f=open(sys.argv[1],"r+b"); f.seek(4000); b=f.read(1)[0]; f.seek(4000); f.write(bytes([b ^ 0xFF]))' "$WORK/feed/Hop-0.0.2.zip"
  fresh_old
  echo "  tampered download"
  run_old tampered PASS "call checkupdates" "wait 6" "show update" 'expect-has update "update is improperly signed"' "expect-not update ready" \
    'expect-has updateStatus "Couldn’t install the update:"'
  [[ "$(installed_build)" == "$OLD_BUILD" ]] || fail "a tampered download was installed"
  cp "$WORK/good.zip" "$WORK/feed/Hop-0.0.2.zip"

  # A feed without its signature is refused, even after failing for longer
  # than Sparkle's default 20 days of grace.
  cp "$WORK/feed/appcast.xml" "$WORK/good.xml"
  sed -i '' '/sparkle-signatures/,$d' "$WORK/feed/appcast.xml"
  grep -q '</rss>' "$WORK/feed/appcast.xml" || echo '</rss>' >> "$WORK/feed/appcast.xml"
  fresh_old
  defaults write sh.amr.hop.debug SUInitialFailedFeedSigningValidationDate -date "$(date -u -v-30d '+%Y-%m-%d %H:%M:%S +0000')"
  echo "  unsigned feed, failing for 30 days"
  run_old unsigned PASS "call checkupdates" "wait 4" "show update" 'expect-has update "feed is improperly signed"' "expect-not update ready" \
    'expect-has updateStatus "Couldn’t check:"'
  [[ "$(installed_build)" == "$OLD_BUILD" ]] || fail "an unsigned feed's update was installed"
  cp "$WORK/good.xml" "$WORK/feed/appcast.xml"

  # The real thing: found, downloaded, waiting, installed when Hop quits.
  fresh_old
  echo "  update, installed on quit"
  # Settings says so (a picture of it is left in build/ to look at).
  run_old update quitting "call checkupdates" 'waitfor update "ready 0.0.2" 30' \
    'expect updateStatus "Hop 0.0.2 is downloaded and installs when you quit."' \
    "key cmd+," "wait 1.5" "scrollend" "snapshot $ROOT/build/update-test-settings-$PASS.png" "quit"
  for _ in $(seq 1 120); do [[ "$(installed_build)" == "$NEW_BUILD" ]] && break; sleep 0.5; done
  [[ "$(installed_build)" == "$NEW_BUILD" ]] || fail "the update wasn't installed (still build $(installed_build))"
  [[ "$(installed_feed)" == "$FEED" ]] || fail "the installed app didn't switch to the new feed ($(installed_feed))"
  codesign --verify --deep --strict "$WORK/app/Hop.app" || fail "the installed app's signature doesn't verify"
  [[ "$(codesign -dv "$WORK/app/Hop.app" 2>&1 | grep -c 'flags=.*runtime')" == "$([[ "$PASS" == hardened ]] && echo 1 || echo 0)" ]] \
    || fail "the installed app isn't signed as this pass builds"
  echo "    installed the new build in the old one's place"

  # Restart to Update: Hop quits at once, the new build goes in and is
  # reopened (on its own throwaway data, where it saves as it quits).
  fresh_old
  rm -rf "$RELAUNCH_DATA"
  echo "  restart to update"
  run_old restart "ok update = ready 0.0.2" "call checkupdates" 'waitfor update "ready 0.0.2" 30' "call installnow" "wait 20" "log not-restarted"
  ! grep -q '\[drive\] not-restarted' "$WORK/restart.stdout.log" || fail "Restart to Update didn't quit Hop"
  for _ in $(seq 1 120); do [[ "$(installed_build)" == "$NEW_BUILD" ]] && break; sleep 0.5; done
  [[ "$(installed_build)" == "$NEW_BUILD" ]] || fail "Restart to Update didn't install (still build $(installed_build))"
  for _ in $(seq 1 60); do [[ -f "$RELAUNCH_DATA/state.json" ]] && break; sleep 0.5; done
  [[ -f "$RELAUNCH_DATA/state.json" ]] || fail "the new build wasn't reopened"
  for _ in $(seq 1 40); do [[ -z "$(running_from_app)" ]] && break; sleep 0.25; done
  pid=$(running_from_app); [[ -z "$pid" ]] || { kill_work_hop; fail "the reopened build didn't quit"; }
  echo "    installed and reopened"
done
kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; SERVER=""
echo "PASS"
rm -rf "$WORK"

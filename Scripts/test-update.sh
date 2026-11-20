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
# Debug builds ("Hop Debug") on throwaway data, with a throwaway key (never
# your Keychain's) and a feed served from this Mac. Hop windows open and
# close while it runs; it needs no focus.
set -uo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
BIN=.build/artifacts/sparkle/Sparkle/bin
if (( $# )); then PASSES=("$@"); else PASSES=(plain hardened); fi

WORK=$(mktemp -d /tmp/hop-update-test.XXXXXX)
SERVER=""
cleanup() {
  [[ -n "$SERVER" ]] && kill "$SERVER" 2>/dev/null
  reset_sparkle
}
trap cleanup EXIT
fail() { echo "  FAIL: $*"; echo "  (kept $WORK)"; trap - EXIT; cleanup; exit 1; }

# Sparkle keeps its own state outside Hop's data folder: settings in the debug
# app's defaults, downloads in its cache, and launchd jobs while installing.
reset_sparkle() {
  local key
  for key in $(defaults read sh.amr.hop.debug 2>/dev/null | sed -n 's/^ *"\{0,1\}\(SU[A-Za-z]*\)"\{0,1\} = .*/\1/p'); do
    defaults delete sh.amr.hop.debug "$key" 2>/dev/null
  done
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

PORT=$((20000 + RANDOM % 20000))
FEED="http://127.0.0.1:$PORT/appcast.xml"

# Builds one version into $2 (a folder), with the test feed and key.
build_version() { # version build folder
  ARK_VERSION="$1" ARK_BUILD="$2" ARK_UPDATE_FEED="$FEED" ARK_UPDATE_KEY="$PUBLIC" \
    ARK_HARDENED=$([[ "$PASS" == hardened ]] && echo 1 || echo 0) \
    Scripts/build.sh >"$WORK/build.log" 2>&1 || { cat "$WORK/build.log"; fail "build $1"; }
  rm -rf "$3"; mkdir -p "$3"
  ditto build/Hop.app "$3/Hop.app"
}

# The feed for the new version, signed, as release.sh makes it.
make_feed() {
  rm -rf "$WORK/feed"; mkdir -p "$WORK/feed"
  ditto -c -k --sequesterRsrc --keepParent "$WORK/new/Hop.app" "$WORK/feed/Hop-0.0.2.zip"
  printf '# Test notes\n\nThe new one.\n' > "$WORK/feed/Hop-0.0.2.md"
  "$BIN/generate_appcast" --ed-key-file "$WORK/key" --download-url-prefix "http://127.0.0.1:$PORT/" \
    --embed-release-notes --maximum-deltas 0 "$WORK/feed" >"$WORK/appcast.log" 2>&1 \
    || { cat "$WORK/appcast.log"; fail "generate_appcast"; }
  rm -rf "$WORK/feed/old_updates"
  "$BIN/sign_update" --verify --ed-key-file "$WORK/key" "$WORK/feed/appcast.xml" >/dev/null 2>&1 \
    || fail "the feed isn't signed"
}

installed_build() { /usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$WORK/app/Hop.app/Contents/Info.plist" 2>/dev/null; }

# Runs the old build with a driver script; it checks, and quits if told to.
run_old() { # name script-lines…
  local name="$1"; shift
  local data; data=$(mktemp -d "$WORK/data-$name.XXXX")
  cp -R Tests/Fixtures/. "$data/"
  printf '%s\n' "$@" > "$WORK/$name.ark"
  reset_sparkle
  open -n -W --env ARK_DATA_DIR="$data" --env ARK_SCRIPT="$WORK/$name.ark" --env ARK_UPDATE_TEST=1 \
    --stdout "$WORK/$name.log" --stderr "$WORK/$name.log" "$WORK/app/Hop.app" &
  local opener=$!
  for _ in $(seq 1 360); do kill -0 "$opener" 2>/dev/null || break; sleep 0.25; done
  if kill -0 "$opener" 2>/dev/null; then
    # Only the copy started here, in this run's own folder.
    local pid; pid=$(pgrep -f "$WORK/app/Hop.app/Contents/MacOS/Hop" | head -1)
    [[ -n "$pid" ]] && kill "$pid"
    fail "$name: timed out"
  fi
  grep '\[drive\]' "$WORK/$name.log" | sed 's/^.*\[drive\] /    /'
  ! grep -q '\[drive\].*FAIL' "$WORK/$name.log" || fail "$name"
}

for PASS in "${PASSES[@]}"; do
  echo "▶ $PASS"
  build_version 0.0.2 2 "$WORK/new"
  build_version 0.0.1 1 "$WORK/old"
  make_feed
  python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/feed" >/dev/null 2>&1 &
  SERVER=$!
  sleep 0.5

  # A download changed after it was signed is refused, and nothing changes.
  cp "$WORK/feed/Hop-0.0.2.zip" "$WORK/good.zip"
  printf 'x' | dd of="$WORK/feed/Hop-0.0.2.zip" bs=1 seek=4000 conv=notrunc 2>/dev/null
  rm -rf "$WORK/app"; ditto "$WORK/old" "$WORK/app"
  echo "  tampered download"
  run_old tampered "call checkupdates" "wait 6" "show update" 'expect-has update "update is improperly signed"' "expect-not update ready"
  [[ "$(installed_build)" == 1 ]] || fail "a tampered download was installed"
  cp "$WORK/good.zip" "$WORK/feed/Hop-0.0.2.zip"

  # A feed without its signature is refused.
  cp "$WORK/feed/appcast.xml" "$WORK/good.xml"
  sed -i '' '/sparkle-signatures/,$d' "$WORK/feed/appcast.xml"
  grep -q '</rss>' "$WORK/feed/appcast.xml" || echo '</rss>' >> "$WORK/feed/appcast.xml"
  echo "  unsigned feed"
  run_old unsigned "call checkupdates" "wait 4" "show update" 'expect-has update "feed is improperly signed"' "expect-not update ready"
  [[ "$(installed_build)" == 1 ]] || fail "an unsigned feed's update was installed"
  cp "$WORK/good.xml" "$WORK/feed/appcast.xml"

  # The real thing: found, downloaded, waiting, installed when Hop quits.
  echo "  update"
  run_old update "call checkupdates" 'waitfor update "ready 0.0.2" 30' "quit"
  for _ in $(seq 1 120); do [[ "$(installed_build)" == 2 ]] && break; sleep 0.5; done
  [[ "$(installed_build)" == 2 ]] || fail "the update wasn't installed (still build $(installed_build))"
  codesign --verify --deep --strict "$WORK/app/Hop.app" || fail "the installed app's signature doesn't verify"
  [[ "$(codesign -dv "$WORK/app/Hop.app" 2>&1 | grep -c 'flags=.*runtime')" == "$([[ "$PASS" == hardened ]] && echo 1 || echo 0)" ]] \
    || fail "the installed app isn't signed as this pass builds"
  echo "    installed build 2 at the old one's place"

  kill "$SERVER" 2>/dev/null; wait "$SERVER" 2>/dev/null; SERVER=""
done
echo "PASS"
rm -rf "$WORK"

#!/bin/bash
# Debug builds only. Launches build/Hop.app on a throwaway data folder, saves a
# picture of its window, then quits it. Your real Hop data is never touched.
#
#   Scripts/snapshot.sh OUT.png [commandbar|find] [DATA_DIR]
#
# DATA_DIR defaults to /tmp/hop-test; put a state.json there to stage a session.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${1:?usage: Scripts/snapshot.sh OUT.png [commandbar|find] [DATA_DIR]}"
SHOW="${2:-}"
DATA="${3:-/tmp/hop-test}"
mkdir -p "$DATA"
rm -f "$OUT"

# Only ever the debug build: a release build ignores HOP_DATA_DIR.
[[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" build/Hop.app/Contents/Info.plist 2>/dev/null)" == "sh.amr.hop.debug" ]] \
  || { echo "build/Hop.app isn't the debug build; run Scripts/build.sh first"; exit 2; }

HOP_DATA_DIR="$DATA" HOP_SNAPSHOT="$OUT" HOP_SNAPSHOT_SHOW="$SHOW" HOP_SNAPSHOT_DELAY="${HOP_SNAPSHOT_DELAY:-5}" \
  build/Hop.app/Contents/MacOS/Hop >"$DATA/log.txt" 2>&1 &
PID=$!
for _ in $(seq 1 80); do [[ -s "$OUT" ]] && break; sleep 0.25; done
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
[[ -s "$OUT" ]] && echo "$OUT" || { echo "no snapshot; see $DATA/log.txt" >&2; exit 1; }

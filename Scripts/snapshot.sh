#!/bin/bash
# Debug builds only. Launches build/Hop.app on a throwaway data folder, saves a
# picture of its window, then quits it. Your real Hop data is never touched.
#
#   Scripts/snapshot.sh OUT.png [commandbar|find] [DATA_DIR]
#
# DATA_DIR defaults to a fresh temporary folder; pass a path with a state.json
# to stage a specific session.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${1:?usage: Scripts/snapshot.sh OUT.png [commandbar|find] [DATA_DIR]}"
SHOW="${2:-}"
OWN_DATA=false
if [[ -n "${3:-}" ]]; then
  DATA="$3"
  mkdir -p "$DATA"
else
  DATA=$(mktemp -d /tmp/hop-snapshot.XXXXXX)
  OWN_DATA=true
fi
rm -f "$OUT"

# Only ever the debug build: a release build ignores HOP_DATA_DIR.
[[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" build/Hop.app/Contents/Info.plist 2>/dev/null || true)" == "sh.amr.hop.debug" ]] \
  || { echo "build/Hop.app isn't the debug build; run Scripts/build.sh first" >&2; [[ "$OWN_DATA" == true ]] && rm -rf "$DATA"; exit 2; }

PID=""
cleanup() {
  if [[ -n "$PID" ]]; then
    kill "$PID" 2>/dev/null || true
    for _ in $(seq 1 10); do kill -0 "$PID" 2>/dev/null || break; sleep 0.2; done
    kill -9 "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
  fi
  if [[ "$OWN_DATA" == true && -s "$OUT" ]]; then
    rm -rf "$DATA"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

DELAY="${HOP_SNAPSHOT_DELAY:-5}"
DELAY_INT="${DELAY%%.*}"
[[ "$DELAY_INT" =~ ^[0-9]+$ ]] || DELAY_INT=0
POLLS=$(( (DELAY_INT + 15) * 4 ))
HOP_DATA_DIR="$DATA" HOP_SNAPSHOT="$OUT" HOP_SNAPSHOT_SHOW="$SHOW" HOP_SNAPSHOT_DELAY="$DELAY" \
  build/Hop.app/Contents/MacOS/Hop >"$DATA/log.txt" 2>&1 &
PID=$!
for _ in $(seq 1 "$POLLS"); do [[ -s "$OUT" ]] && break; sleep 0.25; done
if [[ -s "$OUT" ]]; then
  echo "$OUT"
else
  echo "no snapshot; see $DATA/log.txt" >&2
  exit 1
fi

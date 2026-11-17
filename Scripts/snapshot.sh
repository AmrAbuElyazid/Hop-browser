#!/bin/bash
# Debug builds only. Launches build/Ark.app on a throwaway data folder, saves a
# picture of its window, then quits it. Your real Ark data is never touched.
#
#   Scripts/snapshot.sh OUT.png [commandbar|find] [DATA_DIR]
#
# DATA_DIR defaults to /tmp/ark-test; put a state.json there to stage a session.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${1:?usage: Scripts/snapshot.sh OUT.png [commandbar|find] [DATA_DIR]}"
SHOW="${2:-}"
DATA="${3:-/tmp/ark-test}"
mkdir -p "$DATA"
rm -f "$OUT"

ARK_DATA_DIR="$DATA" ARK_SNAPSHOT="$OUT" ARK_SNAPSHOT_SHOW="$SHOW" ARK_SNAPSHOT_DELAY="${ARK_SNAPSHOT_DELAY:-5}" \
  build/Ark.app/Contents/MacOS/Ark >"$DATA/log.txt" 2>&1 &
PID=$!
for _ in $(seq 1 80); do [[ -s "$OUT" ]] && break; sleep 0.25; done
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
[[ -s "$OUT" ]] && echo "$OUT" || { echo "no snapshot; see $DATA/log.txt" >&2; exit 1; }

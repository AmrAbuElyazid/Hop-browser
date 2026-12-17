#!/bin/bash
# Debug builds only. Plays a test script against Hop: real key presses and
# mouse drags sent into its window, with checks on what happened. Runs on a
# throwaway copy of Tests/Fixtures, so your real Hop data is never touched.
#
#   Scripts/drive.sh Tests/UI/commandbar.hop [more scripts…]
#
# Script commands (one per line, # for comments):
#   activate                       bring Hop forward (needed for real key routing)
#   key cmd+t | down | escape      press a key or shortcut
#   keydown cmd+q | keyup cmd+q    only press it, or only let it go (held keys)
#   type "text"                    type characters
#   click LABEL [fx fy [count]]    click a labeled view (fx/fy: where inside it, 0–1)
#   drag FROM TO [fy [dx [hold]]]  drag one labeled view to another (fy: how far down TO)
#   dragby LABEL DX DY             drag a labeled view by an offset
#   call ACTION [args]             set something up directly (open URL, newFolder, peek…)
#   expect NAME VALUE              check the state; `dump` lists every NAME
#   waitfor NAME VALUE [SECONDS]   wait (up to 2s) for the state to become VALUE
#   expect-has NAME TEXT           check NAME contains TEXT
#   snapshot OUT.png | dump | show NAME | labels | wait SECONDS | log TEXT | quit (as ⌘Q, saving)
#   popup LABEL TITLE              pick from a labeled pop-up button's menu
#   scrollend                      scroll the window in front to its end (Settings' last section)
#   raise                          put Hop's window on top without taking the keys (for "# background")
#   screenshot OUT.png [panel]     the window as the screen shows it, pixel for pixel (must be on
#                                  screen); panel: the panel in front instead (⌘Q's)
#   hover LABEL [fx fy]            the pointer moving over the page there, without the keys
#   zoomto SCALE | magnify SCALE   View › Zoom to a scale | where a pinch ends
#   pdfbar zoomin|zoomout|download|hide   a button on WebKit's PDF bar
#   display add NAME W H [SCALE] | display remove NAME
#                                  a stand-in monitor plugged in (W×H points, SCALE 2
#                                  for Retina) or unplugged (Tests/Tools/vdisplay)
#   movetodisplay NAME|main [fill|center|W H]   the window onto a monitor
#   fullscreen on|off | minimize | restore | hideapp | unhideapp
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
[[ $# -ge 1 ]] || { sed -n '2,33p' "$0"; exit 2; }

# The stand-in monitor scripts plug in and out (display add|remove).
if [[ ! -x build/vdisplay || Tests/Tools/vdisplay.m -nt build/vdisplay ]]; then
  mkdir -p build
  xcrun clang -fobjc-arc -O2 -framework Foundation -framework CoreGraphics Tests/Tools/vdisplay.m -o build/vdisplay || exit 1
fi

# Only ever the debug build: a release build (left in build/ by
# Scripts/release.sh) ignores HOP_DATA_DIR and would run on your real data.
bundle_id=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" build/Hop.app/Contents/Info.plist 2>/dev/null)
if [[ "$bundle_id" != "sh.amr.hop.debug" ]]; then
  echo "build/Hop.app isn't the debug build (${bundle_id:-none}); run Scripts/build.sh first"; exit 2
fi

# Folders kept from failed runs, after a week.
find /private/tmp -maxdepth 1 -name 'hop-drive.*' -type d -mtime +7 -exec rm -rf {} + 2>/dev/null
# Stopped partway (^C, a kill): its web server goes too.
server=""; opener=""
cleanup() {
  [[ -n "$server" ]] && kill "$server" 2>/dev/null
  [[ -n "$opener" ]] && kill "$opener" 2>/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT TERM

status=0
for script in "$@"; do
  data=$(mktemp -d /tmp/hop-drive.XXXXXX)
  cp -R Tests/Fixtures/. "$data/"
  # Its tabs moved to the present, in the order they were used, whenever
  # the fixture was saved: unpinned tabs archive after 12 hours, which
  # would empty Today.
  python3 -c '
import json, sys, time
path = sys.argv[1]
state = json.load(open(path))
shift = time.time() - 978307200 - max(tab["lastActive"] for tab in state["tabs"])
for tab in state["tabs"]: tab["lastActive"] += shift
json.dump(state, open(path, "w"), indent=1)
' "$data/state.json"
  echo "▶ $script"
  [[ -r "$script" ]] || { echo "  can't read $script"; status=1; continue; }
  [[ "$script" = /* ]] || script="$PWD/$script"
  # Opened the way you'd open it, so macOS lets it come to the front even
  # when another app is there. It's the debug build ("Hop Debug"), a separate
  # app from your Hop.
  # A local web server over the fixtures, for pages that must be http(s).
  port=$((20000 + RANDOM % 20000))
  python3 -m http.server "$port" --bind 127.0.0.1 --directory "$data" >/dev/null 2>&1 &
  server=$!
  # A script that starts "# background" is opened behind the app in front,
  # as Sparkle reopens Hop after an update.
  behind=(); [[ "$(head -1 "$script")" == "# background"* ]] && behind=(-g)
  open -n -W ${behind[@]+"${behind[@]}"} --env HOP_DATA_DIR="$data" --env HOP_SCRIPT="$script" --env HOP_TEST_PORT="$port" \
    --env HOP_VDISPLAY="$PWD/build/vdisplay" \
    --stdout "$data/log.txt" --stderr "$data/log.txt" build/Hop.app &
  opener=$!
  for _ in $(seq 1 720); do kill -0 "$opener" 2>/dev/null || break; sleep 0.25; done
  if kill -0 "$opener" 2>/dev/null; then
    # Only the copy started here: the newest debug build running, on this run's data folder.
    pid=$(pgrep -n -f "$PWD/build/Hop.app/Contents/MacOS/Hop")
    [[ -n "$pid" ]] && kill "$pid"
    echo "  timed out"; status=1
  fi
  wait "$opener" 2>/dev/null
  kill "$server" 2>/dev/null; wait "$server" 2>/dev/null
  server=""; opener=""
  grep '\[drive\]' "$data/log.txt" | sed 's/^.*\[drive\] /  /'
  if grep -q '\[drive\] PASS' "$data/log.txt"; then rm -rf "$data"
  elif grep -q '\[drive\] STOPPED' "$data/log.txt"; then rm -rf "$data"; status=3; break
  else status=1; echo "  (log kept in $data)"; fi
done
exit $status

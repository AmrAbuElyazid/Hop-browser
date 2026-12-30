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
#   clickpopover LABEL             click a labeled view in the open popover
#   drag FROM TO [fy [dx [hold]]]  drag one labeled view to another (fy: how far down TO)
#   dragby LABEL DX DY             drag a labeled view by an offset
#   dropin LABEL ADDRESS [fy [dx]] drop a link (or a file: address) from another app there;
#                                  dragin only holds it over it
#   call ACTION [args]             set something up directly (open URL, newFolder, peek…)
#   expect NAME VALUE              check the state; `dump` lists every NAME
#   waitfor NAME VALUE [SECONDS]   wait (up to 2s) for the state to become VALUE
#   expect-has NAME TEXT           check NAME contains TEXT
#   snapshot OUT.png | dump | show NAME | labels | wait SECONDS | log TEXT | quit (as ⌘Q, saving)
#   popup LABEL TITLE [FX]         pick from a labeled pop-up button's menu (FX: where across it to click)
#   row N click|double|menu [TITLE]  a row of the list in front (0 is the first, section titles
#                                  count): clicked, double-clicked, or TITLE from its right-click menu
#   hold LABEL | rightclick LABEL  open the menu a button has besides its click, and go on while it's open
#   menupick TITLE                 pick from it, or from a page's right-click menu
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
[[ $# -ge 1 ]] || { sed -n '2,40p' "$0"; exit 2; }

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

# Terminates the Hop Debug process recorded in $target_dir/hop.pid (escalating
# SIGTERM -> SIGKILL). If hop.pid exists and its process already exited, does
# nothing so other Hop instances are never touched. If interrupted before
# hop.pid is written, falls back to killing build/Hop.app only when exactly
# one such process is running.
kill_hop() {
  local target_dir="${1:-}" launched="${2:-false}" pid alive comm
  [[ -n "$target_dir" ]] || return 0
  local -a pids=()
  if [[ -r "$target_dir/hop.pid" ]]; then
    pid=$(tr -d '[:space:]' < "$target_dir/hop.pid" 2>/dev/null || true)
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      comm=$(ps -p "$pid" -o comm= 2>/dev/null || true)
      if [[ "$comm" == *Hop* ]]; then
        pids+=("$pid")
      fi
    fi
    (( ${#pids[@]} > 0 )) || return 0
  elif [[ "$launched" == true ]]; then
    while IFS= read -r pid; do
      [[ -n "$pid" ]] && pids+=("$pid")
    done < <(ps -eo pid=,args= 2>/dev/null | awk -v bin="$PWD/build/Hop.app/Contents/MacOS/Hop" 'index($0, bin) { print $1 }')
    # Only kill the fallback target when unambiguous (a single running instance).
    (( ${#pids[@]} == 1 )) || return 0
  else
    return 0
  fi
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

# Stopped partway (^C, a kill): its web server, Hop process, and temp folder go too.
server=""; opener=""; current_data=""; hop_launched=false; interrupted=false
cleanup() {
  [[ -n "$server" ]] && { kill "$server" 2>/dev/null || true; }
  [[ -n "$opener" ]] && { kill "$opener" 2>/dev/null || true; }
  [[ -n "$current_data" ]] && kill_hop "$current_data" "$hop_launched"
  if [[ "$interrupted" == true && -n "$current_data" ]]; then
    rm -rf "$current_data"
  fi
}
trap cleanup EXIT
trap 'interrupted=true; exit 130' INT TERM

status=0
for script in "$@"; do
  echo "▶ $script"
  [[ -r "$script" ]] || { echo "  can't read $script"; status=1; continue; }
  [[ "$script" = /* ]] || script="$PWD/$script"

  data=$(mktemp -d /tmp/hop-drive.XXXXXX) || { echo "  mktemp failed"; status=1; continue; }
  current_data="$data"
  if ! cp -R Tests/Fixtures/. "$data/"; then
    echo "  failed to copy fixtures"
    rm -rf "$data"
    current_data=""
    status=1
    continue
  fi

  # Shift fixture timestamps to the present so Today tabs don't archive after
  # 12 hours and history recency remains realistic whenever tests run.
  if ! python3 - "$data" <<'PY'
import glob, json, os, sys, time

data_dir = sys.argv[1]
now_cocoa = time.time() - 978307200

state_path = os.path.join(data_dir, "state.json")
with open(state_path, encoding="utf-8") as f:
    state = json.load(f)
tabs = state.get("tabs") or []
if tabs:
    shift = now_cocoa - max(tab["lastActive"] for tab in tabs)
    for tab in tabs:
        tab["lastActive"] += shift
    with open(state_path, "w", encoding="utf-8") as f:
        json.dump(state, f, indent=1)

for hist_path in glob.glob(os.path.join(data_dir, "history-*.json")):
    with open(hist_path, encoding="utf-8") as f:
        entries = json.load(f)
    if entries:
        shift = now_cocoa - max(entry["lastVisit"] for entry in entries)
        for entry in entries:
            entry["lastVisit"] += shift
        with open(hist_path, "w", encoding="utf-8") as f:
            json.dump(entries, f, indent=1)
PY
  then
    echo "  failed to prepare fixture timestamps"
    rm -rf "$data"
    current_data=""
    status=1
    continue
  fi

  # Local loopback HTTP server bound to an ephemeral port (0) with a readiness
  # file so parallel runs never collide and Hop never races server startup.
  port_file="$data/port"
  python3 - "$data" "$port_file" >/dev/null 2>&1 <<'PY' &
import functools, http.server, os, sys, time

directory, port_file = sys.argv[1], sys.argv[2]

class QuietHandler(http.server.SimpleHTTPRequestHandler):
    cut = set()

    def log_message(self, format, *args):
        pass

    # Files for the downloads list, both 10 MB: slow/NAME stops arriving at 4,
    # and cut/NAME drops there the first time it's asked for.
    def do_GET(self):
        kind, _, name = self.path[1:].partition("/")
        if kind not in ("slow", "cut"):
            return super().do_GET()
        whole = kind == "cut" and self.path in self.cut
        self.cut.add(self.path)
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Disposition", f'attachment; filename="{name}"')
        self.send_header("Content-Length", "10000000")
        self.end_headers()
        self.wfile.write(bytes(10_000_000 if whole else 4_000_000))
        self.wfile.flush()
        time.sleep(120 if kind == "slow" else 0.5)
        self.close_connection = True

server = http.server.ThreadingHTTPServer(
    ("127.0.0.1", 0),
    functools.partial(QuietHandler, directory=directory),
)
tmp = port_file + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(str(server.server_address[1]))
os.replace(tmp, port_file)
server.serve_forever()
PY
  server=$!
  for _ in $(seq 1 100); do [[ -s "$port_file" ]] && break; sleep 0.05; done
  if [[ ! -s "$port_file" ]]; then
    echo "  fixture HTTP server failed to start"
    kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true
    server=""
    rm -rf "$data"
    current_data=""
    status=1
    continue
  fi
  port=$(cat "$port_file")

  # A script that starts "# background" is opened behind the app in front,
  # as Sparkle reopens Hop after an update.
  behind=(); [[ "$(head -n 1 "$script")" == "# background"* ]] && behind=(-g)
  open -n -W ${behind[@]+"${behind[@]}"} --env HOP_DATA_DIR="$data" --env HOP_SCRIPT="$script" --env HOP_TEST_PORT="$port" \
    --env HOP_VDISPLAY="$PWD/build/vdisplay" \
    --stdout "$data/stdout.log" --stderr "$data/stderr.log" build/Hop.app &
  opener=$!
  hop_launched=true
  for _ in $(seq 1 720); do kill -0 "$opener" 2>/dev/null || break; sleep 0.25; done
  if kill -0 "$opener" 2>/dev/null; then
    kill_hop "$data" true
    kill "$opener" 2>/dev/null || true
    echo "  timed out"; status=1
  fi
  wait "$opener" 2>/dev/null || true
  hop_launched=false
  kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true
  server=""; opener=""
  touch "$data/stdout.log"
  grep '\[drive\]' "$data/stdout.log" | sed 's/^.*\[drive\] /  /'
  if grep -qE '^\[drive\] PASS$' "$data/stdout.log"; then
    rm -rf "$data"
  elif grep -qE '^\[drive\] STOPPED:' "$data/stdout.log"; then
    rm -rf "$data"
    current_data=""
    status=3
    break
  else
    status=1
    echo "  (logs kept in $data)"
  fi
  current_data=""
done
exit "$status"

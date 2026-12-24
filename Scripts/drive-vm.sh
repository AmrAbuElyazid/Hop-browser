#!/bin/bash
# Plays UI scripts (Scripts/drive.sh) in a macOS virtual machine that has no
# window, so they never take your screen, keyboard, clipboard or sound.
#
#   Scripts/drive-vm.sh Tests/UI/commandbar.hop [more scripts…]
#   Scripts/drive-vm.sh --setup    get the virtual machine (once; a 34 GB download)
#   Scripts/drive-vm.sh --stop     shut the runners down now, to free their memory
#   Scripts/drive-vm.sh --reset    throw the runners away; the next run makes new ones
#
# Needs Tart (https://tart.run) and a debug build (Scripts/build.sh). The
# build happens on this Mac: the app is copied in, and the scripts can be
# anywhere. Several scripts are shared between two runners, as many as macOS
# allows at once. Any checkout can use them: a run takes the runners that are
# free, or waits for one. They start when needed and shut down after half an
# hour without a run.
#
# Prints what drive.sh prints and ends with its status. Every run's output,
# and what failed scripts leave behind, is in build/vm-logs. Pictures a script
# takes (snapshot, screenshot) come back to the path it names.
#
# HOP_VM names another virtual machine, made with --setup from HOP_VM_IMAGE:
# an older macOS, say. HOP_VM_RUNNERS=1 uses only one runner.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

BASE="${HOP_VM:-hop-ui}"
IMAGE="${HOP_VM_IMAGE:-ghcr.io/cirruslabs/macos-golden-gate-base:latest}"
RUNNERS="${HOP_VM_RUNNERS:-2}"
IDLE_MINUTES=30

usage() { sed -n '2,23p' "$0"; exit 2; }
exists() { grep -qx "$1" <<< "$(tart list --source local --quiet)"; }

# The base is only ever copied, never started. A runner is a copy of it that
# takes no room of its own until it changes. Each has a lock, held on file
# descriptor 6 + its number for as long as a run uses it, whose date says when
# one last did.
lock() { echo "/tmp/$BASE-$1.$UID.lock"; }
take() {
  local fd=$((6 + $1))
  eval "exec $fd>>\"$(lock "$1")\"" && lockf -s -t 0 "$fd" && touch "$(lock "$1")"
}

# Runs a runner until nothing has used it for a while. It holds the lock as it
# stops it, so a run that wants it then waits, and starts it again. One that
# was just stopped can still count towards the two macOS allows, for a moment.
keep() {
  local tries=0
  until tart run "$1" --no-graphics --no-clipboard --no-audio & sleep 5; kill -0 $! 2>/dev/null; do
    (( ++tries < 6 )) || { echo "Gave up"; return; }
  done
  while sleep 60 && kill -0 $! 2>/dev/null; do
    lockf -s -k -t 0 "$2" /bin/sh -c '[ -n "$(find "$1" -mmin "-$2")" ] || tart stop "$0"' "$1" "$2" "$IDLE_MINUTES"
  done
}

# The desktop is up and answers. One that's stuck never does, so it gets 10
# seconds.
ready() { { perl -e 'alarm 10; exec @ARGV' tart exec "$1" pgrep -qx Dock; } 2>/dev/null; }

# macOS spends its first minute or so on work of its own, and scripts type
# faster than it keeps up with. It has settled once it's idle twice in a row.
settle() {
  local deadline=$((SECONDS + 180))
  until tart exec "$1" sh -c '
      calm=0
      while [ "$calm" -lt 2 ]; do
        idle=$(top -l 2 -s 2 -n 0 | awk "/CPU usage/ { idle = int(\$7) } END { print idle }")
        if [ "$idle" -ge 90 ]; then calm=$((calm + 1)); else calm=0; fi
        [ "$(date +%s)" -lt "$1" ] || exit 0
      done' sh "$(($(date +%s) + 180))" 2>/dev/null; do
    (( SECONDS < deadline )) || return 0
    sleep 2
  done
}

start() {
  local vm="$BASE-$1"
  if ! exists "$vm"; then
    tart clone "$BASE" "$vm" && tart set "$vm" --cpu 4 --memory 8192 --display 1920x1200 || return 1
  fi
  if ! ready "$vm"; then
    echo "Starting ${vm}…"
    # In case it's up, and stuck.
    tart stop "$vm" 2>/dev/null
    # In a process group of its own, so ^C here doesn't shut it down, and
    # without the locks, which it would hold for as long as it runs.
    ( set -m; trap '' HUP; keep "$vm" "$(lock "$1")" </dev/null >>"$RUN/$vm.log" 2>&1 7>&- 8>&- & )
    local deadline=$((SECONDS + 120))
    until ready "$vm"; do
      if (( SECONDS > deadline )) || grep -q '^Gave up' "$RUN/$vm.log"; then
        echo "$vm didn't start: $(grep -v '^Gave up' "$RUN/$vm.log" | tail -n 1)" >&2
        return 1
      fi
      sleep 1
    done
    # As on a new Mac: with keyboard navigation on, as the image has it, Tab
    # stops at every control.
    tart exec "$vm" defaults write -g AppleKeyboardUIMode -int 0
    # Its macOS stays as it is: an update would fill its disk.
    tart exec "$vm" sudo softwareupdate --schedule off >/dev/null
    tart exec "$vm" sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
    settle "$vm"
  fi
  # A run that was killed can leave its Hop open.
  tart exec "$vm" sh -c 'pkill -f Scripts/drive.sh; pkill -x Hop; true'
}

# The app and fixtures, into a new folder on the runner (its /tmp empties when
# it restarts), whose path it prints. A runner that has just started can drop
# the connection partway, so this tries again until it settles.
send() {
  local vm="$BASE-$1" dir deadline=$((SECONDS + 60))
  dir=$(tart exec "$vm" mktemp -d /tmp/hop-run.XXXXXX) || return 1
  until COPYFILE_DISABLE=1 tar --no-xattrs -cf - Scripts/drive.sh Tests/Fixtures Tests/Tools build/Hop.app \
      | tart exec -i "$vm" sh -c 'cat > /tmp/hop-run.tar' 2>>"$RUN/$vm.log" \
      && tart exec "$vm" tar -xf /tmp/hop-run.tar -C "$dir" 2>>"$RUN/$vm.log"; do
    (( SECONDS < deadline )) || { tail -n 1 "$RUN/$vm.log" >&2; return 1; }
    sleep 2
  done
  echo "$dir"
}

# Plays one script and prints what it said in one go, as two run at a time.
play() {
  local vm="$BASE-$1" dir="$2" script="$3" log="$4" code picture kept sum tries=0
  local -a pictures=()
  if [[ ! -r "$script" ]]; then
    echo "  can't read $script" >> "$log"
    lockf -k "$RUN/print.lock" cat "$log"
    return 1
  fi
  while IFS= read -r picture; do
    pictures+=("$picture")
    # A folder that's only on this Mac.
    tart exec "$vm" sh -c '[ -d "$1" ] || sudo install -d -o "$USER" "$1"' sh "$(dirname "$picture")"
  done < <(sed -nE -e 's|^ *(snapshot\|screenshot) +"(/[^"]+)".*|\2|p;t' -e 's|^ *(snapshot\|screenshot) +(/[^ "]+).*|\2|p' "$script")

  # Checked on arrival: if the connection drops, the script before this one, or
  # part of this one, would be played in its place.
  sum=$(shasum < "$script")
  until tart exec -i "$vm" sh -c 'cat > "$1"' sh "$dir/script.hop" < "$script" 2>/dev/null \
      && [[ "$(tart exec "$vm" sh -c 'shasum < "$1"' sh "$dir/script.hop")" == "$sum" ]]; do
    (( ++tries < 5 )) || { echo "  can't be sent to $vm" >> "$log"; lockf -k "$RUN/print.lock" cat "$log"; return 1; }
    sleep 2
  done
  touch "$(lock "$1")"
  # The first line is the script's name there.
  tart exec "$vm" "$dir/Scripts/drive.sh" "$dir/script.hop" 2>&1 | sed 1d >> "$log"
  code=${PIPESTATUS[0]}

  for picture in ${pictures[@]+"${pictures[@]}"}; do
    # Taken by this script, not left there by an earlier one.
    if tart exec "$vm" test "$picture" -nt "$dir/script.hop"; then tart exec "$vm" cat "$picture" > "$picture"; fi
  done
  kept=$(sed -n 's|.*(logs kept in /tmp/\(hop-drive\.[A-Za-z0-9]*\)).*|\1|p' "$log")
  if [[ -n "$kept" ]]; then
    tart exec "$vm" tar -cf - -C /tmp "$kept" | tar -xf - -C "$RUN"
    sed -i '' "s|(logs kept in /tmp/|(logs kept in $RUN/|" "$log"
  fi
  lockf -k "$RUN/print.lock" cat "$log"
  return "$code"
}

# One runner's share: the next script nobody has started, until none is left.
# Making a script's log, which only one of them can, is what claims it.
work() {
  local dir script log code i=0
  start "$1" && dir=$(send "$1") || { echo "$BASE-$1 can't be used" >&2; return; }
  for script in "${scripts[@]}"; do
    i=$((i + 1))
    [[ -e "$RUN/stopped" ]] && return
    log="$RUN/$(printf %02d "$i")-$(basename "$script" .hop).log"
    ( set -o noclobber; echo "▶ $script" > "$log" ) 2>/dev/null || continue
    play "$1" "$dir" "$script" "$log"; code=$?
    echo "$code $script" >> "$RUN/results"
    [[ "$code" == 3 ]] && touch "$RUN/stopped"
  done
}

[[ $# -ge 1 ]] || usage
command -v tart >/dev/null || { echo "Tart isn't installed: see https://tart.run/quick-start" >&2; exit 2; }
[[ "$RUNNERS" == 1 || "$RUNNERS" == 2 ]] || { echo "HOP_VM_RUNNERS is 1 or 2" >&2; exit 2; }

case "$1" in
  --setup)
    exists "$BASE" && { echo "$BASE is already set up"; exit 0; }
    exec tart clone "$IMAGE" "$BASE" ;;
  --stop|--reset)
    status=0
    for n in 1 2; do
      exists "$BASE-$n" || continue
      take "$n" || { echo "$BASE-$n is running tests; left alone"; status=1; continue; }
      tart stop "$BASE-$n" 2>/dev/null
      [[ "$1" == --reset ]] && tart delete "$BASE-$n"
    done
    exit "$status" ;;
  -*) usage ;;
esac

exists "$BASE" || { echo "No virtual machine yet: run Scripts/drive-vm.sh --setup (a 34 GB download)" >&2; exit 2; }
[[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" build/Hop.app/Contents/Info.plist 2>/dev/null)" == "sh.amr.hop.debug" ]] \
  || { echo "build/Hop.app isn't the debug build; run Scripts/build.sh first" >&2; exit 2; }
scripts=("$@")

mkdir -p build/vm-logs
RUN=$(mktemp -d "$PWD/build/vm-logs/$(date +%m%d-%H%M%S).XXXX") || exit 1

# Every free runner there's work for, or else the first to come free.
(( RUNNERS > $# )) && RUNNERS=$#
mine=()
until (( ${#mine[@]} )); do
  for n in 1 2; do
    (( ${#mine[@]} < RUNNERS )) && take "$n" && mine+=("$n")
  done
  if (( ! ${#mine[@]} )); then
    [[ -n "${waiting:-}" ]] || echo "Waiting for a runner (other tests are using them)…"
    waiting=true
    sleep 2
  fi
done

# Stopped partway: the scripts being played stop too, and Hop with them (^C
# reaches drive.sh too, which may be gone before it can close it).
stop() {
  trap '' INT TERM
  touch "$RUN/stopped"
  for n in "${mine[@]}"; do
    tart exec "$BASE-$n" sh -c 'pkill -f Scripts/drive.sh; pkill -x Hop' 2>/dev/null
  done
  wait
  exit 130
}
trap stop INT TERM

touch "$RUN/results"
for n in "${mine[@]}"; do work "$n" & done
wait

passed=$(grep -c '^0 ' "$RUN/results")
echo "$passed of ${#scripts[@]} passed (logs in $RUN)"
grep -v '^0 ' "$RUN/results" | sed 's/^[0-9]* /  failed: /'
[[ -e "$RUN/stopped" ]] && exit 3
(( passed == ${#scripts[@]} ))

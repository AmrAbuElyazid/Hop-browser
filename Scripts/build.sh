#!/bin/bash
# Builds Ark.app into build/, signed with your Apple Development certificate
# (a stable signature keeps keychain prompts from coming back after every build).
#
#   Scripts/build.sh           debug build
#   Scripts/build.sh release   optimized build
#   Scripts/build.sh run       debug build, then quit any running Ark and open the new one
#   Scripts/build.sh install   optimized build, copied to ~/Applications/Ark.app and opened
#                              (kept apart from build/, which the UI tests rebuild)
#
# ARK_SIGN_IDENTITY overrides the certificate.
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-debug}"
CONFIG=debug
[[ "$MODE" == "release" || "$MODE" == "install" ]] && CONFIG=release
# Debug builds are the test builds: a separate app to macOS ("Ark Debug"),
# with their own WebKit data and caches, so they never mix with your Ark.
if [[ "$CONFIG" == "release" ]]; then BUNDLE_ID=com.amrabuelyazid.ark; NAME=Ark
else BUNDLE_ID=com.amrabuelyazid.ark.debug; NAME="Ark Debug"; fi

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Ark"

APP=build/Ark.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Ark"
VERSION="$(tr -d '[:space:]' < VERSION)"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$(date +%Y%m%d%H%M)/" \
    -e "s/__BUNDLE_ID__/$BUNDLE_ID/" -e "s/__NAME__/$NAME/" Resources/Info.plist > "$APP/Contents/Info.plist"

IDENTITY="${ARK_SIGN_IDENTITY:-Apple Development}"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
echo "Built $APP ($CONFIG, signed with \"$IDENTITY\")"

if [[ "$MODE" == "run" || "$MODE" == "install" ]]; then
  # Quit politely so Ark saves its session, then open the fresh build.
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    if [[ "$MODE" == "install" ]]; then pgrep -qf "Applications/Ark.app/Contents/MacOS/Ark" || break
    else pgrep -qf "$PWD/$APP/Contents/MacOS/Ark" || break; fi
    sleep 0.2
  done
  if [[ "$MODE" == "install" ]]; then
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Ark.app"
    cp -R "$APP" "$HOME/Applications/Ark.app"
    APP="$HOME/Applications/Ark.app"
    echo "Installed $APP"
  fi
  open "$APP"
fi

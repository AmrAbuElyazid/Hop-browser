#!/bin/bash
# Builds Ark.app into build/, signed with your Apple Development certificate
# (a stable signature keeps keychain prompts from coming back after every build).
#
#   Scripts/build.sh           debug build
#   Scripts/build.sh release   optimized build
#   Scripts/build.sh run       debug build, then quit any running Ark and open the new one
#
# ARK_SIGN_IDENTITY overrides the certificate.
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-debug}"
CONFIG=debug
[[ "$MODE" == "release" ]] && CONFIG=release

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Ark"

APP=build/Ark.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Ark"
VERSION="$(tr -d '[:space:]' < VERSION)"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$(date +%Y%m%d%H%M)/" Resources/Info.plist > "$APP/Contents/Info.plist"

IDENTITY="${ARK_SIGN_IDENTITY:-Apple Development}"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
echo "Built $APP ($CONFIG, signed with \"$IDENTITY\")"

if [[ "$MODE" == "run" ]]; then
  # Quit politely so Ark saves its session, then open the fresh build.
  osascript -e 'tell application id "com.amrabuelyazid.ark" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do pgrep -qf "$PWD/$APP/Contents/MacOS/Ark|Ark.app/Contents/MacOS/Ark" || break; sleep 0.2; done
  open "$APP"
fi

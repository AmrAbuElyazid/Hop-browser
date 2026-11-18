#!/bin/bash
# Builds Hop.app into build/, signed with your Apple Development certificate
# (a stable signature keeps keychain prompts from coming back after every build).
#
#   Scripts/build.sh           debug build
#   Scripts/build.sh release   optimized build
#   Scripts/build.sh run       debug build, then quit any running Hop and open the new one
#   Scripts/build.sh install   optimized build, copied to ~/Applications/Hop.app and opened
#                              (kept apart from build/, which the UI tests rebuild)
#
# ARK_SIGN_IDENTITY overrides the certificate.
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-debug}"
CONFIG=debug
[[ "$MODE" == "release" || "$MODE" == "install" ]] && CONFIG=release
# Debug builds are the test builds: a separate app to macOS ("Hop Debug"),
# with their own WebKit data and caches, so they never mix with your Hop.
# The code calls itself Ark (its old working name); the app is Hop.
if [[ "$CONFIG" == "release" ]]; then BUNDLE_ID=sh.amr.hop; NAME=Hop
else BUNDLE_ID=sh.amr.hop.debug; NAME="Hop Debug"; fi

swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Ark"

APP=build/Hop.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Hop"
VERSION="$(tr -d '[:space:]' < VERSION)"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$(date +%Y%m%d%H%M)/" \
    -e "s/__BUNDLE_ID__/$BUNDLE_ID/" -e "s/__NAME__/$NAME/" Resources/Info.plist > "$APP/Contents/Info.plist"
# The icon is an Icon Composer document (open Resources/AppIcon.icon in Icon
# Composer to change it). actool renders it into the asset catalog macOS 26
# draws icons from, with an .icns beside it.
if ! icon_log=$(xcrun actool Resources/AppIcon.icon --compile "$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
    --output-partial-info-plist build/AppIcon-info.plist \
    --errors --warnings --output-format human-readable-text 2>&1); then
  echo "$icon_log" >&2
  exit 1
fi

IDENTITY="${ARK_SIGN_IDENTITY:-Apple Development}"
# Passkeys need Apple's web browser passkey entitlement, which only counts
# with a provisioning profile that grants it. Put the profile for this bundle
# id at ~/Library/Developer/Hop/<bundle id>.provisionprofile (or point
# ARK_PROFILE at it); without one, Hop is built as before, passkeys off.
PROFILE="${ARK_PROFILE:-$HOME/Library/Developer/Hop/$BUNDLE_ID.provisionprofile}"
ENTITLEMENTS=()
if [[ -f "$PROFILE" ]]; then
  decoded=$(mktemp)
  trap 'rm -f "$decoded"' EXIT
  security cms -D -i "$PROFILE" > "$decoded" 2>/dev/null || true
  # A key the profile doesn't have reads as empty, rather than ending the build.
  read_profile() { local value; value=$(/usr/libexec/PlistBuddy -c "Print :$1" "$decoded" 2>/dev/null) && echo "$value" || true; }
  TEAM=$(read_profile "TeamIdentifier:0")
  APP_ID=$(read_profile "Entitlements:com.apple.application-identifier")
  GRANTED=$(read_profile "Entitlements:com.apple.developer.web-browser.public-key-credential")
  if [[ "$APP_ID" != "$TEAM.$BUNDLE_ID" || "$GRANTED" != "true" ]]; then
    echo "warning: $PROFILE isn't a profile for $BUNDLE_ID with the passkey entitlement${APP_ID:+ (it is for $APP_ID)}; building without it" >&2
  else
    # A Developer ID profile signs with Developer ID; a development one with Apple Development.
    [[ "$(read_profile ProvisionsAllDevices)" == "true" && -z "${ARK_SIGN_IDENTITY:-}" ]] && IDENTITY="Developer ID Application"
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
    plist="build/Hop.entitlements"
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.application-identifier</key><string>$TEAM.$BUNDLE_ID</string>
  <key>com.apple.developer.team-identifier</key><string>$TEAM</string>
  <key>com.apple.developer.web-browser.public-key-credential</key><true/>
</dict></plist>
PLIST
    ENTITLEMENTS=(--entitlements "$plist")
    echo "Passkeys on: $(basename "$PROFILE")"
  fi
fi
codesign --force --sign "$IDENTITY" --timestamp=none ${ENTITLEMENTS[@]+"${ENTITLEMENTS[@]}"} "$APP"
echo "Built $APP ($CONFIG, signed with \"$IDENTITY\")"

if [[ "$MODE" == "run" || "$MODE" == "install" ]]; then
  # Quit politely so Hop saves its session, then open the fresh build.
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    if [[ "$MODE" == "install" ]]; then pgrep -qf "Applications/Hop.app/Contents/MacOS/Hop" || break
    else pgrep -qf "$PWD/$APP/Contents/MacOS/Hop" || break; fi
    sleep 0.2
  done
  if [[ "$MODE" == "install" ]]; then
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Hop.app"
    cp -R "$APP" "$HOME/Applications/Hop.app"
    APP="$HOME/Applications/Hop.app"
    echo "Installed $APP"
  fi
  open "$APP"
fi

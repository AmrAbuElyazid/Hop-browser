#!/bin/bash
# Builds Hop.app into build/, signed with your Apple Development certificate
# (a stable signature keeps keychain prompts from coming back after every build).
#
#   Scripts/build.sh           debug build
#   Scripts/build.sh release   optimized build
#   Scripts/build.sh run       debug build, then quit any running Hop and open the new one
#   Scripts/build.sh install   optimized build, copied to ~/Applications/Hop.app and opened
#                              (kept apart from build/, which the UI tests rebuild)
#   Scripts/build.sh dist      optimized build signed with Developer ID, notarized by Apple
#                              and zipped into build/Hop-<version>.zip, to open on any Mac
#
# ARK_SIGN_IDENTITY overrides the certificate. dist notarizes with the
# credentials notarytool keeps in your Keychain as "hop-notary" (or
# ARK_NOTARY_PROFILE); make them once with
#   xcrun notarytool store-credentials hop-notary --apple-id <you> --team-id <team>
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-debug}"
CONFIG=debug
[[ "$MODE" == "release" || "$MODE" == "install" || "$MODE" == "dist" ]] && CONFIG=release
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
[[ "$MODE" == "dist" && -z "${ARK_SIGN_IDENTITY:-}" ]] && IDENTITY="Developer ID Application"
# Entitlements to sign with, as plist lines.
KEYS=""
# Passkeys need Apple's web browser passkey entitlement, which only counts
# with a provisioning profile that grants it. Put the profile for this bundle
# id at ~/Library/Developer/Hop/<bundle id>.provisionprofile (or point
# ARK_PROFILE at it); without one, Hop is built as before, passkeys off.
PROFILE="${ARK_PROFILE:-$HOME/Library/Developer/Hop/$BUNDLE_ID.provisionprofile}"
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
    KEYS+="  <key>com.apple.application-identifier</key><string>$TEAM.$BUNDLE_ID</string>
  <key>com.apple.developer.team-identifier</key><string>$TEAM</string>
  <key>com.apple.developer.web-browser.public-key-credential</key><true/>
"
    echo "Passkeys on: $(basename "$PROFILE")"
  fi
fi
SIGN=(--force --sign "$IDENTITY")
if [[ "$MODE" == "dist" ]]; then
  # Notarizing needs the hardened runtime, which keeps from Hop what it
  # doesn't claim: what pages can ask for, and asking Dia for its pinned tabs.
  KEYS+="  <key>com.apple.security.device.camera</key><true/>
  <key>com.apple.security.device.audio-input</key><true/>
  <key>com.apple.security.personal-information.location</key><true/>
  <key>com.apple.security.automation.apple-events</key><true/>
"
  SIGN+=(--options runtime --timestamp)
else
  SIGN+=(--timestamp=none)
fi
if [[ -n "$KEYS" ]]; then
  plist="build/Hop.entitlements"
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
    '<plist version="1.0"><dict>' "$KEYS" '</dict></plist>' > "$plist"
  SIGN+=(--entitlements "$plist")
fi
codesign "${SIGN[@]}" "$APP"
echo "Built $APP ($CONFIG, signed with \"$IDENTITY\")"

if [[ "$MODE" == "dist" ]]; then
  ZIP="build/Hop-$VERSION.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  echo "Sending $ZIP to Apple to notarize (a few minutes)…"
  result=$(xcrun notarytool submit "$ZIP" --keychain-profile "${ARK_NOTARY_PROFILE:-hop-notary}" --wait --output-format json)
  status=$(plutil -extract status raw - <<< "$result" 2>/dev/null || true)
  if [[ "$status" != "Accepted" ]]; then
    echo "$result" >&2
    id=$(plutil -extract id raw - <<< "$result" 2>/dev/null || true)
    [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "${ARK_NOTARY_PROFILE:-hop-notary}" >&2
    rm -f "$ZIP"
    exit 1
  fi
  # Staple the ticket so the app opens offline too, then zip it again with it.
  xcrun stapler staple -q "$APP"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  spctl --assess --type execute "$APP"
  echo "Notarized $ZIP ($(du -h "$ZIP" | cut -f1 | tr -d ' '))"
fi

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

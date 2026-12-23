#!/bin/bash
# Builds Hop.app into build/, signed with your Apple Development certificate
# (a stable signature keeps keychain prompts from coming back after every build).
#
#   Scripts/build.sh           debug build
#   Scripts/build.sh release   optimized build
#   Scripts/build.sh run       debug build, then quit any running Hop and open the new one
#   Scripts/build.sh install   optimized build signed like dist (not notarized), copied to
#                              ~/Applications/Hop.app and opened (kept apart from build/,
#                              which the UI tests rebuild); it updates itself from releases
#   Scripts/build.sh dist      optimized build signed with Developer ID, notarized by Apple
#                              and zipped into build/Hop-<version>.zip, to open on any Mac
#                              (Scripts/release.sh publishes one)
#
# Versions: VERSION holds the version people see (0.2.0). The build number,
# which updates compare, is the build's UTC time (20261120153012), so a build
# is newer than every build made before it.
#
# HOP_SIGN_IDENTITY overrides the certificate (otherwise it's the kind's
# certificate for HOP_TEAM, Hop's team by default). dist notarizes with the
# credentials notarytool keeps in your Keychain as "hop-notary" (or
# HOP_NOTARY_PROFILE); make them once with
#   xcrun notarytool store-credentials hop-notary --apple-id <you> --team-id <team>
#
# For Scripts/test-update.sh only, debug builds take HOP_VERSION and HOP_BUILD
# (in place of VERSION and the time), HOP_UPDATE_FEED and HOP_UPDATE_KEY (a
# test feed and its key, which turn the updater on), HOP_HARDENED=1 (signed
# like dist, but not notarized), and HOP_RELAUNCH_DATA_DIR with
# HOP_RELAUNCH_SCRIPT (what the build runs when Sparkle reopens it after
# updating: a debug build opened plainly would use your real data).
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-debug}"
CONFIG=debug
[[ "$MODE" == "release" || "$MODE" == "install" || "$MODE" == "dist" ]] && CONFIG=release
# Debug builds are the test builds: a separate app to macOS ("Hop Debug"),
# with their own WebKit data and caches, so they never mix with your Hop.
if [[ "$CONFIG" == "release" ]]; then BUNDLE_ID=sh.amr.hop; NAME=Hop
else BUNDLE_ID=sh.amr.hop.debug; NAME="Hop Debug"; fi

# Where released builds look for updates, and the public half of the key
# their updates are signed with (Sparkle's generate_keys --account hop keeps
# the private half in your Keychain; see Docs/Releasing.md).
UPDATE_FEED=https://github.com/AmrAbuElyazid/Hop-browser/releases/latest/download/appcast.xml
UPDATE_KEY=5D6co+JM0ie2l89hsQ9TOHuBafJFkuOaJNE+pT64xr4=
if [[ "$CONFIG" == "debug" ]]; then
  UPDATE_FEED="${HOP_UPDATE_FEED:-}"
  UPDATE_KEY="${HOP_UPDATE_KEY:-}"
fi
# Signed like the public download: Developer ID under the hardened runtime.
HARDENED=false
[[ "$MODE" == "dist" || "$MODE" == "install" || ( "$CONFIG" == "debug" && "${HOP_HARDENED:-}" == 1 ) ]] && HARDENED=true

swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BIN="$BIN_DIR/Hop"
CLI_BIN="$BIN_DIR/hop-cli"

APP=build/Hop.app
rm -rf "$APP"
# A build that stops before it's signed (no certificate, say) takes the app
# with it: macOS kills an app with a broken signature as it opens, which looks
# like Hop crashing.
decoded=""
trap 'rm -rf "$APP" "$decoded"' EXIT
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Hop"
cp "$CLI_BIN" "$APP/Contents/Helpers/hop"
# SwiftPM's binary looks for frameworks beside itself; in the app they're in Frameworks.
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Hop"
VERSION="$(tr -d '[:space:]' < VERSION)"
BUILD="$(date -u +%Y%m%d%H%M%S)"
if [[ "$CONFIG" == "debug" ]]; then
  VERSION="${HOP_VERSION:-$VERSION}"
  BUILD="${HOP_BUILD:-$BUILD}"
fi
COMMIT="$(git rev-parse --short=10 HEAD 2>/dev/null || echo unknown)"
[[ -n "$(git status --porcelain 2>/dev/null)" ]] && COMMIT+="-dirty"
sed -e "s/__VERSION__/$VERSION/" -e "s/__BUILD__/$BUILD/" -e "s/__COMMIT__/$COMMIT/" \
    -e "s/__BUNDLE_ID__/$BUNDLE_ID/" -e "s/__NAME__/$NAME/" Resources/Info.plist > "$APP/Contents/Info.plist"
if [[ -n "$UPDATE_FEED" && -n "$UPDATE_KEY" ]]; then
  # Checks hourly; an update downloads quietly and installs when Hop quits
  # (Updates.swift takes that over from Sparkle). Each update and the feed
  # itself must carry the key's signature, checked before anything unpacks.
  plist="$APP/Contents/Info.plist"
  pb() { /usr/libexec/PlistBuddy -c "$1" "$plist" >/dev/null; }
  pb "Add :SUFeedURL string $UPDATE_FEED"
  pb "Add :SUPublicEDKey string $UPDATE_KEY"
  pb "Add :SUEnableAutomaticChecks bool true"
  pb "Add :SUAutomaticallyUpdate bool true"
  pb "Add :SUAllowsAutomaticUpdates bool true"
  pb "Add :SUScheduledCheckInterval integer 3600"
  pb "Add :SUVerifyUpdateBeforeExtraction bool true"
  pb "Add :SURequireSignedFeed bool true"
  # And never stops requiring it: by default Sparkle accepts an unsigned feed
  # again after 20 days of signature failures.
  pb "Add :SUSignedFeedFailureExpirationInterval integer 0"
  # Hop only ships as an app: never an installer package, which can run as root.
  pb "Add :SUAllowsPackageUpdates bool false"
  # Sparkle logs that SURequireFeedBundleIdentifier (only take a feed that
  # names this app) should be on too. It can be once the live feed names Hop,
  # which it does from the first release made with Sparkle 2.11: a copy that
  # requires it can't update from a feed without it.
  # A test feed on this Mac is plain http (Scripts/test-update.sh).
  [[ "$CONFIG" == "debug" ]] && pb "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true"
fi
if [[ "$CONFIG" == "debug" && -n "${HOP_RELAUNCH_DATA_DIR:-}" && -n "${HOP_RELAUNCH_SCRIPT:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Add :LSEnvironment:HOP_DATA_DIR string $HOP_RELAUNCH_DATA_DIR" \
    -c "Add :LSEnvironment:HOP_SCRIPT string $HOP_RELAUNCH_SCRIPT" "$APP/Contents/Info.plist" >/dev/null
fi

# Sparkle, trimmed to what Hop uses: Apple silicon only, and without its XPC
# services (only sandboxed apps use them) or anything that's for compiling.
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
ditto --arch arm64 "$(dirname "$BIN")/Sparkle.framework" "$FRAMEWORK"
for part in XPCServices Headers PrivateHeaders Modules; do
  rm -rf "${FRAMEWORK:?}/$part" "${FRAMEWORK:?}/Versions/B/$part"
done
# Hop's licence travels with the app, and so do Sparkle's and Search's.
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
# The icon is an Icon Composer document (open Resources/AppIcon.icon in Icon
# Composer to change it). actool renders it into the asset catalog macOS 26
# draws icons from, with an .icns beside it. Paths are absolute: actool works
# through a helper shared with any other build running (another worktree's),
# which can read relative ones from that build's folder.
if ! icon_log=$(xcrun actool "$PWD/Resources/AppIcon.icon" --compile "$PWD/$APP/Contents/Resources" \
    --platform macosx --minimum-deployment-target 26.0 --app-icon AppIcon \
    --output-partial-info-plist "$PWD/build/AppIcon-info.plist" \
    --errors --warnings --output-format human-readable-text 2>&1); then
  echo "$icon_log" >&2
  exit 1
fi

IDENTITY="${HOP_SIGN_IDENTITY:-Apple Development}"
[[ "$HARDENED" == true && -z "${HOP_SIGN_IDENTITY:-}" ]] && IDENTITY="Developer ID Application"
# Entitlements to sign with, as plist lines.
KEYS=""
# Passkeys need Apple's web browser passkey entitlement, which only counts
# with a provisioning profile that grants it. Put the profile for this bundle
# id at ~/Library/Developer/Hop/<bundle id>.provisionprofile (or point
# HOP_PROFILE at it); without one, Hop is built as before, passkeys off.
PROFILE="${HOP_PROFILE:-$HOME/Library/Developer/Hop/$BUNDLE_ID.provisionprofile}"
if [[ -f "$PROFILE" ]]; then
  decoded=$(mktemp)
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
    [[ "$(read_profile ProvisionsAllDevices)" == "true" && -z "${HOP_SIGN_IDENTITY:-}" ]] && IDENTITY="Developer ID Application"
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
    KEYS+="  <key>com.apple.application-identifier</key><string>$TEAM.$BUNDLE_ID</string>
  <key>com.apple.developer.team-identifier</key><string>$TEAM</string>
  <key>com.apple.developer.web-browser.public-key-credential</key><true/>
"
    echo "Passkeys on: $(basename "$PROFILE")"
  fi
fi
# A kind of certificate ("Apple Development") names every one of that kind
# in the keychain, another team's too (an employer's), and codesign won't
# pick: sign with Hop's team's.
SIGN_WITH="$IDENTITY"
if [[ -z "${HOP_SIGN_IDENTITY:-}" ]]; then
  HOP_TEAM="${HOP_TEAM:-WK36M23SMM}"
  while read -r hash name; do
    pem=$(security find-certificate -a -Z -p -c "$IDENTITY" | awk -v h="$hash" '/^SHA-1 hash:/ { p = ($3 == h) } p' || true)
    if openssl x509 -noout -subject <<<"$pem" 2>/dev/null | grep -Eq "OU ?= ?$HOP_TEAM(,|$)"; then
      SIGN_WITH="$hash" IDENTITY="${name//\"/}"
      break
    fi
  done < <(security find-identity -v -p codesigning | awk -v kind="\"$IDENTITY:" 'index($0, kind) { hash = $2; sub(/^[^"]*/, ""); print hash, $0 }')
fi
SIGN=(--force --sign "$SIGN_WITH")
if [[ "$HARDENED" == true ]]; then
  # The hardened runtime (needed to notarize) keeps from Hop what it doesn't
  # claim: what pages can ask for, and asking Dia for its pinned tabs.
  KEYS+="  <key>com.apple.security.device.camera</key><true/>
  <key>com.apple.security.device.audio-input</key><true/>
  <key>com.apple.security.personal-information.location</key><true/>
  <key>com.apple.security.automation.apple-events</key><true/>
"
  SIGN+=(--options runtime)
fi
# Only notarizing needs a secure timestamp (and the network to get one).
if [[ "$MODE" == "dist" ]]; then SIGN+=(--timestamp); else SIGN+=(--timestamp=none); fi
# Sparkle's helpers first, inside out, with the same identity but none of
# Hop's entitlements: a helper claiming the passkey entitlement without a
# profile of its own wouldn't be allowed to run, and updates would never
# install. Never --deep.
codesign "${SIGN[@]}" "$FRAMEWORK/Versions/B/Autoupdate"
codesign "${SIGN[@]}" "$FRAMEWORK/Versions/B/Updater.app"
codesign "${SIGN[@]}" "$FRAMEWORK"
codesign "${SIGN[@]}" --identifier "$BUNDLE_ID.cli" "$APP/Contents/Helpers/hop"
if [[ -n "$KEYS" ]]; then
  plist="build/Hop.entitlements"
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
    '<plist version="1.0"><dict>' "$KEYS" '</dict></plist>' > "$plist"
  SIGN+=(--entitlements "$plist")
fi
codesign "${SIGN[@]}" "$APP"
trap - EXIT
rm -f "$decoded"
echo "Built $APP ($VERSION, build $BUILD, $CONFIG, signed with \"$IDENTITY\"${UPDATE_FEED:+, updates from $UPDATE_FEED})"

if [[ "$MODE" == "dist" ]]; then
  ZIP="build/Hop-$VERSION.zip"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  echo "Sending $ZIP to Apple to notarize (a few minutes)…"
  result=$(xcrun notarytool submit "$ZIP" --keychain-profile "${HOP_NOTARY_PROFILE:-hop-notary}" --wait --output-format json)
  status=$(plutil -extract status raw - <<< "$result" 2>/dev/null || true)
  if [[ "$status" != "Accepted" ]]; then
    echo "$result" >&2
    id=$(plutil -extract id raw - <<< "$result" 2>/dev/null || true)
    [[ -n "$id" ]] && xcrun notarytool log "$id" --keychain-profile "${HOP_NOTARY_PROFILE:-hop-notary}" >&2
    rm -f "$ZIP"
    exit 1
  fi
  # Staple the ticket so the app opens offline too, then zip it again with it.
  xcrun stapler staple -q "$APP"
  rm -f "$ZIP"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
  spctl --assess --type execute "$APP"
  codesign --verify --strict "$APP/Contents/Helpers/hop"
  echo "Notarized $ZIP ($(du -h "$ZIP" | cut -f1 | tr -d ' '))"
fi

if [[ "$MODE" == "run" || "$MODE" == "install" ]]; then
  # An update waiting in the copy being replaced would install over it as
  # it quits: call that off first (it's found again at the next check).
  for job in "$BUNDLE_ID-sparkle-updater" "$BUNDLE_ID-sparkle-progress"; do
    launchctl remove "$job" 2>/dev/null || true
  done
  # Quit politely so Hop saves its session, then open the fresh build.
  osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do
    if [[ "$MODE" == "install" ]]; then pgrep -qf "Applications/Hop.app/Contents/MacOS/Hop" || break
    else pgrep -qf "$PWD/$APP/Contents/MacOS/Hop" || break; fi
    sleep 0.2
  done
  if [[ "$MODE" == "install" ]]; then
    # Never replaced under a running Hop (a dialog can keep it from quitting).
    if pgrep -qf "Applications/Hop.app/Contents/MacOS/Hop"; then
      echo "Hop is still running: quit it, then run this again"; exit 1
    fi
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Hop.app"
    ditto "$APP" "$HOME/Applications/Hop.app"
    APP="$HOME/Applications/Hop.app"
    echo "Installed $APP"
  fi
  open "$APP"
fi

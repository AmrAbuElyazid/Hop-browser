#!/bin/bash
# Releases a version of Hop: built, notarized, signed for updates and published
# to GitHub Releases (where every copy of Hop that updates itself finds it
# within the hour) and the Homebrew tap (amrabuelyazid/tap/hop).
#
#   Scripts/release.sh 0.7.2 --prepare        drafts CHANGELOG.md, Releases/0.7.2.md
#                                             and VERSION from merged PRs (for a PR)
#   Scripts/release.sh 0.7.2                  everything up to publishing (local build,
#                                             signed appcast, local tap commit & tag)
#   Scripts/release.sh 0.7.2 --publish        and publishes it (pushes the tag, creates
#                                             the GitHub release with ZIP + appcast.xml,
#                                             verifies both live, then pushes the tap)
#   Scripts/release.sh 0.7.2 --publish --install
#                                             and puts it in ~/Applications too
#                                             (once; after that Hop updates itself)
#
# Standard flow:
#   1. On a branch off main, run `Scripts/release.sh <version> --prepare`, review
#      CHANGELOG.md and Releases/<version>.md, commit VERSION + notes + changelog,
#      open a PR (`release: <version>`), squash-merge to main, and pull main.
#   2. On main, run `Scripts/release.sh <version> --publish`:
#      - checks: clean main on GitHub, newer version, Homebrew tap clean and up
#        to date, notarizing set up, update key in Keychain, gh signed in with
#        write access, and CHANGELOG.md has the version's section;
#      - runs the unit tests (Swift + release helper tests);
#      - builds, notarizes and checks the download (Scripts/build.sh dist);
#      - fetches and verifies the live GitHub appcast.xml (if one exists), adds
#        the new release and signs appcast.xml in build/release-<version>/;
#      - updates the Homebrew cask (Casks/hop.rb) and commits the tap locally;
#      - tags HEAD v<version>, pushes the tag, atomically publishes the GitHub
#        release (draft -> upload ZIP + appcast.xml -> publish), verifies the
#        live feed and ZIP byte for byte, then pushes the Homebrew tap.
# If a step fails, fix it (committing any fix on main) and run the same command
# again. Once tagged, rerunning with --publish or --install resumes publishing
# or installing the staged release without rebuilding.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION_NEW="${1:-}"
shift || true
PREPARE=false; PUBLISH=false; INSTALL=false
for flag in "$@"; do
  case "$flag" in
    --prepare) PREPARE=true ;;
    --publish) PUBLISH=true ;;
    --install) INSTALL=true ;;
    *) echo "unknown option $flag" >&2; exit 2 ;;
  esac
done
[[ "$VERSION_NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { sed -n '2,35p' "$0"; exit 2; }
if [[ "$PREPARE" == true && ( "$PUBLISH" == true || "$INSTALL" == true ) ]]; then
  echo "release: --prepare cannot be combined with --publish or --install" >&2
  exit 2
fi

REPO="${HOP_REPO:-AmrAbuElyazid/Hop-browser}"
TAP="${HOP_TAP:-$HOME/Development/homebrew-tap}"
CASK="$TAP/Casks/hop.rb"
BIN=.build/artifacts/sparkle/Sparkle/bin
NOTES="Releases/$VERSION_NEW.md"
TAG="v$VERSION_NEW"
FEED_URL="https://github.com/$REPO/releases/latest/download/appcast.xml"
RELEASE_URL="https://github.com/$REPO/releases/download/$TAG"
STAGE="build/release-$VERSION_NEW"
ZIP="$STAGE/Hop-$VERSION_NEW.zip"
APPCAST="$STAGE/appcast.xml"
ACCOUNT=hop
CHECK=$(mktemp -d /tmp/hop-release.XXXXXX)
# While the tap has this release's edits but not its commit, a failure puts them back.
TAP_STAGED=false
restore_tap() {
  git -C "$TAP" reset -q -- Casks/hop.rb 2>/dev/null || true
  git -C "$TAP" checkout -q -- Casks/hop.rb 2>/dev/null || true
}
trap 'rm -rf "$CHECK"; [[ "$TAP_STAGED" == true ]] && restore_tap; true' EXIT
step() { echo "▶ $*"; }
die() { echo "release: $*" >&2; exit 1; }
# a < b, for versions like 0.10.2
older() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | sed -n 1p)" == "$1" ]]; }
# Whether a line is in a command's output. Not `cmd | grep -q`: grep stops at
# the match, the command dies writing to it, and pipefail makes that a failure.
has_line() { local lines; lines="$("${@:2}")" && grep -qxF -- "$1" <<< "$lines"; }
# The published tag has to be of a commit that's on main on GitHub.
check_on_main() {
  git fetch -q --no-tags origin main || die "couldn't fetch main from GitHub"
  git merge-base --is-ancestor "$1" FETCH_HEAD \
    || die "$(git rev-parse --short "$1") isn't on GitHub's main; merge your release PR onto main, pull, then run this again"
  if [[ "$(git rev-parse "$1")" != "$(git rev-parse FETCH_HEAD)" ]]; then
    echo "  note: origin/main has newer commits; releasing $(git rev-parse --short "$1")"
  fi
}

# ── --prepare: draft CHANGELOG.md, Releases/<version>.md and VERSION ─────────
if [[ "$PREPARE" == true ]]; then
  step "Preparing release $VERSION_NEW"
  [[ -z "$(git status --porcelain --untracked-files=all)" ]] \
    || die "commit or stash existing changes before running --prepare"
  CURRENT="$(tr -d '[:space:]' < VERSION)"
  LAST_TAG="$(git tag --list 'v*' | sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)"
  for earlier in "$LAST_TAG" "$CURRENT"; do
    [[ -z "$earlier" ]] || older "$earlier" "$VERSION_NEW" || die "$VERSION_NEW isn't newer than $earlier"
  done
  command -v gh >/dev/null || die "no gh, which lists merged PRs (brew install gh)"
  gh auth status --active --hostname github.com >/dev/null 2>&1 || die "gh isn't signed in to GitHub (gh auth login)"
  python3 Scripts/release_notes.py draft "$VERSION_NEW" "$REPO" --write \
    || die "couldn't draft release notes"
  echo "  review CHANGELOG.md and $NOTES, then commit them with VERSION and open a release PR"
  exit 0
fi

# ── 1. Checks ────────────────────────────────────────────────────────────────
step "Checking"
[[ "$(git rev-parse --abbrev-ref HEAD)" == main ]] || die "not on main"
[[ -d "$TAP/.git" ]] || die "no Homebrew tap repo at $TAP (set HOP_TAP)"
[[ "$(git -C "$TAP" rev-parse --abbrev-ref HEAD)" == main ]] || die "the Homebrew tap repo isn't on main"
[[ -f "$CASK" ]] || die "no cask at $CASK"
mkdir -p build

if [[ "$PUBLISH" == true ]]; then
  python3 Scripts/release_notes.py extract "$VERSION_NEW" "$REPO" --output "$CHECK/github-notes.md" \
    || die "write the changelog first: CHANGELOG.md needs a non-empty \"## [$VERSION_NEW] - <date>\" section"
  command -v gh >/dev/null || die "no gh, which makes the GitHub release (brew install gh)"
  gh auth status --active --hostname github.com >/dev/null 2>&1 || die "gh isn't signed in to GitHub (gh auth login)"
  [[ "$(gh api "repos/$REPO" --jq .permissions.push 2>/dev/null)" == true ]] \
    || die "gh's account can't write to $REPO"
fi

if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  # Released locally already: only publishing or installing is left to do.
  [[ "$PUBLISH" == true || "$INSTALL" == true ]] || die "$VERSION_NEW is already tagged ($TAG)"
  [[ -f "$ZIP" ]] || die "$TAG exists but $ZIP is missing; rebuild or download it to $STAGE first"
  if [[ "$PUBLISH" == true ]]; then
    [[ -f "$APPCAST" ]] || die "$TAG exists but $APPCAST is missing"
    [[ -x "$BIN/sign_update" ]] || swift package resolve >/dev/null
    "$BIN/sign_update" --account "$ACCOUNT" --verify "$APPCAST" >/dev/null \
      || die "staged $APPCAST signature doesn't verify"
    has_line "Hop $VERSION_NEW" git -C "$TAP" log --format=%s \
      || die "$TAG exists but the Homebrew tap has no commit for it"
    [[ -z "$(git -C "$TAP" status --porcelain)" ]] || die "the Homebrew tap repo has uncommitted changes"
    STAGED_SHA="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
    grep -q "sha256 \"$STAGED_SHA\"" "$CASK" \
      || die "$ZIP doesn't match the sha256 recorded in $CASK"
    check_on_main "$TAG^{commit}"
  fi
  ALREADY=true
  echo "  $VERSION_NEW is tagged; publishing or installing from $STAGE"
else
ALREADY=false
CURRENT="$(tr -d '[:space:]' < VERSION)"
LAST_TAG="$(git tag --list 'v*' | sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)"
# Carrying on: VERSION already matches the target version (squash-merged via a
# release PR, or committed locally on an earlier failed attempt).
RESUMING=false
if [[ "$CURRENT" == "$VERSION_NEW" ]]; then
  RESUMING=true
  echo "  VERSION is already $VERSION_NEW; building $(git rev-parse --short HEAD)"
fi
if [[ "$PUBLISH" == true ]]; then
  [[ "$RESUMING" == true ]] \
    || die "to publish, merge VERSION, $NOTES and CHANGELOG.md for $VERSION_NEW onto GitHub's main first (run Scripts/release.sh $VERSION_NEW --prepare on a branch, merge the PR, pull main, then run this again)"
  check_on_main HEAD
fi
for earlier in "$LAST_TAG" "$([[ "$RESUMING" == true ]] || echo "$CURRENT")"; do
  [[ -z "$earlier" ]] || older "$earlier" "$VERSION_NEW" || die "$VERSION_NEW isn't newer than $earlier"
done
[[ -s "$NOTES" ]] || die "write the release notes first, in $NOTES"
changed="$(git status --porcelain --untracked-files=all)"
if [[ "$RESUMING" == true ]]; then
  [[ -z "$changed" ]] || die "commit or put away changes first (the build must be of a commit):"$'\n'"$changed"
else
  [[ -z "$changed" || "$changed" == "?? $NOTES" || "$changed" == " M $NOTES" || "$changed" == "A  $NOTES" ]] \
    || die "commit or put away other changes first:"$'\n'"$changed"
fi

[[ -z "$(git -C "$TAP" status --porcelain)" ]] || die "the Homebrew tap repo has uncommitted changes"
git -C "$TAP" pull -q --ff-only || die "couldn't bring the Homebrew tap repo up to date"
if [[ "$(git -C "$TAP" log -1 --format=%s)" == "Hop $VERSION_NEW" ]]; then
  if [[ "$(git -C "$TAP" rev-parse HEAD)" != "$(git -C "$TAP" rev-parse '@{upstream}' 2>/dev/null)" ]]; then
    die "the Homebrew tap has an unpublished commit for $VERSION_NEW from an earlier run; drop it (git -C \"$TAP\" reset --hard HEAD~1) and run again"
  fi
  die "the Homebrew tap already published $VERSION_NEW but $TAG is missing; tag the release commit by hand"
fi

swift package resolve >/dev/null
[[ -x "$BIN/generate_appcast" && -x "$BIN/sign_update" && -x "$BIN/generate_keys" ]] \
  || die "no Sparkle tools in $BIN"
KEY_IN_BUILD="$(sed -n 's/^UPDATE_KEY=//p' Scripts/build.sh)"
KEY_IN_KEYCHAIN="$("$BIN/generate_keys" --account "$ACCOUNT" -p 2>/dev/null)" \
  || die "no update key in your Keychain (Sparkle's generate_keys --account $ACCOUNT; see Docs/Releasing.md)"
[[ "$KEY_IN_BUILD" == "$KEY_IN_KEYCHAIN" ]] || die "the Keychain's update key isn't the one in Scripts/build.sh"
xcrun notarytool history --keychain-profile "${HOP_NOTARY_PROFILE:-hop-notary}" >/dev/null 2>&1 \
  || die "notarizing isn't set up (see Docs/Releasing.md)"

# ── 2. Tests ─────────────────────────────────────────────────────────────────
step "Unit tests"
python3 -B -m unittest discover -s Scripts >/dev/null || die "release script tests failed"
swift test >build/release-tests.log 2>&1 || { tail -30 build/release-tests.log; die "unit tests failed (build/release-tests.log)"; }

# ── 3. Local release commit (only for local dry-runs without --publish) ──────
if [[ "$RESUMING" == false ]]; then
  step "Committing release: $VERSION_NEW"
  echo "$VERSION_NEW" > VERSION
  git add VERSION "$NOTES"
  git commit -q -F - <<EOF
release: $VERSION_NEW

$(cat "$NOTES")
EOF
fi
COMMIT="$(git rev-parse --short=10 HEAD)"

# ── 4. Build, notarize, check ────────────────────────────────────────────────
step "Building and notarizing"
Scripts/build.sh dist
BUILT_ZIP="build/Hop-$VERSION_NEW.zip"
cp "$BUILT_ZIP" "$CHECK/download.zip"
# As a download: quarantined, so Gatekeeper judges it as it would on any Mac.
xattr -w com.apple.quarantine "0081;$(printf %x "$(date +%s)");Safari;" "$CHECK/download.zip"
ditto -x -k "$CHECK/download.zip" "$CHECK"
plist="$CHECK/Hop.app/Contents/Info.plist"
read_plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
BUILD="$(read_plist CFBundleVersion)"
[[ "$(read_plist CFBundleShortVersionString)" == "$VERSION_NEW" ]] || die "the build isn't $VERSION_NEW"
[[ "$(read_plist HopCommit)" == "$COMMIT" ]] || die "the build isn't of the release commit $COMMIT ($(read_plist HopCommit))"
[[ "$(read_plist SUPublicEDKey)" == "$KEY_IN_KEYCHAIN" ]] || die "the build's update key isn't the Keychain's"
[[ "$(read_plist SUFeedURL)" == "$FEED_URL" ]] || die "the build's update feed is $(read_plist SUFeedURL) (expected $FEED_URL)"
xcrun stapler validate -q "$CHECK/Hop.app" || die "the notarization ticket isn't stapled"
spctl --assess --type execute "$CHECK/Hop.app" 2>/dev/null || die "Gatekeeper refuses the download"

# ── 5. Generate signed Sparkle appcast.xml ───────────────────────────────────
step "Generating signed update feed"
rm -rf "$STAGE"
mkdir -p "$STAGE"
cp "$BUILT_ZIP" "$ZIP"
cp "$NOTES" "$STAGE/Hop-$VERSION_NEW.md"

# Preserve previous GitHub items by seeding from the live GitHub appcast.xml
# (verified against our update key). On the very first GitHub release, start fresh.
HTTP_CODE="$(curl -sSL -o "$CHECK/prev-appcast.xml" -w '%{http_code}' \
  --connect-timeout 10 --max-time 30 "$FEED_URL" || true)"
if [[ "$HTTP_CODE" == "200" ]]; then
  "$BIN/sign_update" --account "$ACCOUNT" --verify "$CHECK/prev-appcast.xml" >/dev/null \
    || die "the live GitHub appcast.xml signature doesn't verify"
  newest="$(sed -n 's:.*<sparkle\:version>\([0-9.]*\)</sparkle\:version>.*:\1:p' "$CHECK/prev-appcast.xml" | sort -n | tail -1)"
  [[ -z "$newest" || "$BUILD" -gt "$newest" ]] \
    || die "build $BUILD isn't newer than the feed's newest, $newest"
  cp "$CHECK/prev-appcast.xml" "$APPCAST"
elif [[ "$HTTP_CODE" == "404" ]]; then
  if command -v gh >/dev/null && gh release view --repo "$REPO" >/dev/null 2>&1; then
    die "a latest GitHub release exists on $REPO, but $FEED_URL returned 404"
  fi
  echo "  no previous GitHub appcast found; creating the first GitHub feed"
else
  die "couldn't check $FEED_URL (HTTP $HTTP_CODE)"
fi

# Signs the new item and the feed with the Keychain's update key. macOS may
# ask once whether generate_appcast and sign_update can use it: Always Allow.
"$BIN/generate_appcast" --account "$ACCOUNT" \
  --download-url-prefix "$RELEASE_URL/" \
  --link "https://github.com/$REPO/releases/tag/$TAG" \
  --embed-release-notes --maximum-deltas 0 "$STAGE"
rm -rf "$STAGE/old_updates" "$STAGE/Hop-$VERSION_NEW.md"

"$BIN/sign_update" --account "$ACCOUNT" --verify "$APPCAST" >/dev/null \
  || die "the feed's signature doesn't verify"
grep -q "<sparkle:version>$BUILD</sparkle:version>" "$APPCAST" \
  || die "the feed doesn't list build $BUILD"
python3 - "$APPCAST" "$RELEASE_URL/Hop-$VERSION_NEW.zip" <<'PY' \
  || die "the feed enclosure doesn't have the expected GitHub URL and EdDSA signature"
import sys, xml.etree.ElementTree as ET
tree = ET.parse(sys.argv[1])
expected_url = sys.argv[2]
ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
for enc in tree.findall(".//enclosure"):
    if enc.attrib.get("url") == expected_url:
        sig = enc.attrib.get(f"{{{ns['sparkle']}}}edSignature", "")
        if sig:
            sys.exit(0)
sys.exit(1)
PY

# ── 6. Update Homebrew tap locally ───────────────────────────────────────────
step "Updating Homebrew tap to $VERSION_NEW"
TAP_STAGED=true
SHA256="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
python3 - "$CASK" "$VERSION_NEW" "$SHA256" "$REPO" "$(read_plist LSMinimumSystemVersion)" <<'PY'
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
version, sha, repo, macos = sys.argv[2:6]
# Homebrew goes by names: `depends_on macos: :tahoe` is macOS 26 or later.
names = {"27.0": "golden_gate"}
if macos not in names:
    sys.exit(f"release: add Homebrew's name for macOS {macos} to Scripts/release.sh")
text = path.read_text()
text, n5 = re.subn(r'^(\s*depends_on macos:\s+):\w+', rf'\1:{names[macos]}', text, count=1, flags=re.M)
text, n1 = re.subn(r'^(\s*version\s+)"[^"]+"', rf'\1"{version}"', text, count=1, flags=re.M)
text, n2 = re.subn(r'^(\s*sha256\s+)"[0-9a-fA-F]{64}"', rf'\1"{sha}"', text, count=1, flags=re.M)
text, n3 = re.subn(
    r'^(\s*url\s+)"[^"]+"',
    rf'\1"https://github.com/{repo}/releases/download/v#{{version}}/Hop-#{{version}}.zip"',
    text,
    count=1,
    flags=re.M,
)
livecheck_block = (
    "  livecheck do\n"
    "    url :url\n"
    "    strategy :github_latest\n"
    "  end"
)
text, n4 = re.subn(r'^  livecheck do\n.*?\n  end', livecheck_block, text, count=1, flags=re.M | re.S)
if n1 != 1 or n2 != 1 or n3 != 1 or n4 != 1 or n5 != 1:
    sys.exit(f"release: unexpected cask format in {path} (version={n1}, sha256={n2}, url={n3}, livecheck={n4}, macos={n5})")
path.write_text(text)
PY
ruby -c "$CASK" >/dev/null || die "the updated Homebrew cask has a syntax error"
grep -q "version \"$VERSION_NEW\"" "$CASK" || die "the Homebrew cask doesn't list $VERSION_NEW"
grep -q "sha256 \"$SHA256\"" "$CASK" || die "the Homebrew cask doesn't list $SHA256"
grep -q "https://github.com/$REPO/releases/download/v#{version}/Hop-#{version}.zip" "$CASK" \
  || die "the Homebrew cask doesn't point at GitHub Releases"

git -C "$TAP" add Casks/hop.rb
git -C "$TAP" commit -q -m "Hop $VERSION_NEW" -m "Build $BUILD, from Hop's commit $COMMIT."
TAP_STAGED=false

# ── 7. Tag locally ───────────────────────────────────────────────────────────
git tag -a "$TAG" -m "Hop $VERSION_NEW (build $BUILD)"
step "Prepared $VERSION_NEW (build $BUILD), tagged $TAG; staged in $STAGE and Homebrew tap commit is ready"
fi

# ── 8. Publish: GitHub Release first, verify live, then Homebrew tap ─────────
if [[ "$PUBLISH" == true ]]; then
  step "Publishing to GitHub Releases"
  # Nothing to push if the tag's there already; refused if a different one is.
  git push -q origin "refs/tags/$TAG" || die "couldn't push $TAG to GitHub; check the one there, then run this again"

  # Mark as Latest only when no newer published version exists on GitHub,
  # so backfilling or retrying an older tag never hijacks releases/latest.
  NEWEST_GH="$(gh release list --repo "$REPO" --exclude-drafts --exclude-pre-releases --limit 100 --json tagName \
    --jq '.[].tagName | ltrimstr("v")' 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1 || true)"
  IS_LATEST=true
  if [[ -n "$NEWEST_GH" ]] && older "$VERSION_NEW" "$NEWEST_GH"; then
    IS_LATEST=false
  fi

  # Named for the tag alone, as every release on GitHub is: v0.7.3, not Hop v0.7.3.
  release_meta=(--repo "$REPO" --title "$TAG" --notes-file "$CHECK/github-notes.md")
  if ! gh release view "$TAG" --repo "$REPO" --json isDraft,assets > "$CHECK/gh-release.json" 2>/dev/null; then
    # Create as a draft first so ZIP and appcast.xml go live atomically together.
    gh release create "$TAG" --draft --verify-tag "${release_meta[@]}" >/dev/null \
      || die "couldn't create draft GitHub release for $TAG; run this again"
    printf '{"isDraft":true,"assets":[]}\n' > "$CHECK/gh-release.json"
  fi

  upload_if_needed() {
    local file="$1" name sha remote_digest
    name="$(basename "$file")"
    sha="sha256:$(shasum -a 256 "$file" | awk '{print $1}')"
    remote_digest="$(python3 - "$CHECK/gh-release.json" "$name" <<'PY'
import json, sys
data = json.loads(open(sys.argv[1]).read())
for asset in data.get("assets", []):
    if asset.get("name") == sys.argv[2]:
        print(asset.get("digest") or "")
        break
PY
)"
    if [[ "$remote_digest" == "$sha" ]]; then
      echo "  $name already uploaded with matching sha256"
      return 0
    fi
    gh release upload "$TAG" "$file" --repo "$REPO" --clobber \
      || die "couldn't upload $name to $TAG; run this again"
  }

  upload_if_needed "$ZIP"
  upload_if_needed "$APPCAST"
  gh release edit "$TAG" "${release_meta[@]}" --draft=false --latest="$IS_LATEST" >/dev/null \
    || die "couldn't publish GitHub release $TAG; run this again"

  step "Verifying live GitHub Release"
  verify_urls=("$RELEASE_URL/appcast.xml")
  [[ "$IS_LATEST" == true ]] && verify_urls+=("$FEED_URL")
  for url in "${verify_urls[@]}"; do
    live=false
    deadline=$((SECONDS + 300))
    while (( SECONDS < deadline )); do
      if curl -fsSL --connect-timeout 10 --max-time 30 "$url" -o "$CHECK/live.xml" 2>/dev/null \
           && cmp -s "$CHECK/live.xml" "$APPCAST"; then
        live=true
        break
      fi
      sleep 5
    done
    [[ "$live" == true ]] || die "live feed at $url didn't match after 5 minutes; run this again"
  done

  curl -fsSL --connect-timeout 10 --max-time 300 "$RELEASE_URL/Hop-$VERSION_NEW.zip" \
    -o "$CHECK/live.zip" || die "the GitHub Release ZIP isn't live at $RELEASE_URL/Hop-$VERSION_NEW.zip"
  cmp -s "$CHECK/live.zip" "$ZIP" || die "the live GitHub Release ZIP doesn't match $ZIP"

  if [[ "$(git -C "$TAP" rev-parse HEAD)" != "$(git -C "$TAP" rev-parse '@{upstream}' 2>/dev/null)" ]]; then
    git -C "$TAP" push -q origin main
  fi
  echo "  live at https://github.com/$REPO/releases/tag/$TAG and brew install --cask amrabuelyazid/tap/hop"
elif [[ "$ALREADY" == false ]]; then
  echo "  publish with: Scripts/release.sh $VERSION_NEW --publish (once the release commit is on GitHub's main)"
fi

if [[ "$INSTALL" == true ]]; then
  step "Installing in ~/Applications"
  # An update waiting in the copy being replaced would install over it as it
  # quits: call that off first.
  for job in sh.amr.hop-sparkle-updater sh.amr.hop-sparkle-progress; do launchctl remove "$job" 2>/dev/null || true; done
  # Quit politely so Hop saves its session.
  osascript -e 'tell application id "sh.amr.hop" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 50); do pgrep -qf "Applications/Hop.app/Contents/MacOS/Hop" || break; sleep 0.2; done
  pgrep -qf "Applications/Hop.app/Contents/MacOS/Hop" && die "Hop didn't quit; quit it and run this again"
  rm -rf "$CHECK/install"; mkdir -p "$CHECK/install" "$HOME/Applications"
  ditto -x -k "$ZIP" "$CHECK/install"
  rm -rf "$HOME/Applications/Hop.app"
  ditto "$CHECK/install/Hop.app" "$HOME/Applications/Hop.app"
  open "$HOME/Applications/Hop.app"
  echo "  installed; from now on it updates itself"
fi

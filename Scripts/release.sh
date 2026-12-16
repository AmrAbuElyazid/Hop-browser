#!/bin/bash
# Releases a version of Hop: built, notarized, signed for updates and put on
# amr.sh (where every copy of Hop that updates itself finds it within the hour),
# the Homebrew tap (amrabuelyazid/tap/hop) and GitHub Releases.
#
#   Scripts/release.sh 0.2.0                  everything up to publishing
#   Scripts/release.sh 0.2.0 --publish        and publishes it (pushes the site, tap and
#                                             tag, and makes the GitHub release)
#   Scripts/release.sh 0.2.0 --publish --install
#                                             and puts it in ~/Applications too
#                                             (once; after that Hop updates itself)
#
# Write the release notes first, in Releases/<version>.md (Markdown; they're
# shown when someone checks for updates by hand), and commit the version's
# section in CHANGELOG.md (the GitHub release's notes). To publish, that and
# "Release <version>", the commit of VERSION and the notes, have to be on
# GitHub's main already: main takes pull requests, so this never pushes it. Then:
#   1. checks: this repo on main with nothing else changed, the version newer
#      than the last one, the site repo (HOP_SITE, ~/Development/amr-sh) and
#      Homebrew tap (HOP_TAP, ~/Development/homebrew-tap) clean and up to date,
#      notarizing set up, the update key in your Keychain, and to publish, gh
#      signed in with write access;
#   2. runs the unit tests;
#   3. commits VERSION and the notes as "Release <version>", unless that's done;
#   4. builds, notarizes and checks the download (Scripts/build.sh dist);
#   5. adds it to the site's update feed (public/hop/updates/appcast.xml, signed),
#      the download page (src/data/hop.json), and the Homebrew cask (Casks/hop.rb),
#      and commits both repos;
#   6. tags the commit it built v<version> (the pull request's merge commit, if
#      that's what main is at), so a tag means it's ready to ship;
#   7. with --publish, pushes the site, checks the live feed and download, then
#      pushes the tap and the tag and makes the GitHub release, with the same ZIP.
# If a step fails, fix it (committing any fix) and run the same command again:
# it carries on from the release commit rather than making another, and
# builds what's committed. Once tagged, the same command with --publish or
# --install only publishes or installs that release. Publishing again updates
# the GitHub release.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION_NEW="${1:-}"
shift || true
PUBLISH=false; INSTALL=false
for flag in "$@"; do
  case "$flag" in
    --publish) PUBLISH=true ;;
    --install) INSTALL=true ;;
    *) echo "unknown option $flag" >&2; exit 2 ;;
  esac
done
[[ "$VERSION_NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { sed -n '2,37p' "$0"; exit 2; }

SITE="${HOP_SITE:-$HOME/Development/amr-sh}"
UPDATES="$SITE/public/hop/updates"
TAP="${HOP_TAP:-$HOME/Development/homebrew-tap}"
CASK="$TAP/Casks/hop.rb"
BIN=.build/artifacts/sparkle/Sparkle/bin
NOTES="Releases/$VERSION_NEW.md"
REPO=AmrAbuElyazid/Hop-browser
TAG="v$VERSION_NEW"
ACCOUNT=hop
CHECK=$(mktemp -d /tmp/hop-release.XXXXXX)
# While the site or tap has this release's files but not its commit, a failure puts them back.
SITE_STAGED=false
TAP_STAGED=false
restore_site() {
  git -C "$SITE" reset -q -- public/hop src/data 2>/dev/null || true
  git -C "$SITE" checkout -q -- public/hop src/data 2>/dev/null || true
  git -C "$SITE" clean -qfd -- public/hop src/data 2>/dev/null || true
}
restore_tap() {
  git -C "$TAP" reset -q -- Casks/hop.rb 2>/dev/null || true
  git -C "$TAP" checkout -q -- Casks/hop.rb 2>/dev/null || true
}
trap 'rm -rf "$CHECK"; [[ "$SITE_STAGED" == true ]] && restore_site; [[ "$TAP_STAGED" == true ]] && restore_tap; true' EXIT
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
    || die "$(git rev-parse --short "$1") isn't on GitHub's main, which takes pull requests; merge it there with a merge commit (squashing or rebasing makes a different one), then run this again"
}

# ── 1. Checks ────────────────────────────────────────────────────────────────
step "Checking"
[[ "$(git rev-parse --abbrev-ref HEAD)" == main ]] || die "not on main"
[[ -d "$SITE/.git" ]] || die "no site repo at $SITE (set HOP_SITE)"
[[ "$(git -C "$SITE" rev-parse --abbrev-ref HEAD)" == main ]] || die "the site repo isn't on main"
[[ -d "$TAP/.git" ]] || die "no Homebrew tap repo at $TAP (set HOP_TAP)"
[[ "$(git -C "$TAP" rev-parse --abbrev-ref HEAD)" == main ]] || die "the Homebrew tap repo isn't on main"
[[ -f "$CASK" ]] || die "no cask at $CASK"
mkdir -p build

# The GitHub release's notes: the version's section of CHANGELOG.md, with wrapped
# lines joined, as GitHub shows every newline in a release's notes as a line break.
awk -v heading="## [$VERSION_NEW] - " '
  index($0, heading) == 1 { found = 1; next }
  found && /^## / { exit }
  found && /^  [^ -]/ { sub(/^ +/, " "); printf "%s", $0; next }
  found { printf "\n%s", $0 }
  END { print "" }' CHANGELOG.md > "$CHECK/github-notes.md" || die "couldn't read CHANGELOG.md"
grep -q '[^[:space:]]' "$CHECK/github-notes.md" \
  || die "write the changelog first: CHANGELOG.md has nothing under \"## [$VERSION_NEW] - <date>\""
if [[ "$PUBLISH" == true ]]; then
  command -v gh >/dev/null || die "no gh, which makes the GitHub release (brew install gh)"
  gh auth status --active --hostname github.com >/dev/null 2>&1 || die "gh isn't signed in to GitHub (gh auth login)"
  [[ "$(gh api "repos/$REPO" --jq .permissions.push 2>/dev/null)" == true ]] || die "gh's account can't write to $REPO"
fi

if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  # Released already: only publishing or installing is left to do.
  [[ "$PUBLISH" == true || "$INSTALL" == true ]] || die "$VERSION_NEW is released ($TAG)"
  [[ -f "$UPDATES/Hop-$VERSION_NEW.zip" ]] && has_line "Hop $VERSION_NEW" git -C "$SITE" log --format=%s \
    || die "$TAG exists but the site has no commit for it"
  [[ -z "$(git -C "$SITE" status --porcelain)" ]] || die "the site repo has uncommitted changes"
  if [[ "$PUBLISH" == true ]]; then
    has_line "Hop $VERSION_NEW" git -C "$TAP" log --format=%s \
      || die "$TAG exists but the Homebrew tap has no commit for it"
    [[ -z "$(git -C "$TAP" status --porcelain)" ]] || die "the Homebrew tap repo has uncommitted changes"
    check_on_main "$TAG^{commit}"
  fi
  ALREADY=true
  echo "  $VERSION_NEW is released; publishing or installing it"
else
ALREADY=false
CURRENT="$(tr -d '[:space:]' < VERSION)"
LAST_TAG="$(git tag --list 'v*' | sed 's/^v//' | sort -t. -k1,1n -k2,2n -k3,3n | tail -1)"
# Carrying on: VERSION already says it and its release commit is since the last tag.
RESUMING=false
if [[ "$CURRENT" == "$VERSION_NEW" ]] \
   && has_line "Release $VERSION_NEW" git log --format=%s ${LAST_TAG:+"v$LAST_TAG..HEAD"}; then
  RESUMING=true
  echo "  carrying on from the release commit; building $(git rev-parse --short HEAD)"
fi
if [[ "$PUBLISH" == true ]]; then
  [[ "$RESUMING" == true ]] \
    || die "to publish, \"Release $VERSION_NEW\" has to be on GitHub's main first: commit VERSION and $NOTES with that subject, merge the pull request with a merge commit, pull and run this again"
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

[[ -z "$(git -C "$SITE" status --porcelain)" ]] || die "the site repo has uncommitted changes"
git -C "$SITE" pull -q --ff-only || die "couldn't bring the site repo up to date"
# A failed run after the site's commit but before the tag: that commit has
# an older build of this version, which a new run would rebuild.
if [[ "$(git -C "$SITE" log -1 --format=%s)" == "Hop $VERSION_NEW" ]]; then
  if [[ "$(git -C "$SITE" rev-parse HEAD)" != "$(git -C "$SITE" rev-parse '@{upstream}' 2>/dev/null)" ]]; then
    die "the site has an unpublished commit for $VERSION_NEW from an earlier run; drop it (git -C \"$SITE\" reset --hard HEAD~1) and run again"
  fi
  die "the site already published $VERSION_NEW but $TAG is missing; tag the release commit by hand"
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
[[ -x "$BIN/generate_appcast" && -x "$BIN/sign_update" ]] || die "no Sparkle tools in $BIN"
KEY_IN_BUILD="$(sed -n 's/^UPDATE_KEY=//p' Scripts/build.sh)"
KEY_IN_KEYCHAIN="$("$BIN/generate_keys" --account "$ACCOUNT" -p 2>/dev/null)" \
  || die "no update key in your Keychain (Sparkle's generate_keys --account $ACCOUNT; see Docs/Releasing.md)"
[[ "$KEY_IN_BUILD" == "$KEY_IN_KEYCHAIN" ]] || die "the Keychain's update key isn't the one in Scripts/build.sh"
xcrun notarytool history --keychain-profile "${HOP_NOTARY_PROFILE:-hop-notary}" >/dev/null 2>&1 \
  || die "notarizing isn't set up (see Docs/Releasing.md)"

# ── 2. Tests ─────────────────────────────────────────────────────────────────
step "Unit tests"
swift test >build/release-tests.log 2>&1 || { tail -30 build/release-tests.log; die "unit tests failed (build/release-tests.log)"; }

# ── 3. The release commit ────────────────────────────────────────────────────
if [[ "$RESUMING" == false ]]; then
  step "Committing Release $VERSION_NEW"
  echo "$VERSION_NEW" > VERSION
  git add VERSION "$NOTES"
  git commit -q -F - <<EOF
Release $VERSION_NEW

$(cat "$NOTES")
EOF
fi
COMMIT="$(git rev-parse --short=10 HEAD)"

# ── 4. Build, notarize, check ────────────────────────────────────────────────
step "Building and notarizing"
Scripts/build.sh dist
ZIP="build/Hop-$VERSION_NEW.zip"
cp "$ZIP" "$CHECK/download.zip"
# As a download: quarantined, so Gatekeeper judges it as it would on any Mac.
xattr -w com.apple.quarantine "0081;$(printf %x "$(date +%s)");Safari;" "$CHECK/download.zip"
ditto -x -k "$CHECK/download.zip" "$CHECK"
plist="$CHECK/Hop.app/Contents/Info.plist"
read_plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
BUILD="$(read_plist CFBundleVersion)"
[[ "$(read_plist CFBundleShortVersionString)" == "$VERSION_NEW" ]] || die "the build isn't $VERSION_NEW"
[[ "$(read_plist HopCommit)" == "$COMMIT" ]] || die "the build isn't of the release commit $COMMIT ($(read_plist HopCommit))"
[[ "$(read_plist SUPublicEDKey)" == "$KEY_IN_KEYCHAIN" ]] || die "the build's update key isn't the Keychain's"
[[ "$(read_plist SUFeedURL)" == "https://amr.sh/hop/updates/appcast.xml" ]] || die "the build's update feed is $(read_plist SUFeedURL)"
xcrun stapler validate -q "$CHECK/Hop.app" || die "the notarization ticket isn't stapled"
spctl --assess --type execute "$CHECK/Hop.app" 2>/dev/null || die "Gatekeeper refuses the download"
if [[ -f "$UPDATES/appcast.xml" ]]; then
  newest="$(sed -n 's:.*<sparkle\:version>\([0-9.]*\)</sparkle\:version>.*:\1:p' "$UPDATES/appcast.xml" | sort -n | tail -1)"
  [[ -z "$newest" || "$BUILD" -gt "$newest" ]] || die "build $BUILD isn't newer than the feed's newest, $newest"
fi

# ── 5. The site ──────────────────────────────────────────────────────────────
step "Adding $VERSION_NEW to the site"
SITE_STAGED=true
mkdir -p "$UPDATES" "$SITE/src/data"
cp "$ZIP" "$UPDATES/Hop-$VERSION_NEW.zip"
cp "$NOTES" "$UPDATES/Hop-$VERSION_NEW.md"
# Signs the new item and the feed with the Keychain's update key. macOS may
# ask once whether generate_appcast and sign_update can use it: Always Allow.
"$BIN/generate_appcast" --account "$ACCOUNT" \
  --download-url-prefix "https://amr.sh/hop/updates/" --link "https://amr.sh/hop" \
  --embed-release-notes --maximum-deltas 0 "$UPDATES"
# Older versions it dropped from the feed go to old_updates/, which mustn't deploy.
rm -rf "$UPDATES/old_updates"
for notes in "$UPDATES"/*.md; do [[ -f "${notes%.md}.zip" ]] || rm -f "$notes"; done
"$BIN/sign_update" --account "$ACCOUNT" --verify "$UPDATES/appcast.xml" >/dev/null || die "the feed's signature doesn't verify"
grep -q "<sparkle:version>$BUILD</sparkle:version>" "$UPDATES/appcast.xml" || die "the feed doesn't list build $BUILD"
grep -q "url=\"https://amr.sh/hop/updates/Hop-$VERSION_NEW.zip\"" "$UPDATES/appcast.xml" || die "the feed doesn't point at the download"

SIZE="$(python3 -c 'import os,sys; print(f"{os.path.getsize(sys.argv[1]) / 1e6:.1f} MB")' "$ZIP")"
cat > "$SITE/src/data/hop.json" <<EOF
{
  "version": "$VERSION_NEW",
  "build": "$BUILD",
  "date": "$(date -u +%Y-%m-%d)",
  "download": "/hop/updates/Hop-$VERSION_NEW.zip",
  "size": "$SIZE"
}
EOF
(cd "$SITE" && bun run build >/dev/null 2>&1) || die "the site doesn't build"

step "Updating Homebrew tap to $VERSION_NEW"
TAP_STAGED=true
SHA256="$(shasum -a 256 "$ZIP" | awk '{print $1}')"
python3 - "$CASK" "$VERSION_NEW" "$SHA256" <<'PY'
import pathlib, re, sys
path = pathlib.Path(sys.argv[1])
version, sha = sys.argv[2], sys.argv[3]
text = path.read_text()
text, n1 = re.subn(r'^(\s*version\s+)"[^"]+"', rf'\1"{version}"', text, count=1, flags=re.M)
text, n2 = re.subn(r'^(\s*sha256\s+)"[0-9a-fA-F]{64}"', rf'\1"{sha}"', text, count=1, flags=re.M)
if n1 != 1 or n2 != 1:
    sys.exit(f"release: unexpected cask format in {path} (version={n1}, sha256={n2})")
path.write_text(text)
PY
ruby -c "$CASK" >/dev/null || die "the updated Homebrew cask has a syntax error"
grep -q "version \"$VERSION_NEW\"" "$CASK" || die "the Homebrew cask doesn't list $VERSION_NEW"
grep -q "sha256 \"$SHA256\"" "$CASK" || die "the Homebrew cask doesn't list $SHA256"

git -C "$SITE" add public/hop src/data/hop.json
git -C "$SITE" commit -q -m "Hop $VERSION_NEW" -m "Build $BUILD, from Hop's commit $COMMIT."
SITE_STAGED=false
git -C "$TAP" add Casks/hop.rb
git -C "$TAP" commit -q -m "Hop $VERSION_NEW" -m "Build $BUILD, from Hop's commit $COMMIT."
TAP_STAGED=false

# ── 6. Tag ───────────────────────────────────────────────────────────────────
git tag -a "$TAG" -m "Hop $VERSION_NEW (build $BUILD)"
step "Released $VERSION_NEW (build $BUILD), tagged $TAG; the site and Homebrew tap commits are ready"
fi

# What was put on the site, byte for byte.
ZIP="$UPDATES/Hop-$VERSION_NEW.zip"

if [[ "$PUBLISH" == true ]]; then
  step "Publishing"
  if [[ "$(git -C "$SITE" rev-parse HEAD)" != "$(git -C "$SITE" rev-parse '@{upstream}' 2>/dev/null)" ]]; then
    git -C "$SITE" push -q origin main
  fi
  # Live once the site's build has deployed: the feed byte for byte, and the download.
  live=false
  deadline=$((SECONDS + 600))
  while (( SECONDS < deadline )); do
    if curl -fsS --compressed --connect-timeout 10 --max-time 30 "https://amr.sh/hop/updates/appcast.xml?$RANDOM" \
         -o "$CHECK/live.xml" 2>/dev/null && cmp -s "$CHECK/live.xml" "$UPDATES/appcast.xml"; then live=true; break; fi
    sleep 10
  done
  [[ "$live" == true ]] || die "the live feed didn't match after 10 minutes; check the site's deploy, then run this again"
  curl -fsS --connect-timeout 10 --max-time 300 "https://amr.sh/hop/updates/Hop-$VERSION_NEW.zip?$RANDOM" \
    -o "$CHECK/live.zip" || die "the download isn't live"
  cmp -s "$CHECK/live.zip" "$ZIP" || die "the live download isn't this build"
  if [[ "$(git -C "$TAP" rev-parse HEAD)" != "$(git -C "$TAP" rev-parse '@{upstream}' 2>/dev/null)" ]]; then
    git -C "$TAP" push -q origin main
  fi
  echo "  live at https://amr.sh/hop and brew install --cask amrabuelyazid/tap/hop"
  # Nothing to push if the tag's there already; refused if a different one is.
  git push -q origin "refs/tags/$TAG" || die "couldn't push $TAG to GitHub; check the one there, then run this again"
  release=(--repo "$REPO" --title "Hop $TAG" --notes-file "$CHECK/github-notes.md")
  if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    # --draft=false: a create that was cut off leaves a draft.
    gh release upload "$TAG" "$ZIP" --repo "$REPO" --clobber \
      && gh release edit "$TAG" "${release[@]}" --draft=false >/dev/null
  else
    gh release create "$TAG" "$ZIP" "${release[@]}" --verify-tag >/dev/null
  fi || die "couldn't make the GitHub release; the rest is published, so run this again"
  echo "  released at https://github.com/$REPO/releases/tag/$TAG"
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

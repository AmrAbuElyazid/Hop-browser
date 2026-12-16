# Releasing Hop

For a local development build, follow [Build and run](../CONTRIBUTING.md#build-and-run). Publishing a release requires Hop's Developer ID certificate, Apple notarization credentials, the Sparkle update key and the [GitHub CLI](https://cli.github.com) (`gh`), signed in to an account that can write to this repository.

## Distribution builds

| Command | Result |
| --- | --- |
| `Scripts/build.sh release` | An optimized local build in `build/Hop.app` |
| `Scripts/build.sh install` | A Developer ID build installed in `~/Applications` and opened |
| `Scripts/build.sh dist` | A signed, notarized and stapled app in `build/Hop-<version>.zip` |

`install` and `dist` use the hardened runtime. Only `dist` notarizes. For everyday browsing, the installed copy stays separate from the app that test runs rebuild. It accepts automatic updates once the feed has a newer build.

Set `HOP_SIGN_IDENTITY` to choose a different certificate. Switching from Apple Development to Developer ID changes the signer, so macOS may ask again about Keychain items, camera, microphone, location and Dia access.

For notarization, configure a Keychain profile once with `xcrun notarytool store-credentials hop-notary --apple-id <you> --team-id <team>`. Use an app-specific password from your Apple Account. Set `HOP_NOTARY_PROFILE` if you use a different profile name.

### Passkeys

Hop's native passkey integration requires Apple's `com.apple.developer.web-browser.public-key-credential` entitlement. Once Apple grants it, create a provisioning profile for the bundle ID. Use a Developer ID profile for distribution under `sh.amr.hop`.

Save the profile as `~/Library/Developer/Hop/<bundle id>.provisionprofile` or set `HOP_PROFILE` to its path. The build embeds a matching profile and signs with the entitlement. Without it, sites use WebKit's WebAuthn implementation.

## Updates

[VERSION](../VERSION) holds the public version. Sparkle compares build numbers, which are UTC timestamps in `YYYYMMDDhhmmss` format. The `HopCommit` entry in Info.plist records the source revision and adds `-dirty` if the checkout has uncommitted changes.

[Scripts/build.sh](../Scripts/build.sh) embeds the Apple silicon slice of [Sparkle](https://sparkle-project.org), omits the XPC services and signs the helpers without Hop's entitlements. It adds the [feed URL](https://amr.sh/hop/updates/appcast.xml) and public key to Info.plist. Ordinary debug builds get neither.

Release builds check hourly and download updates in the background. Hop installs the update on quit. **Hop › Restart to Update…** installs it immediately and reopens the app. **Settings › General** controls checks and installation separately. Move Hop to Applications before updating.

### Update key

Sparkle verifies signatures on both the feed and the download before extraction. Hop keeps requiring a signed feed even after prolonged failures.

Sparkle's `generate_keys` stores the private key under the `hop` account in the maintainer's login Keychain. The public key is `UPDATE_KEY` in the build script. Keep a secure backup of the private key. Losing it prevents existing installations from verifying future updates. Sparkle's `generate_appcast` and `sign_update` may request Keychain access on the first release from a Mac.

## Publishing a version

1. Start on `main` with a clean checkout. The site and Homebrew tap must also be clean and on `main`. Their locations default to `~/Development/amr-sh` and `~/Development/homebrew-tap`. Override them with `HOP_SITE` and `HOP_TAP`.
2. Write [release notes](../Releases/) in `Releases/<version>.md`. Sparkle shows these when someone checks for updates manually. Choose a version newer than the last release. Add the version to [CHANGELOG.md](../CHANGELOG.md) too, with the date, credit for each pull request and a link to its diff, and commit it: the release script commits only `VERSION` and the notes, and stops if anything else is uncommitted.
3. Run the relevant [UI tests](../CONTRIBUTING.md#tests) and `Scripts/test-update.sh` for changes to the updater or signing. The release script runs the unit tests only.
4. To publish, get the release onto GitHub's `main` first. Set `VERSION`, commit it with the notes as `Release <version>`, merge that and the changelog through a pull request, then pull. Use a merge commit: the script looks for that commit subject on `main`, and squashing changes it.
5. Run `Scripts/release.sh <version> --publish`. Omit `--publish` to prepare the release locally. Add `--install` to install the packaged app in `~/Applications`.

[Scripts/release.sh](../Scripts/release.sh) checks the repositories and signing setup, runs tests, commits the version and notes if that isn't done, builds the archive and checks it with Gatekeeper. It updates the signed feed, download page and Homebrew cask, commits both repositories and tags the commit it built, normally the pull request's merge commit, as `v<version>`.

With `--publish`, the script pushes the site, verifies that the live feed and ZIP match the local files byte for byte, then pushes the tap. Last, it pushes the tag and creates the GitHub release `Hop v<version>`, with the version's section of the changelog as its notes and the same ZIP attached. Sparkle and Homebrew keep downloading from amr.sh.

The script never pushes Hop's `main`, which takes pull requests. With `--publish` it stops during the checks if the commit to release isn't on GitHub's `main`. Without that flag it still creates local commits and a tag. Merge those commits with a merge commit before publishing, so the tagged commit ends up on `main`.

### Retrying a release

If a step fails, commit any fix and rerun the same command. To publish, the fix has to be on GitHub's `main` too. The script resumes from the release commit. Once tagged, rerunning with `--publish` or `--install` only publishes or installs that version. If its GitHub release exists, publishing again updates the title and notes and replaces the ZIP.

[Scripts/test-update.sh](../Scripts/test-update.sh) uses debug builds, a local feed and a temporary key. It tests installation on quit and restart, and rejection of tampered downloads and unsigned feeds. It runs with both development and distribution signing.

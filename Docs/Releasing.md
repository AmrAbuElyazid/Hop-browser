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

[Scripts/build.sh](../Scripts/build.sh) embeds the Apple silicon slice of [Sparkle](https://sparkle-project.org), omits the XPC services and signs the helpers without Hop's entitlements. It adds the [feed URL](https://github.com/AmrAbuElyazid/Hop-browser/releases/latest/download/appcast.xml) and public key to Info.plist. Ordinary debug builds get neither.

Release builds check hourly and download updates in the background. Hop installs the update on quit. **Hop › Restart to Update…** installs it immediately and reopens the app. **Settings › General** controls checks and installation separately. Move Hop to Applications before updating.

### Update key

Sparkle verifies signatures on both the feed and the download before extraction. Hop keeps requiring a signed feed even after prolonged failures.

Sparkle's `generate_keys` stores the private key under the `hop` account in the maintainer's login Keychain. The public key is `UPDATE_KEY` in the build script. Keep a secure backup of the private key. Losing it prevents existing installations from verifying future updates. Sparkle's `generate_appcast` and `sign_update` may request Keychain access on the first release from a Mac.

## Publishing a version

1. Create a release branch from `main` and run `Scripts/release.sh <version> --prepare`. This inspects PRs merged since the last tag, drafts the new section in [CHANGELOG.md](../CHANGELOG.md) (with `@author` and PR links plus the compare link), drafts a starter [Releases/<version>.md](../Releases/) for Sparkle's in-app update sheet, and updates `VERSION`.
2. Review and polish `CHANGELOG.md` and `Releases/<version>.md`, commit them with `VERSION` (e.g. `release: <version>`), open a `release: <version>` pull request, and merge it into `main`.
3. Run the relevant [UI tests](../CONTRIBUTING.md#tests) and `Scripts/test-update.sh` for changes to the updater or signing. The release script runs the unit tests only.
4. Switch back to `main`, pull, ensure the Homebrew tap (`~/Development/homebrew-tap`, override with `HOP_TAP`) is clean and on `main`, and run `Scripts/release.sh <version> --publish`. Omit `--publish` to build and stage locally. Add `--install` to install the notarized app in `~/Applications`.

[Scripts/release.sh](../Scripts/release.sh) checks the repositories, signing setup and GitHub access, runs the unit tests, builds and notarizes the archive, and verifies it with Gatekeeper. It fetches and verifies the live GitHub `appcast.xml` (if one exists), adds the new version, signs `appcast.xml` in `build/release-<version>/`, updates the Homebrew cask and commits the tap locally, and tags `HEAD` as `v<version>`.

With `--publish`, the script pushes the tag, creates a draft GitHub release named `v<version>` (just the tag, never `Hop v<version>`) (using that version's section of `CHANGELOG.md`, with relative links rewritten to GitHub URLs), uploads both `Hop-<version>.zip` and `appcast.xml`, publishes the release atomically, verifies the live feed and ZIP byte for byte, and only then pushes the Homebrew tap.

### Retrying a release

If a step fails, fix it (committing any fix onto `main`) and rerun the same command. Once tagged locally, rerunning with `--publish` or `--install` resumes from `build/release-<version>/` without rebuilding, skipping any GitHub Release asset whose SHA-256 already matches.

[Scripts/test-update.sh](../Scripts/test-update.sh) uses debug builds, a local feed with 302 redirects (matching GitHub Releases and the legacy `amr.sh` redirect) and a temporary key. It tests installation on quit and restart, feed URL migration, and rejection of tampered downloads and unsigned feeds. It runs with both development and distribution signing.

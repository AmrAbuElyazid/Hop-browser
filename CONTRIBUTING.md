# Contributing to Hop

Thanks for helping. Hop is a small browser with firm ideas about how it should
feel, so for anything bigger than a bug fix, open an issue (or a discussion)
first and agree on the approach before writing code. [PLAN.md](PLAN.md) is the
roadmap and the record of what's been decided; check it before proposing
something.

## What you need

- A Mac with Apple silicon. The build trims Sparkle to arm64, so an Intel Mac
  can't run it.
- macOS 26 and Xcode 26.4 or later (Hop calls macOS 26.4 APIs). CI builds
  with Xcode 26.4.1.

Nothing else to install: Sparkle, the one dependency, comes through Swift
Package Manager.

## Build and run

```
Scripts/build.sh run      # build build/Hop.app (debug), quit any running copy, open the new one
```

A debug build is a separate app to macOS ("Hop Debug", `sh.amr.hop.debug`),
with its own WebKit data (cookies, sign-ins, caches), and it never updates
itself.

**Your tabs are shared, though.** Opened plainly, a debug build reads and
writes the same `~/Library/Application Support/Hop` as your everyday Hop:
spaces, tabs, folders, history. If you browse with Hop, quit it first, or give
the debug build a folder of its own (quit Hop Debug first, or `open` only
brings the running one forward):

```
Scripts/build.sh
open --env HOP_DATA_DIR="$HOME/Library/Application Support/Hop Dev" build/Hop.app
```

A run with `HOP_DATA_DIR` counts as a test run: its windows stay on the Mac's
built-in display, and update checks are off.

### Signing

`build.sh` signs with an Apple Development certificate (a stable signature
keeps the Keychain from asking again after every build), preferring the one
for Hop's team. If you aren't on that team:

- **With your own Apple Development certificate** (any Apple ID can make one:
  Xcode › Settings › Accounts › Manage Certificates › + › Apple Development):
  if it's the only one in your Keychain, the build uses it. With more than one,
  name it:
  `HOP_SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" Scripts/build.sh run`.
  `security find-identity -v -p codesigning` lists them.
- **Without one**: `HOP_SIGN_IDENTITY=- Scripts/build.sh run` signs ad hoc.
  Hop runs as usual, but every build is a new app to the Keychain, so it asks
  again for saved passwords.

Passkeys need an entitlement from Apple and a provisioning profile; without
one (the usual case) they're off and pages get WebKit's own WebAuthn, which is
fine for working on anything else.

`Scripts/build.sh release` is an optimized build anyone can make. `install`,
`dist` and `Scripts/release.sh` sign and publish Hop as releases are signed,
with the Developer ID certificate, Apple's notary credentials and the update
key, so leave them, `VERSION`, `Releases/` and `CHANGELOG.md` to the
maintainer.
See [Releasing Hop](Docs/Releasing.md).

## Finding your way around

See [How Hop is built](Docs/Architecture.md) for the window model and tab lifecycle.
Open [Resources/AppIcon.icon](Resources/AppIcon.icon/) in Icon Composer to edit
the app icon. The build compiles it with `actool`.

| | |
|---|---|
| `Sources/Hop/App` | Launch, menus and commands, shortcuts, updates, default browser; the debug-only test driver |
| `Sources/Hop/Model` | The browser's state: spaces, tabs, pinned folders, favorites, splits, history, passwords, imports, saving to disk (`Store`) |
| `Sources/Hop/UI` | The sidebar, command bar, cards, settings, library and the rest of the views |
| `Sources/Hop/Web` | Everything around WebKit: pages, tab sleep and restore, the blocker, Reader, PDFs, floating video, translation, passkeys |
| `Sources/Hop/Agent` | Hop Agent's live side: its server in the app and the consent interface |
| `Sources/HopJSON` | Indexing, folding and searching JSON documents |
| `Sources/HopAgent` | Hop Agent's library: protocol, socket, security policy, MCP server, headless sessions |
| `Sources/HopCLI` | The `hop` command, bundled as `Hop.app/Contents/Helpers/hop` |
| `Tests/HopTests`, `Tests/HopAgentTests` | Unit tests (`swift test`) |
| `Tests/UI` | Scripts that drive the real interface (`Scripts/drive.sh`, or `Scripts/drive-vm.sh` in a virtual machine) |
| `Tests/Fixtures` | Pages, PDFs, state and history the UI scripts start from, and made-up Arc and Dia data for imports |
| `Releases` | Release notes, one file per version |

## Ground rules

The [ground rules in PLAN.md](PLAN.md#ground-rules) hold for every change;
read them before touching page scripts, networking, or anything that talks to
the outside. The ones that come up most:

- Our scripts in pages run in an isolated content world. Nothing of ours is
  ever exposed to the page's own world.
- Native fetches stream with a size cap; never buffer a whole response first.
- Nothing controls Hop without the person's say-so: no network port, and
  agents reach Hop's windows only through a session approved in Hop. Private
  windows, passwords and passkeys stay out of their reach.
- List every service Hop contacts in [What Hop connects to](README.md#privacy).
  No telemetry.

And no new dependencies without agreeing on it first.

Found a security problem? Don't open an issue or a pull request for it;
see [SECURITY.md](SECURITY.md).

## Tests

```
swift test
```

runs the unit tests and builds Hop and its command-line tool in debug mode.
Run it before opening a pull request that changes Swift code or fixtures. The suites
share process-wide state and run one at a time, so a new suite in
`Tests/HopTests` goes inside `AllTests`.

```swift
extension AllTests {
    @MainActor @Suite struct ThingTests {
        @Test func thingHolds() { … }
    }
}
```

Suites in `Tests/HopAgentTests` stand on their own.

CI waits until a pull request is ready for review. A new push cancels the
previous run for that pull request, and a separate Linux workflow checks the
PR title on open and edit without re-triggering macOS builds. A Linux job
compares the proposed merge with its first parent, so the check covers the
whole pull request even if `main` has moved since it opened.

- If you change only the guides, `AGENTS.md`, changelog, screenshots, issue
  and PR templates or `.hop` UI scripts, CI skips the Mac. Run changed UI
  scripts locally.
- Scripts and workflows CI never runs on a Mac skip it too: releasing,
  `drive.sh`, `drive-vm.sh`, `snapshot.sh`, `test-update.sh`, the JSON
  benchmark and the Linux-only CI helpers. Every run checks that shell
  scripts parse and pass `shellcheck`, validates `Resources/Info.plist` and
  `.hop` UI script syntax, and runs all CI and release helper Python tests on
  Linux. Try a changed script locally.
- Release metadata alone stays on Linux too. CI checks that `VERSION`
  increases and has matching, nonempty notes in `Releases/`.
- Changes to Swift sources, unit tests or fixtures run `swift test --disable-xctest`
  (automatically filtered on pull requests targeting `main` when only one
  isolated test target declared in `Package.swift` — such as `HopAgentTests` —
  changed), backed by incremental SwiftPM and `.build` caching.
- Packaging inputs (including `Scripts/build.sh`), CI changes and
  unrecognized paths run the tests and package both debug and optimized
  apps. You can request the same checks from **Actions › CI › Run
  workflow**. CI signs ad hoc and never publishes.

On `main`, CI reuses successful PR tests and optimized builds when the entire
Git tree matches. If it can't verify that, it runs them again. Both `Test and
build` and `Optimized build on main` coalesce queued runs on `main` so rapid
merges don't saturate macOS runners.

The run summary shows which checks ran, the SwiftPM download cache result
and the time spent resolving packages, testing and packaging. To test the
selection rules locally, run `python3 -B -m unittest discover -s .github/ci`.

The UI tests drive the app on your Mac.

```
Scripts/build.sh && Scripts/drive.sh Tests/UI/*.hop
Scripts/build.sh && Scripts/drive.sh Tests/UI/folders.hop    # just one
```

Each script presses real keys and clicks and drags in Hop's window, then
checks what happened, on a throwaway copy of `Tests/Fixtures`; your data is
never touched. They need an unlocked screen and bring Hop forward for a few
seconds each, so run the ones covering what you changed, and all of them
before a pull request that changes the interface broadly. A change in
interface behaviour comes with a script, new or extended; `Scripts/drive.sh`
with no arguments lists what a script can do.

To keep using your Mac meanwhile, play them in a macOS virtual machine that
has no window. It needs [Tart](https://tart.run/quick-start/) and about 50 GB
of disk:

```
Scripts/drive-vm.sh --setup                      # once: a 34 GB download
Scripts/build.sh && Scripts/drive-vm.sh Tests/UI/*.hop
```

It takes the same scripts and prints the same results. Two are played at a
time, and every checkout on the Mac shares the same two runners. They start
when needed, which takes about a minute, shut down after half an hour without a
run, and use up to 16 GB of memory while they're up. Output and what failed
scripts leave behind is in `build/vm-logs`; pictures a script takes come back
to the path it names. The macOS there can be newer or older than yours, so a
script that fails in only one place may have found a difference between them.
A few scripts open real sites such as example.com, and fail if the virtual
machine can't reach the internet.

When it applies:

- `HOP_REAL_DATA=1 swift test` also reads this Mac's Arc and Dia data, for
  changes to moving over.
- `Scripts/test-update.sh` for changes to updates (`Updates.swift`, Sparkle,
  how `build.sh` signs).

## Code style

There's no formatter or linter: match the code around you.

- Swift 6.2 in language mode 5, with the main actor as the default isolation
  (see `Package.swift`); the interface and WebKit are main-thread by nature.
- Four spaces to indent Swift, two for shell scripts (`.editorconfig`).
- Comments say why, in plain sentences, the way the existing ones do.
- Test-only code (the driver, snapshots) stays inside `#if DEBUG`, so release
  builds don't contain it.
- Words people see (menus, settings, notices) are short and plain, like the
  rest of Hop.
- Settings' search is opt-out: a new setting gets a case in `SettingsItem` (its
  name and other words for it) and `.settingsItem(…)` on its row. A test fails
  until it does, or until you list it there as left out on purpose.

## Docs

Keep the docs in the same pull request as the change.

- Cover user-facing changes in the [user guide](Docs/Guide.md) or [Hop Agent guide](Docs/HopAgent.md).
- Update [keyboard shortcuts](Docs/Guide.md#keyboard-shortcuts) and [data locations](Docs/Guide.md#where-your-data-is-stored) when they change.
- List every new network destination in [What Hop connects to](README.md#privacy).

If the work is on PLAN.md, tick it off or add it there.

## Commits and pull requests

Pull requests are **squash-merged** onto `main` using the PR title, so `main`'s
history reads like a clean changelog. Both commit subjects and PR titles use
Conventional Commits:

```
<type>(<optional scope>): <imperative summary>
```

| Type | Use for | Example |
| --- | --- | --- |
| `feat` | User-visible features or capabilities | `feat(library): search Library with Cmd+F` |
| `fix` | Bug fixes | `fix(find): refocus find field when already open` |
| `perf` | Performance improvements | `perf(sidebar): cache drag drop targets` |
| `refactor` | Code restructuring with no behavior change | `refactor(browser): split tab wake helpers` |
| `docs` | Guides, README, comments, contributor docs | `docs: document commit and PR conventions` |
| `test` | Adding, fixing or hardening tests | `test(agent): verify socket start race on real threads` |
| `ci` | GitHub Actions workflows and `.github/ci/` | `ci: run Mac-unused script checks on Linux only` |
| `build` | Packaging, `Package.swift`, `Scripts/build.sh` | `build: remove unsigned app bundle when signing fails` |
| `chore` | Repo maintenance, templates, tooling | `chore: update issue templates` |
| `revert` | Reverting an earlier change | `revert(find): restore previous focus timing` |
| `release` | Release PRs (`VERSION`, `Releases/`, `CHANGELOG.md`) | `release: 0.7.4` |

- **Summary style:** imperative mood ("add", "fix", "remove" — not "added" or
  "fixes"), starting lowercase after `: ` (proper nouns and acronyms inside the
  summary, like `Library` or `Cmd+F`, keep their capitals), 72 characters or
  fewer, no trailing period. GitHub's `Revert "…"` titles are also acceptable
  when reverting a PR. Use a short lowercase scope (`sidebar`, `find`, `split`,
  `pdf`, `json`, `agent`, `cli`, `updates`, `import`, `passkeys`, `settings`,
  `window`, `shortcuts`, `media`, `reader`, `blocker`, `translate`, `cookies`,
  `history`, `passwords`, `ui`) when the change belongs to one area; omit it
  when repo-wide. Explain *why* in the commit body when the diff alone isn't
  enough.
- **Security fixes:** follow [SECURITY.md](SECURITY.md) first; once a fix is
  ready for a public PR, add the `security` label so release notes place it
  under **Security**.
- **Branch names:** `<type>/<short-kebab-slug>` branched off `main`, e.g.
  `feat/library-find`, `fix/find-refocus`, `test/harden-page-loader`,
  `ci/optimize-pipeline`, `docs/commit-guidelines`, `release/0.7.4`.
- **Scope and rebasing:** one topic per pull request (small ones get reviewed
  sooner). Rebase onto `main` rather than merging `main` into your branch.
- **Screenshots:** for interface changes, attach a screenshot or a short
  recording. `Scripts/snapshot.sh /tmp/shot.png` saves a picture of the debug
  build's window on throwaway data.
- **Release metadata:** leave `VERSION`, `Releases/` and `CHANGELOG.md` alone
  outside `release: <version>` PRs. Fill in `## Release note` in the PR
  template instead (`None` for internal, CI, test or docs-only changes; one
  plain sentence someone using Hop would understand for user-facing changes).
  `Scripts/release_notes.py` uses PR titles, labels and release notes to draft
  the changelog automatically.
- **Template and license:** fill in the pull request template. Your
  contribution is released under Hop's [MIT License](LICENSE), like the rest of
  the code. Only send code you wrote or have the right to share.

## Reporting bugs

Use the issue templates. A useful bug report has Hop's version (Settings ›
General, or Hop › About Hop), the macOS version, steps to make it happen, and
the page's address if it's about one site. Questions, and ideas that aren't
ready to be an issue, go in Discussions.

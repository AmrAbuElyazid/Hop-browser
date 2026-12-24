# Agent Guidelines for Hop

Read [CONTRIBUTING.md](CONTRIBUTING.md), [PLAN.md](PLAN.md#ground-rules), and
[Docs/Architecture.md](Docs/Architecture.md) before making non-trivial changes.

## Ground rules (PLAN.md is authoritative; never relaxed)

- **Isolated content worlds:** Every Hop page script and message handler runs in
  an isolated content world (`.defaultClient` or an agent-specific world). Never
  expose `window.webkit` or Hop objects to the page's own world.
- **Size-capped streaming fetches:** Native network fetches must stream with an
  explicit byte cap; never buffer an unbounded response first.
- **User consent & isolation:** Hop opens no network port. Links that open other
  apps ask first. The Hop Agent socket does not exist until Settings › Agents
  allows it; when enabled, it uses local Unix sockets in `0700` directories and
  reaches live Hop windows only through an approved session. Private windows,
  saved passwords, and passkeys stay out of agent reach.
- **Privacy & dependencies:** No telemetry. List every new network destination
  in [README.md](README.md#privacy). Never add external SwiftPM dependencies
  without maintainer agreement.
- **Debug-only test hooks:** Keep UI driver, snapshot, and test-only hooks
  inside `#if DEBUG`.

## Branches, commits, and pull requests

- **Branches:** `<type>/<short-kebab-slug>` branched from `main` (for example
  `fix/find-refocus`, `feat/library-find`, `test/harden-socket-race`,
  `ci/cache-builds`, `docs/guide-shortcuts`, `release/0.7.4`).
- **Commit subjects & PR titles:** Conventional Commits (PRs are squash-merged
  onto `main` using the PR title):
  ```
  <type>(<optional scope>): <imperative summary>
  ```
  Allowed types: `feat`, `fix`, `perf`, `refactor`, `docs`, `test`, `ci`,
  `build`, `chore`, `revert`, `release` (or GitHub's `Revert "<title>"`). Start
  the summary lowercase after `: ` (proper nouns and acronyms inside the
  summary keep their capitals), keep the full title ≤ 72 chars, and omit any
  trailing period.
- **PR body:** Fill in `.github/pull_request_template.md`, including
  `## Release note` (`None` for internal/CI/test/docs changes, or one plain
  user-facing sentence).
- **Release files:** Never modify `VERSION`, `Releases/`, or `CHANGELOG.md`
  outside a `release: <version>` PR.
- **Docs & settings:** Update `Docs/Guide.md` or `Docs/HopAgent.md` in the same
  PR for user-facing changes. Any new setting in `AppSettings` must have a
  `SettingsItem` case (or explicit exclusion) so `SettingsSearchTests` passes.

## Testing & verification

Run the checks matching what you changed before opening or updating a PR:

- **Swift sources, unit tests, or fixtures:** `swift test`
- **CI selection helpers:** `python3 -B -m unittest discover -s .github/ci`
- **Release helpers:** `python3 -B -m unittest discover -s Scripts`
- **Shell scripts:** `bash -n <script>` (or `sh -n <script>` for `sh` scripts)
- **UI behavior changes:** `Scripts/build.sh && Scripts/drive-vm.sh Tests/UI/<script>.hop`
  (plays them in a virtual machine with no window; never touch real Hop data —
  both scripts use throwaway copies). `Scripts/drive.sh` takes over the screen
  and keyboard of the Mac it runs on: use it only when the user asks for it.
  Without the virtual machine, ask before setting it up
  (`Scripts/drive-vm.sh --setup`, a 34 GB download).
- **Updater or signing changes:** `Scripts/test-update.sh`

### Writing reliable tests

- Suites in `Tests/HopTests` share process-wide state and go inside `AllTests`
  so they run serially (`CONTRIBUTING.md`). Suites in `Tests/HopAgentTests`
  stand on their own and run in parallel.
- Never hit the public internet or live DNS in unit tests; use `about:blank`,
  inline HTML, or a loopback `127.0.0.1:0` server.
- Never write to the user's real `~/Library/Application Support/Hop`, real
  caches, or `$HOME`; clean up temp files and `Browser`/`WKWebView` instances
  in `defer`.
- Avoid fixed sleeps; poll with explicit deadlines or use deterministic queues
  and barriers.

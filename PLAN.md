# Ark: plan

A small, fast WebKit browser for macOS 26, organized the way Arc was: a sidebar, spaces, pinned tabs in nested folders, and unpinned tabs that archive themselves.

## Ground rules (lessons from auditing Search)

- **Our page scripts run in an isolated content world.** Nothing of ours is ever exposed to the page's own world. Sites read `window.webkit` as "embedded web view" and Google then blocks sign-in.
- **Native fetches stream with a size cap.** Never buffer a whole response and only then check its size.
- **No remote-control socket.** If we ever need automation for tests, it runs only in a separate test profile, and the restriction is enforced in code, not in instructions.
- **Links that open other apps (`zoommtg:`, `vscode:`, …) ask first.**
- **Every network destination the app itself contacts is listed in the README.**
- **No telemetry.**

## Phases

### Phase 1: core (in progress)
- [x] Window: Liquid Glass sidebar, tinted per space, page on a rounded card
- [x] Tabs that load only when opened, sleep when idle, and restore with their back/forward history
- [x] Spaces, each using a profile (its own cookies, sign-ins and history)
- [x] Pinned tabs in nested folders; drag to reorder, nest or pin
- [x] Unpinned tabs archive after 12 h (adjustable); archived tabs are searchable
- [x] Command bar (⌘T new tab, ⌘L current tab): addresses, search, open tabs, history, archive
- [x] Find in page, downloads, JavaScript dialogs, file uploads, popups as tabs
- [x] Settings: search engine, archive and sleep timing, profiles

### Phase 2: privacy
- Ad and tracker blocking, compiled once and run inside WebKit (adapt Search's `Shield.swift`, MIT)
- Per-site switches (blocker off, zoom)
- Camera, microphone and location prompts, remembered per site

### Phase 3: passwords
- Keychain password storage and an autofill offer under sign-in fields (adapt `Vault.swift`)
- Passkeys (needs Apple's `web-browser.public-key-credential` entitlement, applied for under team WK36M23SMM)
- Import passwords, bookmarks and pinned tabs from Dia and Arc (adapt `Import.swift`, `ImportArc.swift`)

### Phase 4: power features
- Split view
- Peek: preview a link without leaving the page
- Reader mode
- Floating video (picture in picture)
- Swipe between spaces; resizable sidebar

### Later
- Signed, notarized releases with an auto-updater (adapt `Updater.swift`)
- WebKit extensions (`WKWebExtension`), only if a needed extension can't be built in

## Code adapted from Search

github.com/driceroland/Search is MIT-licensed. Any file adapted from it keeps a header naming it, and its license is copied into `THIRD_PARTY_NOTICES.md` once the first file lands.

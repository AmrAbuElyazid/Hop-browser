# Hop: plan

A small, fast WebKit browser for macOS 27, organized the way Arc was: a sidebar, spaces, pinned tabs in nested folders, and unpinned tabs that archive themselves.

Named Hop on 2026-11-18 (bundle id `sh.amr.hop`, from the amr.sh domain); renamed throughout from its early working name (Ark) on 2026-11-23.

## Ground rules

- **Our page scripts run in an isolated content world.** Nothing of ours is ever exposed to the page's own world. Sites read `window.webkit` as "embedded web view" and Google then blocks sign-in.
- **Native fetches stream with a size cap.** Never buffer a whole response and only then check its size.
- **Nothing controls Hop without the person's say-so.** Hop opens no network port. Hop Agent's socket is a Unix socket in a private directory that only the same user can connect to, and there is none until **Settings › Agents** allows it. Agents reach Hop's own windows only through a session the person approves in Hop. Private windows, saved passwords and passkeys are never in reach. The UI test driver exists only in debug builds. All of this is enforced in code, not in instructions.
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
- [x] Sidebar drag rebuilt: rows step aside, folders open when held over, sideways picks depth, edge auto-scroll
- [x] Command bar: keys typed right after ⌘T are kept, addresses complete inline, live search suggestions
- [x] Hidden sidebar slides out from the window's left edge
- [x] UI test driver (`Scripts/drive.sh Tests/UI/*.hop`): real input into the window, no permissions needed
- [x] Middle-click closes a tab; double-clicking the top of the window zooms it (follows System Settings)
- [x] Web Inspector: Inspect Element in the page menu, Develop menu (⌥⌘I, ⌥⌘J, ⌥⌘C, ⌥⌘R)

### Phase 2: privacy
- [x] Ad and tracker blocking, compiled once and run inside WebKit; YouTube ads that play anyway go by muted at 16×. Page-world `JSON.parse` patching for YouTube isn't used: it would break the isolated-world rule.
- [x] Site panel from the lock in the address pill: blocker off for a site, remembered zoom, camera and microphone, clear site data
- [x] Camera and microphone prompts, remembered per site; a tab shows when it's using them
- [x] Browser shortcuts (⌘T, ⌘L, ⌘W, ⌘1–9…) answered before the page, as in Chrome
- [x] Location prompts, remembered per site, with WebKit's geolocation provider; macOS's own question comes only after a site is allowed
- Fuller filter lists (EasyList-style), if the built-in list proves too short
- [x] Private windows (⇧⌘N), as in Arc's incognito:
  - its own window, visibly marked, with a non-persistent `WKWebsiteDataStore` shared by its tabs, so its cookies and site data exist only in memory and are gone when it closes
  - nothing written: no history, no session in `state.json`, no favicon cache, no command-bar memory; downloads still save, as in Safari
  - suggestions and inline completion off by default there; the blocker always on
  - needs Hop to support more than one window first (the window and its tabs become a unit the Browser holds several of)

### Phase 3: passwords
- [x] Passwords in the login Keychain: a bar offers to save on sign-in and to fill when a sign-in field is focused (filling only on a click, into the frame that asked, on https or localhost); Settings › Passwords lists them, showing or copying behind Touch ID
- Apple Passwords (iCloud Keychain) through Apple's helper — blocked on the same `com.apple.developer.web-browser.public-key-credential` entitlement as Passkeys (macOS enforces a parent launch constraint on `PasswordManagerBrowserExtensionHelper.app` and SIGKILLs it without the entitlement)
- Passkeys: built, waiting on Apple's `web-browser.public-key-credential` entitlement (being requested under team WK36M23SMM). Hop replaces navigator.credentials in pages, relays requests through its own script world (pages never see a handler) and runs them through AuthenticationServices with the frame's real origin. The page side is tested in a web view; the sheet itself can only be tried once a profile with the entitlement is in ~/Library/Developer/Hop/
- [x] Import from Arc (spaces, pinned tabs, folders, favorites, history) and Dia (bookmarks bar, history)
- [x] Import passwords from Arc and Dia (macOS asks before handing over their key; ones already in Hop are kept)

### Phase 4: power features
- [x] Split view: two tabs side by side, draggable divider, click a pane to focus it
- [x] Peek: ⇧-click, or a pinned tab's link to another site, opens a card over the page; "Open in Tab" keeps it
- [x] Reader (⇧⌘R): the article in a view of its own with JavaScript off
- [x] Floating video: ⇧⌘P, and automatically when leaving a tab whose video plays
- [x] Swipe between spaces (two fingers across the sidebar)
- [x] Resizable sidebar (220–420 pt, remembered)

### Overnight, 2026-11-17 → 18 (Arc and Dia parity)
Each item is its own commit. The screen locked overnight, so the UI scripts (Tests/UI) are written for each feature but run in the morning; logic is checked headlessly (`swift test`) as it goes. The user's Dia and Arc data serve as read-only test material, copied to /tmp, never into the repo.
- [x] Favorites row: icons above the pinned tabs, shared by the spaces of a profile (Arc's and Dia's favorites land here)
- [x] Migrators the user runs: Dia (bookmarks bar = its sidebar: Favorites folder, one folder per space; history; auto-archive) and Arc (spaces, pins, favorites, space icons, history); checked against a copy of the real data
- [x] Little Hop: links from other apps open in a small window, with a button to move them into the main window
- [x] ⌃Tab switches to the most recent tab (hold ⌃ to go further back); the command bar runs commands too
- [x] Library: browse archived tabs and history
- [x] Real-size check: launch, drag, search and memory with a real-sized migrated session
- [x] Review follow-ups (below) and location prompts
- [x] Sol review loop over the night's work (3 rounds, plus a 4th on high-risk fixes), install, morning report

### After moving over, 2026-11-18 (the user's first day on Hop)
- [x] Favorites are each space's own, as in Dia (they were shared by a profile's spaces, which made them follow you around; N14 and N24 go with it)
- [x] Closing a tab goes back to the tab it was opened from, else to the next one down (the one above if it was last), as in Safari; nothing you haven't opened is ever loaded for you (closing used to load the next bookmark down)
- [x] Sign-ins: Dia's and Arc's cookies come over into the matching profile (same Keychain key as passwords, asked once); 2,795 of the user's Dia cookies qualify (partitioned and expired ones are left); moving over again keeps the ones Hop has
- [x] Site icons for what comes over: from the browser's own icon cache (Chromium's Favicons file), then from what a site's home page names (notion.so's icon isn't at /favicon.ico)
- [x] Dia's pinned tabs (the rest of its icon grid) come over as each space's favorites. Dia keeps them in an encrypted database, so Hop asks Dia over AppleScript (opening it hidden if needed); checked against the real Dia: 12 icons for MySpace, in order

- [x] Sol review loop over the day's work (5 rounds: 20 findings, 19 fixed, 1 declined: unspecified SameSite stays WebKit's default rather than Lax)

### Everyday browser behavior, 2026-11-18 (the user's second batch)
- [x] Links as in other browsers: the middle button and ⌘ open a tab behind the page, ⇧ with either a tab in front, ⌥ downloads. The middle button did nothing: WebKit gives buttons as a mask (middle = 4), not AppKit's numbers
- [x] The right-click menu says "Open Link in New Tab" for WebKit's "New Window" (a tab, behind the page), and adds "Open Link in New Window" (a Little Hop window; from a private window, another private window) and "Open Link in Private Window". Images, videos and frames say "New Tab" too
- [x] "Download Linked File" and "Download Image" start downloads (WebKit hands them over through a delegate method Hop didn't answer, so they never began)
- [x] A download shows a card in the window's corner: progress, then done (click to open, or show in Finder) or failed; the Dock's Downloads stack bounces. UI test runs download into their own folder
- [x] The Downloads list can cancel a download, try a failed one again (from the start: the part that arrived is deleted, so WebKit's resume data has nothing to go on) and open a finished one; quitting in the middle of one asks. A replaced file goes to the Trash only once the new one is complete, and files Hop writes itself are written off the main thread
- [x] ⌫ outside a text field no longer goes back (WebKit's default); the mouse's side buttons go back and forward
- [x] ⌘W closes an empty private window, and closes Settings rather than a tab behind it
- [x] Tabs open at the bottom of Today, not the top, so the ones above keep their places and ⌘1–⌘8 keep their tabs: New Tab, links, popups, a kept peek or Little Hop, and closed or archived tabs brought back. The sidebar scrolls to the new row. A split with a favorite goes first instead, which keeps the same numbers. A duplicate of a tab in Today still goes right below it; one of a pinned tab goes to the bottom
- [x] Pages under a peek ignore the pointer, so nothing hovers or changes the cursor through the dimming

### Page menu (roadmap, from Arc and Dia)
WebKit's own page menu already has Back, Forward, Reload and Inspect Element. Still to add, with the shortcuts other browsers use:
- [x] Save Page As… (⇧⌘S, since ⌘S is the sidebar): a web archive, the page's source as it arrived (the same fetch as View Page Source), or a PDF in pages (Print's layout)
- [x] Print… (⌘P, and the page's own Print button): `printOperation(with:)` on the page's view; UI scripts print to a PDF, since the print sheet looks for printers and macOS asks about that first
- [x] Cast… (AirPlay): opens WebKit's native AirPlay playback target picker for the page's best castable `<video>` (preferring playing, then largest visible, skipping `x-webkit-airplay="deny"`, `disableRemotePlayback`, and MediaStream); falls back to a Screen Mirroring sheet pointing to Control Center with an Open Displays Settings button. Available from the page right-click menu, View menu, and command bar
- [x] Translate to English: macOS's Translation framework on the page's text, as Safari does (WebKit's own "Translate" item covers a selection only). Groups text nodes into whole-sentence blocks across inline links and styling using macOS's attributed-string translation (`HopSegmentAttribute` + `skipsTranslation` for inline code/`translate="no"`), with automatic per-piece fallback on word reordering or dropped spans. A client-world `MutationObserver` + `.defaultClient` `hopTranslate` handler translates dynamically inserted/updated text with an independent installed `TranslationSession`, 3-in-10s per-node loop guards, 200 blocks/min per-tab budget, hidden-tab deferral, and bfcache self-healing restore
- [x] View Page Source (⌥⌘U): the original response, fetched again by the page (from WebKit's cache when it has it), highlighted, on a card over the page like Reader rather than a tab (a tab would have to save, sleep and restore a page that exists only in memory)
- [x] More windows of the main kind (⌘N), as in Arc, each with its own tabs over the same spaces. Each window has a Browser of its own over a shared Library (profiles, settings, sites, archive, history, site data, downloads); spaces' shared parts (name, look, profile, favorites, pinned) pass between windows' copies, coalesced; each window keeps its own copy of a pinned page. Other windows are saved in state.json and reopened by the first at launch; closing one archives its unpinned tabs. "Open Link in New Window" now opens one

### Follow-ups from review (minor)
- [x] Reader opened in a Little Hop window can show over the main window when that comes forward (N23): Reader and Source now show only in their page's window
- [x] Sidebar controls (back/forward, site settings) read the selected tab while their actions go to an open Peek; use one target for both
- [x] ⇧⌘P in Peek floats the tab underneath's video instead of the peek's
- [x] A failed Keychain save closes the offer silently; keep it open with an error

### Releases and updates, 2026-11-20
- [x] Signed, notarized download (`Scripts/build.sh dist`) and a page for it at amr.sh/hop
- [x] Updates with Sparkle 2: hourly checks, a signed feed, installed when Hop quits (Settings › General, Hop › Check for Updates…)
- [x] Versions: VERSION plus a UTC build number; `Scripts/release.sh` cuts, notarizes, signs and publishes a release
- [x] `Scripts/test-update.sh`: an update end to end, and refusing a tampered download or an unsigned feed

### Bugs and polish, reported 2026-11-21 (the user's)
- [x] Split view: ⌘W on one half left the other half blank. When a split ended, SwiftUI updated the old pane once more on its way out, after the single page view had taken the page; the old pane took it back and left with it. A WebHost leaving the window now hands its page to the host that wants it (this covers a peek kept and Little Hop too). Closing, archiving or removing the half in front shows the other half, even one never clicked into; a tab split in counts as used. A half that's asleep wakes with its pair
- [x] Move tabs, folders, favorites and splits between spaces: batched multi-window space sync (`receive(spaceIDs:from:)` preserves live tabs across same-profile moves and sleeps cross-profile moves cleanly), `Browser.moveToSpace(_:to:follow:)` preserving kind/nesting/split records, context menus (`MoveToSpaceMenu` with non-template colored space dots on tabs, splits, folders, favorites), `Tabs › Move to Space`, Command Bar fuzzy `"move to <space>"`, and drag-and-drop onto bottom-bar `SpaceDot`s with floating glass pill and edge auto-scroll suppression
- [x] Split view polish, as in Arc: up to 3 panes side by side on an N-pane foundation, multiple independent splits per space (per window) with backward-compatible persistence; borderless rounded pane cards with 8pt gaps, a subtle top-edge grabber capsule that morphs into a Liquid Glass pill menu and drags to swap/reorder or separate into the sidebar, and magnetic dividers (½, ⅓, ⅔, equal) with double-click to equalize; unified sidebar `SplitRow` (mixed Pinned+Today hosted at the visible Pinned slot, compact 3-pane segments, per-segment hover close, Favorite tile badge) and live drag-to-split from Today, Pinned, Favorites, or peeking sidebar; `⌥`-click on web links, right-click › Open Link in Split View, Peek › Split, Command Bar `.split` mode (`⌃⇧=` and `⌥↩` in `⌘T`), Arc shortcuts (`⌃⇧=`, `⌃⇧-`, `⌃⇧\`, `⌃⇧[`/`]`, `⌃⇧1–3`), collapsed `⌃Tab`/`⌘1–9`/`⇧⌘[`/`]`, `⌘W` keeping all-pinned splits paired, `⇧⌘T` snapping closed panes back into their split, and split-aware sleep/archive housekeeping
- [x] PDFs, in WebKit's own viewer (Safari's). Nothing in Hop hid its bar: WebKit shows it for 3 seconds as a PDF comes up, then only when the pointer nears the bottom middle, as in Safari (a window entirely covered drops it, which made it look missing in tests run behind other apps). Now:
  - The bar comes up whenever the pointer moves over the PDF, and fades 3 seconds after it stops. WebKit hears the pointer through a tracking area owned by another object (not the view's mouseMoved), and hides the bar on any move away from it; Hop's own tracking area shows it after WebKit's has had the move, whatever order AppKit uses
  - Its download button works: WebKit hands the file to the UI delegate (`_webView:saveDataToFile:…`), which Hop didn't answer; it goes into Downloads like any download, marked as from the web (without the address from a private window; not at all in test runs)
  - A PDF tab is named for its file ("report.pdf", from the response, as WebKit names it when saving), not the site
  - ⌘+/⌘−/⌘0 zoom the PDF about the middle of the view (WebKit's own zoom for it) and aren't the site's zoom; a site's zoom isn't put on its PDFs; the site panel's zoom row hides on a PDF. History gets the PDF's name
  - Save As writes the PDF (`_getMainResourceData`: the file that arrived, with anything typed into its form), named for it, once all of it has arrived; View Page Source and Translate are off for PDFs. ⌘F and Print already worked. Names are kept by address, for a PDF brought back from history without a new response
  - Blurry zoom didn't reproduce: ⌘+, the bar's zoom and where a pinch ends all redraw sharp, in captures of the window as the screen shows it (Scripts/drive.sh `screenshot`, ScreenCaptureKit on Hop's own window, no permission needed). Ask what was zoomed if it comes back: a PDF inside a web page (a frame) zooms with the page, not by itself
  - Tests/UI/pdf.hop runs behind other apps: `raise` floats Hop's window on top without taking the keys
- [x] PDFs, Hop's own native viewer (PDFKit): mounts `PDFViewerContainer` inside `PageView` from WebKit's main-resource bytes (zero re-fetch, preserves auth/cookies/POST/private store/back-forward history), with a persistent 38pt toolbar (page X of N with editable jump field, zoom menu, fit width, rotate, download, Open in Preview, print, responsive overflow menu) and collapsible 176pt Thumbnails & Table of Contents sidebar; routes ⌘F/⌘G/⇧⌘G, ⌘+/⌘−/⌘0, ⌘P, ⇧⌘S (preserving exact original bytes unless edited/rotated), modifier-aware links, back-swipe passthrough, and per-URL page/zoom memory; falls back silently to WebKit's viewer for locked, oversized (>150 MB), invalid, or Settings-disabled PDFs
- [x] ⌃Tab:
  - A tab opened from a link behind the page (middle button, ⌘-click, a popup opened behind) is next in line after the one you're on, so one ⌃Tab reaches it, and closing the current tab goes there. Imported tabs still don't count. With every other tab opened that way, ⌃Tab used to do nothing at all: likely the "sometimes doesn't work" report
  - Acts only when its window is the key window: in Little Hop, Settings or a sheet, ⌃Tab is theirs (it used to switch the main window's tab out of sight). The ⌃Tab list is dropped when its window loses key, as the ⌃ release never arrives
  - 0.2.1 broke ⌃Tab entirely (the user, 2026-11-23): a browser learned its window only on didBecomeKey, from NSApp.keyWindow, which is nil while Hop isn't active, and Sparkle reopens Hop behind the app in front. Each browser now takes its window from its view as soon as it's in one, and ⌃Tab finds the browser by the window taking the keys (Browser.windowed). Tests/UI/background.hop opens Hop behind (drive.sh: a first line "# background")
  - A PDF in front (same tab, its own tab or a peek) didn't stop ⌃Tab with the driver's keys (Tests/UI/switcher.hop); the report was likely a PDF opened behind the page. Real key presses can't be sent from here: if it happens again, note what was in front
- [x] Review leftovers: Settings says whether checking, downloading or installing went wrong (Sparkle's error codes are numbered by stage); "Checked … ago" ticks each minute; Scripts/test-update.sh checks Settings' line in every case and leaves a picture of the Updates section in build/; Hop-0.1.0.zip removed from the site (goes out with the next release's push)

### To do, reported 2026-12-03 (the user's; start when they say)
- [x] Media lifecycle, hardened for every tab: audio and video keep playing after their tabs close, worst in private windows, where closing every private window still leaves sound playing. Closing, sleeping or archiving a tab, and closing any window (private or not), must stop everything it played: peeks, Little Hop, split panes, PiP and pages kept for their inspector included. Cause: the page that had the keys stayed held after its tab let go, and nothing closed it; now pages give up the keys, are closed for good (PageLife), and strays are swept (Tests/UI/media.hop)
- [x] Picture in Picture: the window snaps as you drag it, so it's hard to place; resizing snaps back to its old size; sometimes it changes size by itself. That window was macOS's own (PIPAgent), which snaps by design. The user chose Hop's own window (Arc's way): FloatWindow, a borderless panel on every space (full screen ones too) that never takes the keys. The page moves into it at its tab's size and shows only its video, scaled (so protected films play as ever); moves freely, resizes from any edge or corner at the video's shape (wide edges), comes back where it was left, reshapes only when the video's shape changes (never for a stream changing sharpness). Hover buttons: close (pauses), back to tab, play/pause, sound; double-click goes back. The tab shows "Playing in Picture in Picture" with Bring Back. Pages' own PiP calls (requestPictureInPicture, webkitSetPresentationMode) come to it; macOS's is off. Players in frames (embeds) float by hand, or by themselves when the page plays sound. Tests/UI/video.hop, FloatGeometryTests, FloatingVideoTests. Netflix untested (no login in test runs): the user to check
- [x] Drag a tab out of the window to open a new window holding just that tab (a Today tab moves with its page; a favorite or pinned tab stays and the window opens its page)
- [x] Drag a tab onto the favorites (the icon grid, which the user calls bookmarks) to add it there; today only right-click › Add to Favorites does
- [x] ⌘T: what you type also offers favorites and pinned tabs, not only open tabs. They're tabs in Hop's model and the matcher already goes over every tab, so first find what misses: it matches a tab's current address, not its pinned one; only 4 tab matches show; a private window has none of them

### Whole-app review, overnight 2026-12-03 → 04 (Fable 5.2 and Gemini 4 Neon, three rounds)
- [x] Round 1 (72 findings), round 2 (34), round 3 (both approved): fixes in da46a14, 5083037, 6005289 and the scripts in 6714e15. Pages that fail show a card; dialogs from pages out of sight can't stop the app; leave-page question; HTTP sign-in; crash handling; saves off the main thread and only on change; unreadable files never overwritten; drafts keep tabs awake; Delete Space asks; imports read WAL logs; ⌃⇧- separates one pane; split.hop and window.hop pass whole
- Follow-ups (minor, deferred from review):
  - [x] Ask per site before a download starts with no click, and cap repeats (F3): a click or key on a page is good for one download from its site, and an address you had Hop open needs none; the rest ask on a card, in the name of the frame WebKit says started them (`DownloadGate`)
  - [x] Closing a tab doesn't ask "Leave this page?" (it uses `_close`; `_tryClose` would) (F11); ⌘W can't close a tab whose page has a sheet up (F2)
  - [ ] A lock file so a debug build opened on the real data and the daily Hop can't both save (F6)
  - [ ] Unit tests still load real sites (example.com, github.com…) (F7)
  - [ ] Move Over's reads, Keychain saves and Dia's AppleScript still on the main thread (F16, G38); cookie database copied per query (G36)
  - [x] View Source tokenizing on the main thread (F28): over a second for 8 MB
  - [ ] PDF thumbnails on the main thread (F28)
  - [x] Sidebar rows lack VoiceOver button traits (F30); folders, split tabs, the Library, the command bar's results and a PDF's sidebar too
  - [x] A popup opened from a peek tears its opener down inside WebKit's callback (F31): it lost a sign-in window its way back; the peek becomes a tab when the window has one
  - [x] Little Hop has no translation consent sheet of its own (G27); a second Translate before the first starts strands the first (G60)
  - [ ] Passkey sheets aren't cancelled when their tab closes (G29; passkeys are off until Apple's entitlement)
  - [x] Drafts in iframes aren't noticed (G47); one pane of a background split can sleep while its partner has a draft (G46)
  - [x] Translate and Cast sheets can attach to the floating video window (G66, F49); a peek's password bar can stay after the peek closes (G68)
  - [x] History load/indexing moved off the main thread (G35); `WebHost.focus` retries after SwiftUI settles (F46)
  - [ ] Two PageView tests still use a default WKWebViewConfiguration (G69)

### Overnight upgrade, 2026-12-07 → 08 (Media, Tab State & Performance, Visuals & Motion — reviewed with Claude Opus 5.5)
- [x] **Phase A — Media, AirPods & Fullscreen:** protected HTML5 fullscreen videos from view rips, VisionKit click-blocking (`VKCImageAnalysisOverlayView`), and accidental auto-float; routed reserved shortcuts (`⌘T`, `⌘L`, `⌘W`, `⌘1–9`, `⌃1–9`, `⌘S`, splits) cleanly out of WebKit's fullscreen window; swallowed unused Escape in window fullscreen and unused keys on `WebHost`; added `FullScreenReturn`, `FullScreenTitle`, and `VideoKeys` (`Space`/`K`/`J`/`L`/`M`/`←`/`→` for inline videos without hijacking inputs); added `MediaCoordinator` (macOS sleep-assertion keep-awake, AirPods/headphone `MPRemoteCommandCenter` arbitration via `MediaKeysKeeper` with Settings toggle, background timer-pace unthrottling, `AutoplayPolicy`, per-tab mute button, and `SidebarAudioBar` mini-player with Play/Pause/Mute/Dismiss and 2 h paused-media sleep grace).
- [x] **Phase B — Tab State Management & P0/P1 Performance:** LRU warm-host pool (up to 6 recent awake tabs in current space), `whenInWindow` layout-first wake with `pendingWakeState` protection, disk-backed `KeptPicture` wake cover (in-memory only for private windows), one-shot `.defaultClient` `KeptSession` (`sessionStorage`) & `KeptPlace` (inner-scroller) restore keyed per `(windowID, tabID)`, `KeptScroll` bfcache manual-scroll restoration, persistent per-profile `SessionCookies` (0o600, backup-excluded, anti-stale-rotation, network-process restart recovery), rolling hard-linked `state.backup.json` + 7-day `state.pre-shrink.json` recovery, `Duplicate Tab` (`⌘D`/context menu), dialog/iframe-draft/split-aware sleep protections, `Stuck` hung-WebContent-process reaper, `GlassPanes` 4-pane behind-window blur cutout around settled opaque pages, off-main async `HistoryStore` loading/indexing with safe quit-before-load merging, `Forms.swift` no-password fast path, shared `WKProcessPool`, `NSCache` + shared `URLSession` chunked favicon fetcher, `Blocker` SHA-256 cache lookup, `SidebarList.LayoutBox` & `FavoritesGrid.LayoutBox`, live `SidebarResizer` drag state, and `CommandBarModel` result caching.
- [x] **Phase C — Visuals, Motion & Surface Polish:** unified `Motion` spring vocabulary (`glide`, `settle`, `snap`, `pop`, `quick`, `fade`) with live `MotionState` observation for Reduce Motion and Low Power / thermal states; tactile `PressGive` & `PressableIconStyle`; single gliding `SelectionPill` in `SidebarList`, `TabSwitcherView` (`⌃Tab`), and `CommandBar` with insertion-only overlay arrivals and lockstep row/pill motion; Core Animation `LoadingRing` (0.25 s delayed fade-in), `TabSpeakerButton`, animated `SidebarAudioBar` waveform, and `DownloadsGlyph` radial progress ring + completion checkmark + pulse; elastic two-finger `SpaceSwipe` drift via render-only `.visualEffect`, directional page-turn arrival nudge, and morphing capsule `SpaceDot`; 64 pt Retina `Grain` overlay and WCAG `IconContrast` contrast plates behind low-contrast favicons.

### Polish, reported 2026-12-15 (the user's)
- [x] Long tab names fade where they're cut instead of ending in "…"; resting the pointer on a row slides the name along to show the rest (`SweepingTitle`; a tooltip under Reduce Motion)
- [x] Link status: where a link goes, in a pill in the page's bottom corner while the pointer is on it (WebKit's `_webView:mouseDidMoveOverElement:…`; moves to the other corner when the pointer is there)
- [x] One look for what comes up beside a page (`NoticeCard`): the password save and fill offers, and camera, microphone, location and other-app questions, now cards in the page's corner instead of a strip or a sheet; the page waits for an answer, the window doesn't. The agent's banner is a pill to match. JavaScript dialogs, HTTP sign-in and "Leave this page?" stay sheets: they stop the page.

### JSON viewer, 2026-12-15 (the user's)
- [x] JSON opens in Hop's own viewer, built in (no extension): formatted JSON in Xcode's colours that folds by click, double-click, ⌥ for everything inside, and the arrow keys; indent guides, item counts, a glance at what a closed object holds; the path to where you are in its bar (crumbs you can click); ⌘C and right-click copy a value, key, or path (JavaScript or jq), Copy Formatted / Minified for the file; ⌘F searches the whole file off the main thread, closed values included, and opens what holds the match; ⌘+/⌘− size its text (never the site's zoom); Show Full Value for long strings; VoiceOver reads the picked value; links open under the usual click rules. Raw is WebKit's text below Hop's bar (`obscuredContentInsets`). A broken file says what and where, with the text around it. Plain text that's JSON opens in it. Save As and Download write the file as it arrived. Settings › Browsing turns it off (Tests/UI/json.hop)
- [x] `HopJSON` (its own target, always optimized): a strict RFC 8259 parser that indexes rather than builds values: 16 bytes a value in a table read top to bottom as the file formatted, 64-bit offsets, memory that never copies as it grows. Numbers, key order and repeated keys stay as sent. Folding is runs of that table, so Expand All on 295 million values is one run (2 ms); opening an array of 9.5 million objects takes about 90 ms (its children are listed the first time, on every core, from the parent each entry records, rather than by jumping child to child through main memory). Agrees with Foundation on thousands of mutated documents, but for what JSON allows and Foundation doesn't, or the reverse (Tests/HopTests/JSONViewerTests.swift; `Scripts/bench-json.sh FILE…` times it)
- [x] Large files (32 MB and up) never reach WebKit as text: from the web, the same response becomes a download into Hop's temporary folder, mapped and deleted at once; from disk, mapped where it is. The tab shows a stand-in page (`loadSimulatedRequest`) with progress while it arrives and is indexed. A 5 GB file opens in seconds, in debug builds too. Coming back to its page shows the viewer as it was (kept until the tab sleeps), or reads the file again into the stand-in
- [x] Memory for number-dense files (GeoJSON): a small array of numbers (16 or fewer, 128 bytes at most, a coordinate say) is one entry and one row, shown inline, instead of an entry per number and a closing one: a 5 GB GeoJSON file's index went from 14.3 GB to 3.8 GB
- [x] All cores (Gemini 4 Neon's work, as are the two above's speed-ups): files from 8 MB parse in 512 KB chunks started at guessed boundaries, each trusted only once the chunk before it ends exactly there (else parsed again from where the last good one ended), into a table byte for byte the same as one pass's; errors come from one pass, so they're the same too. Faster scanning on each core too (eight bytes at a time for spaces and strings, sixteen for numbers). 5 GB: 0.5 s (API records), 0.7 s (GeoJSON)
- [ ] From the single-core work, not yet carried into the chunked parser: its state kept in registers (a raw stack instead of arrays, no reference-counted fields), one check where four run per value, and the containers' bits written while parsing. Some 15–20% more a core, by its measure

### Later
- WebKit extensions (`WKWebExtension`), only if a needed extension can't be built in

## Code adapted from Search

github.com/driceroland/Search is MIT-licensed. Any file adapted from it keeps a header naming it (or, for a part of a file, a comment at that part), and its license stays in `THIRD_PARTY_NOTICES.md`, which ships inside the app.

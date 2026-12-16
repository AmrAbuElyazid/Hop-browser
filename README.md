# Hop

A small, fast browser for macOS 26, built on the WebKit engine that ships with macOS. It's organized the way Arc was: a sidebar of tabs, spaces with their own profiles, pinned tabs in nested folders, and unpinned tabs that archive themselves.

macOS 26 · Apple silicon · Swift 6.2 and SwiftUI · one dependency (Sparkle, for updates) · no telemetry, no analytics, no account

![Hop's window: the sidebar with a space's pinned tabs in nested folders, and Wikipedia open beside it](.github/assets/window.png)

[Quick start](#quick-start) · [How Hop is built](#how-hop-is-built) · [Development](#development) · [Using it](#using-it) · [Hop Agent](#hop-agent) · [Where your data is](#where-your-data-is) · [What Hop connects to](#what-hop-connects-to) · [Releasing](#releasing-maintainers) · [Contributing](#contributing)

## Quick start

You need an Apple silicon Mac with macOS 26 and Xcode 26 (Swift 6.2 or later). Nothing else: Sparkle comes through Swift Package Manager.

```
git clone https://github.com/AmrAbuElyazid/Hop-browser.git
cd Hop-browser
Scripts/build.sh run      # build Hop Debug and open it
swift test                # the unit tests, about half a minute
```

Two things to know before your first run, both in [CONTRIBUTING.md](CONTRIBUTING.md#build-and-run):

- **Signing.** The build signs with an Apple Development certificate for Hop's team. With your own, name it in `HOP_SIGN_IDENTITY`; with none, `HOP_SIGN_IDENTITY=- Scripts/build.sh run` signs ad hoc.
- **Your tabs.** A debug build opened plainly uses the same tabs and history as your everyday Hop. If you browse with Hop, quit it first, or give the debug build its own folder with `HOP_DATA_DIR`.

## How Hop is built

One Swift package, four targets:

| Target | What it is |
|---|---|
| `Hop` (`Sources/Hop`) | The app: SwiftUI windows over AppKit and WebKit |
| `HopJSON` (`Sources/HopJSON`) | The JSON viewer's index: parsing, folding and search, pure Foundation and off the main thread. Always built optimized, debug builds included |
| `HopAgent` (`Sources/HopAgent`) | Driving pages from outside: protocol, Unix socket, security policy, MCP server, headless sessions. Used by the app and the CLI |
| `hop-cli` (`Sources/HopCLI`) | The `hop` command ([Hop Agent](#hop-agent)), bundled as `Hop.app/Contents/Helpers/hop` |

Everything runs on the main actor by default (`.defaultIsolation(MainActor.self)` in `Package.swift`): the interface and WebKit both live there.

### The model

```mermaid
flowchart TD
    L["Library<br/>what every main window shares: profiles, settings,<br/>archive, history, downloads, each space's pinned tabs and favorites"]
    L -->|"one per main window"| B["Browser<br/>a window's spaces and tabs, and what's on screen"]
    B --> S["Space<br/>this window's Today, selection and splits"]
    B --> T["BrowserTab<br/>an address, a title, saved history"]
    T -->|"only while awake"| P["TabController + PageView<br/>the live WKWebView"]
    L -->|"at most every 2 s"| F[("state.json")]
    L --> D["WKWebsiteDataStore<br/>one per profile"]
```

- **`Library`** (`Model/Library.swift`) holds what every main window shares, as in Arc. A change to a space's shared parts in one window reaches the other windows' copies a moment later. It saves everything to `state.json` through `Store`, at most every two seconds. A private window has a library of its own, kept only in memory.
- **`Browser`** (`Model/Browser.swift`) is one main window: everything it shows and every change to it. It's `@Observable` and observed per property, so a ticking title redraws one row and nothing else. Features are extensions beside it: `Browser+Split.swift`, `Browser+Peek.swift`, `Browser+Favorites.swift`, `Browser+Import.swift` and so on.
- **`Space`** and **`BrowserTab`** are live objects built at launch from the plain `Codable` records in `Model/Records.swift`, and turned back into them to save.
- **Profiles** each get their own `WKWebsiteDataStore` (`Library.dataStore(for:)`). Spaces on the same profile share sign-ins; different profiles share nothing.

### Pages

- A tab has a web view only while it's awake. `Browser.wake(_:)` makes one through `WebFactory` and gives it a `TabController`; `Browser.sleep(_:)` lets it go, keeping its back/forward history, scroll position and a picture of the page (`Web/TabState.swift`). `PageLife` closes any page no tab holds.
- **`WebFactory`** (`Web/WebFactory.swift`) configures every page: the shared process pool, the profile's data store, the blocker's rules, and Hop's scripts.
- **`TabController`** (`Web/TabController.swift`) mirrors the page's state onto its tab and answers WebKit's questions: new windows, downloads, dialogs, file pickers.
- **`PageView`** (`Web/PageView.swift`) is the `WKWebView` subclass: link clicks, context menus, zoom.
- Hop's own scripts run in an isolated content world, with their message handlers registered only there. Nothing of Hop's is visible to the page, which sees plain Safari (Google refuses sign-in to apps it spots).
- **`Blocker`** compiles a list built into the app into a WebKit content rule list at launch, which WebKit enforces before a request is made. Nothing is downloaded.

### Interface

- **`App/HopApp.swift`** declares the scenes: the main window, more main windows (`⌘N`), private windows, Little Hop windows and Settings.
- **`UI/MainView.swift`** lays out the sidebar (`Sidebar.swift`, `SidebarRows.swift`, dragging in `TabDrag.swift`) and the pages (`ContentPane.swift`). Each tab's web view stays in its own `WebHost`, so it never leaves the window when a split changes.
- **`UI/CommandBar.swift`** and **`UI/CommandActions.swift`** are the command bar and the commands it runs; **`App/HopCommands.swift`** has the menus, and **`App/Shortcuts.swift`** the shortcuts Settings can change.
- Debug builds also contain the test driver (`App/DebugDriver.swift`), snapshots (`DebugSnapshot.swift`) and stand-in displays (`DebugDisplays.swift`), all inside `#if DEBUG`.

### Where to start reading

1. `Sources/Hop/App/HopApp.swift`, 130 lines, for the windows.
2. The comments at the top of `Model/Library.swift` and `Model/Browser.swift`, for the model.
3. `Browser.wake(_:)` and `Web/WebFactory.swift`, for how a page comes to life.
4. A UI script such as `Tests/UI/folders.hop`, for a feature from the outside.

The rules every change keeps (isolated content world, size-capped fetches, every network destination listed below, no telemetry) are the [ground rules in PLAN.md](PLAN.md#ground-rules).

## Development

| Command | What it does |
|---|---|
| `Scripts/build.sh` | Debug build: `build/Hop.app`, "Hop Debug" to macOS |
| `Scripts/build.sh run` | The same, then quits any running Hop Debug and opens the new one |
| `Scripts/build.sh release` | Optimized build |
| `swift test` | Unit tests: logic that needs no screen |
| `Scripts/drive.sh Tests/UI/*.hop` | UI tests: real key presses, clicks and drags in Hop's window |
| `Scripts/snapshot.sh OUT.png [commandbar\|find] [DATA_DIR]` | A picture of the window, on throwaway data |
| `Scripts/test-update.sh` | Updates end to end, on debug builds with a throwaway key |
| `Scripts/build.sh install`, `dist`, `Scripts/release.sh` | For the maintainer: see [Releasing](#releasing-maintainers) |

Debug builds are a separate app to macOS (`sh.amr.hop.debug`), with their own WebKit data and caches, and never update themselves. Their state and history are shared with your everyday Hop unless you set `HOP_DATA_DIR` (see [CONTRIBUTING.md](CONTRIBUTING.md#build-and-run)).

### Testing

```
swift test                                        # logic that needs no screen
HOP_REAL_DATA=1 swift test                        # also read this Mac's Dia and Arc data, and time a real-sized session
Scripts/build.sh && Scripts/drive.sh Tests/UI/*.hop
```

The unit tests' suites run one at a time: they share process-wide state, so each suite in `Tests/HopTests` is nested in `AllTests`.

The UI scripts need an unlocked screen. Each script in `Tests/UI` plays real key presses, clicks and drags into Hop's window and checks what happened: what has the keyboard, what the command bar offers, where a dragged tab ended up. Hop comes to the front for a few seconds per script, runs on a throwaway copy of `Tests/Fixtures`, and quits; your real data is never touched. `Scripts/drive.sh` with no arguments lists the script commands (including `snapshot` to save a picture of the window). Nothing needs screen-recording or accessibility permission, and release builds don't contain the driver.

`Scripts/snapshot.sh /tmp/shot.png [commandbar|find] [DATA_DIR]` saves a single picture of the window without a script.

### Versions and the icon

VERSION holds the version people see (0.2.0). The build number, which updates
compare, is the build's UTC time (20261120153012), so every build is newer than
the ones before it; `HopCommit` in Info.plist says which commit it was built
from ("-dirty" with uncommitted changes).

The app icon is `Resources/AppIcon.icon`, an Icon Composer document (Icon
Composer comes with Xcode); the build compiles it with `actool`.

## Using it

| | |
|---|---|
| `⌘T` new tab · `⌘L` change this tab's address | `⌘W` close · `⇧⌘T` reopen closed tab |
| `⌘D` pin or unpin · `⌥⌘N` new folder | `⌃1`–`⌃9` switch space · `⌃⌘N` new space |
| `⌘1`–`⌘9` jump to a tab · `⇧⌘[` `⇧⌘]` previous, next tab | `⌘[` `⌘]` back, forward · `⌘R` reload |
| `⌘F` find · `⌘G` `⇧⌘G` next, previous | `⌘S` hide or show the sidebar · `⇧⌘C` copy URL |
| `⌥⌘I` Web Inspector · `⌥⌘J` console · `⌥⌘C` pick an element | `⌥⌘R` reload ignoring the cache |
| `⇧⌘R` Reader · `⇧⌘P` float the video | ⇧-click a link to Peek at it |
| `⌃Tab` back to the last tab (hold ⌃ for more) | `⌘Y` Library · `⌘N` new window · `⇧⌘N` private window |
| `⌃⇧=` add split pane · `⌃⇧-` separate pane | `⌃⇧\` swap panes · `⌃⇧[` `⌃⇧]` `⌃⇧1`–`3` focus pane |
| `⌘P` print · `⇧⌘S` save the page | `⌥⌘U` view the page's source |

Settings › Shortcuts changes any of these (click one, press the keys you want) and gives others one: Translate, Cast, Edit Space, Archive Today's Tabs, Equalize Panes. A shortcut another command had moves over. The numbered ones, `⌃Tab`, `⌘Q` and macOS's own stay as they are.

Middle-click a tab to close it. Links open as in other browsers: middle-click or ⌘-click opens a tab behind the page (add ⇧ for one in front), ⌥-click opens a link in Split View, and right-click offers a new tab, Split View, a new window, a private window, or Download Linked File. A mouse's side buttons go back and forward (acting on the pane under the pointer in Split View); ⌫ never does. Right-click a page for Inspect Element. Double-click the top of the sidebar (or the window's margin) to zoom the window, or whatever System Settings › Desktop & Dock sets a title bar's double-click to do.

- **Moving over**: File › Move Over from Dia or Arc rebuilds your sidebar: Dia's spaces (the folders of its bookmarks bar, nested as they were) with their pinned tabs as favorites (asked from Dia itself, which macOS checks with you), Arc's spaces, pinned tabs, folders and favorites, plus history, archived tabs, passwords and sign-ins (cookies). Moving over again only adds what's new. With more than one Hop profile, the sheet asks which one the browser's main profile goes into, and remembers. Your other browser is left as it was.
- **Favorites**: the icons above the pinned tabs, each space's own (as in Dia). Right-click a tab › Add to Favorites; drag icons to reorder.
- **Going back**: closing a tab goes back to the one you were on before, and ⌃Tab walks back through the tabs you've used. Neither ever opens a tab you haven't: an imported bookmark stays asleep until you click it.
- **Default browser**: Settings › General › Make Default (or "default" in the command bar) asks macOS to send Hop the links other apps open, and web pages saved on the Mac.
- **Finding a setting**: type in the field at the top of Settings' sidebar (`⌘F` goes there). Pick a result, or press Return for the first, and Settings opens its pane with the row marked. It knows other words for things too, like "pip" for floating videos.
- **Quitting**: hold `⌘Q`, or press it twice. One press on its own only shows a reminder, so a slip doesn't close every tab. Hop › Quit and the Dock quit at once. Off in Settings › General.
- **Little Hop**: a link from another app opens in a small window; "Open in Hop" (`⌘O`) moves it into the main window. Off in Settings › General.
- **Command bar**: besides addresses and searches, it runs commands: type "archive", "split", "reader", "library", "private"…
- **Library** (`⌘Y`): archived tabs and history, by day. Double-click to reopen; clear history for the last hour, today or all.
- **Pinned tabs** stay until you remove them. Closing one unloads it and sends it back to its pinned page. Right-click for more.
- **Dragging**: a dragged tab goes where the row under it is, and that row steps aside. Drop it on a folder's middle to file it inside (holding there opens a closed folder); at the end of a folder, move left or right to choose inside or outside it. Drag up into the pinned area to pin, down under New Tab to unpin.
- **Folders**: `⌥⌘N`, the folder button by the space's name, or right-click. Right-click a folder to rename it or add one inside. Deleting a folder moves its tabs to Today.
- **Hidden sidebar** (`⌘S`): move the pointer to the window's left edge and it slides out over the page.
- **Peek**: ⇧-click a link, or click a pinned tab's link to another site, and it opens on a card over the page; "Open in Tab" keeps it.
- **Split view**: up to 3 panes side by side, with multiple splits per space. Drag any tab or favorite onto the page area to split or replace a pane, `⌥`-click any web link (or right-click › Open Link in Split View), press `⌃⇧=` (or `⌥↩` in `⌘T`), or click Split on a Peek card. Each split shows as one unified row in the sidebar; drag dividers with magnetic ½/⅓ snaps (double-click to equalize), hover or click a pane's top grabber pill for pane actions, drag a grabber sideways to reorder or into the sidebar to separate, and use `⌃⇧-` / `⌃⇧\` / `⌃⇧[` / `⌃⇧]` / `⌃⇧1`–`3` from the keyboard. `⌘W` on an all-pinned split unloads it intact, and `⇧⌘T` snaps a closed pane back into its split.
- **Reader** (`⇧⌘R`, or the page icon in the address pill): the article alone, in a view where no page script runs.
- **Printing** (`⌘P`, or right-click the page): prints what's showing, the article while Reader is up. A page's own Print button works too. A site with its own printing (a document editor) gets `⌘P` first.
- **Save Page As** (`⇧⌘S`, or right-click the page): a web archive (the page as it is now, with its pictures, as Safari saves it), the page's source as it arrived, or a PDF in pages.
- **Translate** (View › Translate to English, right-click the page, or "translate" in the command bar): macOS's own translation, on this Mac, as in Safari; macOS offers to download a language the first time. Text is translated as whole sentences across inline links and styling (macOS 26.4+) while keeping DOM elements, links and listeners intact; inline code, form fields and anything marked not to translate stay verbatim. Dynamically added or updated text keeps translating as you browse. Show Original puts it back. Pages go into your first language in System Settings.
- **Cast / AirPlay** (View › Cast…, right-click the page, or "cast" in the command bar): opens WebKit's native AirPlay picker for the page's video, or guides you to Control Center › Screen Mirroring (with a shortcut to Displays Settings) to cast the whole tab.
- **JSON**: opened in Hop's own viewer, as formatted JSON you can fold. Click a value's arrow or double-click it to open or close it (⌥ for everything inside), or use the arrow keys, Space and Return; Collapse All and Expand All are in its bar, beside where you are in the file. A closed object shows its first few keys, and a few numbers (a coordinate) show on one line. ⌘C or right-click copies a value, a key, or its path (as JavaScript or for jq); ⌘F searches the whole file, closed values included, and opens what holds the match; ⌘+ and ⌘− size its text. Numbers, key order and repeated keys stay exactly as sent (no rounding 12345678901234567890). A file that isn't valid JSON says what's wrong and where, over its text, and Raw shows the text as it arrived. Plain text that's JSON (GitHub's raw files) opens in it too. Files of any size: past 32 MB, JSON goes to the viewer without WebKit showing it as text first, so a 5 GB file opens in seconds, from disk or the web. Turn it off in Settings › Browsing.
- **PDFs**: opened in Hop's native PDFKit viewer with a persistent toolbar (page jump, zoom, fit width, rotate, download, Open in Preview, print) and collapsible Thumbnails & Table of Contents sidebar, while keeping back/forward history, cookies and private-window isolation. Locked PDFs fall back to WebKit's viewer, and you can switch back to WebKit's viewer anytime in Settings › Browsing.
- **View Page Source** (`⌥⌘U`, or right-click the page): the page's HTML as it arrived, not as its scripts have changed it since, coloured and numbered, on a card over the page. ⌘F searches it. To get it, the page asks for its own address again, the way it would itself (WebKit answers from its cache when it has the page).
- **Floating video**: a playing video floats in picture in picture when you leave its tab (`⇧⌘P` by hand).
- **Spaces**: swipe two fingers across the sidebar to move between them. Move any tab, folder, favorite or split view to another space from its right-click menu, Tabs › Move to Space, the command bar ("move to …"), or by dragging it onto a space dot at the bottom of the sidebar. A new space you don't name is called after its profile ("Work", then "Work 2").
- **Windows** (`⌘N`), as in Arc: each window has its own unpinned tabs over the same spaces, pinned tabs and favorites. Pinning, folders, favorites and spaces changed in one window change in all of them; each window loads its own copy of a pinned page. Closing a window sends its unpinned tabs to the archive; quitting keeps every window, and they open again at launch. Links from other apps go to the first window.
- **Private windows** (`⇧⌘N`): site data kept only in memory, no history, nothing saved; closing the window (or `⌘W` once it's empty) leaves nothing. Each private window is a session of its own.
- **Downloads** go to your Downloads folder. A card in the window's corner shows each one's progress, then lets you open it or show it in Finder; the Downloads button keeps the list.
- **Passkeys and security keys**, once Hop is built with Apple's entitlement (see [Distribution builds](#distribution-builds)): a site's request opens macOS's passkey sheet. Hop checks the request against the page's real origin. Passkeys in sign-in fields' autofill aren't offered.
- **Passwords**: Hop offers to save a password when you sign in, and to fill it when you focus that site's sign-in form (it fills only when you choose). They live in your login Keychain; Settings › Passwords lists them.
- **Page zoom**: Settings › Browsing › Page zoom sets the size every site opens at. `⌘+` and `⌘−` change it for the site you're on, which is remembered; `⌘0` puts that site back to the default.
- **Site settings**: click the lock in the address pill to turn the blocker off for a site, reset its zoom (remembered per site), allow or block its camera, microphone and location, or clear its cookies and data.
- **Command bar**: typing a site's first letters fills in one you visit often, with the added part selected; keep typing to replace it, or press Return to go. Turn it off in Settings › Browsing.
- **Unpinned tabs** sit under New Tab and archive after 12 hours unused (adjustable in Settings › Tabs). Archived tabs come back from the command bar or the Library.
- **Spaces** each use a profile. Spaces on the same profile share sign-ins, cookies and history; different profiles are fully separate.
- **Idle tabs sleep** after 30 minutes (adjustable). A sleeping tab keeps its place and back/forward history, and wakes when you click it. Tabs playing audio or using the camera stay awake.

## Hop Agent

`hop`, the command bundled in the app, lets scripts and coding agents (Claude Code, Codex, Antigravity) read and drive web pages, directly or through MCP. Hop › Install Command Line Tool… puts it on your path (a link in `/usr/local/bin`, or in `~/.local/bin` when that isn't writable). `hop help` lists every command.

```mermaid
flowchart LR
    C["hop · hop mcp"] -->|"Unix socket"| H["Headless session<br/>a background hop process,<br/>off-screen WebKit, nothing kept"]
    C -->|"Unix socket, live mode,<br/>once you approve in Hop"| A["Hop.app<br/>LiveAgentServer"]
```

- **Headless**: `hop open https://example.com` starts a background `hop` process with its own off-screen WebKit and no saved data, which quits after 15 minutes unused. `hop snapshot -i` lists the page's elements as refs (`@e1`, `@e2`…) for `hop click @e3`, `hop fill`, `hop text`, `hop screenshot` and the rest.
- **Live**: with Settings › Agents › "Allow local AI agents to control Hop" on, `hop connect` asks you in Hop for approval and makes a session token; commands with `--live` then work in Hop itself, within what you approved. By default that's an Agent space of its own, on its own profile; `--scope current` or `--scope all` asks for more. Private windows, saved passwords and passkeys are never reachable, `eval` and console capture need approving too, and Settings › Agents lists sessions and stops them.
- **MCP**: `hop mcp` (with `--live` for Hop's own tabs) is a stdio MCP server. `hop skill install` writes a skill file for Claude Code, Codex or Antigravity.

Everything goes over Unix sockets in folders only you can open; nothing listens on the network. The agent's page scripts run in a content world of their own (`hop-agent`), apart from both the page and Hop's own scripts. The code is in `Sources/HopAgent`, `Sources/HopCLI` and `Sources/Hop/Agent`.

## Where your data is

| What | Where |
|---|---|
| Spaces, tabs, folders, archive, settings | `~/Library/Application Support/Hop/state.json` |
| History, one file per profile | `~/Library/Application Support/Hop/history-<profile>.json` |
| Cookies and site data, per profile | WebKit's own store for the app |
| Site icons | `~/Library/Caches/sh.amr.hop/favicons` |
| Update settings, and an update waiting to install | `~/Library/Preferences/sh.amr.hop.plist` (the `SU…` keys), `~/Library/Caches/sh.amr.hop/org.sparkle-project.Sparkle` |
| A large JSON file from the web while it arrives (deleted as soon as it's opened; the viewer keeps it in memory) | `Hop-JSON-<process>` in your temporary folder |

## What Hop connects to

Hop itself makes no connections beyond these. There's no telemetry, no analytics, and no account.

- **The pages you open**, and whatever those pages load. View Page Source, and Save Page As's Page Source, ask the page you're on for itself again.
- **Site icons**, fetched over https from the site you're visiting (or have pinned, for pins brought over from another browser), without cookies, at most once a week per site.
- **Your search engine**, when you search. While you type in the command bar, what you've typed is also sent to it for suggestions, without cookies; addresses with a scheme (`https://…`), local files and `localhost` aren't. Turn suggestions off in Settings › Browsing.
- **Apple's fraudulent-website check**, which WebKit provides, as in Safari.
- **amr.sh, for updates** (released builds): once an hour Hop asks for `https://amr.sh/hop/updates/appcast.xml`, saying only which version it is ("Hop/0.2.0 Sparkle/2.10.1"), and downloads a newer version from there when there is one. Sparkle's system profiling is off. Turn checks off in Settings › General.

The ad and tracker blocker's list is built into Hop; it downloads nothing. Imports read Arc's and Dia's files on this Mac and send nothing anywhere. Passwords stay in your Keychain.

## Releasing (maintainers)

What follows needs Hop's Developer ID certificate, Apple's notary credentials and the update key.

### Distribution builds

```
Scripts/build.sh install  # optimized build signed like dist, copied to ~/Applications/Hop.app and opened
Scripts/build.sh dist     # Developer ID, notarized, zipped: build/Hop-<version>.zip
Scripts/release.sh 0.2.0  # a release, on amr.sh (see Releasing below)
```

`dist` makes the copy for others to download: signed with your Developer ID
certificate under the hardened runtime, notarized by Apple and stapled, so it
opens on any Mac. It needs notarytool's credentials in your Keychain once, as
`xcrun notarytool store-credentials hop-notary --apple-id <you> --team-id <team>`
(with an app-specific password from account.apple.com), or name another profile
in `HOP_NOTARY_PROFILE`.

Use `install` for the copy you browse with: `build/` is rebuilt by every test run.
It's signed with Developer ID under the hardened runtime, as releases are (but
not notarized), so it updates itself from releases like everyone's copy. A
release is installed over it only once the release is newer than the build.
The first install signed this way is, to macOS, a different signer than an
Apple Development build: expect it to ask once more for each saved password in
the Keychain, and for camera, microphone, location and Dia access.

`HOP_SIGN_IDENTITY` picks another certificate.

**Passkeys** need Apple's web browser passkey entitlement
(`com.apple.developer.web-browser.public-key-credential`, requested at
developer.apple.com/contact/request/macos-browsers-passkeys). Once it's granted,
make a provisioning profile for the bundle id with it (Developer ID for
`sh.amr.hop`) and save it as
`~/Library/Developer/Hop/<bundle id>.provisionprofile`, or point `HOP_PROFILE`
at it. The build embeds it and signs with the entitlement (with Developer ID for
a Developer ID profile); without one, passkeys stay off and pages get WebKit's
own WebAuthn.

### Updates

Released builds update themselves with [Sparkle](https://sparkle-project.org)
(2.10.1, pinned in Package.swift). The build embeds Sparkle's framework trimmed
to what Hop uses (Apple silicon only, no XPC services: Hop isn't sandboxed) and
signs its helpers with Hop's identity but none of Hop's entitlements. Info.plist
gets the feed (`https://amr.sh/hop/updates/appcast.xml`) and the public update
key; debug builds get neither, so they never update.

Hop checks once an hour. A newer version downloads quietly and installs when
Hop quits; Hop never restarts on its own (Hop › Restart to Update does it now).
Settings › General turns checks or automatic installs off. Each update and the
feed itself must carry the update key's signature, which Sparkle checks before
unpacking anything, and keeps requiring (Sparkle's default would accept an
unsigned feed again after 20 days of failures). The key is the guarantee: the
new app's code signature need only be valid. A copy run from where it was
unzipped can't update; Hop says so once and asks to be moved to Applications.

`Scripts/test-update.sh` tests it end to end on debug builds with a throwaway
key and a feed on this Mac: a build finds, downloads and is replaced by a newer
one when it quits, or straight away with Restart to Update (which reopens it,
on throwaway data of its own), and refuses a
tampered download and an unsigned feed (even one failing for 30 days). It runs
once with Apple Development signing and once signed like releases.

### Releasing

1. Write the notes in `Releases/<version>.md` (Markdown). They're embedded in
   the update feed and shown when someone checks for updates by hand.
2. `Scripts/release.sh <version> --publish`. It checks everything first (this
   repo on main and clean, the version newer than the last, the site repo at
   `HOP_SITE` or `~/Development/amr-sh` and Homebrew tap at `HOP_TAP` or
   `~/Development/homebrew-tap` clean and up to date, notarizing and
   the update key set up), runs the unit tests, commits VERSION and the notes
   as "Release <version>", builds and notarizes, checks the download as
   Gatekeeper would, adds it to the site's signed feed and download page,
   updates `Casks/hop.rb` in the Homebrew tap, commits both repos, tags the
   release `v<version>`, pushes the site, waits until the live feed and
   download match, and then pushes the Homebrew tap. Without `--publish` it
   stops before pushing. A failed run can be run again (commit any fix first):
   it carries on from the release commit and builds what's committed. Once a
   release is tagged, the same command with `--publish` or `--install` only
   publishes or installs it.
3. Run the UI scripts and `Scripts/test-update.sh` before releasing anything
   that touches what they cover; the release script doesn't (they take a while
   and open windows).

The feed keeps the newest three versions. Every copy of Hop that updates itself
finds a release within the hour; the one in `~/Applications` is the first check
that it works.

**The update key** signs every release. Sparkle's `generate_keys --account hop`
made it and keeps the private half in your login Keychain; its public half is
`UPDATE_KEY` in `Scripts/build.sh`. Back it up once:
`.build/artifacts/sparkle/Sparkle/bin/generate_keys --account hop -x <file>`,
then keep that file somewhere safe (a password manager) and delete it. Without
the key, no copy of Hop can be updated again: everyone would have to download
Hop by hand. The first release on a Mac asks whether `generate_appcast` and
`sign_update` may use the key: Always Allow.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md): building without Hop's signing
certificate, keeping a debug build off your everyday tabs, the tests, and how
pull requests go.

## Plan

See [PLAN.md](PLAN.md).

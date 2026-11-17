# Ark

A small, fast browser for macOS 26, built on the WebKit engine that ships with macOS. It's organized the way Arc was: a sidebar of tabs, spaces with their own profiles, pinned tabs in nested folders, and unpinned tabs that archive themselves.

Working name. Rename before sharing it publicly: "Ark" sounds like Arc, a trademark of The Browser Company.

## Build and run

Requires macOS 26 and Xcode 26 (Swift 6.2 or later).

```
Scripts/build.sh          # build/Ark.app, signed with your Apple Development certificate
Scripts/build.sh run      # build, quit any running Ark, open the new one
Scripts/build.sh release  # optimized build
```

`ARK_SIGN_IDENTITY` picks another certificate.

### Checking the interface (debug builds)

```
Scripts/snapshot.sh /tmp/shot.png [commandbar|find] [DATA_DIR]
```

Launches the debug build on a throwaway data folder (default `/tmp/ark-test`; put a `state.json` there to stage a session), saves a picture of its window, and quits. It needs no screen-recording permission and never touches your real data. Release builds don't contain this hook.

## Using it

| | |
|---|---|
| `⌘T` new tab · `⌘L` change this tab's address | `⌘W` close · `⇧⌘T` reopen closed tab |
| `⌘D` pin or unpin · `⌥⌘N` new folder | `⌃1`–`⌃9` switch space · `⌃⌘N` new space |
| `⌘1`–`⌘9` jump to a tab · `⇧⌘[` `⇧⌘]` previous, next tab | `⌘[` `⌘]` back, forward · `⌘R` reload |
| `⌘F` find · `⌘G` `⇧⌘G` next, previous | `⌘S` hide the sidebar · `⇧⌘C` copy URL |

- **Pinned tabs** stay until you remove them. Closing one unloads it and sends it back to its pinned page. Drag tabs and folders to reorder, nest or pin them; right-click for more.
- **Unpinned tabs** sit under New Tab and archive after 12 hours unused (adjustable in Settings). Archived tabs come back from the command bar.
- **Spaces** each use a profile. Spaces on the same profile share sign-ins, cookies and history; different profiles are fully separate.
- **Idle tabs sleep** after 30 minutes (adjustable). A sleeping tab keeps its place and back/forward history, and wakes when you click it. Tabs playing audio or using the camera stay awake.

## Where your data is

| What | Where |
|---|---|
| Spaces, tabs, folders, archive, settings | `~/Library/Application Support/Ark/state.json` |
| History, one file per profile | `~/Library/Application Support/Ark/history-<profile>.json` |
| Cookies and site data, per profile | WebKit's own store for the app |
| Site icons | `~/Library/Caches/com.amrabuelyazid.ark/favicons` |

## What Ark connects to

Ark itself makes no connections beyond these. There's no telemetry, no analytics, and no account.

- **The pages you open**, and whatever those pages load.
- **Site icons**, fetched over https from the site you're visiting, without cookies, at most once a week per site.
- **Your search engine**, only when you press Return on a search. Nothing is sent while you type.
- **Apple's fraudulent-website check**, which WebKit provides, as in Safari.

## Plan

See [PLAN.md](PLAN.md).

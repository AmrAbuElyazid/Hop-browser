# How Hop is built

Hop uses SwiftUI for the interface, AppKit for window and input handling, and WebKit for pages. [Package.swift](../Package.swift) defines four production targets and two test targets.

| Target | Responsibility |
| --- | --- |
| [Hop](../Sources/Hop/) | The Mac app, including the live side of Hop Agent |
| [HopJSON](../Sources/HopJSON/) | A Foundation index for parsing, folding and searching JSON. It runs off the main thread and builds with optimizations even in debug builds. |
| [HopAgent](../Sources/HopAgent/) | The automation protocol, local sockets, access policy, MCP server and headless sessions |
| [hop-cli](../Sources/HopCLI/) | The `hop` command, bundled at `Hop.app/Contents/Helpers/hop` |

The app, HopAgent and CLI targets use main actor isolation by default. Sparkle handles updates and is the only external dependency.

## What a window owns

```mermaid
flowchart TD
    L["Library"] -->|One per regular window| B["Browser"]
    B --> S["Space"]
    B --> T["BrowserTab"]
    T -->|While awake| P["TabController + PageView"]
    L -->|Save| F[("state.json")]
    L -->|One per profile| D["WKWebsiteDataStore"]
```

[Library](../Sources/Hop/Model/Library.swift) shares profiles, settings, history, downloads and the archive across regular windows. It also propagates changes to each space's pins, folders and favorites. A private window gets a separate library in memory.

Each [Browser](../Sources/Hop/Model/Browser.swift) owns one window's spaces and tabs. Selection, splits and unpinned tabs belong to that window. The model uses `@Observable` so views can track individual properties. Features such as [splits](../Sources/Hop/Model/Browser+Split.swift) and [imports](../Sources/Hop/Model/Browser+Import.swift) live in extensions.

At launch, Hop creates `Space` and `BrowserTab` objects from the values in [Records.swift](../Sources/Hop/Model/Records.swift). The library batches changes over two seconds, then asks [Store](../Sources/Hop/Model/Store.swift) to write a snapshot. Hop saves immediately on quit.

## Opening a tab

1. `Browser.wake(_:)` asks [WebFactory](../Sources/Hop/Web/WebFactory.swift) for a page. The factory sets up the process pool, the profile's website data store, content rules and scripts.
2. [TabController](../Sources/Hop/Web/TabController.swift) copies page state to the tab and handles WebKit requests for windows, downloads, dialogs and file pickers. [PageView](../Sources/Hop/Web/PageView.swift) subclasses `WKWebView` for link clicks, context menus and zoom.
3. [ContentPane](../Sources/Hop/UI/ContentPane.swift) keeps each web view in its own `WebHost` as splits change.
4. When the tab sleeps, Hop releases the live view and keeps its navigation history, scroll position and a preview. See [TabState](../Sources/Hop/Web/TabState.swift) and [PageLife](../Sources/Hop/Web/PageLife.swift).

Hop registers its scripts and message handlers in an isolated content world. [Blocker](../Sources/Hop/Web/Blocker.swift) compiles the bundled rules for WebKit to apply before a request goes out. Read the [ground rules](../PLAN.md#ground-rules) before changing page scripts or networking.

## Following a user action

[HopApp](../Sources/Hop/App/HopApp.swift) declares the window scenes. [MainView](../Sources/Hop/UI/MainView.swift) lays out the sidebar and the page area. To follow a folder drag, start with the [UI test](../Tests/UI/folders.hop), then read [TabDrag](../Sources/Hop/UI/TabDrag.swift) and [SidebarRows](../Sources/Hop/UI/SidebarRows.swift).

[CommandBar](../Sources/Hop/UI/CommandBar.swift) finds results and [CommandActions](../Sources/Hop/UI/CommandActions.swift) runs commands. See [HopCommands](../Sources/Hop/App/HopCommands.swift) for menus and [Shortcuts](../Sources/Hop/App/Shortcuts.swift) for keyboard bindings.

Debug builds include the [test driver](../Sources/Hop/App/DebugDriver.swift), [window snapshots](../Sources/Hop/App/DebugSnapshot.swift) and [simulated displays](../Sources/Hop/App/DebugDisplays.swift). The [contributing guide](../CONTRIBUTING.md#tests) covers running the tests.

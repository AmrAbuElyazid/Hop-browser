<h1 align="center">
  <img src=".github/assets/hop.png" width="88" alt=""><br>
  Hop
</h1>

<p align="center">
  A native Mac browser with an Arc-style sidebar and Safari's WebKit engine.
</p>

<p align="center">
  <strong><a href="https://amr.sh/hop">Download Hop</a></strong> · macOS 26 or later on Apple silicon
</p>

![Wikipedia open in Hop, with pinned tabs and nested folders in the sidebar](.github/assets/window.png)

Pin your inbox with <kbd>⌘D</kbd>, read a message, then close the tab. The pin stays in the sidebar. Click it again and you're back at your inbox.

Each space has its own pins, folders and favorites. Give your work and personal spaces separate profiles to stay signed in to two accounts on the same site.

By default, Hop archives unpinned tabs you haven't used in 12 hours. Press <kbd>⌘T</kbd> and type part of a title to bring one back.

Shift-click a link to preview it. Option-click to open it beside the current page in Split View.

[User guide](Docs/Guide.md) · [Keyboard shortcuts](Docs/Guide.md#keyboard-shortcuts) · [Release notes](Releases/)

## Install

[Download Hop](https://amr.sh/hop), unzip it and drag it to Applications. Or use Homebrew.

```sh
brew install --cask amrabuelyazid/tap/hop
```

**File › Move Over from Dia or Arc…** lets you choose what to import, including your sidebar, history, archived tabs, passwords and sign-ins. Each import adds only what's new and leaves the other browser untouched.

## Privacy

Hop blocks ads and trackers by default. It requires no account and collects no analytics or telemetry.

Imports run on your Mac. Passwords stay in your Keychain. [Where Hop stores your data](Docs/Guide.md#where-your-data-is-stored)

<details>
<summary>What Hop connects to</summary>

Hop makes only the requests below. The ad and tracker blocker uses a built-in list and downloads nothing.

| Destination | What Hop requests |
| --- | --- |
| Sites you open | Pages and the resources they load. Viewing or saving page source can request the page again. |
| Sites and their icon hosts | Hop fetches icons over HTTPS without cookies, including for imported pins. It caches icons for a week. |
| Your search engine | Searches and, by default, suggestions as you type. Suggestion requests omit cookies and skip addresses with a scheme like `https://`, local paths and `localhost`. Turn off **Search suggestions** in **Settings › Browsing**. |
| Apple | WebKit's fraudulent website check. |
| [amr.sh](https://amr.sh/hop/updates/appcast.xml) | Release builds check hourly and download updates. Checks include the Hop and Sparkle versions. System profiling is off. Change update settings in **Settings › General**. |

</details>

## Development

[Hop Agent](Docs/HopAgent.md) lets scripts and coding agents control pages through the bundled `hop` command or MCP. It uses local Unix sockets and opens no network port.

To [build from source](CONTRIBUTING.md#build-and-run), install Xcode 26 with Swift 6.2 or later. These commands give Hop Debug its own tabs and history.

```sh
git clone https://github.com/AmrAbuElyazid/Hop-browser.git
cd Hop-browser
HOP_SIGN_IDENTITY=- Scripts/build.sh
open --env HOP_DATA_DIR="$HOME/Library/Application Support/Hop Dev" build/Hop.app
```

[Contributing](CONTRIBUTING.md) · [Architecture](Docs/Architecture.md) · [Roadmap](PLAN.md) · [Releasing](Docs/Releasing.md)

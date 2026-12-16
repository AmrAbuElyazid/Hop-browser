<h1 align="center">
  <img src=".github/assets/hop.png" width="88" alt=""><br>
  Hop
</h1>

<p align="center">
  A WebKit browser for Mac with a sidebar inspired by Arc.
</p>

<p align="center">
  <strong><a href="https://amr.sh/hop">Download Hop</a></strong> · macOS 26 or later on Apple silicon
</p>

![Wikipedia open in Hop, with GitHub, WebKit Documentation and Swift.org pinned in the sidebar](.github/assets/window.png)

Pin your inbox with <kbd>⌘D</kbd>, open a message, then close the tab. The next time you click the pin, you're back at your inbox.

Each space has its own pins, folders and favorites. Spaces can share a profile, or you can use separate profiles to stay signed in to two accounts on the same site.

Hop archives unpinned tabs after 12 hours of inactivity by default. Press <kbd>⌘T</kbd> and type part of the title to find one again.

## Getting started

[Download Hop](https://amr.sh/hop) and move it to Applications, or install it with Homebrew.

```sh
brew install --cask amrabuelyazid/tap/hop
```

Coming from Arc or Dia? Choose **File › Move Over from Dia or Arc…** to copy your sidebar, history, archived tabs, passwords and sign-ins. You choose what to bring over. The original browser stays as it was.

Shift-click a link to preview it over the page. Option-click to open it alongside the page in Split View.

[User guide](Docs/Guide.md) · [Keyboard shortcuts](Docs/Guide.md#keyboard-shortcuts) · [Hop Agent and MCP](Docs/HopAgent.md) · [Release notes](Releases/)

## What Hop connects to

Hop has no accounts, analytics or telemetry. The ad and tracker blocker ships with the app.

| Destination | When |
| --- | --- |
| Websites | Pages you open and the resources they load. Viewing or saving page source can request the page again. |
| Site icons | Hop fetches icons over HTTPS without cookies, including for imported pins. |
| Your search engine | Searches and, by default, what you type in the command bar for suggestions. Turn off **Search suggestions** in **Settings › Browsing**. |
| Apple | WebKit checks for fraudulent websites. |
| [amr.sh](https://amr.sh/hop/updates/appcast.xml) | Release builds check for updates hourly and download new versions. Change this in **Settings › General**. |

[Where your data is stored](Docs/Guide.md#where-your-data-is-stored)

## Building from source

You'll need Xcode 26 with Swift 6.2 or later. [Build and run](CONTRIBUTING.md#build-and-run) covers signing and how to keep debug builds separate from your everyday tabs.

[Contributing](CONTRIBUTING.md) · [Architecture](Docs/Architecture.md) · [Roadmap](PLAN.md) · [Releasing](Docs/Releasing.md)

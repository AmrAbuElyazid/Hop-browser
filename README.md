<h1 align="center">
  <img src=".github/assets/hop.webp" alt="Hop showing NASA's Earth page, with favorites and nested folders in the Astronomy space">
</h1>

<p align="center">
  A native Mac browser with an Arc-style sidebar and Safari's WebKit engine.
</p>

<p align="center">
  <strong><a href="https://github.com/AmrAbuElyazid/Hop-browser/releases/latest">Download Hop</a></strong> ·
  <a href="Docs/Guide.md">Guide</a> ·
  <a href="Docs/Guide.md#keyboard-shortcuts">Shortcuts</a> ·
  <a href="Releases/">Releases</a>
</p>

## Install

Hop requires an Apple silicon Mac running **macOS 27 or later**. Unzip the download and drag Hop to Applications, or use Homebrew.

```sh
brew install --cask amrabuelyazid/tap/hop
```

**File › Move Over from Dia or Arc…** lets you choose what to import, including your sidebar, history, archived tabs, passwords and sign-ins. Each import adds only what's new and leaves the other browser untouched.

## Tabs and spaces

Pin [NASA's Astronomy Picture of the Day](https://apod.nasa.gov/apod/astropix.html) with <kbd>⌘D</kbd>. Browse past photos, then close the tab. The pin stays in the sidebar. Click it again and you're back at today's picture.

Each space has its own pins, folders and favorites. Give your work and personal spaces separate profiles to stay signed in to two accounts on the same site.

By default, Hop archives unpinned tabs you haven't used in 12 hours. Press <kbd>⌘T</kbd> and type part of a title to bring one back.

Shift-click a link to preview it. Option-click to open it beside the current page in [Split View](Docs/Guide.md#links-and-split-view).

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
| Your search engine | Searches and, by default, suggestions as you type. Suggestion requests omit cookies and skip addresses with a scheme like `https://`, local paths, `localhost` and local addresses like `nas:5000` or `192.168.1.20`. Turn off **Search suggestions** in **Settings › Browsing**. |
| Apple | WebKit's fraudulent website check. |
| [GitHub](https://github.com/AmrAbuElyazid/Hop-browser/releases/latest/download/appcast.xml) | Release builds check hourly and download updates from GitHub Releases (redirected to GitHub's asset host, `githubusercontent.com`). Checks include the Hop and Sparkle versions. System profiling is off. Change update settings in **Settings › General**. |

</details>

## Development

[Hop Agent](Docs/HopAgent.md) lets scripts and coding agents control pages through the bundled `hop` command or MCP. It uses local Unix sockets and opens no network port.

To [build from source](CONTRIBUTING.md#build-and-run), install Xcode 27 or later. These commands give Hop Debug its own tabs and history.

```sh
git clone https://github.com/AmrAbuElyazid/Hop-browser.git
cd Hop-browser
HOP_SIGN_IDENTITY=- Scripts/build.sh
open --env HOP_DATA_DIR="$HOME/Library/Application Support/Hop Dev" build/Hop.app
```

[Contributing](CONTRIBUTING.md) · [Architecture](Docs/Architecture.md) · [Roadmap](PLAN.md) · [Releasing](Docs/Releasing.md) · [Security](SECURITY.md)

## License

Hop is released under the [MIT License](LICENSE). It includes Sparkle and code adapted from [Search](https://github.com/driceroland/Search), under their own licenses: see [third-party notices](THIRD_PARTY_NOTICES.md).

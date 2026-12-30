# Changelog

All notable changes to Hop are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.7.13] - 2026-12-30

### Changed
- **macOS:** Hop now needs macOS 27. On macOS 26, 0.7.12 is the last version.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#100](https://github.com/AmrAbuElyazid/Hop-browser/pull/100)

### Security
- **Agents:** An agent can't read or click a page it's blocked from while the next page in that tab
  loads, whether that's a site on **Blocked Domains** or a file you haven't approved. See
  [GHSA-rwrh-m2ff-754f](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-rwrh-m2ff-754f).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#203](https://github.com/AmrAbuElyazid/Hop-browser/pull/203),
  reported by [@ahmed-hassan19](https://github.com/ahmed-hassan19)
- **Agents:** Pause, Resume and Stop on a tab act on every agent that used it, not only the last one.
  Until you press Resume or Stop, no other agent can see the tab, use it or put another tab in front
  of it. A tab that several agents use opens a file only if each of them is approved for it. See
  [GHSA-6hgc-56f5-x64x](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-6hgc-56f5-x64x).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#204](https://github.com/AmrAbuElyazid/Hop-browser/pull/204),
  reported by [@ahmed-hassan19](https://github.com/ahmed-hassan19)
- **Agents:** A command that's still running when you pause gives nothing back to the agent, and
  console and network capture stops until you press Resume. See
  [GHSA-wr2c-mhvx-5jpm](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-wr2c-mhvx-5jpm).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#205](https://github.com/AmrAbuElyazid/Hop-browser/pull/205)
- **Agents:** A domain is blocked however you write it, such as `bücher.de`, `localhost:8080` or a
  whole address. Anything that isn't a domain is refused, in Settings and by `hop --deny-domain` and
  `hop --allow-domain`, and `--allow-domain` takes a domain on its own, with no port or path. See
  [GHSA-vq38-vhx2-4qvq](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-vq38-vhx2-4qvq).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#202](https://github.com/AmrAbuElyazid/Hop-browser/pull/202),
  reported by [@ahmed-hassan19](https://github.com/ahmed-hassan19)

## [0.7.12] - 2026-12-24

### Security
- **Address:** A page can no longer show another site's address and lock in the sidebar while it's
  still the one on screen. After you follow a link, the address changes once the next page starts
  to show; one you type still shows at once. See
  [GHSA-x247-j46w-4fg5](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-x247-j46w-4fg5).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#95](https://github.com/AmrAbuElyazid/Hop-browser/pull/95),
  reported by [@ahmed-hassan19](https://github.com/ahmed-hassan19)
- **Address:** A page can no longer write in a window it opened while that window shows another
  site's address. The window shows `about:blank` until its own page does. See
  [GHSA-hjh9-fxg2-vmhr](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-hjh9-fxg2-vmhr).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#97](https://github.com/AmrAbuElyazid/Hop-browser/pull/97)
- **Agents:** A page can no longer close Hop, or a windowless `hop` session, while an agent waits
  for it to go idle. See
  [GHSA-qm26-rv7q-hfx8](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-qm26-rv7q-hfx8).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#93](https://github.com/AmrAbuElyazid/Hop-browser/pull/93),
  reported by [@ahmed-hassan19](https://github.com/ahmed-hassan19)
- **Agents:** An agent can't see files open in your tabs unless you approved their folder. See
  [GHSA-fgvm-fw42-94hr](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-fgvm-fw42-94hr).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#92](https://github.com/AmrAbuElyazid/Hop-browser/pull/92),
  reported by [@ahmed-hassan19](https://github.com/ahmed-hassan19)
- **Agents:** An agent can't see pages that a site on **Blocked Domains** makes in the browser,
  such as a statement in a window of its own. See
  [GHSA-jj8v-j5f6-qf6h](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-jj8v-j5f6-qf6h).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#98](https://github.com/AmrAbuElyazid/Hop-browser/pull/98)
- **Agents:** Stop and Pause end an agent's trusted click before its next press, and one click can
  be a triple click at most. See
  [GHSA-p9p9-5w4m-3rww](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-p9p9-5w4m-3rww).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#96](https://github.com/AmrAbuElyazid/Hop-browser/pull/96),
  reported by [@ahmed-hassan19](https://github.com/ahmed-hassan19)
- **Agents:** An offer to fill a saved password goes away when an agent takes the tab, and Fill no
  longer works there. See
  [GHSA-g85r-45cf-79rx](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-g85r-45cf-79rx).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#94](https://github.com/AmrAbuElyazid/Hop-browser/pull/94),
  reported by [@ahmed-hassan19](https://github.com/ahmed-hassan19)

## [0.7.11] - 2026-12-24

### Security
- **Typing:** A page can no longer take the keyboard while you're typing in the command bar, Find or
  another tab, which sent the rest of what you typed to that page. See
  [GHSA-5x25-9vf4-2q6r](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-5x25-9vf4-2q6r).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#89](https://github.com/AmrAbuElyazid/Hop-browser/pull/89)

## [0.7.10] - 2026-12-24

### Added
- **Command bar:** Moving through the results with the arrow keys shows each one's address in the
  field, where you can edit it before opening it. Back on the top result, the field has what you
  typed. Tab no longer moves the keyboard out of the field.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#85](https://github.com/AmrAbuElyazid/Hop-browser/pull/85)

## [0.7.9] - 2026-12-23

### Added
- **Downloads:** A page that starts a download by itself has to ask you first. A click or key press
  is good for one download from that site. Your answer can be remembered for the site, and changed
  under **Automatic downloads** in the panel that opens from the lock in the address bar.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#74](https://github.com/AmrAbuElyazid/Hop-browser/pull/74)
- **Tabs:** Closing a tab, split or Peek whose page has unsaved changes asks you first. ⌘W also closes
  a tab whose page keeps showing dialogs.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#75](https://github.com/AmrAbuElyazid/Hop-browser/pull/75)

### Changed
- **Tabs:** Closing a tab returns to the tab it was opened from, or shows the next one down the
  sidebar, instead of the last tab you used.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#71](https://github.com/AmrAbuElyazid/Hop-browser/pull/71)
- **View Source:** Large pages no longer make Hop pause while their source is colored.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#80](https://github.com/AmrAbuElyazid/Hop-browser/pull/80)

### Fixed
- **Peek:** Signing in through a pop-up window works from a page open in Peek, which becomes a tab
  instead of closing.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#76](https://github.com/AmrAbuElyazid/Hop-browser/pull/76)
- **Translation:** A page in a Little Hop window asks about language downloads in that window, and
  translating a second page while macOS is still asking about the first no longer leaves the first
  one stuck.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#78](https://github.com/AmrAbuElyazid/Hop-browser/pull/78)
- **Passwords:** An offer to fill in a password goes away with the Peek that asked for it. Notes from
  Translate and Cast show over the page's own window, not over a floating video.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#79](https://github.com/AmrAbuElyazid/Hop-browser/pull/79)
- **Accessibility:** VoiceOver can press folders, split tabs, Library entries, command bar results,
  finished downloads and the rows of a PDF's sidebar, and says whether a folder is open.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#81](https://github.com/AmrAbuElyazid/Hop-browser/pull/81)
- **Downloads:** Save As and Open in Preview work with very long names, including page titles in
  emoji or non-Latin scripts.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#70](https://github.com/AmrAbuElyazid/Hop-browser/pull/70)

## [0.7.8] - 2026-12-22

### Security
- **Downloads:** A site can no longer make Hop save a download as a hidden file, such as `.zshenv`,
  by starting its name with a space or a character that doesn't show. Reported by
  [@ahmed-hassan19](https://github.com/ahmed-hassan19). See
  [GHSA-2jjp-fgpf-xmp3](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-2jjp-fgpf-xmp3).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#67](https://github.com/AmrAbuElyazid/Hop-browser/pull/67)
- **Downloads:** A site can no longer disguise a download as another kind of file, such as a script
  that looks like a PDF, with line breaks, right-to-left controls or blank characters in its name.
  See [GHSA-fgrh-mj7w-f8xm](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-fgrh-mj7w-f8xm).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#68](https://github.com/AmrAbuElyazid/Hop-browser/pull/68)

## [0.7.7] - 2026-12-22

### Fixed
- **Downloads:** A file whose name is too long for the disk, such as an export named after a long
  document title, saves under a shortened name that keeps its extension, instead of failing.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#62](https://github.com/AmrAbuElyazid/Hop-browser/pull/62)
- **Downloads:** A link that turns out to be a file to save no longer leaves an empty tab, split
  pane or Peek behind.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#64](https://github.com/AmrAbuElyazid/Hop-browser/pull/64)
- **Links:** Links opened in a new tab, a split or Peek send the same `Referer` as a plain click,
  so sites that check it no longer refuse them.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#65](https://github.com/AmrAbuElyazid/Hop-browser/pull/65)
- **Search:** Right-click › "Search with …" on selected text searches in a new Hop tab, with the
  search engine chosen in Settings › Browsing, instead of opening Safari.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#63](https://github.com/AmrAbuElyazid/Hop-browser/pull/63)

## [0.7.6] - 2026-12-22

### Security
- **Hop Agent:** Live agents can no longer see or use a tab that's open on one of your Blocked
  Domains (Settings › Agents), whether it was open before the session or got there since, and a
  `download` link can't fetch from a blocked domain either. See
  [GHSA-6p28-f3xj-9cwf](https://github.com/AmrAbuElyazid/Hop-browser/security/advisories/GHSA-6p28-f3xj-9cwf).
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#59](https://github.com/AmrAbuElyazid/Hop-browser/pull/59)

## [0.7.5] - 2026-12-22

### Changed
- **Pages:** The right-click menu for links, on pages and in the JSON viewer, starts with "Open
  Link in New Tab", as in Safari. The plain "Open Link" is gone: click the link to open it.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#55](https://github.com/AmrAbuElyazid/Hop-browser/pull/55)

## [0.7.4] - 2026-12-20

### Added
- **Downloads:** Settings › General › File download location chooses where downloads are saved:
  your Downloads folder, another folder, or a save panel for each download, where you pick the
  folder and name and Cancel stops the download.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#51](https://github.com/AmrAbuElyazid/Hop-browser/pull/51)

### Changed
- **Agents:** The hop skill for coding agents is shorter and sends agents to `hop help` for every
  command and flag, so it stays accurate as Hop changes. Settings › Agents shows an installed
  skill as out of date until you update it there or with `hop skill install`.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#52](https://github.com/AmrAbuElyazid/Hop-browser/pull/52)
- **Tests:** The unit tests never touch your real Hop data or home folder, wait for conditions
  instead of fixed pauses, and cover more of the CLI, security checks and models. The UI driver
  and `.hop` scripts are more reliable.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#38](https://github.com/AmrAbuElyazid/Hop-browser/pull/38), [#39](https://github.com/AmrAbuElyazid/Hop-browser/pull/39) and [#41](https://github.com/AmrAbuElyazid/Hop-browser/pull/41)
- **Contributing:** Commits, branches and pull request titles follow Conventional Commits, and
  `AGENTS.md` sums up the rules for coding agents. CI checks PR titles, shell scripts and `.hop`
  scripts on Linux, and caches builds so pull requests finish sooner.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#37](https://github.com/AmrAbuElyazid/Hop-browser/pull/37) and [#40](https://github.com/AmrAbuElyazid/Hop-browser/pull/40)

### Fixed
- **Downloads:** CSV, PDF and other files that sites download through a hidden frame, such as
  Google Sheets and Docs exports, now save instead of doing nothing.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#43](https://github.com/AmrAbuElyazid/Hop-browser/pull/43)
- **Agents:** Settings › Agents › Agent Skills shows whether the skill is installed or out of
  date, and confirms each install.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#47](https://github.com/AmrAbuElyazid/Hop-browser/pull/47)

## [0.7.3] - 2026-12-17

### Changed
- **Library:** `⌘F` searches the Library, as it searches Settings in Settings.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#33](https://github.com/AmrAbuElyazid/Hop-browser/pull/33)
- **Building:** `Scripts/build.sh` removes the app when signing fails, instead of leaving one
  that macOS refuses to open.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#27](https://github.com/AmrAbuElyazid/Hop-browser/pull/27)
- **Tests:** The unit tests fail instead of hanging when a page doesn't load, the copy on select
  test no longer fails on slow CI runs, and CI stops the unit tests after 20 minutes.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#29](https://github.com/AmrAbuElyazid/Hop-browser/pull/29), [#30](https://github.com/AmrAbuElyazid/Hop-browser/pull/30) and [#31](https://github.com/AmrAbuElyazid/Hop-browser/pull/31), and [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#32](https://github.com/AmrAbuElyazid/Hop-browser/pull/32)

### Fixed
- **Find:** Pressing `⌘F` or choosing Edit › Find… while the find bar is open puts the cursor
  back in it, with its text selected.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#28](https://github.com/AmrAbuElyazid/Hop-browser/pull/28)
- **Find:** Over a sheet, Find no longer opens the find bar on the page behind it.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#33](https://github.com/AmrAbuElyazid/Hop-browser/pull/33)

## [0.7.2] - 2026-12-16

### Added
- **Copy on select:** Settings › Browsing › Copy text as you select it copies text on a page as
  soon as you select it with the mouse. It's off by default.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#16](https://github.com/AmrAbuElyazid/Hop-browser/pull/16)

### Changed
- **Updates:** Hop now checks GitHub Releases for updates instead of amr.sh.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#24](https://github.com/AmrAbuElyazid/Hop-browser/pull/24)

## [0.7.1] - 2026-12-16

### Added
- **Pinned tabs:** When you leave a pinned page, a small dot appears on its site icon. Hover
  over the icon and click the return arrow to go back to the address you pinned, even in
  Split View.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#17](https://github.com/AmrAbuElyazid/Hop-browser/pull/17)
- **Folders:** Collapsing a folder that contains your current tab highlights the folder and
  shows the tab's site icon beside the item count.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#17](https://github.com/AmrAbuElyazid/Hop-browser/pull/17)
- **Page zoom:** Zooming or resetting the zoom briefly shows the percentage at the bottom of
  the pane. After a pinch, it includes the extra magnification.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#17](https://github.com/AmrAbuElyazid/Hop-browser/pull/17)
- **License:** Hop is open source under the [MIT License](LICENSE). `SECURITY.md` says how to
  report a security problem privately.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#15](https://github.com/AmrAbuElyazid/Hop-browser/pull/15)

### Changed
- **Sidebar:** A single chevron beside the space name collapses or expands the top-level
  folders, in place of the double chevrons.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#17](https://github.com/AmrAbuElyazid/Hop-browser/pull/17)
- **Building:** Building Hop needs Xcode 26.4 or later. Pull requests are tested and built in CI.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#15](https://github.com/AmrAbuElyazid/Hop-browser/pull/15)

### Fixed
- **Page zoom:** Zooming in Reader or Page Source changes the document you're looking at and
  leaves the site's saved zoom alone.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#17](https://github.com/AmrAbuElyazid/Hop-browser/pull/17)
- **License:** The notice for code adapted from [Search](https://github.com/driceroland/Search)
  is back in `THIRD_PARTY_NOTICES.md`.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#15](https://github.com/AmrAbuElyazid/Hop-browser/pull/15)

## [0.7.0] - 2026-12-16

### Added
- **Sidebar:** Click the space name to switch or edit spaces. The double chevrons collapse
  or expand the top-level folders and keep nested folders as you left them.
- **Sidebar:** Hover over a tab to pin or unpin it. A split button beside New Tab opens a
  page alongside the current one.
- **Sidebar:** Today shows how many unpinned tabs are in the space. Hover over it and choose
  Archive… to archive them all, after a confirmation.
- **Sidebar:** The link button beside the address copies the URL, and a checkmark confirms it.
- **Docs:** A user guide and separate guides to Hop Agent, the architecture and releasing.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#12](https://github.com/AmrAbuElyazid/Hop-browser/pull/12)

### Changed
- **Spaces:** Empty spaces open on an illustrated landscape in the space's colour. Start
  typing to search or enter an address.
- **Command bar:** Page titles and addresses are on separate lines, with a hint about what
  Return will do.
- **Settings:** All seven panes have a new layout, with aligned controls and descriptions
  beneath their labels. Settings also opens from a gear at the bottom of the sidebar.
- **Sidebar:** Hop works out where a dragged tab will land faster, especially in spaces with
  many tabs and split views.

## [0.6.3] - 2026-12-16

### Added
- **Settings:** Search from the field at the top of the sidebar, or with `⌘F` or Edit › Find….
  Picking a result opens its pane with the setting marked. Search also knows other words for
  settings, such as "pip" for floating videos.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#11](https://github.com/AmrAbuElyazid/Hop-browser/pull/11)
  and [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#13](https://github.com/AmrAbuElyazid/Hop-browser/pull/13)

## [0.6.2] - 2026-12-16

### Added
- **Page zoom:** Settings › Browsing › Page zoom sets the zoom every site opens at, from 50%
  to 300%. It starts at 100%, and open tabs follow when you change it.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#9](https://github.com/AmrAbuElyazid/Hop-browser/pull/9)

### Changed
- **Page zoom:** `⌘0`, and Reset in the site's settings, go back to the default zoom you
  chose. `⌘+` and `⌘−` still set a zoom for one site. PDFs and the JSON viewer keep their own
  Actual Size.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#9](https://github.com/AmrAbuElyazid/Hop-browser/pull/9)

## [0.6.1] - 2026-12-16

### Added
- **JSON viewer:** Select text in the tree by dragging across rows, double-clicking a key or
  value, or triple-clicking a row. Shift-click extends the selection, `⌘A` selects everything
  and Escape clears it.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#10](https://github.com/AmrAbuElyazid/Hop-browser/pull/10)
- **JSON viewer:** `⌘C` copies the selection as indented JSON, without the item numbers and
  counts the tree adds. A closed object or array selected whole is copied in full.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#10](https://github.com/AmrAbuElyazid/Hop-browser/pull/10)

### Fixed
- **JSON viewer:** Copying very large values no longer freezes Hop. Big copies are made in the
  background, and anything over 100 MB is refused with a notice.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#10](https://github.com/AmrAbuElyazid/Hop-browser/pull/10)

## [0.6.0] - 2026-12-16

### Added
- **JSON viewer:** JSON pages open in Hop's own viewer, as a tree you fold with clicks or the
  arrow keys, with a path bar that shows where you are. Plain text that turns out to be JSON,
  like raw files on GitHub, opens in it too. Settings › Browsing › Open JSON in Hop's viewer
  turns it off.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#8](https://github.com/AmrAbuElyazid/Hop-browser/pull/8)
- **JSON viewer:** Right-click a value to copy it, its path or its jq path. The bar copies the
  whole file, formatted or minified, and collapses or expands everything.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#8](https://github.com/AmrAbuElyazid/Hop-browser/pull/8)
- **JSON viewer:** Find (`⌘F`) searches keys and values, including ones inside closed objects.
  The viewer has its own text size, Raw shows the text as the server sent it, and Save As
  saves it unchanged.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#8](https://github.com/AmrAbuElyazid/Hop-browser/pull/8)
- **JSON viewer:** A file that isn't valid JSON says what's wrong, with the line and column.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#8](https://github.com/AmrAbuElyazid/Hop-browser/pull/8)
- **JSON viewer:** Files up to half your Mac's memory open in the viewer, and larger ones
  download as usual. A 5 GB file is indexed in under a second.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#8](https://github.com/AmrAbuElyazid/Hop-browser/pull/8)

## [0.5.3] - 2026-12-15

### Added
- **Docs:** A contributing guide, and templates for issues and pull requests.
  by [@AmrAbuElyazid](https://github.com/AmrAbuElyazid) in [#2](https://github.com/AmrAbuElyazid/Hop-browser/pull/2)

### Changed
- **Spaces:** A new space you don't name is called after its profile ("Work", then "Work 2")
  instead of "Space 2". The New Space sheet shows that name before you create it.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#3](https://github.com/AmrAbuElyazid/Hop-browser/pull/3)

### Fixed
- **Spaces:** New unnamed spaces no longer get the same name as another space after you've
  deleted one, and a name made only of spaces counts as no name.
  by [@ahmed-hassan19](https://github.com/ahmed-hassan19) in [#3](https://github.com/AmrAbuElyazid/Hop-browser/pull/3)

## [0.5.2] - 2026-12-15

### Added
- **Hop Agent:** `hop mcp` has 24 tools, up from 17. The new ones are `browser_hover`,
  `browser_check`, `browser_upload`, `browser_dialog`, `browser_pdf` (read-only),
  `browser_cookies` and `browser_debug`. `browser_tabs` gains `show`, and error hints are
  worded for MCP.
- **Hop Agent:** Text output for `cookies`, `pdf outline`, `pdf fields`, `show` and
  `dialog --clear`.
- **Hop Agent:** Snapshots include text from `<frameset>` pages and visible `<iframe>`s.

### Changed
- **Hop Agent:** Screenshots default to 1× logical pixels. `--retina` takes them at full
  resolution.
- **Hop Agent:** `wait --url` waits for the new document to be parsed before it returns.
- **Hop Agent:** `--timeout` and `--idle-timeout` are checked upfront. Startup policy flags are
  rejected on running sessions and on commands that don't start one.

### Fixed
- **Hop Agent:** `click --trusted` reliably reaches pages in headless sessions and in live Hop
  windows in the background. In live Hop, trusted input needs a visible, uncovered window.
- **Hop Agent:** `back` and `forward` work when WebKit restores a page from its back-forward
  cache.
- **Hop Agent:** Snapshots handle Shadow DOM `<slot>`s, keep plain-text `<li>` elements and
  respect `--depth` with `snapshot -i`.
- **Hop Agent:** The console keeps uncaught error messages, and `split` handles unknown tab IDs.

### Security
- **Hop Agent:** `hop debug on` and `--debug` now require consent in live Hop.

## [0.5.1] - 2026-12-15

### Fixed
- **Sidebar:** Long tab titles sweep at a steady reading speed instead of going faster the
  longer they are.
- **Sidebar:** Moving the pointer away mid-sweep glides the title back to its start instead of
  flashing blank and sweeping backwards.

## [0.5.0] - 2026-12-15

### Added
- **Hop Agent:** A bundled `hop` command-line tool for scripts and coding agents. Install it
  from Hop › Install Command Line Tool…; Homebrew installs it automatically.
- **Hop Agent:** Headless sessions open, read and control pages in isolated WebKit sessions,
  without touching your own browsing data.
- **Hop Agent:** `hop connect --live` and `hop mcp --live` let an agent you approve work inside
  Hop. Live control is off by default in Settings › Agents, asks for consent and starts in an
  Agent Space of its own. Controlled tabs show a Pause / Stop pill, and idle sessions expire.
  Agents never see private windows, passwords or passkeys.
- **Hop Agent:** `hop mcp` is a stdio MCP server for Claude Code, Codex, Cursor and other MCP
  hosts, with experimental WebMCP tool discovery.
- **Pages:** Hovering a link shows its destination in the bottom-left corner of the page. The
  pill moves out of the way as the pointer approaches.

### Changed
- **Sidebar:** Long tab titles fade at the edge instead of ending in an ellipsis, and glide
  across to show the rest when you hover. With Reduce Motion on, a tooltip shows the title.
- **Pages:** Password offers, site permission prompts and the agent banner share one card
  design over the page, in place of modal sheets.

## [0.4.2] - 2026-12-14

### Fixed
- **Pages:** Hop could quit unexpectedly if you went back, went forward or followed a link to
  another site right after a pinch-to-zoom or two-finger double-tap.

## [0.4.1] - 2026-12-13

### Added
- **Picture in Picture:** A Minimize button slides the video off the side of the screen and
  leaves a small tab, while the video keeps playing. Click the tab to bring it back, or drag
  it along the edge.
- **Picture in Picture:** The window's edges show resize pointers, even while you're using
  another app.

### Changed
- **Sidebar:** A hidden sidebar slides out only once the pointer rests at the window's left
  edge, not every time it passes by.

### Fixed
- **Picture in Picture:** Sites' search boxes, such as YouTube's, no longer open over the video.

## [0.4.0] - 2026-12-08

### Added
- **Media:** A mini-player at the bottom of the sidebar controls background tabs playing sound,
  with Play/Pause, Mute and Dismiss.
- **Media:** Every tab has a mute button, and Settings has an autoplay policy.
- **Media:** Space, K, J, L, M and the arrow keys control inline videos, except while you're
  typing in a field.
- **Picture in Picture:** Buttons to skip back or forward 10 seconds.
- **Tabs:** Duplicate Tab.
- **Tabs:** A rolling backup of your open spaces and tabs, which Hop recovers from
  automatically.
- **Tabs:** Tabs and favorites show a loading ring on slower loads.
- **Downloads:** The Downloads button shows progress, a pulse when a download starts and a
  checkmark when it finishes.

### Changed
- **Tabs:** Switching between recent tabs in a space is instant. Up to six stay warm in the
  background.
- **Tabs:** Sleeping tabs show a snapshot while they wake, and keep their `sessionStorage` and
  inner scroll positions.
- **Tabs:** Tabs with open dialogs, or with drafts in an iframe or a split companion, stay
  awake. Paused videos and audio stay awake for two hours before sleeping or archiving.
- **Profiles:** Session cookies survive quitting Hop and network restarts, per profile and never
  for private windows.
- **Spaces:** Two-finger swipes between spaces are elastic, and the current space's dot becomes
  a capsule.
- **Interface:** One set of springs drives animation across the sidebar, the `⌃Tab` switcher and
  the command bar. It respects Reduce Motion and Low Power Mode.
- **Interface:** The window has a subtle grain, and site icons that would blend into the
  background get a contrast plate.
- **Performance:** History loads and indexes off the main thread, resizing the sidebar no longer
  redraws its list, and window blur is skipped behind opaque pages.

### Fixed
- **Media:** Fullscreen videos stay intact when you switch tabs or spaces, no longer float into
  Picture in Picture, and respond to clicks while paused.
- **Media:** Shortcuts such as `⌘T`, `⌘W` and `⌘1–9` leave a fullscreen video before they run.
- **Media:** Play and pause on AirPods and headphones work reliably alongside other apps, with
  a setting to change this.
- **Windows:** Escape no longer takes the window out of full screen.
- **Pages:** Hop detects and recovers unresponsive pages.

## [0.3.1] - 2026-12-08

### Changed
- **Spaces:** A space with no tab open shows a single address field. Click it or start typing,
  and the command bar opens in its place with what you typed.
- **Command bar:** The command bar (`⌘T`, `⌘L`) opens in the middle of the page instead of near
  the top of the window.

## [0.3.0] - 2026-12-03

### Added
- **Pages:** A page that can't open says why, with Try Again. It used to stay blank.
- **Pages:** A page with something you typed asks before you leave it.
- **Pages:** Sites that ask for a name and password before showing anything get a sign-in sheet.
- **Pages:** A page that keeps showing alerts can be told to stop.
- **Tabs:** Drag a tab out of the window to open it in a new window, or onto your favorites to
  add it there.

### Changed
- **Picture in Picture:** Videos float in Hop's own window. Drag it anywhere, or resize it from
  any edge or corner. It opens where you left it, has buttons for close, back to the tab, play
  or pause, and sound, and floats over full-screen apps.
- **Picture in Picture:** Sites' own Picture in Picture buttons and videos embedded from other
  sites use Hop's window. If you stay on the video's tab, it shows a Bring Back button.
- **Command bar:** `⌘T` lists matching favorites and pinned tabs ahead of search suggestions.
- **Split View:** `⌃⇧-` takes the pane you're in out of a split and leaves the rest together.
- **Spaces:** Delete Space asks first and sends the space's open tabs to the Library.
- **Moving over:** Imports include the latest history, passwords and cookies from Arc, Chrome
  and Dia even while they're open.
- **Performance:** Hop saves in the background, and only when something changed.

### Fixed
- **Media:** Closing a tab or window stops whatever it was playing, private windows included.
- **Tabs:** A background tab can no longer stop Hop with an alert.
- **Tabs:** A tab with something typed and not yet sent isn't put to sleep or archived.
- **Pages:** A page that keeps crashing no longer reloads forever.
- **Command bar:** Typing an email address searches for it.
- **Data:** A saved file that can't be read is never replaced with an empty one.
- **Translate:** Long pages translate faster.

### Security
- **Reader and PDFs:** Links can't open local files or run scripts.
- **Pages:** Frames from other sites can't ask for your location.
- **Passwords:** A copied password is hidden from clipboard managers.

## [0.2.12] - 2026-12-03

### Fixed
- **Sidebar:** Hop could quit unexpectedly while the sidebar was hidden, if the pointer left the
  window while an alert was up.

## [0.2.11] - 2026-11-30

### Changed
- **Sidebar:** Keeping a peeking sidebar open settles it where it is, instead of closing it and
  sliding it in again.

### Fixed
- **Sidebar:** Showing the hidden sidebar no longer animates your favorites into place each time.

## [0.2.10] - 2026-11-28

### Fixed
- **Little Hop:** Open in Hop brings the page into the main window as it is, instead of a grey,
  empty page.

## [0.2.9] - 2026-11-28

### Changed
- **Favorites:** In a narrow sidebar the grid uses more, smaller tiles so every favorite shows.
  It scrolls only when there are too many even for those.

## [0.2.8] - 2026-11-28

### Added
- **Shortcuts:** Change any command's shortcut in Settings › Shortcuts, or give one to a command
  that has none, like Translate or Edit Space. If another command had those keys, they move
  over, and Settings says which.
- **Default browser:** Settings › General shows whether Hop is your default browser, with a Make
  Default button. Links from other apps and web pages saved on your Mac then open in Hop.

### Changed
- **Settings:** A sidebar of panes (General, Browsing, Tabs, Shortcuts, Passwords, Profiles)
  replaces the single long list.
- **Quitting:** `⌘Q` quits when you hold it or press it twice, and a single press shows a
  reminder. Hop › Quit and the Dock still quit at once. Settings › General turns this off.

## [0.2.7] - 2026-11-27

### Fixed
- **Windows:** Unplugging a monitor, or moving the window to a smaller screen, no longer hides
  the sidebar and cuts off the page. The window can also be made smaller by hand again.

## [0.2.6] - 2026-11-25

### Changed
- **Floating video:** Leaving a tab floats its video only when it's playing with sound, never a
  muted preview, an ad or a short looping clip.
- **Floating video:** Double-clicking the floating video goes to its tab, in whichever window or
  space it's in. A tab whose video floats is never put to sleep.

### Fixed
- **Floating video:** The floating window's buttons work, including "back to tab".
- **Site icons:** Icons brought over from Arc or another browser no longer show another site's
  icon. Wrong ones correct themselves the next time the site loads.

## [0.2.5] - 2026-11-25

### Added
- **Spaces:** Move tabs, folders, favorites and splits to another space from the right-click
  menu, the Tabs menu or the command bar, or by dragging onto a space's dot. Pages stay loaded
  when the space uses the same profile.
- **PDFs:** PDFs open in Hop's own viewer, with a toolbar and a sidebar of thumbnails or the
  table of contents. Find, zoom, print and Save As work on the PDF, and Hop remembers your place
  in each one. Locked or very large PDFs still open in Safari's viewer, as all do with the
  setting off.
- **Cast:** Cast… sends the page's video to an AirPlay device, or offers Screen Mirroring when
  there's no video to send.

### Changed
- **Translate:** Sentences stay whole across links and inline formatting, and the links still
  work. Text the page adds or changes later is translated too.

## [0.2.4] - 2026-11-24

### Added
- **Split View:** Up to three panes side by side, and several independent splits per space.
- **Split View:** Open a split by dragging a tab or favorite onto the page, with `⌥`-click or
  Open Link in Split View on a link, with `⌃⇧=`, with `⌥↩` in `⌘T`, or with Split on a Peek card.
- **Split View:** Shortcuts to separate, swap and move between panes (`⌃⇧-`, `⌃⇧\`, `⌃⇧[`, `⌃⇧]`,
  `⌃⇧1–3`).

### Changed
- **Split View:** Each split is a single row in the sidebar. Panes have a grabber for actions and
  reordering, and double-clicking a divider makes them equal.
- **Split View:** `⌃Tab` and `⌘1–9` treat a split as one stop, `⇧⌘T` puts a closed pane back in
  its split, and `⌘W` on an all-pinned split unloads it but keeps the panes paired. Panes in a
  split sleep and archive together.
- **Links:** `⌥`-click opens a link in Split View. It used to download the link.

## [0.2.3] - 2026-11-23

### Changed
- **PDFs:** A PDF's tab is named for its file. `⌘+` and `⌘−` zoom the PDF without changing the
  site's zoom, and Save As saves the PDF itself.

### Fixed
- **PDFs:** The bar with zoom, Open in Preview and download comes up whenever you move the
  pointer over a PDF, and its download button works.
- **Private windows:** A download no longer leaves its address in the file's quarantine record.

## [0.2.2] - 2026-11-23

### Fixed
- **Tabs:** `⌃Tab` works again when Hop was opened behind another app, as it is after updating.
  0.2.1 broke it.

## [0.2.1] - 2026-11-23

### Changed
- **Updates:** Settings › General says whether checking, downloading or installing an update went
  wrong, and "Checked … ago" keeps up while it's open.

### Fixed
- **Tabs:** One press of `⌃Tab` reaches a tab you just opened behind the page. It no longer
  changes tabs in the main window while a Little Hop window or Settings is in front.
- **Split View:** Closing one half of a split leaves the other half on screen instead of a blank
  window.

## [0.2.0] - 2026-11-20

### Added
- **Updates:** Hop checks for a new version once an hour, downloads it and installs it the next
  time you quit. Hop › Restart to Update installs a waiting update straight away, and Settings ›
  General turns automatic checks or installs off. Updating from 0.1.0 takes one last download by
  hand.

## 0.1.0

The first version, developed from 2026-11-17 to 2026-11-20. It has no tag.

### Added
- **Sidebar:** Spaces with their own profiles, favorites, pinned tabs in nested folders, and
  unpinned tabs that archive themselves after 12 hours unused.
- **Tabs:** Idle tabs sleep and keep their place and history. `⌃Tab` goes back through the tabs
  you've used.
- **Command bar:** Addresses, searches, suggestions, commands and archived tabs in one field.
- **Moving over:** Import spaces, pinned tabs, folders, favorites, history, archived tabs,
  passwords and sign-ins from Dia and Arc.
- **Windows:** Several main windows over the same spaces, private windows that keep site data
  only in memory, and Little Hop for links from other apps.
- **Pages:** Peek, Split View, Reader, floating video, Find, on-device translation, printing, page
  source, and saving as a web archive, page source or PDF.
- **Library:** Archived tabs and history by day.
- **Passwords:** Saving and filling from the login Keychain.
- **Privacy:** A built-in ad and tracker blocker, and settings per site for the blocker, zoom,
  camera, microphone and location.

[0.7.13]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.12...v0.7.13
[0.7.12]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.11...v0.7.12
[0.7.11]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.10...v0.7.11
[0.7.10]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.9...v0.7.10
[0.7.9]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.8...v0.7.9
[0.7.8]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.7...v0.7.8
[0.7.7]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.6...v0.7.7
[0.7.6]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.5...v0.7.6
[0.7.5]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.4...v0.7.5
[0.7.4]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.3...v0.7.4
[0.7.3]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.2...v0.7.3
[0.7.2]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.6.3...v0.7.0
[0.6.3]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.6.2...v0.6.3
[0.6.2]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.6.1...v0.6.2
[0.6.1]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.6.0...v0.6.1
[0.6.0]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.5.3...v0.6.0
[0.5.3]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.5.2...v0.5.3
[0.5.2]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.4.2...v0.5.0
[0.4.2]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.12...v0.3.0
[0.2.12]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.11...v0.2.12
[0.2.11]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.10...v0.2.11
[0.2.10]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.9...v0.2.10
[0.2.9]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.8...v0.2.9
[0.2.8]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.7...v0.2.8
[0.2.7]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.6...v0.2.7
[0.2.6]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.5...v0.2.6
[0.2.5]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.4...v0.2.5
[0.2.4]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.3...v0.2.4
[0.2.3]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.2...v0.2.3
[0.2.2]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/AmrAbuElyazid/Hop-browser/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/AmrAbuElyazid/Hop-browser/releases/tag/v0.2.0

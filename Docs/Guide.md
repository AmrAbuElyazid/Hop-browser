# Using Hop

[Keyboard shortcuts](#keyboard-shortcuts) · [Site settings](#site-settings) · [Where your data is stored](#where-your-data-is-stored)

## Moving from Arc or Dia

Choose **File › Move Over from Dia or Arc…**. Pick a browser and check what you want to copy. Hop can import your sidebar, history, archived tabs, passwords and sign-ins. Your open tabs stay in the original browser. Run the import again to add anything new. Once a profile's sign-ins have come over, running it again keeps the ones Hop has. Passwords already saved in Hop are always kept.

Hop keeps Arc's spaces and nested folders. For Dia, each top-level folder on the bookmarks bar becomes a space, and pinned tabs become favorites. macOS may ask for permission to read Dia's pins or import saved passwords and sign-ins. Some sites will ask you to sign in again.

If you have several Hop profiles, choose where the browser's main profile should go. Hop remembers your choice and matches other profiles by name.

## The sidebar

Click the space name to switch or edit spaces. You can also swipe two fingers across the sidebar or click a space dot. Each space has its own folders, pinned tabs and favorites. Two spaces that use the same profile share cookies, sign-ins and history. Choose different profiles to keep them separate.

- New tabs open at the bottom of **Today**, so the tabs above keep their `⌘1` to `⌘8` shortcuts. Drag a tab to move it.
- Hover over a tab and click the pin, or drag it above **Today**. Drag it back down to unpin it. An unpinned tab gets the full time in **Today** before it’s archived, however long ago you last opened it.
- A dot on a pinned tab’s icon means you’ve left the page you pinned. Hover over the icon and click the return arrow, or right-click the tab and choose **Back to Pinned Page**. Unloading the tab also resets it to the original address. Press `⇧⌘T` to go back to the page you were on.
- A dotted ring around a tab’s icon means the tab is asleep. Click the tab to wake it. The minus on a pinned tab unloads its page, so a sleeping one doesn’t have it.
- `⇧⌘T` also brings back a pinned tab or favorite you removed, in the same place.
- Right-click a tab and choose **Add to Favorites** to put its icon at the top. Drag the icons to reorder them, or drag one down into the list to pin it, file it in a folder or move it to Today.
- Right-click a tab in Today and choose **Close Other Tabs** to close the rest of Today in this space. Pinned tabs and favorites stay, and so does any split with one in it. If the tab is in a split, the whole split stays. A page that warns you about unsaved changes asks first, even in Peek. If you choose **Stay**, none of the tabs close. Press `⇧⌘T` to bring the closed tabs back one at a time, up to 100 of them.
- Use the folder button beside the space name to create a folder. The chevron beside it collapses or expands the top level, keeping nested folders as you left them. When a folder hides the current tab, Hop highlights the folder and shows the tab’s icon beside the item count.
- Drop a tab on a folder to file it. Hover to open a closed folder. Drag left or right at the end of a folder to change the nesting level. Deleting a folder moves its tabs to Today, in the same order. Press Escape while dragging to put back what you’re carrying.
- Drag a link from a page, or a file from Finder, into the list to open it as a tab where you let go. Web links work, and so do files Hop can show, such as web pages, PDFs, images, text, audio and video.
- Drag a tab, folder, favorite or split onto a space dot to move it. You can also use **Tabs › Move to Space** for the current tab or split.

<img src="../.github/assets/pinned-tabs.webp" width="524" alt="A dot marks the Earth tab after navigating away from its pinned page. With Missions collapsed, the highlight and NASA icon move to the folder.">

Click the link button beside the address to copy the page’s link. The gear at the bottom opens Settings.

Press `⌘S` to hide the sidebar. Move the pointer to the left edge to see it over the page. Making a new folder brings it back while you type the name.

With **Reduce Motion** on in macOS, the sidebar and split panes change place without sliding, and Peek and the download card fade in.

### Finding a tab

Press `⌘T` and type a title or address. The command bar searches open tabs, history and the archive. It also runs commands. Try typing `reader`, `split` or `new window`. Press `↓` and `↑` to go through the results. The field shows each one's address, which you can edit before pressing `↩`. Back on the top row, it shows what you typed. You can turn off address completion and search suggestions separately in **Settings › Browsing**.

A name with a common file ending, such as `node.js` or `package.json`, is a search. Other endings open as a site, including `.sh` and `.md`, which are real domains too. A one-word name with a port (`nas:5000`), an IP address (`192.168.1.20` or `[::1]`) or a `.localhost` name opens over HTTP. Type `http://` or `https://` first to open anything as an address. An address that starts that way can have spaces after the site's name.

By default, background tabs sleep after 30 minutes. Hop keeps their scroll position and back and forward history. Tabs playing audio or using the camera stay awake.

A page that asks for a name and password before it opens waits in the background and asks when you go to its tab. A page that stops working loads again by itself. If that happens three times in a minute, Hop stops and shows a card with **Try Again**.

Hover over **Today** and click **Archive…** to archive all unpinned tabs in this space. **Tabs › Archive Today’s Tabs** and the command bar do the same, and all three ask first. By default, Hop archives individual unpinned tabs after 12 hours of inactivity. Change either timer in **Settings › Tabs**. To browse the archive and history by day, open the Library with `⌘Y` and double-click an entry to reopen it. History includes the pages you visit inside sites that move between pages without reloading. Scroll down for older history. Press `⌘F` there to search it: history lists the best match first, and `↩` opens the first result. `↓` moves into the list, where the arrow keys choose an entry and `↩` opens it. You can clear the last hour of history, today's history or all of it.

### Links and Split View

![Hop showing NASA's Earth and Moon pages side by side in a single split](../.github/assets/split-view.webp)

| Gesture | Result |
| --- | --- |
| Shift-click a link | Preview it in Peek. Choose **Open in Tab** to keep it. |
| Option-click a link | Open it beside the current page in Split View. |
| Command-click or middle-click a link | Open a background tab. Add Shift to switch to it. |
| Right-click a link | Open it in a new tab, Split View, a new window or a private window. |
| Right-click selected text | Choose **Search with** to search for it in a new tab, using the search engine in **Settings › Browsing**. |
| Middle-click a tab | Close it. If it was active, Hop returns to the tab it was opened from, or shows the next one down (the one above if it was last). |

Links from a pinned tab to another site open in Peek by default. Change this in **Settings › Tabs**. A mouse's side buttons go back and forward in the pane under the pointer. Hold or right-click **Back** or **Forward** for a list of up to 12 pages, nearest first, and choose one to go straight to it. Option-click **Reload** to reload without the cache. A page that warns you about unsaved changes asks before you close its tab, and before Archive Tab or Archive Today’s Tabs archives it. If you choose **Stay** while archiving all of Today, none of its tabs are archived.

Click the split button next to **New Tab** to choose a page to open alongside the current one. You can also drag a tab or favorite onto the page to add or replace a pane. Each split holds up to three panes and takes one row in the sidebar. You can keep several splits in a space.

Drag a divider to resize the panes or double-click it to make them equal. Drag the handle at the top of a pane sideways to reorder it, or into the sidebar to separate it. **Separate Tab** takes one tab out of its split, and **Separate Tabs** ends the split. Both keep the tabs open. `⇧⌘T` restores a closed pane to its split. Closing a split of pinned tabs leaves the group together, and `⇧⌘T` returns each pane to the page it was on.

## Windows

Regular windows share spaces, pins and favorites. Each window has its own unpinned tabs and loads its own copy of each pinned page. Closing a window archives its unpinned tabs. Quitting Hop keeps the windows for next time.

Hold `⌘Q` or press it twice to quit. To quit with one press, turn off **Hold ⌘Q to quit** in **Settings › General**. The menu and Dock quit immediately.

**Settings › General › Make Default** asks macOS to open links in Hop. Links from other apps open in a small window called Little Hop. Press `⌘O` to move the page to the main window. You can turn off Little Hop in General. The find bar and the password card stay in the window whose page they're for.

Each private window has its own temporary site data. Hop skips history, address completion and search suggestions there. Closing the window discards the session. Files you download are kept.

## Reading and saving pages

- **Find** (`⌘F`) shows which match you're on and how many there are, such as "2 of 5". After the last match it starts again at the first. Past 1,000 matches it says "More than 1,000". It works the same in Reader, page source, PDFs and JSON. PDFs in WebKit's viewer show no count.
- **Reader** shows the article with page scripts disabled. The **A** buttons at its top change the text size and keep your place. Printing while Reader is open prints the article. Sites with their own print command get `⌘P` first.
- **Translate** uses macOS on your Mac and translates into your preferred language. macOS may offer to download a language first. Hop keeps translating new text and skips code and form fields. Choose **Show Original** to switch back.
- **View › Cast…** opens AirPlay for the page's video or points you to Screen Mirroring. A playing video floats when you switch tabs. Change this in **Settings › Tabs**.
- **Save Page As** offers a web archive, page source or PDF. When the tab shows a file such as a CSV, text or an image, it saves that file under its own name. **View Page Source** shows the HTML the server returns, before scripts change the page. Press `⌘F` to search it.
- **Downloads** shows progress. Click a finished file to open it, or use its magnifying glass to show it in Finder. A file arriving from a site has a Cancel button, and one that failed or was canceled has **Try Again**, which starts it over (not for a file a form sent or a page made). Hop deletes the part that arrived of a download that stops, keeps a file you chose to replace until the new one is complete, and asks before quitting in the middle of a download. Files go to your Downloads folder. To save them somewhere else, choose a folder with **Other…** in **Settings › General › File download location**, or choose **Ask for each download** to pick a folder and name each time. Cancel stops that download. A page that starts a download without a click from you, or several from one click, asks first.
- To copy text without pressing `⌘C`, turn on **Copy text as you select it** in **Settings › Browsing**. Hop then copies what you drag over, double-click or triple-click on web pages and in Reader. It skips text fields and editors. Each selection replaces what's on the clipboard, so it's off by default.

### PDFs and JSON

The PDF toolbar has page, zoom, rotation, download and print controls, plus **Open in Preview**. Type a page number to go there, or press `↑` and `↓` in the box to turn pages. Open the sidebar for thumbnails and the table of contents. WebKit handles locked PDFs.

In a JSON document, click an arrow to fold a value or Option-click to fold everything inside it. `⌘F` searches inside closed objects and expands them to show matches. The toolbar shows the path to the selected value, leaving out the middle of a long one. Right-click a value to copy it, its key or its path for JavaScript or jq. Selecting a whole folded object copies the full object.

**Raw** shows the original text. Hop preserves large numbers, key order and repeated keys. Invalid JSON shows the line and column of the error. The viewer accepts files up to half the Mac's memory and copies up to 100 MB at a time. Save the file for larger copies.

To use WebKit's viewer for either format, turn off the corresponding viewer in **Settings › Browsing**.

## Site settings

Click the lock by the address to control the blocker, camera, microphone, location and automatic downloads for that site, reset its zoom or clear its cookies and data.

Hop tries an `http://` address over HTTPS first. If the site doesn't answer that way, the page opens over HTTP as before. Addresses on your own network (`localhost`, IP addresses, single-word names, and names ending in `.local`, `.lan`, `.internal` or `.home.arpa`), addresses with a port number, forms sent with POST and tabs an agent is controlling are left as they are.

**Not Secure** takes the lock's place on pages opened over plain `http`, where others on the way can read or change what you see and send. Click it for the same settings. `localhost`, `.local` names and private addresses such as `192.168.1.1` don't show it.

Two more signs beside the address say why a page may look different:

- A slashed shield means the blocker is off for the site. Click it to turn the blocker back on. While the blocker is on, point at the address to see a plain shield, and click that to turn it off. It's the same switch as **Block ads and trackers** in the site's settings, and the page reloads. There is no shield in private windows, or when blocking is off for every site in **Settings › Browsing**.
- A percentage means the page isn't at its normal size. Click it to reset the zoom. PDFs show their zoom in their own toolbar instead.

Press `⌘+` or `⌘−` to zoom. The percentage appears briefly at the bottom of the page. Every open tab of the site takes the same zoom, and Hop remembers it until you press `⌘0` to return to the default set in **Settings › Browsing**. A pinch shows the combined magnification without changing the saved zoom.

Hop offers to save passwords in your login Keychain. Choose a saved login to fill it, or manage logins in **Settings › Passwords**. If a site asks for your name on one screen and your password on the next, Hop saves the name if the second screen keeps it in a field marked as a username or email. Otherwise the password is saved with no name, and Hop won't replace it with a different one. Delete it in Settings to save a new one. Hop's passkey and security key sheet requires [Apple's browser entitlement](Releasing.md#passkeys). Other builds use WebKit's WebAuthn support.

To find a setting, press `⌘F` in Settings and type a name or keyword. Try `pip` for floating videos. Press Return to jump to the first match.

## Keyboard shortcuts

These are the defaults. In **Settings › Shortcuts**, select a command and press a new shortcut. If another command used it, that command loses the shortcut. You can also assign keys to Translate, Cast, Edit Current Space, Archive Today's Tabs and Equalize Panes. Numbered shortcuts, `⌃Tab`, `⌘Q` and macOS shortcuts are fixed.

| Tabs and windows | Shortcut |
| --- | --- |
| New tab or edit the current address | `⌘T` or `⌘L` |
| Choose a result and edit its address | `↓` or `↑` in the command bar |
| Close or reopen a tab | `⌘W` or `⇧⌘T` |
| Pin or unpin a tab | `⌘D` |
| New folder or space | `⌥⌘N` or `⌃⌘N` |
| Switch space | `⌃1` to `⌃9` |
| Select a tab by position | `⌘1` to `⌘8`, or `⌘9` for the last tab |
| Previous or next tab | `⇧⌘[` or `⇧⌘]` |
| Return to the last tab | `⌃Tab`, hold Control for more |
| Show or hide the sidebar | `⌘S` |
| Library | `⌘Y` |
| New window or private window | `⌘N` or `⇧⌘N` |

| Split View | Shortcut |
| --- | --- |
| Add a pane | `⌃⇧=` or `⌥↩` in the command bar |
| Separate Tab, for the current pane | `⌃⇧-` |
| Swap panes | `⌃⇧\` |
| Focus the previous or next pane | `⌃⇧[` or `⌃⇧]` |
| Select a pane | `⌃⇧1` to `⌃⇧3` |

| Pages | Shortcut |
| --- | --- |
| Back or forward | `⌘[` or `⌘]` |
| Reload or reload without cache | `⌘R` or `⌥⌘R` |
| Copy Link | `⇧⌘C` |
| Find | `⌘F` |
| Next or previous match | `⌘G` or `⇧⌘G` |
| Zoom in, zoom out or reset | `⌘+`, `⌘−` or `⌘0` |
| Reader or floating video | `⇧⌘R` or `⇧⌘P` |
| Print or save | `⌘P` or `⇧⌘S` |
| View page source | `⌥⌘U` |
| Web Inspector, console or element picker | `⌥⌘I`, `⌥⌘J` or `⌥⌘C` |

## Where your data is stored

Hop keeps its main files in `~/Library/Application Support/Hop/`.

| Data | File or location |
| --- | --- |
| Spaces, tabs, folders, archive and settings | `state.json` and local backups `state.backup.json` and `state.pre-shrink.json` |
| History | `history-<profile>.json` |
| Site data and cookies | A WebKit store per profile. Hop also saves session cookies in `session-cookies-<store>.json` to restore sign-ins. |
| Passwords | Your login Keychain |
| Site icons | `~/Library/Caches/sh.amr.hop/favicons` |
| Update preferences | The `SU` entries in `~/Library/Preferences/sh.amr.hop.plist` |
| Pending updates | `~/Library/Caches/sh.amr.hop/org.sparkle-project.Sparkle` |
| Sleeping tab previews, PDF copies and large JSON downloads | `sh.amr.hop.sleeping`, `Hop-PDF-<process>` and `Hop-JSON-<process>` in your temporary folder. Hop removes the JSON file once it opens. |

See [what Hop connects to](../README.md#privacy) for network activity.

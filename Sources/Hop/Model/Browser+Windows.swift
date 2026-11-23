import AppKit
import WebKit

/// More main windows, as in Arc (see Library): what reaches this window from
/// the others.
extension Browser {
    /// A space's shared part changed here: the other windows hear of it.
    func sharedPartChanged(_ space: Space) {
        guard !receiving else { return }
        library.spaceChanged(space.id, in: self)
    }

    /// Another window added, removed or reordered spaces.
    func receiveSpaces(from source: Browser) {
        receiving = true
        defer { receiving = false }
        var mine = Dictionary(spaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var added: [UUID] = []
        let next = source.spaces.map { theirs in
            if let space = mine.removeValue(forKey: theirs.id) { return space }
            added.append(theirs.id)
            return Space(id: theirs.id, name: theirs.name, tint: theirs.tint, profileID: theirs.profileID, source: theirs.source)
        }
        // A space deleted there goes here too, with its pages, its peek and
        // its Little Hop windows.
        let gone = mine.values.flatMap(\.allTabIDs)
        if peek.map({ mine[$0.spaceID] != nil }) == true { closePeek() }
        for (id, tab) in littleTabs where mine[tab.spaceID] != nil { closeLittle(id) }
        for id in gone {
            if let tab = tabs[id] { teardown(tab) }
            tabs[id] = nil
        }
        spaces = next
        if space(currentSpaceID) == nil {
            currentSpaceID = spaces[0].id
            if let tab = selectedTab {
                wake(tab)
                if let split = split(of: tab) { split.tabIDs.compactMap { tabs[$0] }.forEach(wake) }
            }
        }
        receiving = false
        for id in added { receive(spaceID: id, from: source) }
    }

    /// Another window changed a space's shared parts: name, look, profile,
    /// favorites, pinned tabs. A pinned tab new to this window gets a copy of
    /// its own, asleep at its pinned page; one that's gone (unpinned or
    /// removed there) goes here too, unless it moved to another space.
    func receive(spaceID id: UUID, from source: Browser) {
        guard let theirs = source.space(id), let space = space(id) else { return }
        receiving = true
        defer { receiving = false }
        let before = space.sharedTabIDs
        space.name = theirs.name
        space.tint = theirs.tint
        space.source = theirs.source
        if space.profileID != theirs.profileID {
            // Its pages were signed in under the old profile; they come back
            // under the new one. A peek or Little Hop window from it goes.
            if peek?.spaceID == space.id { closePeek() }
            for (id, tab) in littleTabs where tab.spaceID == space.id { closeLittle(id) }
            for id in space.allTabIDs { if let tab = tabs[id] { sleep(tab) } }
            space.profileID = theirs.profileID
            if space.id == currentSpaceID { shownTabs(in: space).compactMap { tabs[$0] }.forEach(wake) }
        }
        space.favorites = theirs.favorites
        space.pinned = theirs.pinned
        let after = space.sharedTabIDs
        for id in after {
            if let tab = tabs[id] {
                tab.spaceID = space.id
                if tab.pinnedURL == nil { tab.pinnedURL = source.tabs[id]?.pinnedURL ?? tab.url }
            } else if let original = source.tabs[id] {
                let copy = BrowserTab(record: original.sharedCopy)
                copy.spaceID = space.id
                copy.favicon = original.favicon
                tabs[id] = copy
            }
        }
        let stillShared = Set(spaces.flatMap { $0.sharedTabIDs })
        for id in before.subtracting(after) {
            space.recent.removeAll { $0 == id }
            let otherHalf: BrowserTab? = {
                guard let existing = split(containing: id, in: space),
                      let slot = existing.tabIDs.firstIndex(of: id) else { return nil }
                let remaining = existing.tabIDs.filter { $0 != id }
                let neighborID = remaining.indices.contains(slot) ? remaining[slot] : remaining.last
                return neighborID.flatMap { tabs[$0] }
            }()
            space.removeFromSplits(id)
            let wasSelected = space.selectedTabID == id
            if wasSelected { space.selectedTabID = nil }
            if !stillShared.contains(id), !space.today.contains(id), let tab = tabs[id] {
                teardown(tab)
                tabs[id] = nil
            }
            if wasSelected, let next = otherHalf ?? previousTab(in: space) {
                if space.id == currentSpaceID { select(next) } else { space.selectedTabID = next.id }
            }
        }
        validateSplits(in: space)
    }

    /// The first window, or another.
    var isFirstWindow: Bool { library.main === self }

    /// ⌘N: another main window, in the space you're in; with a link, it
    /// opens there in a tab of its own.
    func openNewWindow(with url: URL? = nil, in spaceID: UUID? = nil) {
        guard let openWindow, !isPrivate else { return }
        let id = UUID()
        library.opening[id] = (spaceID ?? currentSpaceID, url)
        openWindow(id: "window", value: id)
    }

    /// At launch, the first window opens the others saved at the last quit.
    func reopenSavedWindows() {
        guard isFirstWindow, !isPrivate, let openWindow else { return }
        for record in library.windowsToRestore { openWindow(id: "window", value: record.id) }
    }
}

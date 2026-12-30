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
        // its Little Hop windows. This window's tabs in its Today go to the
        // Library, as Delete Space says.
        for space in mine.values {
            for id in space.today { if let tab = tabs[id] { archiveTab(tab, save: false, reselecting: false) } }
        }
        let gone = mine.values.flatMap(\.allTabIDs)
        if peek.map({ mine[$0.spaceID] != nil }) == true { closePeek() }
        for (id, tab) in littleTabs where mine[tab.spaceID] != nil { closeLittle(id) }
        for id in gone {
            if let tab = tabs[id] { teardown(tab) }
            tabs[id] = nil
            liveAgentServer?.tabClosed(id, in: windowID)
        }
        spaces = next
        if space(currentSpaceID) == nil {
            currentSpaceID = spaces[0].id
            closeMainFind()
            dropMainPasswordOffer()
            closePageViews()
            if let tab = selectedTab {
                wake(tab)
                if let split = split(of: tab) { split.tabIDs.compactMap { tabs[$0] }.forEach(wake) }
            }
            screenChanged(from: [], to: shownTabs(in: currentSpace))
        }
        receiving = false
        if !added.isEmpty { receive(spaceIDs: Set(added), from: source) }
    }

    /// Another window changed one or more spaces' shared parts: name, look,
    /// profile, favorites, pinned tabs. Applied as a single batch so a pinned
    /// tab or favorite moving between spaces is re-homed instead of torn down,
    /// and a cross-profile move sleeps any live copy before it can load again.
    func receive(spaceIDs: Set<UUID>, from source: Browser) {
        let pairs: [(mine: Space, theirs: Space)] = spaceIDs.compactMap { id in
            guard let theirs = source.space(id), let mine = space(id) else { return nil }
            return (mine, theirs)
        }
        guard !pairs.isEmpty else { return }

        // Phase 0: snapshot prior ownership, profiles and visible tabs before mutating.
        let shownBefore = shownTabs(in: currentSpace)
        let focusedBefore = selectedTab?.id
        var beforeShared: [UUID: Set<UUID>] = [:]
        for (mine, _) in pairs { beforeShared[mine.id] = mine.sharedTabIDs }
        var priorProfile: [UUID: UUID] = [:]
        for (id, tab) in tabs {
            if let oldSpace = space(tab.spaceID) { priorProfile[id] = oldSpace.profileID }
        }

        receiving = true
        defer { receiving = false }

        // Phase 1: apply every changed space's shared fields first.
        for (space, theirs) in pairs {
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
            }
            space.favorites = theirs.favorites
            space.pinned = theirs.pinned
        }

        // Phase 2: reconcile all present shared tabs once every space is up to date.
        let stillShared = Set(spaces.flatMap(\.sharedTabIDs))
        let allToday = Set(spaces.flatMap(\.today))
        for (space, _) in pairs {
            for id in space.sharedTabIDs {
                if let tab = tabs[id] {
                    if let oldProfile = priorProfile[id], oldProfile != space.profileID, tab.isAwake {
                        sleep(tab)
                    }
                    tab.spaceID = space.id
                    if tab.pinnedURL == nil { tab.pinnedURL = source.tabs[id]?.pinnedURL ?? tab.url }
                } else if let original = source.tabs[id] {
                    let copy = BrowserTab(record: original.sharedCopy)
                    copy.spaceID = space.id
                    copy.favicon = original.favicon
                    tabs[id] = copy
                }
            }
        }

        // Phase 3: handle removals (before - after) per changed space.
        for (space, _) in pairs {
            // If every member of a split in this space moved together to one
            // destination space, carry the split record along with them.
            var remainingSplits: [SplitRecord] = []
            for split in space.splits {
                let destinations = Set(split.tabIDs.compactMap { tabs[$0]?.spaceID })
                if destinations.count == 1, let destID = destinations.first, destID != space.id,
                   let dest = self.space(destID), split.tabIDs.allSatisfy({ dest.allTabIDs.contains($0) }) {
                    if !dest.splits.contains(where: { $0.id == split.id }) { dest.splits.append(split) }
                } else {
                    remainingSplits.append(split)
                }
            }
            if remainingSplits != space.splits { space.splits = remainingSplits }

            let removed = beforeShared[space.id, default: []].subtracting(space.sharedTabIDs)
            guard !removed.isEmpty else { continue }
            var wasSelectedRemoved = false
            var preferredNext: BrowserTab?
            for id in removed {
                space.recent.removeAll { $0 == id }
                let otherHalf: BrowserTab? = {
                    guard let existing = split(containing: id, in: space),
                          let slot = existing.tabIDs.firstIndex(of: id) else { return nil }
                    let remaining = existing.tabIDs.filter { $0 != id && !removed.contains($0) }
                    guard !remaining.isEmpty else { return nil }
                    let neighborID = remaining.indices.contains(slot) ? remaining[slot] : remaining.last
                    return neighborID.flatMap { tabs[$0] }
                }()
                space.removeFromSplits(id)
                if space.selectedTabID == id {
                    space.selectedTabID = nil
                    wasSelectedRemoved = true
                    if preferredNext == nil { preferredNext = otherHalf }
                }
                if !stillShared.contains(id), !allToday.contains(id), let tab = tabs[id] {
                    teardown(tab)
                    tabs[id] = nil
                    liveAgentServer?.tabClosed(id, in: windowID)
                }
            }
            if wasSelectedRemoved, let next = preferredNext ?? previousTab(in: space),
               space.allTabIDs.contains(next.id) {
                space.selectedTabID = next.id
                space.visited(next.id)
            }
        }

        liveAgentServer?.tabsChangedSpace()

        // Phase 4: validate, wake what's visible, and notify floating video / page views.
        for (space, _) in pairs { validateSplits(in: space) }
        let shownAfter = shownTabs(in: currentSpace)
        for id in shownAfter {
            if let tab = tabs[id], !tab.isAwake { wake(tab) }
        }
        closePageViews(keeping: visiblePageIDs)
        if shownBefore != shownAfter {
            screenChanged(from: shownBefore, to: shownAfter, focusedLeaving: focusedBefore)
        }
    }

    #if DEBUG
    /// Checks structural invariants across spaces, tabs, splits, recency and
    /// profile data stores. Empty means every invariant holds.
    func invariantViolations() -> [String] {
        var issues: [String] = []
        var claimed: [UUID: UUID] = [:]
        for space in spaces {
            let lists: [(String, [UUID])] = [
                ("favorites", space.favorites),
                ("pinned", space.pinned.tabIDs),
                ("today", space.today),
            ]
            for (kind, ids) in lists {
                for id in ids {
                    if let other = claimed[id] {
                        issues.append("tab \(id) appears in both \(other) and \(space.id) (\(kind))")
                    }
                    claimed[id] = space.id
                    guard let tab = tabs[id] else {
                        issues.append("missing tab \(id) referenced in \(space.name).\(kind)")
                        continue
                    }
                    if tab.spaceID != space.id {
                        issues.append("tab \(id) has spaceID \(tab.spaceID) != \(space.id)")
                    }
                    if let webView = tab.webView,
                       webView.configuration.websiteDataStore !== dataStore(for: space.profileID) {
                        issues.append("awake tab \(id) in \(space.name) has wrong profile dataStore")
                    }
                }
            }
            let mine = Set(space.allTabIDs)
            if let selected = space.selectedTabID, !mine.contains(selected) {
                issues.append("\(space.name).selectedTabID \(selected) not in space")
            }
            var seenRecent = Set<UUID>()
            for id in space.recent {
                if !mine.contains(id) { issues.append("\(space.name).recent has foreign tab \(id)") }
                if !seenRecent.insert(id).inserted { issues.append("\(space.name).recent has duplicate \(id)") }
            }
            var splitClaimed = Set<UUID>()
            for split in space.splits {
                if split.tabIDs.count < 2 || split.tabIDs.count > SplitRecord.maxPanes {
                    issues.append("\(space.name) split \(split.id) has invalid pane count \(split.tabIDs.count)")
                }
                if split.widths.count != split.tabIDs.count {
                    issues.append("\(space.name) split \(split.id) widths count mismatch")
                }
                for id in split.tabIDs {
                    if !mine.contains(id) { issues.append("\(space.name) split \(split.id) has foreign tab \(id)") }
                    if !splitClaimed.insert(id).inserted { issues.append("\(space.name) tab \(id) in multiple splits") }
                }
            }
        }
        for id in tabs.keys where claimed[id] == nil {
            issues.append("orphaned tab \(id) in browser.tabs")
        }
        return issues
    }
    #endif

    /// The first window, or another.
    var isFirstWindow: Bool { library.main === self }

    /// ⌘N: another main window, in the space you're in; with a link, it
    /// opens there in a tab of its own.
    func openNewWindow(with url: URL? = nil, in spaceID: UUID? = nil) {
        guard let openWindow, !isPrivate else { return }
        let id = UUID()
        library.opening[id] = Library.Opening(spaceID: spaceID ?? currentSpaceID, url: url)
        openWindow(id: "window", value: id)
    }

    /// At launch, the first window opens the others saved at the last quit.
    func reopenSavedWindows() {
        guard isFirstWindow, !isPrivate, let openWindow else { return }
        for record in library.windowsToRestore { openWindow(id: "window", value: record.id) }
    }
}

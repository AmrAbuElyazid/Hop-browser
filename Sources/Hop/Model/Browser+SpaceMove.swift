import SwiftUI

/// What can be moved from one space to another.
enum SpaceMoveItem: Equatable {
    case tab(UUID)
    case folder(UUID)
    case split(UUID)
}

/// Moving tabs, folders, favorites and splits between spaces.
///
/// Moving keeps the item's kind (favorite stays favorite, pinned stays pinned,
/// Today stays Today). Same-profile moves keep live pages running; cross-profile
/// moves sleep them first so they wake bound to the destination profile's store.
extension Browser {
    func moveToSpace(_ item: SpaceMoveItem, to destination: Space, follow: Bool = false) {
        library.passOnNow()
        guard !isPrivate, let dest = space(destination.id) else { return }

        guard let plan = makeSpaceMovePlan(item, destination: dest) else { return }
        let source = plan.source
        let memberIDs = plan.memberIDs
        let memberSet = Set(memberIDs)

        let before = shownTabs(in: currentSpace)
        let focusedBefore = selectedTab?.id
        let wasSelected = source.selectedTabID.map { memberSet.contains($0) } ?? false
        let preferredFocused: BrowserTab? = {
            if let sel = source.selectedTabID, memberSet.contains(sel), let tab = tabs[sel] { return tab }
            if let recent = source.recent.first(where: memberSet.contains), let tab = tabs[recent] { return tab }
            return memberIDs.compactMap { tabs[$0] }.first
        }()
        let otherHalf: BrowserTab? = {
            guard wasSelected, let sel = source.selectedTabID,
                  let existing = split(containing: sel, in: source),
                  let slot = existing.tabIDs.firstIndex(of: sel) else { return nil }
            let remaining = existing.tabIDs.filter { !memberSet.contains($0) }
            guard !remaining.isEmpty else { return nil }
            let neighborID = remaining.indices.contains(slot) ? remaining[slot] : remaining.last
            return neighborID.flatMap { tabs[$0] }
        }()

        // Close page overlays on moving tabs and sleep across a profile boundary
        // before mutating lists so no live web view ever outlives its profile.
        let crossProfile = source.profileID != dest.profileID
        for id in memberIDs {
            guard let tab = tabs[id] else { continue }
            closePageViews(of: tab)
            if crossProfile { sleep(tab) }
        }

        let now = Date.now
        withAnimation(.snappy(duration: 0.25)) {
            var sourceFavorites = source.favorites
            var sourcePinned = source.pinned
            var sourceToday = source.today
            var sourceSplits = source.splits

            var destFavorites = dest.favorites
            var destPinned = dest.pinned
            var destToday = dest.today
            var destSplits = dest.splits

            switch plan.kind {
            case .tab(let id, let section):
                removeTabIDs([id], fromSplits: &sourceSplits)
                switch section {
                case .favorite:
                    sourceFavorites.removeAll { $0 == id }
                    destFavorites.append(id)
                case .pinned:
                    sourcePinned.remove(id: id)
                    destPinned.append(.tab(id))
                case .today:
                    sourceToday.removeAll { $0 == id }
                    destToday.insert(id, at: 0)
                }

            case .folder(let folderID):
                // Any split whose members are all inside this folder travels with it;
                // splits only partly inside lose the moving members.
                var keptSplits: [SplitRecord] = []
                for split in sourceSplits {
                    if !split.tabIDs.isEmpty, split.tabIDs.allSatisfy(memberSet.contains) {
                        destSplits.append(split)
                    } else {
                        keptSplits.append(split)
                    }
                }
                sourceSplits = keptSplits
                removeTabIDs(memberSet, fromSplits: &sourceSplits)
                if let removed = sourcePinned.remove(id: folderID) {
                    destPinned.append(removed)
                }

            case .split(let split):
                sourceSplits.removeAll { $0.id == split.id }
                destSplits.append(split)
                var movingToday: [UUID] = []
                for id in split.tabIDs where tabs[id] != nil {
                    if sourceFavorites.contains(id) {
                        sourceFavorites.removeAll { $0 == id }
                        destFavorites.append(id)
                    } else if sourcePinned.contains(id: id) {
                        sourcePinned.remove(id: id)
                        destPinned.append(.tab(id))
                    } else if sourceToday.contains(id) {
                        sourceToday.removeAll { $0 == id }
                        movingToday.append(id)
                    }
                }
                if !movingToday.isEmpty {
                    destToday.insert(contentsOf: movingToday, at: 0)
                }
            }

            // Write each space's lists once so multi-window sync coalesces cleanly.
            source.splits = sourceSplits
            source.favorites = sourceFavorites
            source.pinned = sourcePinned
            source.today = sourceToday

            dest.favorites = destFavorites
            dest.pinned = destPinned
            dest.today = destToday
            dest.splits = destSplits

            for id in memberIDs {
                tabs[id]?.spaceID = dest.id
                // Where it was opened from stays behind, unless it's moving too.
                if let origin = tabs[id]?.openedFrom, !memberSet.contains(origin) { tabs[id]?.openedFrom = nil }
                tabs[id]?.lastActive = now
            }

            // Preserve relative recency of moved tabs in destination.
            let movingRecent = source.recent.filter { memberSet.contains($0) }
            source.recent.removeAll { memberSet.contains($0) }
            if !movingRecent.isEmpty {
                var nextRecent = dest.recent
                for id in movingRecent.reversed() {
                    nextRecent.removeAll { $0 == id }
                    nextRecent.insert(id, at: 0)
                }
                if nextRecent.count > 60 { nextRecent.removeLast(nextRecent.count - 60) }
                dest.recent = nextRecent
            }

            if dest.selectedTabID == nil, let target = preferredFocused {
                dest.selectedTabID = target.id
                if !dest.recent.contains(target.id), !target.isPinned || target.isAwake || target.interactionState != nil {
                    dest.visited(target.id)
                }
            }

            if wasSelected {
                source.selectedTabID = nil
                let next = otherHalf ?? previousTab(in: source)
                source.selectedTabID = next?.id
                if let next {
                    source.visited(next.id)
                    if source.id == currentSpaceID {
                        wake(next)
                        next.lastActive = now
                        if let companionSplit = split(of: next) {
                            for companion in companionSplit.tabIDs.compactMap({ tabs[$0] }) {
                                wake(companion)
                                companion.lastActive = now
                            }
                        }
                    }
                }
            }
        }

        validateSplits(in: source)
        validateSplits(in: dest)
        liveAgentServer?.tabsChangedSpace()

        if follow {
            closePeek()
            if let target = preferredFocused {
                dest.selectedTabID = target.id
                dest.visited(target.id)
            }
            currentSpaceID = dest.id
            findVisible = false
            for id in shownTabs(in: dest) {
                if let tab = tabs[id] {
                    wake(tab)
                    tab.lastActive = now
                }
            }
        }

        let after = shownTabs(in: currentSpace)
        closePageViews(keeping: visiblePageIDs)
        if before != after {
            screenChanged(from: before, to: after, focusedLeaving: focusedBefore)
        }
        flushPendingTranslations(for: after)
        scheduleSave()
    }

    // MARK: - Helpers

    private enum TabSection { case favorite, pinned, today }

    private struct SpaceMovePlan {
        enum Kind {
            case tab(UUID, TabSection)
            case folder(UUID)
            case split(SplitRecord)
        }
        let source: Space
        let memberIDs: [UUID]
        let kind: Kind
    }

    private func makeSpaceMovePlan(_ item: SpaceMoveItem, destination dest: Space) -> SpaceMovePlan? {
        switch item {
        case .tab(let id):
            guard let tab = tabs[id], let source = space(tab.spaceID), source.id != dest.id else { return nil }
            let section: TabSection
            if source.favorites.contains(id) {
                section = .favorite
            } else if source.pinned.contains(id: id) {
                section = .pinned
            } else if source.today.contains(id) {
                section = .today
            } else {
                return nil
            }
            return SpaceMovePlan(source: source, memberIDs: [id], kind: .tab(id, section))

        case .folder(let id):
            guard let source = spaces.first(where: { $0.pinned.node(id) != nil }),
                  source.id != dest.id,
                  case .folder(let folder)? = source.pinned.node(id) else { return nil }
            let members = folder.children.tabIDs.filter { tabs[$0] != nil }
            return SpaceMovePlan(source: source, memberIDs: members, kind: .folder(id))

        case .split(let id):
            guard let source = spaces.first(where: { $0.splits.contains { $0.id == id } }),
                  source.id != dest.id,
                  let split = source.splits.first(where: { $0.id == id }) else { return nil }
            let members = split.tabIDs.filter { tabs[$0] != nil }
            guard !members.isEmpty else { return nil }
            return SpaceMovePlan(source: source, memberIDs: members, kind: .split(split))
        }
    }

    private func removeTabIDs(_ removing: Set<UUID>, fromSplits splits: inout [SplitRecord]) {
        guard !removing.isEmpty else { return }
        var updated: [SplitRecord] = []
        for split in splits {
            let kept = zip(split.tabIDs, SplitRecord.normalizedWidths(split.widths, count: split.tabIDs.count))
                .filter { !removing.contains($0.0) }
            guard kept.count >= 2 else { continue }
            updated.append(SplitRecord(id: split.id, tabIDs: kept.map(\.0), widths: kept.map(\.1)))
        }
        splits = updated
    }
}

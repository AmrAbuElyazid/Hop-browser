import SwiftUI
import WebKit

/// The split currently on screen, with live tab references and normalized widths.
struct VisibleSplit: Equatable {
    let id: UUID
    let tabs: [BrowserTab]
    let widths: [Double]
    let focusedIndex: Int

    var fraction: Double { widths.first ?? 0.5 }

    static func == (lhs: VisibleSplit, rhs: VisibleSplit) -> Bool {
        lhs.id == rhs.id && lhs.tabs.map(\.id) == rhs.tabs.map(\.id)
            && lhs.widths == rhs.widths && lhs.focusedIndex == rhs.focusedIndex
    }
}

/// Where an incoming tab lands in a split view.
enum SplitPlacement: Equatable {
    case leading
    case trailing
    case at(Int)
    case replace(UUID)
}

/// Split view: up to `SplitRecord.maxPanes` tabs of a space shown side by side.
/// A space can keep multiple splits; selecting any member shows its split, and
/// selecting another tab shows that tab alone until you return to the split.
/// Splits belong to their window, like selection and Today.
extension Browser {
    /// The split on screen now: the one containing the current space's selected tab.
    var visibleSplit: VisibleSplit? {
        let space = currentSpace
        guard let selected = space.selectedTabID,
              let split = space.splits.first(where: { $0.tabIDs.contains(selected) }) else { return nil }
        let resolved = split.tabIDs.compactMap { tabs[$0] }
        guard resolved.count >= 2, let focusedIndex = resolved.firstIndex(where: { $0.id == selected }) else { return nil }
        let widths = SplitRecord.normalizedWidths(split.widths, count: resolved.count)
        return VisibleSplit(id: split.id, tabs: resolved, widths: widths, focusedIndex: focusedIndex)
    }

    /// The tabs currently visible on screen in `space`: its selected tab and any
    /// split companions. None of them sleep or auto-archive while shown.
    func shownTabs(in space: Space) -> Set<UUID> {
        guard let selected = space.selectedTabID else { return [] }
        if let split = space.splits.first(where: { $0.tabIDs.contains(selected) }) { return Set(split.tabIDs) }
        return [selected]
    }

    func split(of tab: BrowserTab) -> SplitRecord? {
        space(tab.spaceID)?.splits.first { $0.tabIDs.contains(tab.id) }
    }

    func split(containing id: UUID, in space: Space) -> SplitRecord? {
        space.splits.first { $0.tabIDs.contains(id) }
    }

    func split(id: UUID, in space: Space? = nil) -> SplitRecord? {
        (space ?? currentSpace).splits.first { $0.id == id }
    }

    /// Whether every member of `split` is pinned or a favorite.
    func isAllPinned(_ split: SplitRecord, in space: Space) -> Bool {
        let shared = space.sharedTabIDs
        return !split.tabIDs.isEmpty && split.tabIDs.allSatisfy(shared.contains)
    }

    /// The member whose position in the sidebar hosts the unified SplitRow:
    /// the first visible pinned member in tree order (borrowing any Today
    /// members), or else the first Today member. Favorites never host a row
    /// (a Favorite+Favorite split returns nil and keeps badges on both tiles).
    func hostTabID(of split: SplitRecord, in space: Space) -> UUID? {
        SidebarLayout.hostTabID(for: split.tabIDs.filter { tabs[$0] != nil }, pinned: space.pinned, today: space.today)
    }

    /// The most recently focused member of `split` in `space`.
    func preferredTab(in split: SplitRecord, of space: Space) -> BrowserTab? {
        let members = Set(split.tabIDs)
        if let recent = space.recent.first(where: members.contains), let tab = tabs[recent] { return tab }
        return split.tabIDs.compactMap { tabs[$0] }.first
    }

    /// Tabs in `space` in visual sidebar order, with each split collapsed to one
    /// entry at its visible host position (resolving to its most recently focused
    /// pane). Used by ⌘1–9 and ⇧⌘[ / ⇧⌘] so keyboard order matches what's on screen.
    func sidebarOrder(in space: Space) -> [BrowserTab] { sidebarStops(in: space).map(\.tab) }

    /// The same, with the tab whose place in the sidebar each one has: its
    /// own, or its split's host.
    func sidebarStops(in space: Space) -> [(place: UUID, tab: BrowserTab)] {
        let rows = space.pinned.visibleTabIDs + space.today
        // Each split and its host (see hostTabID), found once: this runs on
        // every close, and looking them up tab by tab is slow with many.
        var splits: [UUID: SplitRecord] = [:]
        var hosts: [UUID: UUID] = [:]
        if !space.splits.isEmpty {
            let rank = Dictionary(rows.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
            for split in space.splits {
                for id in split.tabIDs where splits[id] == nil { splits[id] = split }
                hosts[split.id] = split.tabIDs.filter { tabs[$0] != nil && rank[$0] != nil }
                    .min { rank[$0, default: .max] < rank[$1, default: .max] }
            }
        }

        var result: [(place: UUID, tab: BrowserTab)] = []
        var seenSplits = Set<UUID>()
        func emit(_ id: UUID) {
            if let split = splits[id] {
                guard seenSplits.insert(split.id).inserted,
                      let tab = preferredTab(in: split, of: space) else { return }
                result.append((id, tab))
            } else if let tab = tabs[id] {
                result.append((id, tab))
            }
        }
        // Favorites that have no visible Pinned/Today split host appear in the favorites row.
        for id in space.favorites where splits[id].flatMap({ hosts[$0.id] }) == nil { emit(id) }
        for id in rows {
            if let split = splits[id], hosts[split.id] != id { continue }
            emit(id)
        }
        return result
    }

    // MARK: - Creating & modifying splits

    /// Shows `tab` beside the currently selected tab, keeping the current tab focused.
    func splitWithCurrent(_ tab: BrowserTab) {
        openInSplit(tab, beside: selectedTab, placement: .trailing, focusIncoming: false)
    }

    /// Opens `incoming` in a split beside `anchor` (defaulting to the selected tab).
    /// Creates a new split, inserts into an existing split up to `maxPanes`, or
    /// replaces a pane when full (or when `.replace` is explicitly requested).
    func openInSplit(_ incoming: BrowserTab, beside anchor: BrowserTab? = nil,
                     placement: SplitPlacement = .trailing, focusIncoming: Bool = true) {
        guard let anchor = anchor ?? selectedTab, anchor !== incoming, anchor.spaceID == incoming.spaceID,
              let space = space(anchor.spaceID) else { return }
        let before = shownTabs(in: currentSpace)
        let focusedBefore = selectedTab?.id

        // Already in the same split as anchor: reorder if an explicit slot was asked, else just focus.
        if let existingIdx = space.splits.firstIndex(where: { $0.tabIDs.contains(anchor.id) && $0.tabIDs.contains(incoming.id) }) {
            withAnimation(Motion.slide(0.25)) {
                switch placement {
                case .leading:
                    movePane(incoming, to: 0)
                case .trailing:
                    movePane(incoming, to: space.splits[existingIdx].tabIDs.count - 1)
                case .at(let slot):
                    movePane(incoming, to: slot)
                case .replace(let targetID) where targetID != incoming.id:
                    if let targetIdx = space.splits[existingIdx].tabIDs.firstIndex(of: targetID) {
                        movePane(incoming, to: targetIdx)
                    }
                default:
                    break
                }
                if focusIncoming { select(incoming) }
            }
            return
        }

        // A split with no row in the list yet is among the favorites.
        let members = split(containing: anchor.id, in: space)?.tabIDs ?? [anchor.id]
        let leavesFavorites = members.contains(where: space.favorites.contains)
            && SidebarLayout.hostTabID(for: members, pinned: space.pinned, today: space.today) == nil

        // Keep every Space mutation (removing from a prior split, editing splits,
        // and changing selection/recency) inside one animation transaction: mixing
        // animated and unanimated writes to the same @Observable Space in one turn
        // causes SwiftUI to flush dirty views inside willSet and miss updates.
        withAnimation(Motion.slide(0.25)) {
            space.removeFromSplits(incoming.id)
            if let index = space.splits.firstIndex(where: { $0.tabIDs.contains(anchor.id) }) {
                var split = space.splits[index]
                if case .replace(let targetID) = placement, let slot = split.tabIDs.firstIndex(of: targetID) {
                    split.tabIDs[slot] = incoming.id
                } else if split.tabIDs.count < SplitRecord.maxPanes {
                    let slot: Int = switch placement {
                    case .leading: 0
                    case .trailing: (split.tabIDs.firstIndex(of: anchor.id).map { $0 + 1 }) ?? split.tabIDs.count
                    case .at(let requested): min(max(requested, 0), split.tabIDs.count)
                    case .replace: split.tabIDs.count
                    }
                    let newCount = split.tabIDs.count + 1
                    let share = 1.0 / Double(newCount)
                    var widths = SplitRecord.normalizedWidths(split.widths, count: split.tabIDs.count).map { $0 * (1 - share) }
                    split.tabIDs.insert(incoming.id, at: slot)
                    widths.insert(share, at: slot)
                    split.widths = SplitRecord.normalizedWidths(widths, count: split.tabIDs.count)
                } else {
                    // Full split: replace the least-recently-focused unfocused pane so what you're looking at stays.
                    let victimID = leastRecentUnfocused(in: split, keeping: anchor.id, space: space)
                    if let slot = victimID.flatMap({ split.tabIDs.firstIndex(of: $0) }) {
                        split.tabIDs[slot] = incoming.id
                    }
                }
                space.splits[index] = split
            } else {
                let order: [UUID] = switch placement {
                case .leading, .at(0): [incoming.id, anchor.id]
                default: [anchor.id, incoming.id]
                }
                space.splits.append(SplitRecord(tabIDs: order))
            }

            // Its row, and its number, come to Today with a tab that just
            // opened: first, so the numbers of Today's other tabs stay. Not when
            // it took a pane's place, as that one keeps a number up there.
            if leavesFavorites, arrivingTabID == incoming.id, let index = space.today.firstIndex(of: incoming.id),
               let now = split(containing: incoming.id, in: space), members.allSatisfy(now.tabIDs.contains) {
                space.today.insert(space.today.remove(at: index), at: 0)
            }

            // Ensure both anchor and incoming are awake and recorded in recency.
            if let updated = split(of: anchor) {
                updated.tabIDs.compactMap { tabs[$0] }.forEach(wake)
            }
            if focusIncoming {
                if space.recent.first != anchor.id { space.visited(anchor.id) }
                select(incoming)
            } else {
                if space.selectedTabID != anchor.id { select(anchor) }
                space.openedBehind(incoming.id)
                wake(incoming)
                wake(anchor)
            }
            validateSplits(in: space)
        }
        GlassPanes.unsettle(window)
        screenChanged(from: before, to: shownTabs(in: currentSpace), focusedLeaving: focusedBefore)
        scheduleSave()
    }

    /// Where a new tab opened directly into a split belongs in `space.today`:
    /// right after the anchor's Today slot (or its split's Today host) so the
    /// split row stays in place. Nil: at the end, as other new tabs.
    private func splitInsertionIndex(beside anchor: BrowserTab?, in space: Space) -> Int? {
        guard let anchor else { return nil }
        let hostID = split(containing: anchor.id, in: space).flatMap { hostTabID(of: $0, in: space) } ?? anchor.id
        return space.today.firstIndex(of: hostID).map { $0 + 1 }
    }

    /// Creates a new unpinned tab at `url` and opens it straight into a split beside `anchor`.
    @discardableResult
    func openNewTabInSplit(_ url: URL, beside anchor: BrowserTab? = nil,
                           placement: SplitPlacement = .trailing, focusIncoming: Bool = true,
                           referer: String? = nil) -> BrowserTab {
        let anchor = anchor ?? selectedTab
        let space = anchor.flatMap { self.space($0.spaceID) } ?? currentSpace
        let insertion = splitInsertionIndex(beside: anchor, in: space)
        return withAnimation(Motion.slide(0.25)) {
            let tab = newTab(url, in: space, select: false, at: insertion, referer: referer)
            if let anchor {
                openInSplit(tab, beside: anchor, placement: placement, focusIncoming: focusIncoming)
            } else if focusIncoming {
                select(tab)
            }
            return tab
        }
    }

    /// Adopts a popup web view (right-click › Open Link in Split View) straight
    /// into a split in one animation transaction. When opened from a Peek card,
    /// clears the peek without tearing down its web view inside its own delegate.
    @discardableResult
    func adoptInSplit(_ webView: WKWebView, openedBy opener: BrowserTab, url: URL?, picked: Bool = false) -> BrowserTab {
        let space = space(opener.spaceID) ?? currentSpace
        let closingPeek: BrowserTab? = peek === opener ? peek : nil
        let anchor = closingPeek != nil ? selectedTab : opener
        let insertion = splitInsertionIndex(beside: anchor, in: space)
        let tab = BrowserTab(spaceID: space.id, url: url)
        tab.follow(from: opener, picked: picked)
        withAnimation(Motion.slide(0.25)) {
            if let closingPeek {
                closePageViews(of: closingPeek)
                peek = nil
            }
            tabs[tab.id] = tab
            if let insertion { space.today.insert(tab.id, at: insertion) } else { appendToToday(tab, in: space) }
            attach(webView, to: tab)
            if let anchor {
                openInSplit(tab, beside: anchor, placement: .trailing, focusIncoming: true)
            } else {
                select(tab)
                scheduleSave()
            }
        }
        if let closingPeek {
            DispatchQueue.main.async { [weak self] in self?.sleep(closingPeek, keepingState: false) }
        }
        return tab
    }

    /// A tab dragged onto the pages and let go (see SplitDropZones): into the
    /// split on screen (a new pane, or in place of one), or beside the page
    /// shown alone. The tab dropped is the one you're in afterwards.
    func dropInSplit(_ tab: BrowserTab, at target: SplitDropTarget) {
        guard tab.spaceID == currentSpaceID else { return }
        withAnimation(Motion.slide(0.25)) {
            if let visible = visibleSplit {
                let own = visible.tabs.firstIndex { $0 === tab }
                switch target {
                case .insert(let index):
                    if let own {
                        movePane(tab, to: index > own ? index - 1 : index)
                        focusPane(tab)
                    } else {
                        let anchor = visible.tabs[min(max(index - 1, 0), visible.tabs.count - 1)]
                        openInSplit(tab, beside: anchor, placement: .at(index), focusIncoming: true)
                    }
                case .replace(let id):
                    guard id != tab.id, let slot = visible.tabs.firstIndex(where: { $0.id == id }) else { return }
                    if own != nil {
                        movePane(tab, to: slot)
                        focusPane(tab)
                    } else if let anchor = visible.tabs.first(where: { $0.id != id }) {
                        openInSplit(tab, beside: anchor, placement: .replace(id), focusIncoming: true)
                    }
                }
            } else if let selected = selectedTab, selected !== tab {
                openInSplit(tab, beside: selected, placement: target == .insert(index: 0) ? .leading : .trailing,
                            focusIncoming: true)
            }
        }
    }

    /// Replaces `oldTab` inside its split with `newTab`, returning `oldTab` to the sidebar.
    func replacePane(_ oldTab: BrowserTab, with newTab: BrowserTab) {
        guard oldTab !== newTab, oldTab.spaceID == newTab.spaceID,
              let space = space(oldTab.spaceID),
              let split = split(containing: oldTab.id, in: space) else { return }
        let anchor = split.tabIDs.first { $0 != oldTab.id }.flatMap { tabs[$0] } ?? oldTab
        let wasFocused = selectedTab === oldTab
        openInSplit(newTab, beside: anchor, placement: .replace(oldTab.id), focusIncoming: wasFocused || selectedTab === newTab)
    }

    /// Dissolves a split (defaulting to the visible one), keeping all tabs open in the sidebar.
    func separateSplit(_ splitID: UUID? = nil) {
        let space = currentSpace
        guard let id = splitID ?? visibleSplit?.id,
              let index = space.splits.firstIndex(where: { $0.id == id }) else { return }
        let before = shownTabs(in: space)
        let focusedBefore = selectedTab?.id
        withAnimation(Motion.slide(0.25)) {
            _ = space.splits.remove(at: index)
        }
        GlassPanes.unsettle(window)
        screenChanged(from: before, to: shownTabs(in: space), focusedLeaving: focusedBefore)
        scheduleSave()
    }

    /// Pulls a single tab out of its split without closing it. If 2+ panes remain
    /// they stay split; otherwise the split dissolves.
    /// ⌃⇧-: the pane you're in leaves its split and you stay with the rest,
    /// on the pane beside it (a split of two ends, on the other tab).
    func separateFocusedPane() {
        guard let split = visibleSplit else { return }
        let tab = split.tabs[split.focusedIndex]
        let others = split.tabs.filter { $0 !== tab }
        let neighbor = others[min(split.focusedIndex, others.count - 1)]
        separatePane(tab)
        select(neighbor)
    }

    func separatePane(_ tab: BrowserTab) {
        guard let space = space(tab.spaceID),
              let index = space.splits.firstIndex(where: { $0.tabIDs.contains(tab.id) }) else { return }
        let before = shownTabs(in: currentSpace)
        let focusedBefore = selectedTab?.id
        withAnimation(Motion.slide(0.25)) {
            var split = space.splits[index]
            if let slot = split.tabIDs.firstIndex(of: tab.id) {
                split.tabIDs.remove(at: slot)
                if split.widths.indices.contains(slot) { split.widths.remove(at: slot) }
            }
            if split.tabIDs.count >= 2 {
                split.widths = SplitRecord.normalizedWidths(split.widths, count: split.tabIDs.count)
                space.splits[index] = split
            } else {
                space.splits.remove(at: index)
            }
            validateSplits(in: space)
        }
        GlassPanes.unsettle(window)
        screenChanged(from: before, to: shownTabs(in: currentSpace), focusedLeaving: focusedBefore)
        scheduleSave()
    }

    // MARK: - Resizing, reordering & focus

    func setSplitWidths(_ widths: [Double], for splitID: UUID? = nil) {
        let space = currentSpace
        guard let id = splitID ?? visibleSplit?.id,
              let index = space.splits.firstIndex(where: { $0.id == id }) else { return }
        let count = space.splits[index].tabIDs.count
        space.splits[index].widths = SplitRecord.normalizedWidths(widths, count: count)
        scheduleSave()
    }

    func setSplitFraction(_ fraction: Double) {
        let clamped = min(0.8, max(0.2, fraction))
        setSplitWidths([clamped, 1 - clamped])
    }

    func equalizeSplit(_ splitID: UUID? = nil) {
        let space = currentSpace
        guard let id = splitID ?? visibleSplit?.id,
              let index = space.splits.firstIndex(where: { $0.id == id }) else { return }
        let count = space.splits[index].tabIDs.count
        withAnimation(Motion.slide(0.22)) {
            space.splits[index].widths = SplitRecord.normalizedWidths(nil, count: count)
        }
        scheduleSave()
    }

    /// Moves `tab` to slot `targetIndex` within its split, carrying its width with it.
    func movePane(_ tab: BrowserTab, to targetIndex: Int) {
        guard let space = space(tab.spaceID),
              let splitIndex = space.splits.firstIndex(where: { $0.tabIDs.contains(tab.id) }) else { return }
        var split = space.splits[splitIndex]
        guard let from = split.tabIDs.firstIndex(of: tab.id) else { return }
        let clamped = min(max(targetIndex, 0), split.tabIDs.count - 1)
        guard from != clamped else { return }
        var widths = SplitRecord.normalizedWidths(split.widths, count: split.tabIDs.count)
        let id = split.tabIDs.remove(at: from)
        let width = widths.remove(at: from)
        split.tabIDs.insert(id, at: clamped)
        widths.insert(width, at: clamped)
        split.widths = widths
        withAnimation(Motion.slide(0.22)) {
            space.splits[splitIndex] = split
        }
        scheduleSave()
    }

    /// ⌃⇧\: swaps panes (for 2 panes swaps them; for 3 swaps the focused pane with its adjacent neighbor).
    func swapPanes(in splitID: UUID? = nil) {
        let space = currentSpace
        guard let id = splitID ?? visibleSplit?.id,
              let splitIndex = space.splits.firstIndex(where: { $0.id == id }) else { return }
        var split = space.splits[splitIndex]
        guard split.tabIDs.count >= 2 else { return }
        var widths = SplitRecord.normalizedWidths(split.widths, count: split.tabIDs.count)
        let focusedSlot = space.selectedTabID.flatMap { split.tabIDs.firstIndex(of: $0) } ?? 0
        let otherSlot = focusedSlot + 1 < split.tabIDs.count ? focusedSlot + 1 : focusedSlot - 1
        split.tabIDs.swapAt(focusedSlot, otherSlot)
        widths.swapAt(focusedSlot, otherSlot)
        split.widths = widths
        withAnimation(Motion.slide(0.22)) {
            space.splits[splitIndex] = split
        }
        scheduleSave()
    }

    /// ⌃⇧1–⌃⇧3: focuses the Nth pane (1-based) in the visible split.
    func focusPane(number n: Int) {
        guard let split = visibleSplit, n >= 1, n <= split.tabs.count else { return }
        focusPane(split.tabs[n - 1])
    }

    /// ⌃⇧[ / ⌃⇧]: moves focus to the previous or next pane in the visible split (wrapping).
    func focusAdjacentPane(_ step: Int) {
        guard let split = visibleSplit, split.tabs.count >= 2 else { return }
        let next = ((split.focusedIndex + step) % split.tabs.count + split.tabs.count) % split.tabs.count
        focusPane(split.tabs[next])
    }

    /// Selects a pane within the current split and hands keyboard focus to its web view.
    func focusPane(_ tab: BrowserTab) {
        select(tab)
        DispatchQueue.main.async { [weak tab] in
            guard let webView = tab?.webView, let window = webView.window,
                  !(window.firstResponder is NSTextView) else { return }
            window.makeFirstResponder(webView.keyTarget)
        }
    }

    // MARK: - Sidebar operations on a whole split

    /// Moves a split's sidebar members together to `target`, pinning or unpinning
    /// as implied. Reordering a mixed Pinned+Today split inside Pinned moves only
    /// its pinned members and keeps Today members borrowed.
    func moveSplit(_ splitID: UUID, to target: DropTarget) {
        let space = currentSpace
        guard let split = split(id: splitID, in: space) else { return }
        let targetsPinned: Bool = switch target {
        case .pinnedEnd, .into, .firstIn: true
        case .todayStart: false
        case .before(let anchor), .after(let anchor): !space.today.contains(anchor)
        }
        let pinnedMembers = split.tabIDs.filter { tabs[$0] != nil && space.pinned.contains(id: $0) }
        // Favorites stay favorites; pinned-to-pinned moves keep Today tabs borrowed.
        let memberIDs = targetsPinned && !pinnedMembers.isEmpty
            ? pinnedMembers
            : split.tabIDs.filter { tabs[$0] != nil && !space.favorites.contains($0) }
        guard !memberIDs.isEmpty else { return }
        if let anchor = target.anchor, memberIDs.contains(anchor) { return }

        // If moving into pinned, every unpinned member must have a URL to pin.
        if targetsPinned {
            for id in memberIDs {
                if let tab = tabs[id], tab.pinnedURL == nil, tab.url == nil { return }
            }
        }

        // Filing into a folder appends each member in order without opening a closed folder.
        if case .into(let folderID) = target {
            for id in memberIDs { move(id, to: .into(folderID)) }
            return
        }
        // Move the first member to `target`, then chain the remaining members right after it.
        move(memberIDs[0], to: target)
        for index in 1..<memberIDs.count {
            move(memberIDs[index], to: .after(memberIDs[index - 1]))
        }
    }

    /// ⌘D on a split: pins every unpinned member, unpins all members if already all
    /// pinned, or moves an all-favorites split down into Pinned.
    func togglePinSplit(_ splitID: UUID) {
        let space = currentSpace
        guard let split = split(id: splitID, in: space) else { return }
        if isAllPinned(split, in: space) {
            let members = split.tabIDs.compactMap { tabs[$0] }
            if !members.isEmpty, members.allSatisfy({ space.favorites.contains($0.id) }) {
                withAnimation(.snappy(duration: 0.22)) {
                    for tab in members {
                        space.favorites.removeAll { $0 == tab.id }
                        space.pinned.append(.tab(tab.id))
                    }
                }
                scheduleSave()
            } else {
                moveSplit(splitID, to: .todayStart)
            }
        } else {
            // Pin all members beside the existing pinned host if there is one, else at the end of Pinned.
            if let pinnedHost = space.pinned.tabIDs.first(where: { split.tabIDs.contains($0) }) {
                var previous = pinnedHost
                for id in split.tabIDs where id != pinnedHost && tabs[id]?.isPinned != true {
                    guard tabs[id]?.url != nil else { continue }
                    move(id, to: .after(previous))
                    previous = id
                }
            } else {
                moveSplit(splitID, to: .pinnedEnd)
            }
        }
    }

    /// Unloads every member of an all-pinned split (⌘W on a pinned split), keeping the split paired.
    func unloadPinnedSplit(_ split: SplitRecord, in space: Space) {
        let before = shownTabs(in: currentSpace)
        let focusedBefore = selectedTab?.id
        let members = split.tabIDs.compactMap { tabs[$0] }
        let front = members.first { $0.id == space.selectedTabID }
        let neighbor = front.flatMap { nextTab(closing: $0, in: space) }
        // ⇧⌘T goes back to where they'd got to, all at once. (One asleep keeps its place.)
        var away = members.filter { $0.isAwake && $0.hasLeftPinnedHome }
        if let index = away.firstIndex(where: { $0 === front }) { away.swapAt(0, index) }
        if let first = away.first {
            remember(ClosedTab(record: first.record, companions: away.dropFirst().map(\.record)))
        }
        for tab in members {
            space.recent.removeAll { $0 == tab.id }
            guard tab.isAwake else { continue }
            sleep(tab, keepingState: false)
            tab.url = tab.pinnedURL
            tab.openedFrom = nil
        }
        if front != nil {
            space.selectedTabID = nil
            let next = neighbor ?? previousTab(in: space)
            if space.id == currentSpaceID, let next {
                select(next)
            } else {
                space.selectedTabID = next?.id
            }
        }
        GlassPanes.unsettle(window)
        screenChanged(from: before, to: shownTabs(in: currentSpace), focusedLeaving: focusedBefore)
        scheduleSave()
    }

    /// A tab going away (closed, archived, removed) leaves its split.
    /// Returns the adjacent remaining pane to show if this tab was in front.
    @discardableResult
    func leaveSplit(_ tab: BrowserTab) -> BrowserTab? {
        guard let space = space(tab.spaceID),
              let splitIndex = space.splits.firstIndex(where: { $0.tabIDs.contains(tab.id) }) else { return nil }
        var split = space.splits[splitIndex]
        guard let slot = split.tabIDs.firstIndex(of: tab.id) else { return nil }
        split.tabIDs.remove(at: slot)
        if split.widths.indices.contains(slot) { split.widths.remove(at: slot) }
        // Prefer the neighbor that slides into its slot (trailing), else the one before it.
        let neighborID = split.tabIDs.indices.contains(slot) ? split.tabIDs[slot] : split.tabIDs.last
        if split.tabIDs.count >= 2 {
            split.widths = SplitRecord.normalizedWidths(split.widths, count: split.tabIDs.count)
            space.splits[splitIndex] = split
        } else {
            space.splits.remove(at: splitIndex)
        }
        return neighborID.flatMap { tabs[$0] }
    }

    // MARK: - Validation & helpers

    /// Keeps split invariants true for `space`: distinct valid tab IDs in the space,
    /// no tab in two splits, at least 2 panes (capped at `maxPanes`), normalized widths.
    func validateSplits(in space: Space) {
        let mine = Set(space.allTabIDs)
        var claimed = Set<UUID>()
        var valid: [SplitRecord] = []
        for split in space.splits {
            var ids: [UUID] = []
            var widths: [Double] = []
            let rawWidths = split.widths.count == split.tabIDs.count
                ? split.widths : SplitRecord.normalizedWidths(nil, count: split.tabIDs.count)
            for (index, id) in split.tabIDs.enumerated() where mine.contains(id) && claimed.insert(id).inserted {
                ids.append(id)
                widths.append(rawWidths[index])
                if ids.count == SplitRecord.maxPanes { break }
            }
            guard ids.count >= 2 else { continue }
            valid.append(SplitRecord(id: split.id, tabIDs: ids, widths: widths))
        }
        if valid != space.splits { space.splits = valid }
    }

    private func leastRecentUnfocused(in split: SplitRecord, keeping anchorID: UUID, space: Space) -> UUID? {
        let candidates = split.tabIDs.filter { $0 != anchorID }
        guard !candidates.isEmpty else { return nil }
        return candidates.max { a, b in
            let rankA = space.recent.firstIndex(of: a) ?? Int.max
            let rankB = space.recent.firstIndex(of: b) ?? Int.max
            return rankA < rankB
        }
    }
}

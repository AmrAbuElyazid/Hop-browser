import SwiftUI

/// Observed horizontal swipe drift read only by the render-only `SpaceDriftLayer`
/// and `SpaceDot`s, so swiping never invalidates `SidebarList`.
@Observable
final class SpaceDrift {
    var x: CGFloat = 0
    var travel: CGFloat = 0
}

/// Applies render-only elastic swipe drift and a directional page-turn arrival
/// nudge on space changes via `.visualEffect`, leaving layout geometry untouched.
private struct SpaceDriftLayer<Content: View>: View {
    @Environment(Browser.self) private var browser
    let drift: SpaceDrift
    @ViewBuilder let content: () -> Content

    @State private var direction = 0
    @State private var nudge = 0

    private struct Arrival: Sendable {
        var x: CGFloat = 0
        var opacity: Double = 1
    }

    var body: some View {
        let offsetX = Motion.reduced ? 0 : drift.x
        content()
            .visualEffect { view, _ in
                view.offset(x: offsetX)
            }
            .keyframeAnimator(initialValue: Arrival(), trigger: nudge) { view, value in
                view.visualEffect { inner, _ in
                    inner.offset(x: value.x).opacity(value.opacity)
                }
            } keyframes: { _ in
                let reduced = Motion.reduced
                let light = Motion.light
                let startX: CGFloat = (!reduced && direction != 0) ? CGFloat(direction) * 18 : 0
                KeyframeTrack(\.x) {
                    MoveKeyframe(startX)
                    if light {
                        CubicKeyframe(0, duration: 0.16)
                    } else {
                        SpringKeyframe(0, duration: 0.34, spring: .init(response: 0.34, dampingRatio: 0.86))
                    }
                }
                KeyframeTrack(\.opacity) {
                    MoveKeyframe(reduced ? 0.6 : 0.35)
                    CubicKeyframe(1, duration: reduced ? 0.15 : (light ? 0.16 : 0.22))
                }
            }
            .onChange(of: browser.currentSpaceID) { old, new in
                direction = SpaceSwipeMath.direction(from: old, to: new, in: browser.spaces.map(\.id))
                nudge += 1
            }
    }
}

struct Sidebar: View {
    @Environment(Browser.self) private var browser
    @State private var drift = SpaceDrift()

    private func canSwipeSpace(forward: Bool) -> Bool {
        guard let index = browser.spaces.firstIndex(where: { $0.id == browser.currentSpaceID }) else { return false }
        return browser.spaces.indices.contains(index + (forward ? 1 : -1))
    }

    var body: some View {
        VStack(spacing: 8) {
            SidebarTopBar()
            AddressPill()
            SpaceDriftLayer(drift: drift) {
                VStack(spacing: 8) {
                    FavoritesGrid()
                    SidebarList()
                }
                .transaction(value: browser.currentSpaceID) {
                    $0.disablesAnimations = true
                    $0.animation = nil
                }
            }
            SidebarAudioSection()
            SidebarBottomBar(drift: drift)
        }
        .padding(.horizontal, 8)
        .padding(.top, 1)   // centers the top buttons on the traffic lights
        .padding(.bottom, 8)
        // Empty parts of the sidebar move the window, as a title bar would.
        .background { Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture()) }
        .background(SpaceSwipe(
            canGo: { forward in canSwipeSpace(forward: forward) },
            progress: { travel in
                if let travel {
                    let allowed = canSwipeSpace(forward: travel < 0)
                    drift.travel = travel
                    drift.x = Motion.reduced ? 0 : SpaceSwipeMath.drift(travel: travel, canGo: allowed)
                } else {
                    withAnimation(Motion.settle) {
                        drift.x = 0
                        drift.travel = 0
                    }
                }
            },
            swiped: { forward in
                drift.x = 0
                drift.travel = 0
                browser.switchSpace(by: forward ? 1 : -1)
            }
        ))
        .contextMenu { SidebarMenu() }
        .testLabel("sidebar")
    }
}

/// Right-clicking empty sidebar.
struct SidebarMenu: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        Button("New Tab") { browser.showCommandBar(.newTab) }
        Button("New Folder") { browser.newFolder() }
        if !browser.isPrivate {
            Divider()
            Button("Edit Space…") { browser.editingSpaceID = browser.currentSpaceID }
            Button("New Space…") { browser.creatingSpace = true }
        }
    }
}

struct SidebarTopBar: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        // The page the buttons act on: a peek's while one is open.
        let tab = browser.pageTab
        let loading = tab?.isLoading == true
        HStack(spacing: 2) {
            Spacer()
            SidebarIconButton(symbol: "sidebar.left",
                              help: Shortcuts.shared.help(browser.sidebarVisible ? "Hide Sidebar" : "Keep Sidebar Open", .toggleSidebar)) {
                browser.toggleSidebar()
            }
            .testLabel("sidebar-toggle")
            Divider().frame(height: 13).padding(.horizontal, 3)
            SidebarIconButton(symbol: "chevron.left", help: Shortcuts.shared.help("Back", .back), disabled: !(tab?.canGoBack ?? false),
                              menu: { browser.pageEntries(forward: false) }) {
                browser.goBack()
            }
            .testLabel("back")
            SidebarIconButton(symbol: "chevron.right", help: Shortcuts.shared.help("Forward", .forward), disabled: !(tab?.canGoForward ?? false),
                              menu: { browser.pageEntries(forward: true) }) {
                browser.goForward()
            }
            .testLabel("forward")
            SidebarIconButton(symbol: loading ? "xmark" : "arrow.clockwise", help: loading ? "Stop" : Shortcuts.shared.help("Reload", .reload),
                              disabled: tab == nil) {
                if loading { browser.stopLoading() } else { browser.reloadClicked(with: NSEvent.modifierFlags) }
            }
            .testLabel("reload")
        }
        .padding(.leading, 72)   // the window's traffic lights sit here
        .frame(height: 30)
        .background(TitleBarArea())
        .testLabel("topbar")
    }
}

struct AddressPill: View {
    @Environment(Browser.self) private var browser
    @State private var showingSite = false
    @State private var copied = false
    @State var hovering = false

    var body: some View {
        let url = browser.pageTab?.url
        let site = Browser.siteKey(url) != nil ? url : nil
        // Nothing where the blocker can't be switched.
        let blocker = site.flatMap { browser.canSwitchBlocker ? browser.blocksAds(on: $0) : nil }
        // A plain shield comes over the end of the address, which stays where it is.
        let isShieldOverAddress = blocker == true && hovering
        // The split on screen, unless a peek or a Little Hop window is what the pill is about.
        let split = browser.peek == nil && browser.activeLittleID == nil ? browser.visibleSplit : nil
        HStack(spacing: 0) {
            if let site {
                // The site's own settings: blocker, zoom, camera, data.
                Button { showingSite = true } label: {
                    if URLInput.isNotSecure(site) {
                        AddressSign("Not Secure", tint: .orange)
                            .padding(.leading, 4)
                            .padding(.trailing, 6)
                            .testLabel("not-secure")
                    } else {
                        Image(systemName: site.scheme == "https" ? "lock.fill" : "globe")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 32)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(.plain)
                .help("Site Settings")
                .accessibilityLabel(URLInput.isNotSecure(site) ? "Not Secure, Site Settings" : "Site Settings")
                .testLabel("site-button")
                .popover(isPresented: $showingSite, arrowEdge: .bottom) { SitePanel(url: site) }
            }
            Button { browser.showCommandBar(.editCurrent) } label: {
                HStack(spacing: 7) {
                    if let url {
                        if site == nil {
                            Image(systemName: "globe").font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Text(URLInput.display(url))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        Text("Search or enter address")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .padding(.leading, site == nil ? 10 : 0)
                .padding(.trailing, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Shortcuts.shared.help("Open Location", .openLocation))
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: isShieldOverAddress ? 14 : 0)
                    Color.clear.frame(width: isShieldOverAddress ? BlockerSign.width : 0)
                }
            }
            .padding(.trailing, blocker == false ? BlockerSign.width : 0)
            .overlay(alignment: .trailing) {
                if let site, let blocker {
                    BlockerSign(isOn: blocker, isShown: !blocker || hovering) {
                        browser.setBlocker(!blocker, for: Browser.siteKey(site) ?? "")
                    }
                }
            }
            if let zoom = browser.frontZoom, zoom.isChanged {
                Button { browser.zoom(to: nil) } label: { AddressSign("\(zoom.percent)%", tint: .secondary) }
                    .buttonStyle(.plain)
                    .help(Shortcuts.shared.help("Reset Zoom", .actualSize))
                    .accessibilityLabel("Reset Zoom")
                    .accessibilityValue("\(zoom.percent)%")
                    .testLabel("zoom-sign")
            }
            if let split { SplitIndicator(split: split) }
            if browser.pageTab?.readerAvailable == true {
                SidebarIconButton(symbol: browser.reader == nil ? "doc.plaintext" : "doc.plaintext.fill",
                                  help: Shortcuts.shared.help("Reader", .reader)) { browser.toggleReader() }
                    .testLabel("reader-button")
            }
            if url != nil {
                SidebarIconButton(symbol: copied ? "checkmark" : "link", help: Shortcuts.shared.help("Copy Link", .copyURL)) {
                    browser.copySelectedURL()
                    copied = true
                }
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1))
                    if !Task.isCancelled { copied = false }
                }
                .testLabel("copy-url")
            }
        }
        .onChange(of: url) { copied = false }
        .onHover { hovering = $0 }
        .padding(.horizontal, 4)
        .glassEffect(.regular, in: .rect(cornerRadius: 12))
        .testLabel("address")
        .contextMenu {
            Button("Copy Link") { browser.copySelectedURL() }
        }
    }
}

/// A few letters on a small capsule in the address pill.
private struct AddressSign: View {
    let text: String
    let tint: Color

    init(_ text: String, tint: Color) {
        self.text = text
        self.tint = tint
    }

    var body: some View {
        // Toward black or white, to read on glass of any tint.
        let color = tint.mix(with: .primary, by: 0.4)
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .monospacedDigit()
            .fixedSize()
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(tint.opacity(0.18), in: .capsule)
            .frame(height: 32)
            .contentShape(Rectangle())
    }
}

/// “Block ads and trackers” from the site's settings, in the address pill: a
/// slashed shield while it's off, and a plain one under the pointer.
private struct BlockerSign: View {
    static let width: CGFloat = 22
    let isOn: Bool
    let isShown: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // Only the picture hides: VoiceOver finds the button without a pointer.
            Image(systemName: isOn ? "shield" : "shield.slash")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .opacity(isShown ? 1 : 0)
                .frame(width: Self.width, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(isShown)
        .help(isOn ? "Ads and trackers are blocked on this site. Click to allow them."
                   : "Ads and trackers aren’t blocked on this site. Click to block them.")
        .accessibilityLabel("Block ads and trackers")
        .accessibilityValue(isOn ? "On" : "Off")
        .testLabel(isShown ? "blocker-sign" : "")
    }
}

/// In the address pill while a split shows: a mini split-window outline with
/// the focused pane filled. Clicking moves to the next pane.
struct SplitIndicator: View {
    @Environment(Browser.self) private var browser
    let split: VisibleSplit

    var body: some View {
        let count = split.tabs.count
        Button { browser.focusAdjacentPane(1) } label: {
            HStack(spacing: 1.5) {
                ForEach(split.tabs.indices, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(Color.primary.opacity(index == split.focusedIndex ? 0.78 : 0.14))
                }
            }
            .padding(2)
            .frame(width: count > 2 ? 22 : 18, height: 12)
            .overlay(RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.32), lineWidth: 1))
            .frame(width: 24, height: 32)
            .contentShape(Rectangle())
            .animation(.snappy(duration: 0.18), value: split.focusedIndex)
        }
        .buttonStyle(.plain)
        .help(Shortcuts.shared.help("Next Pane", .focusNextPane))
        .accessibilityLabel("Pane \(split.focusedIndex + 1) of \(count)")
        .testLabel("split-indicator")
    }
}

// MARK: - The list

/// Pinned tabs and folders, then Today's tabs, in one list so a drag can
/// carry a row anywhere in it. While dragging, the row lifts out, the rest
/// close up, and a slot opens where it would land.
struct SidebarList: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session
    /// Non-observed geometry and pointer storage so scrolling or moving a drag
    /// pointer never triggers full-list SwiftUI body rebuilds.
    final class LayoutBox {
        var metrics = ScrollMetrics()
        var width: CGFloat = 240
        var contentFrame = CGRect.zero
        var visibleFrame = CGRect.zero
        var location = CGPoint.zero
    }

    @State private var drag: DragState?
    /// A press that didn't start on a row; ignored until released.
    @State private var ignoringPress = false
    @State private var scroll = ScrollPosition(edge: .top)
    @State private var box = LayoutBox()
    @State private var autoScrollSpeed: CGFloat = 0
    @State private var autoScroll: Task<Void, Never>?
    @State private var springLoad: Task<Void, Never>?
    /// True while the mouse is down for a drag. It resets on its own if the
    /// drag is cancelled rather than ended (the sidebar hid under it, say).
    @GestureState private var pressing = false

    struct DragState: Equatable {
        var id: UUID
        var isFolder: Bool
        /// A split's row, carried whole.
        var splitID: UUID?
        var startDepth: Int
        /// The pointer's distance below the row's top when it was picked up.
        var grab: CGFloat
        /// Start x in window (`.global`) coordinates.
        var startX: CGFloat
        var placement: SidebarPlacement?
        /// Not picked up from this list: a favorite, or links or files (see SidebarDropArea).
        var isVisitor = false
    }

    struct ScrollMetrics: Equatable {
        var offset: CGFloat = 0
        var viewport: CGFloat = 0
        var content: CGFloat = 0
    }

    var body: some View {
        let layout = layout(hiding: drag?.id)
        let elements = layout.elements(gap: drag?.placement?.gap, highlightEmpty: drag?.placement == .emptyPinned)
        let elementIDs = elements.map(\.id)
        let selectedTabID = browser.currentSpace.selectedTabID
        let visibleSplitID = browser.visibleSplit?.id
        let slot = layout.selectionSlot(in: elements, selectedTabID: selectedTabID, visibleSplitID: visibleSplitID)
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(elements) { element in
                    view(for: element, folders: layout.folders, activeFolderID: slot?.folderID)
                        .frame(height: element.height, alignment: .top)
                }
            }
            .background(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    if let slot {
                        SelectionPill()
                            .frame(height: slot.height)
                            .offset(y: slot.top)
                            .transition(.opacity)
                    }
                }
                .animation(Motion.glide, value: elementIDs)
                .animation(Motion.snap, value: selectedTabID)
                .animation(Motion.snap, value: visibleSplitID)
            }
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .scrollTargetLayout()
            .coordinateSpace(.named(SidebarLayout.coordinateSpace))
            .simultaneousGesture(dragGesture)
            .onChange(of: pressing) {
                guard !pressing else { return }
                if drag != nil { cancelDrag() }
                ignoringPress = false
            }
            .animation(Motion.glide, value: elementIDs)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { box.width = $0 }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { old, new in
                box.contentFrame = new
                // The list moved under a still pointer (it scrolled, say):
                // the pointer is over another place in it now.
                if drag != nil, old.minY != new.minY { place() }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            box.visibleFrame = $0
            session.listTop = $0.minY
        }
        .background(WindowEventWatch(kinds: [.otherMouseUp]) { event, window in middleClicked(event, in: window) })
        .background(SidebarDropArea(session: session, visit: visit, leave: leave, land: land) { urls, target in
            withAnimation(.snappy(duration: 0.25)) { browser.openDropped(urls, at: target) }
        })
        .scrollPosition($scroll)
        .scrollIndicators(.never)
        .onChange(of: browser.currentSpaceID) { cancelDrag() }
        .onChange(of: browser.renamingFolderID) { _, id in
            // Mount an offscreen folder's editor before the buffered keys arrive.
            if let id { scroll.scrollTo(id: SidebarElement.ID.row(id)) }
        }
        .onChange(of: session.cancels) {
            // Escape: put it back, and ignore the rest of this press.
            // (A favorite's press is the favorites' to ignore.)
            guard let drag, !drag.isVisitor else { return }
            cancelDrag()
            ignoringPress = true
        }
        .onDisappear { cancelDrag() }
        .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
            ScrollMetrics(offset: geometry.contentOffset.y, viewport: geometry.containerSize.height,
                          content: geometry.contentSize.height)
        } action: { box.metrics = $1 }
    }

    private func layout(hiding id: UUID?) -> SidebarLayout {
        let space = browser.currentSpace
        let tabs = browser.tabs
        return SidebarLayout(pinned: space.pinned, today: space.today, splits: space.splits, hiding: id) {
            tabs[$0] != nil
        }
    }

    @ViewBuilder
    private func view(for element: SidebarElement, folders: [UUID: Folder], activeFolderID: UUID?) -> some View {
        let space = browser.currentSpace
        switch element {
        case .header:
            SpaceHeader(space: space)
                .testLabel("header")
        case .emptyPinned(let highlighted):
            Text("Drag tabs here to pin them")
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(highlighted ? 0.8 : 0), lineWidth: 1.5))
                .padding(.bottom, 2)
                .testLabel("empty-pinned")
        case .row(let row):
            let selectedID = space.selectedTabID
            let dragging = browser.sidebarDragging
            Group {
                if row.isFolder {
                    if let folder = folders[row.id] {
                        FolderRow(folder: folder, depth: row.depth, targeted: drag?.placement == .into(row.id),
                                  activeTab: activeFolderID == row.id ? browser.selectedTab : nil, dragging: dragging)
                    }
                } else if let splitID = row.splitID, let split = browser.split(id: splitID, in: space) {
                    SplitRow(split: split, tabs: row.splitTabIDs.compactMap { browser.tabs[$0] }, depth: row.depth,
                             onScreen: browser.visibleSplit?.id == split.id, selectedTabID: selectedID, dragging: dragging)
                } else if let tab = browser.tabs[row.id] {
                    TabRow(tab: tab, depth: row.depth, selected: selectedID == tab.id, dragging: dragging)
                }
            }
            .padding(.bottom, 1)
            .transition(.asymmetric(
                insertion: Motion.reduced
                    ? .opacity
                    : .scale(scale: 0.94, anchor: .leading).combined(with: .opacity),
                removal: .opacity
            ))
        case .gap(let depth):
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                .padding(.leading, CGFloat(depth) * SidebarLayout.indent)
                .padding(.bottom, 1)
                .transition(.opacity)
        case .divider:
            TodayDivider()
        case .newTab:
            NewTabRow(dragging: browser.sidebarDragging)
                .padding(.bottom, 1)
        }
    }

    /// The middle button closes the tab it's on, as in other browsers; on
    /// a split's row, it unloads an all-pinned split intact or closes the
    /// segment under the pointer.
    private func middleClicked(_ event: NSEvent, in window: NSWindow) -> Bool {
        // Not through something covering the sidebar (the command bar, a sheet).
        guard event.buttonNumber == 2, drag == nil, browser.commandBar == nil, !browser.creatingSpace,
              browser.editingSpaceID == nil, let content = window.contentView else { return false }
        let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        guard box.visibleFrame.contains(point),
              let row = layout(hiding: nil).row(at: point.y - box.contentFrame.minY)?.row, !row.isFolder else { return false }
        let space = browser.currentSpace
        if row.isSplit, let splitID = row.splitID, let split = browser.split(id: splitID, in: space) {
            if browser.isAllPinned(split, in: space) {
                browser.askToUnload(split, in: space)
                return true
            }
            let expandedIndex: Int = {
                guard browser.visibleSplit?.id == split.id,
                      let focused = space.selectedTabID,
                      let idx = row.splitTabIDs.firstIndex(of: focused) else { return 0 }
                return idx
            }()
            let index = SplitRow.segment(at: point.x - box.visibleFrame.minX, width: box.width, depth: row.depth,
                                         count: row.splitTabIDs.count, expandedIndex: expandedIndex)
            guard row.splitTabIDs.indices.contains(index), let tab = browser.tabs[row.splitTabIDs[index]] else { return false }
            browser.askToClose(tab)
            return true
        }
        guard let tab = browser.tabs[row.id] else { return false }
        browser.askToClose(tab)
        return true
    }

    /// Converts a window (`.global`) point into list-content coordinates.
    /// Only used while the sidebar is stationary (not slid out). From the
    /// rows' own frame: the scroll view's lags behind when favorites appear
    /// above it, which put rows a few points off until the next resize.
    private func localPoint(_ global: CGPoint) -> CGPoint {
        CGPoint(x: global.x - box.contentFrame.minX, y: global.y - box.contentFrame.minY)
    }

    // MARK: Dragging

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($pressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                if drag == nil {
                    guard !ignoringPress else { return }
                    let localStart = localPoint(value.startLocation)
                    let full = layout(hiding: nil)
                    guard let picked = full.row(at: localStart.y),
                          browser.renamingFolderID != picked.row.id
                    else {
                        ignoringPress = true
                        return
                    }
                    let row = picked.row
                    // It starts with its own place held open, so the rest don't jump.
                    let siblings = row.section == .pinned ? full.pinned : full.today
                    let held = SidebarGap(section: row.section, index: siblings.firstIndex(of: row) ?? 0, depth: row.depth)
                    let start = layout(hiding: row.id).placement(y: picked.top + SidebarLayout.rowHeight / 2,
                                                                 depthHint: row.depth, isFolder: row.isFolder,
                                                                 current: .gap(held, .pinnedEnd))
                    guard !session.isActive else {
                        ignoringPress = true
                        return
                    }
                    box.location = value.location
                    drag = DragState(id: row.id, isFolder: row.isFolder, splitID: row.splitID, startDepth: row.depth,
                                     grab: localStart.y - picked.top, startX: value.startLocation.x, placement: start)
                    let source: TabDragSession.Source = if let splitID = row.splitID { .split(splitID) }
                        else if row.isFolder { .folder(row.id) } else { .tab(row.id) }
                    session.begin(source, at: value.location)
                    browser.sidebarDragging = true
                }
                box.location = value.location
                place()
                updateAutoScroll()
            }
            .onEnded { _ in finish() }
    }

    private func isOutsideList(_ point: CGPoint) -> Bool {
        if session.peekSlidOut || session.isOverContent { return true }
        let localX = point.x - box.visibleFrame.minX
        return localX < -30 || localX > box.width + 40
    }

    /// Works out where the dragged row would land now: a slot in the list,
    /// or (a tab carried onto the pages) a place in a split.
    private func place() {
        guard let current = drag else { return }
        if current.isVisitor { return findSlot(for: current) }
        // The row went away under the drag (closed, archived, its split ended).
        let exists = if let splitID = current.splitID { browser.split(id: splitID) != nil }
            else if current.isFolder { browser.currentSpace.pinned.node(current.id) != nil }
            else { browser.tabs[current.id] != nil }
        guard exists else {
            cancelDrag()
            return
        }
        let pointer = box.location
        session.location = pointer
        session.followPeek(in: browser)
        let carriesTab = !current.isFolder && current.splitID == nil
        // Over the favorites, a tab takes a place among them.
        session.aimAtFavorites(with: carriesTab ? browser.tabs[current.id] : nil, in: browser)
        // Out of the window, a tab goes to a window of its own.
        // (Out of the window is asked either way, so a pointer back over the
        // favorites from outside isn't still taken for outside.)
        let leftWindow = session.aimOutside(allowed: carriesTab && !browser.isPrivate && session.favoriteDrop == nil)
        if session.favoriteDrop != nil || leftWindow {
            session.target = nil
            if session.preview != nil { session.preview = nil }
            drag?.placement = nil
            springLoad?.cancel()
            showGhost()
            return
        }
        if session.aimAtSpaces(excluding: browser.currentSpaceID, allowed: !browser.isPrivate) != nil {
            session.target = nil
            if session.preview != nil { session.preview = nil }
            drag?.placement = nil
            springLoad?.cancel()
            showGhost()
            return
        }
        session.aimAtContent(dragging: carriesTab ? current.id : nil)
        findSlot(for: current)
    }

    /// The slot in the list under the pointer, held open there.
    private func findSlot(for current: DragState) {
        let pointer = box.location
        let local = localPoint(pointer)
        let middle = local.y - current.grab + SidebarLayout.rowHeight / 2
        let depthHint = current.startDepth + Int(((pointer.x - current.startX) / SidebarLayout.indent).rounded())
        // Carried well out of the sidebar (or onto the pages): letting go
        // there leaves the list as it was.
        let outside = isOutsideList(pointer)
        let layout = outside ? nil : layout(hiding: current.id)
        func placement(at y: CGFloat) -> SidebarPlacement? {
            layout?.placement(y: y, depthHint: depthHint, isFolder: current.isFolder,
                              current: current.placement)
        }
        let next = placement(at: middle)
        defer { showGhost() }
        guard next != current.placement else { return }
        // A pointer resting on a boundary doesn't make the slot flicker:
        // it has to go a few points past.
        if current.placement != nil, next != nil,
           placement(at: middle - 4) == current.placement || placement(at: middle + 4) == current.placement { return }
        drag?.placement = next
        scheduleSpringLoad(next)
    }

    /// Tells the window how the dragged row looks: where it is, how deep it
    /// would land, and whether letting go would put it anywhere.
    private func showGhost() {
        // macOS draws what's carried in from outside the window.
        guard let drag, session.isActive else { return }
        let depth = CGFloat(drag.placement?.gap?.depth ?? 0)
        let ghost = TabDragSession.Ghost.row(leading: box.visibleFrame.minX + depth * SidebarLayout.indent,
                                             width: box.width - depth * SidebarLayout.indent, grab: drag.grab)
        if session.ghost != ghost { withAnimation(.snappy(duration: 0.18)) { session.ghost = ghost } }
        let lands = drag.placement != nil || session.target != nil || session.spaceTarget != nil || session.favoriteDrop != nil
            || session.outsideWindow
        if session.willLand != lands { session.willLand = lands }
    }

    /// Holding a row over a closed folder opens it.
    private func scheduleSpringLoad(_ placement: SidebarPlacement?) {
        springLoad?.cancel()
        guard case .into(let id)? = placement, case .folder(let folder)? = browser.currentSpace.pinned.node(id),
              !folder.isOpen else { return }
        springLoad = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, drag?.placement == .into(id) else { return }
            browser.toggleFolder(id)
            place()
        }
    }

    private func updateAutoScroll() {
        let pointer = box.location
        guard drag != nil, session.spaceTarget == nil, !isOutsideList(pointer) else {
            autoScrollSpeed = 0
            autoScroll?.cancel()
            autoScroll = nil
            return
        }
        let y = localPoint(pointer).y - box.metrics.offset
        let edge: CGFloat = 30
        if y < edge {
            autoScrollSpeed = -min(14, (edge - y) / 2.5)
        } else if y > box.metrics.viewport - edge {
            autoScrollSpeed = min(14, (y - (box.metrics.viewport - edge)) / 2.5)
        } else {
            autoScrollSpeed = 0
        }
        guard autoScrollSpeed != 0, autoScroll == nil else { return }
        autoScroll = Task {
            while !Task.isCancelled, self.drag != nil, autoScrollSpeed != 0 {
                let limit = max(0, box.metrics.content - box.metrics.viewport)
                let next = min(max(0, box.metrics.offset + autoScrollSpeed), limit)
                if next != box.metrics.offset { scroll.scrollTo(y: next) }
                try? await Task.sleep(for: .milliseconds(16))
            }
            autoScroll = nil
        }
    }

    private func finish() {
        if drag != nil, session.wasCalledOff() { return cancelDrag() }
        let done = drag
        let target = session.target
        let spaceTarget = session.spaceTarget
        let favoriteDrop = session.favoriteDrop
        let outside = session.outsideWindow ? session.screenLocation : nil
        stopTasks()
        guard let done else { return }
        endSession()
        withAnimation(.snappy(duration: 0.25)) {
            if let index = favoriteDrop, done.splitID == nil, !done.isFolder, let tab = browser.tabs[done.id] {
                browser.addToFavorites(tab, at: index)
            } else if let outside, done.splitID == nil, !done.isFolder, let tab = browser.tabs[done.id] {
                browser.moveToNewWindow(tab, at: outside)
            } else if let destID = spaceTarget, let dest = browser.space(destID) {
                let item: SpaceMoveItem = if let splitID = done.splitID { .split(splitID) }
                    else if done.isFolder { .folder(done.id) } else { .tab(done.id) }
                browser.moveToSpace(item, to: dest)
            } else if let target, done.splitID == nil, !done.isFolder, let tab = browser.tabs[done.id] {
                browser.dropInSplit(tab, at: target)
            } else if let placement = done.placement {
                if let splitID = done.splitID {
                    browser.moveSplit(splitID, to: placement.target)
                } else {
                    browser.move(done.id, to: placement.target)
                }
            }
            drag = nil
            browser.sidebarDragging = false
        }
    }

    /// Something from outside the list is over it: a favorite, or links or
    /// files (nil). Its slot opens as a dragged row's does. False if it
    /// wouldn't land there.
    private func visit(_ favorite: UUID?, at point: CGPoint) -> Bool {
        session.location = point
        guard drag?.isVisitor != false, session.isOverSidebar, !isOutsideList(point),
              (0...box.metrics.viewport).contains(localPoint(point).y - box.metrics.offset) else {
            leave()
            return false
        }
        box.location = point
        if drag == nil {
            // Links and files come in from either side: right of the middle is deeper in folders.
            drag = DragState(id: favorite ?? UUID(), isFolder: false, startDepth: 0, grab: SidebarLayout.rowHeight / 2,
                             startX: favorite == nil ? box.visibleFrame.midX : point.x, isVisitor: true)
            browser.sidebarDragging = true
        }
        place()
        updateAutoScroll()
        return drag?.placement != nil
    }

    /// It went elsewhere, or was called off: the slot closes.
    private func leave() {
        guard drag?.isVisitor == true else { return }
        stopTasks()
        withAnimation(.snappy(duration: 0.25)) { drag = nil }
        // A favorite's drag goes on, and ends with the favorites.
        if !session.isActive { browser.sidebarDragging = false }
    }

    /// It was let go: where it lands.
    private func land() -> DropTarget? {
        let target = drag?.isVisitor == true ? drag?.placement?.target : nil
        leave()
        return target
    }

    /// Puts a drag back without moving anything.
    private func cancelDrag() {
        if drag?.isVisitor == true { return leave() }
        stopTasks()
        // A flag left set with no drag going anywhere is cleared too.
        guard drag != nil || (browser.sidebarDragging && !session.isActive) else { return }
        endSession()
        withAnimation(.snappy(duration: 0.25)) {
            drag = nil
            browser.sidebarDragging = false
        }
    }

    /// The window's part of a drag this list started.
    private func endSession() {
        if session.source?.isSidebarRow == true { session.end() }
        session.settlePeek(in: browser)
    }

    private func stopTasks() {
        ignoringPress = false
        springLoad?.cancel()
        autoScroll?.cancel()
        autoScroll = nil
        autoScrollSpeed = 0
    }
}

struct SpaceHeader: View {
    @Environment(Browser.self) private var browser
    let space: Space

    var body: some View {
        HStack(spacing: 2) {
            if browser.isPrivate {
                Label(space.name, systemImage: "eye.slash.fill")
            } else {
                Menu {
                    ForEach(browser.spaces) { target in
                        Button { browser.switchToSpace(target) } label: {
                            Label { Text(target.name) } icon: { Image(nsImage: target.tint.menuDotImage) }
                        }
                    }
                    Divider()
                    Button("Edit Space…") { browser.editingSpaceID = space.id }
                    Button("New Space…") { browser.creatingSpace = true }
                } label: {
                    HStack(spacing: 7) {
                        Text(space.name)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help("Switch or edit space")
            }
            Spacer(minLength: 0)
            let folders = space.pinned.compactMap { node -> Bool? in
                if case .folder(let folder) = node { return folder.isOpen }
                return nil
            }
            if !folders.isEmpty {
                let fold = folders.contains(true)
                SidebarIconButton(symbol: fold ? "chevron.up" : "chevron.down",
                                  help: fold ? "Collapse Folders" : "Expand Folders") {
                    browser.setTopFolders(open: !fold)
                }
                .testLabel("fold-folders")
            }
            SidebarIconButton(symbol: "folder.badge.plus", help: Shortcuts.shared.help("New Folder", .newFolder)) {
                browser.newFolder()
            }
            .testLabel("new-folder")
        }
        .font(.system(size: 14, weight: .semibold))
        .lineLimit(1)
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .contextMenu { SidebarMenu() }
    }
}

struct TodayDivider: View {
    @Environment(Browser.self) private var browser
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        let count = browser.currentSpace.today.count
        HStack(spacing: 9) {
            Text("Today").font(.system(size: 13, weight: .semibold))
            Text("\(count)")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.primary.opacity(0.06), in: .capsule)
            Spacer()
            if count > 0 {
                Button("Archive…") { browser.confirmClearToday() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .focused($focused)
                    .opacity(hovering || focused ? 1 : 0)
                    .help(Shortcuts.shared.help("Archive Today’s Tabs", .archiveToday))
                    .testLabel("archive-today")
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

struct NewTabRow: View {
    @Environment(Browser.self) private var browser
    var dragging = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button { browser.showCommandBar(.newTab) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "plus").frame(width: 16)
                    Text("New Tab")
                    Spacer(minLength: 2)
                    KeyHint(text: Shortcuts.shared.glyphs(for: .newTab))
                }
                .font(.system(size: 13, weight: .medium))
                .padding(.horizontal, 8)
                .frame(maxHeight: .infinity)
                .background(.primary.opacity(hovering && !dragging ? 0.10 : 0.045), in: .rect(cornerRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableIconStyle(scale: Motion.Give.row))
            .onHover { hovering = $0 }
            .testLabel("newtab")
            SidebarIconButton(symbol: "rectangle.split.2x1", help: Shortcuts.shared.help("Open in Split View", .openSplit),
                              disabled: browser.selectedTab == nil) { browser.showCommandBar(.split()) }
                .padding(2)
                .background(.primary.opacity(0.045), in: .rect(cornerRadius: 8))
                .testLabel("new-split")
        }
        .padding(.vertical, 1)
    }
}

/// Observe audio changes here so they don't rebuild the entire sidebar.
private struct SidebarAudioSection: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let playing = browser.settings.showsMiniPlayer ? browser.backgroundAudioTabs : []
        Group {
            if !playing.isEmpty {
                SidebarAudioBar(tabs: playing)
                    .transition(Motion.reduced ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.settle ?? Motion.fade, value: playing.map(\.id))
    }
}

/// Compact glass audio player for background tabs making sound (or paused from here).
struct SidebarAudioBar: View {
    @Environment(Browser.self) private var browser
    let tabs: [BrowserTab]

    var body: some View {
        VStack(spacing: 4) {
            ForEach(tabs.prefix(2)) { tab in
                HStack(spacing: 6) {
                    Button { browser.select(tab) } label: {
                        HStack(spacing: 7) {
                            Favicon(tab: tab)
                            Text(tab.displayTitle)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(.primary)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Go to “\(tab.displayTitle)”")

                    Image(systemName: "waveform")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tab.isMuted ? AnyShapeStyle(.tertiary) : AnyShapeStyle(browser.currentSpace.tint.color))
                        .symbolEffect(.variableColor.iterative.dimInactiveLayers,
                                      options: .repeat(.continuous),
                                      isActive: tab.isPlayingAudio && !tab.isMuted && !Motion.reduced && !Motion.light)
                        .allowsHitTesting(false)

                    RowButton(symbol: tab.isPlayingAudio ? "pause.fill" : "play.fill",
                              help: tab.isPlayingAudio ? "Pause" : "Resume") {
                        browser.toggleMiniPlayerPlayPause(tab)
                    }
                    RowButton(symbol: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                              help: tab.isMuted ? "Unmute Tab" : "Mute Tab",
                              tint: tab.isMuted ? nil : browser.currentSpace.tint.color) {
                        browser.toggleMute(tab)
                    }
                    if tab.miniPlayerPaused, !tab.isPlayingAudio {
                        RowButton(symbol: "xmark", help: "Dismiss") {
                            browser.dismissMiniPlayer(tab)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 32)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 10))
                .contextMenu { TabMenu(tab: tab) }
            }
        }
        .testLabel("audio-bar")
    }
}

struct SidebarBottomBar: View {
    @Environment(Browser.self) private var browser
    let drift: SpaceDrift

    @Environment(\.openSettings) private var openSettings

    /// A dot or the plus after them, with the gap to the next.
    static let slot: CGFloat = 20

    /// The dots that fit beside the plus: the current space's and, on both
    /// sides, the ones a swipe goes to.
    static func shownDots(of count: Int, active: Int, width: CGFloat) -> Range<Int> {
        let fitting = max(1, Int(width / slot) - 1)
        let first = max(0, min(count - fitting, active - fitting / 2))
        return first..<min(count, first + fitting)
    }

    var body: some View {
        HStack(spacing: 2) {
            DownloadsButton()
            // In a private window too, as ⌘Y: that window's own, kept in memory.
            SidebarIconButton(symbol: "clock.arrow.circlepath", help: Shortcuts.shared.help("Library", .library)) {
                browser.showingLibrary = true
            }
            .testLabel("library")
            Spacer(minLength: 0)
            if browser.isPrivate {
                Text("Private")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("Nothing is kept after this window closes")
            } else {
                // Keep the active dot and its swipe neighbors in view even
                // with dozens of spaces. The name menu lists every space.
                GeometryReader { geometry in
                    let spaces = browser.spaces
                    let active = spaces.firstIndex { $0.id == browser.currentSpaceID } ?? 0
                    HStack(spacing: 2) {
                        ForEach(spaces[Self.shownDots(of: spaces.count, active: active, width: geometry.size.width)]) { space in
                            SpaceDot(space: space, drift: drift)
                        }
                        RowButton(symbol: "plus", help: "New Space") { browser.creatingSpace = true }
                            .testLabel("new-space")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Spacer(minLength: 0)
            SidebarIconButton(symbol: "gearshape", help: "Settings") { openSettings() }
                .testLabel("settings")
        }
        .padding(.horizontal, 3)
        // Leave room above the dots' 6pt drop halo for edge scrolling.
        .frame(height: 38)
        .testLabel("bottombar")
    }
}

struct SpaceDot: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session
    let space: Space
    let drift: SpaceDrift
    @State private var hovering = false

    private var swipeNeighborScale: CGFloat {
        guard !Motion.reduced else { return 1 }
        let travel = drift.travel
        guard travel != 0,
              let currentIndex = browser.spaces.firstIndex(where: { $0.id == browser.currentSpaceID }),
              let myIndex = browser.spaces.firstIndex(where: { $0.id == space.id }) else { return 1 }
        let targetIndex = currentIndex + (travel < 0 ? 1 : -1)
        guard myIndex == targetIndex else { return 1 }
        return 1 + 0.35 * min(1, abs(travel) / SpaceSwipeMath.commitDistance)
    }

    var body: some View {
        let current = browser.currentSpaceID == space.id
        let targeted = session.spaceTarget == space.id
        Button { browser.switchToSpace(space) } label: {
            ZStack {
                if targeted {
                    Circle()
                        .strokeBorder(space.tint.color, lineWidth: 1.5)
                        .frame(width: 18, height: 18)
                } else if !current {
                    // Dimmed, so the current space stands out; the outline is what
                    // shows against the sidebar, whatever the color.
                    Circle()
                        .strokeBorder(.primary.opacity(hovering ? 0.85 : 0.6), lineWidth: 1)
                        .frame(width: 12, height: 12)
                }
                Capsule()
                    .fill(space.tint.color.opacity(current || targeted ? 1 : hovering ? 0.7 : 0.45))
                    .frame(width: current ? 14 : 7, height: 7)
                    .scaleEffect(targeted ? 1.5 : swipeNeighborScale)
            }
            .frame(width: 18, height: 24)
            .contentShape(Rectangle())
            .animation(Motion.pop, value: current)
            .animation(Motion.pop, value: targeted)
        }
        .buttonStyle(PressableIconStyle(scale: Motion.Give.dot))
        .onHover { hovering = $0 }
        .help(space.name)
        .accessibilityLabel(space.name)
        .accessibilityAddTraits(current ? .isSelected : [])
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { session.spaceDots[space.id] = $0 }
        .onDisappear { session.spaceDots[space.id] = nil }
        .testLabel("spacedot:" + space.name)
        .contextMenu {
            Button("Edit Space…") { browser.editingSpaceID = space.id }
            if browser.spaces.count > 1 {
                Button("Delete Space…", role: .destructive) { browser.confirmDelete(space) }
            }
        }
    }
}

import SwiftUI

/// The favorites: site icons in rows above the pinned tabs, each space
/// its own. Drag one among the others to reorder (they
/// step aside as it passes), down into the list to pin or unpin it there, or
/// out onto the pages to open it in a split; right-click for more.
struct FavoritesGrid: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session
    /// Non-observed geometry storage so render-only horizontal swipe drift or
    /// arrival nudges never trigger SwiftUI redraws of `FavoritesGrid`.
    final class LayoutBox {
        var tileFrames: [UUID: CGRect] = [:]
        var gridFrame: CGRect = .zero
        var visibleFrame: CGRect = .zero
        var columns = 1
        var tileHeight: CGFloat = 42
        var count = 0
    }

    @State private var height: CGFloat = 42
    /// The width the tiles have to share.
    @State private var width: CGFloat = 0
    @State private var box = LayoutBox()
    @State private var dragging: UUID?
    /// How the one carried looks anywhere but over the list.
    @State private var tileGhost = TabDragSession.Ghost.none
    /// The order before the drag, for putting it back on Escape.
    @State private var originalOrder: [UUID]?
    /// A drag called off: ignored until the mouse comes up.
    @State private var ignoring = false
    @GestureState private var pressing = false

    private func publishSlots() {
        guard box.visibleFrame.width > 0 else { return }
        session.favoriteSlots = FavoriteSlots(frame: box.gridFrame, visible: box.visibleFrame,
                                              columns: box.columns, tileHeight: box.tileHeight,
                                              count: box.count)
    }

    var body: some View {
        let favorites = browser.currentFavorites
        // A tab from the list held over the favorites: its place opens.
        let incoming = session.favoriteDrop.flatMap { _ in session.source.flatMap { source -> BrowserTab? in
            guard case .tab(let id) = source else { return nil }
            return browser.tabs[id]
        } }
        var shown = favorites
        if let incoming, let index = session.favoriteDrop, !shown.contains(where: { $0 === incoming }) {
            shown.insert(incoming, at: min(index, shown.count))
        }
        let layout = Self.layout(count: shown.count, width: width)
        return Group {
            if !shown.isEmpty {
                ScrollView(.vertical) { grid(shown, layout, incoming: incoming?.id) }
                    .scrollIndicators(.automatic)
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(height, layout.tallest))
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                        if abs(width - $0) > 0.5 { width = $0 }
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                        box.visibleFrame = $0
                        publishSlots()
                    }
                    .testLabel("favorites")
                    .onChange(of: pressing) { if !pressing { pressEnded() } }
                    .onChange(of: session.cancels) { cancelled() }
                    .onChange(of: browser.currentSpaceID) { if dragging != nil { cancelled() } }
                    .onChange(of: SlotsKey(columns: layout.columns, tileHeight: layout.tileHeight, count: favorites.count), initial: true) { _, key in
                        box.columns = key.columns
                        box.tileHeight = key.tileHeight
                        box.count = key.count
                        publishSlots()
                    }
                    .onDisappear {
                        session.favoriteSlots = nil
                        if dragging != nil { cancelled() }
                    }
            }
        }
    }

    private struct SlotsKey: Equatable {
        var columns: Int
        var tileHeight: CGFloat
        var count: Int
    }

    private func grid(_ favorites: [BrowserTab], _ layout: Layout, incoming: UUID?) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Self.spacing), count: layout.columns), spacing: Self.spacing) {
            ForEach(favorites) { tab in
                FavoriteTile(tab: tab, height: layout.tileHeight, hole: dragging == tab.id || incoming == tab.id)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { box.tileFrames[tab.id] = $0 }
                    .simultaneousGesture(drag(tab))
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            box.gridFrame = $0
            publishSlots()
        }
        .padding(.horizontal, Self.inset)
        .animation(Motion.glide, value: favorites.map(\.id))
        .animation(Motion.glide, value: layout.columns)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            if abs(height - $0) > 0.5 { height = $0 }
        }
    }

    // MARK: Layout

    struct Layout: Equatable {
        let columns: Int
        let tileHeight: CGFloat
        /// As tall as the grid gets: three rows; more scroll, so the sidebar fits a small window.
        var tallest: CGFloat { 3 * tileHeight + 2 * FavoritesGrid.spacing }
    }

    static let spacing: CGFloat = 6
    static let inset: CGFloat = 2
    /// A tile's width, as wide as the sidebar allows, and as narrow as it goes
    /// to keep every favorite in sight.
    static let roomyTile: CGFloat = 48
    static let narrowestTile: CGFloat = 34

    /// As many columns as tiles of roomyTile fit, or more, down to tiles of
    /// narrowestTile, when that shows every favorite in three rows instead of
    /// scrolling. Narrow tiles are as tall as they're wide.
    static func layout(count: Int, width: CGFloat) -> Layout {
        let room = max(0, width - 2 * inset)
        func fitting(_ tile: CGFloat) -> Int { max(1, Int((room + spacing) / (tile + spacing))) }
        let inThreeRows = Int((Double(count) / 3).rounded(.up))
        let columns = max(fitting(roomyTile), min(inThreeRows, fitting(narrowestTile)))
        let tile = (room - spacing * CGFloat(columns - 1)) / CGFloat(columns)
        return Layout(columns: columns, tileHeight: min(42, max(narrowestTile, tile.rounded(.down))))
    }

    // MARK: Dragging

    private func drag(_ tab: BrowserTab) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($pressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                guard !ignoring else { return }
                if dragging == nil {
                    guard !session.isActive, let frame = box.tileFrames[tab.id] else {
                        ignoring = true
                        return
                    }
                    dragging = tab.id
                    originalOrder = browser.currentSpace.favorites
                    session.begin(.favorite(tab.id), at: value.location)
                    tileGhost = .tile(size: frame.size, grab: CGSize(width: value.startLocation.x - frame.minX,
                                                                     height: value.startLocation.y - frame.minY))
                    session.ghost = tileGhost
                    browser.sidebarDragging = true
                }
                track(value.location)
            }
            .onEnded { _ in finish() }
    }

    private func track(_ point: CGPoint) {
        guard let id = dragging, let tab = browser.tabs[id], browser.isFavorite(tab) else { return cancelled() }
        session.location = point
        session.followPeek(in: browser)
        // Out of the favorites, the ones it passed on its way go back where they were.
        if session.favoriteSlots?.zone.contains(point) != true, let originalOrder {
            browser.restoreFavorites(originalOrder, in: browser.currentSpace)
        }
        var isOverList = false
        defer {
            if !isOverList {
                session.list?.area.leave()
                if session.ghost != tileGhost { withAnimation(.snappy(duration: 0.18)) { session.ghost = tileGhost } }
            }
        }
        if session.aimAtSpaces(excluding: browser.currentSpaceID, allowed: !browser.isPrivate) != nil {
            // Back in from outside the window, straight onto a space.
            session.aimOutside(allowed: false)
            session.target = nil
            if session.preview != nil { session.preview = nil }
            session.willLand = true
            return
        }
        // Out of the window: a window of its own opens on the favorite's page.
        if session.aimOutside(allowed: !browser.isPrivate) {
            session.target = nil
            if session.preview != nil { session.preview = nil }
            session.willLand = true
            return
        }
        session.aimAtContent(dragging: id)
        if session.isOverContent {
            session.willLand = session.target != nil
            return
        }
        session.willLand = true
        // Over the list: a slot opens there, as for a dragged tab.
        isOverList = session.list?.area.visit(id, point) == true
        if isOverList { return }
        // Over another favorite: it steps aside, to the side the drag came from.
        let list = browser.currentSpace.favorites
        guard let (otherID, _) = box.tileFrames.first(where: { $0.key != id && list.contains($0.key) && $0.value.contains(point) }),
              let other = browser.tabs[otherID], let from = list.firstIndex(of: id), let to = list.firstIndex(of: otherID)
        else { return }
        let before = to > from ? (to + 1 < list.count ? browser.tabs[list[to + 1]] : nil) : other
        browser.moveFavorite(tab, before: before)
    }

    private func finish() {
        guard !ignoring else {
            ignoring = false
            return
        }
        guard let id = dragging else { return }
        if session.wasCalledOff() { return cancelled() }
        let target = session.target
        let spaceTarget = session.spaceTarget
        let outside = session.outsideWindow ? session.screenLocation : nil
        let slot = session.list?.area.land()
        end()
        if let outside, let tab = browser.tabs[id] {
            browser.moveToNewWindow(tab, at: outside)
        } else if let destID = spaceTarget, let dest = browser.space(destID) {
            browser.moveToSpace(.tab(id), to: dest)
        } else if let target, let tab = browser.tabs[id] {
            withAnimation(.snappy(duration: 0.25)) { browser.dropInSplit(tab, at: target) }
        } else if let slot {
            withAnimation(.snappy(duration: 0.25)) { browser.move(id, to: slot) }
        }
    }

    /// Escape, or the drag went away under it: the order goes back as it was.
    private func cancelled() {
        guard dragging != nil else { return }
        if let originalOrder { browser.restoreFavorites(originalOrder, in: browser.currentSpace) }
        ignoring = true
        end()
    }

    /// The press is over. A drag still going wasn't ended but called off
    /// (the sidebar hid under it, say): nothing lands.
    private func pressEnded() {
        if dragging != nil { cancelled() }
        ignoring = false
    }

    private func end() {
        session.list?.area.leave()
        dragging = nil
        originalOrder = nil
        browser.sidebarDragging = false
        if case .favorite? = session.source { session.end() }
        session.settlePeek(in: browser)
    }
}

struct FavoriteTile: View {
    @Environment(Browser.self) private var browser
    @Environment(\.colorScheme) private var scheme
    let tab: BrowserTab
    var height: CGFloat = 42
    /// The copy that follows the pointer during a drag (as big as the tile it left).
    var lifted = false
    /// The place it left while it's carried.
    var hole = false
    @State private var hovering = false

    var body: some View {
        let space = browser.currentSpace
        let selected = space.selectedTabID == tab.id
        let split = browser.split(of: tab)
        let splitOnScreen = split != nil && browser.visibleSplit?.id == split?.id
        let hovered = hovering && !browser.sidebarDragging && !lifted
        let dark = scheme == .dark
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(selected || lifted ? (dark ? 0.2 : 0.75) : hovered ? (dark ? 0.12 : 0.45) : (dark ? 0.06 : 0.25)))
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(space.tint.color.opacity(selected ? 0.85 : splitOnScreen ? 0.45 : 0), lineWidth: 1.5)
            Favicon(tab: tab, plated: !lifted)
                .scaleEffect(1.25)
            if tab.usingCamera || tab.usingMicrophone {
                Circle().fill(.red).frame(width: 6, height: 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(5)
            } else if tab.isLoading, tab.isAwake {
                LoadingRing(size: 9)
                    .frame(width: 9, height: 9)
                    .allowsHitTesting(false)
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.14).delay(0.25)),
                        removal: .opacity.animation(.easeOut(duration: 0.12))
                    ))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(4)
            }
            if tab.isPlayingAudio || tab.isMuted {
                Button { browser.toggleMute(tab) } label: {
                    Image(systemName: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(tab.isMuted ? AnyShapeStyle(.secondary) : AnyShapeStyle(space.tint.color))
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1.5)
                        .background(Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(dark ? 0.55 : 0.72)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(3.5)
                .help(tab.isMuted ? "Unmute Tab" : "Mute Tab")
            }
            if split != nil {
                // In a split: a crisp split badge on a subtle backing pill, lit while its split is on screen.
                Image(systemName: "rectangle.split.2x1.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(splitOnScreen ? AnyShapeStyle(space.tint.color) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color(nsColor: .windowBackgroundColor).opacity(dark ? 0.55 : 0.72)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(3.5)
                    .help("In Split View")
            }
        }
        .frame(height: lifted ? nil : height)
        .opacity(hole ? 0.35 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture { browser.select(tab) }
        .pressGive(Motion.Give.tile, enabled: !browser.sidebarDragging && !lifted, bouncy: true)
        .onHover { hovering = $0 }
        .help(tab.displayTitle)
        .contextMenu {
            Button("Copy Link") {
                guard let url = tab.url else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
            if tab.hasLeftPinnedHome {
                Button("Back to Favorite’s Page") { browser.returnHome(tab) }
            }
            if tab.isAwake || tab.isMuted {
                Button(tab.isMuted ? "Unmute Tab" : "Mute Tab") { browser.toggleMute(tab) }
            }
            Divider()
            if let split {
                // Of two, one out ends the split.
                if split.tabIDs.count > 2 { Button("Separate Tab") { browser.separatePane(tab) } }
                Button("Separate Tabs") { browser.separateSplit(split.id) }
            } else {
                Button("Open in Split View") { browser.openInSplit(tab) }
                    .disabled(browser.selectedTab == nil || browser.selectedTab === tab)
            }
            Divider()
            Button("Move to Pinned") { browser.moveFavoriteToPinned(tab) }
            MoveToSpaceMenu(item: .tab(tab.id), excluding: tab.spaceID)
            if tab.isAwake {
                Button("Unload") { browser.askToClose(tab) }
                    .help("Frees memory and goes back to the favorite’s page")
            }
            Button("Remove from Favorites", role: .destructive) { browser.remove(tab) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tab.displayTitle)
        .accessibilityAddTraits(browser.selectedTab === tab ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { browser.select(tab) }
        .accessibilityActions {
            if tab.isMuted || tab.isPlayingAudio {
                Button(tab.isMuted ? "Unmute Tab" : "Mute Tab") { browser.toggleMute(tab) }
            }
        }
        .testLabel(lifted ? "lifted" : "fav:" + tab.displayTitle)
    }
}

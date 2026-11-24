import SwiftUI

/// The favorites: site icons in rows above the pinned tabs, the same in
/// every space of the profile. Drag one among the others to reorder (they
/// step aside as it passes), or out onto the pages to open it in a split;
/// right-click for more.
struct FavoritesGrid: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session
    @State private var height: CGFloat = 42
    /// Each tile's place in the window, to see which one a drag is over.
    @State private var tileFrames: [UUID: CGRect] = [:]
    @State private var dragging: UUID?
    /// The order before the drag, for putting it back on Escape.
    @State private var originalOrder: [UUID]?
    /// A drag called off: ignored until the mouse comes up.
    @State private var ignoring = false
    @GestureState private var pressing = false
    /// Three rows show; more scroll, so the sidebar fits a small window.
    private let tallest: CGFloat = 3 * 42 + 2 * 6

    var body: some View {
        let favorites = browser.currentFavorites
        if !favorites.isEmpty {
            ScrollView(.vertical) { grid(favorites) }
                .scrollIndicators(.automatic)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(height, tallest))
                .onChange(of: pressing) { if !pressing { pressEnded() } }
                .onChange(of: session.cancels) { cancelled() }
                .onChange(of: browser.currentSpaceID) { if dragging != nil { cancelled() } }
                .onDisappear { if dragging != nil { cancelled() } }
        }
    }

    private func grid(_ favorites: [BrowserTab]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 48, maximum: 80), spacing: 6)], spacing: 6) {
            ForEach(favorites) { tab in
                FavoriteTile(tab: tab, hole: dragging == tab.id)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { tileFrames[tab.id] = $0 }
                    .simultaneousGesture(drag(tab))
            }
        }
        .padding(.horizontal, 2)
        .animation(.snappy(duration: 0.22), value: favorites.map(\.id))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }

    // MARK: Dragging

    private func drag(_ tab: BrowserTab) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($pressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                guard !ignoring else { return }
                if dragging == nil {
                    guard !session.isActive, let frame = tileFrames[tab.id] else {
                        ignoring = true
                        return
                    }
                    dragging = tab.id
                    originalOrder = browser.currentSpace.favorites
                    session.begin(.favorite(tab.id), at: value.location)
                    session.ghost = .tile(size: frame.size, grab: CGSize(width: value.startLocation.x - frame.minX,
                                                                         height: value.startLocation.y - frame.minY))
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
        if session.aimAtSpaces(excluding: browser.currentSpaceID, allowed: !browser.isPrivate) != nil {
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
        // Over another favorite: it steps aside, to the side the drag came from.
        let list = browser.currentSpace.favorites
        guard let (otherID, _) = tileFrames.first(where: { $0.key != id && list.contains($0.key) && $0.value.contains(point) }),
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
        let target = session.target
        let spaceTarget = session.spaceTarget
        let savedOrder = originalOrder
        end()
        if let destID = spaceTarget, let dest = browser.space(destID) {
            if let savedOrder { browser.restoreFavorites(savedOrder, in: browser.currentSpace) }
            browser.moveToSpace(.tab(id), to: dest)
        } else if let target, let tab = browser.tabs[id] {
            withAnimation(.snappy(duration: 0.25)) { browser.dropInSplit(tab, at: target) }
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
    /// The copy that follows the pointer during a drag.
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
            Favicon(tab: tab)
                .scaleEffect(1.25)
            if tab.usingCamera || tab.usingMicrophone {
                Circle().fill(.red).frame(width: 6, height: 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(5)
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
        .frame(height: 42)
        .opacity(hole ? 0.35 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture { browser.select(tab) }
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
            Divider()
            if let split {
                Button("Separate Tab") { browser.separatePane(tab) }
                Button("Separate Tabs") { browser.separateSplit(split.id) }
            } else {
                Button("Open in Split View") { browser.openInSplit(tab) }
                    .disabled(browser.selectedTab == nil || browser.selectedTab === tab)
            }
            Divider()
            Button("Move to Pinned") { browser.moveFavoriteToPinned(tab) }
            MoveToSpaceMenu(item: .tab(tab.id), excluding: tab.spaceID)
            if tab.isAwake { Button("Unload") { browser.close(tab) } }
            Button("Remove from Favorites", role: .destructive) { browser.remove(tab) }
        }
        .accessibilityLabel(tab.displayTitle)
        .accessibilityAddTraits(.isButton)
        .testLabel(lifted ? "lifted" : "fav:" + tab.displayTitle)
    }
}

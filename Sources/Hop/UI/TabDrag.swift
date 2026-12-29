import AppKit
import SwiftUI

/// A pane's place in the window (top-left window coordinates, as SwiftUI's
/// `.global`), for drops and the mouse's side buttons.
struct PaneFrame: Equatable {
    let id: UUID
    let frame: CGRect
}

/// One window's drag of a tab, folder, split, favorite or pane. Whoever
/// started it keeps it up to date with where the pointer is across the whole
/// window, so the sidebar, the favorites and the panes can hand it to one
/// another, and the copy under the pointer draws above all of them (see
/// `DragGhostLayer`), never clipped by a scroll view.
@Observable
final class TabDragSession {
    enum Source: Equatable {
        case tab(UUID)
        case folder(UUID)
        /// A split's row in the sidebar: the split's id.
        case split(UUID)
        case favorite(UUID)
        /// A pane's grabber, above the page.
        case pane(UUID)

        /// Picked up from the sidebar's list.
        var isSidebarRow: Bool {
            switch self {
            case .tab, .folder, .split: true
            case .favorite, .pane: false
            }
        }

        /// Picked up from the sidebar: its list or its favorites.
        var isFromSidebar: Bool {
            if case .pane = self { return false }
            return true
        }

        /// The tab it carries, for a source that can open in a split.
        var tabID: UUID? {
            switch self {
            case .tab(let id), .favorite(let id), .pane(let id): id
            case .folder, .split: nil
            }
        }
    }

    /// What letting go would do, drawn over the content.
    struct Preview: Equatable {
        /// Where the page would go, in window coordinates.
        var rect: CGRect
        var label: String
        var tabID: UUID
    }

    /// How the copy under the pointer looks while it's over the sidebar.
    enum Ghost: Equatable {
        /// A sidebar row: its leading edge (with its depth) and width in the
        /// window, and how far below its top it was picked up.
        case row(leading: CGFloat, width: CGFloat, grab: CGFloat)
        /// A favorite's tile, and where in it it was picked up.
        case tile(size: CGSize, grab: CGSize)
        case none
    }

    private(set) var source: Source?
    /// The pointer, in window coordinates.
    var location: CGPoint = .zero
    var preview: Preview?
    /// Over the content, where a split target is (or isn't) found.
    var target: SplitDropTarget?
    /// Over another space's dot in the bottom bar.
    var spaceTarget: UUID?
    var ghost: Ghost = .none
    /// The drag would land somewhere (a slot in the sidebar, a split, a space):
    /// the ghost shows at full strength.
    var willLand = true
    /// Carried out of a peeking sidebar: it slides away but stays, so the
    /// drag that started in it goes on.
    var peekSlidOut = false
    /// A tab from the list over the favorites: the place it would take
    /// among them, held open there.
    var favoriteDrop: Int?
    /// A tab carried out of the window: letting go opens a new window with it.
    var outsideWindow = false
    /// Counts drags called off (Escape): whoever is dragging puts it back.
    private(set) var cancels = 0

    // Where things are; read during a drag, never drawn from.
    @ObservationIgnored var contentFrame: CGRect = .zero
    @ObservationIgnored var panes: [PaneFrame] = []
    @ObservationIgnored var sidebarFrame: CGRect = .zero
    @ObservationIgnored var spaceDots: [UUID: CGRect] = [:]
    /// The favorites' grid while it shows (see FavoritesGrid), else nil.
    @ObservationIgnored var favoriteSlots: FavoriteSlots?
    /// The top of the sidebar's list, where the favorites would start if
    /// there were any.
    @ObservationIgnored var listTop: CGFloat = 0
    /// The sidebar's list, for a favorite carried over it.
    @ObservationIgnored weak var list: SidebarDropArea.DropView?
    /// The window this session's drags are in.
    @ObservationIgnored weak var window: NSWindow?

    #if DEBUG
    /// The last session dragged in, else the first window's.
    nonisolated(unsafe) static weak var debugCurrent: TabDragSession?
    /// Whether Escape is down, for UI scripts and tests; nil asks the keyboard.
    static var debugEscapeKey: (() -> Bool)?

    init() {
        if Self.debugCurrent == nil { Self.debugCurrent = self }
    }
    #endif

    var isActive: Bool { source != nil }

    func begin(_ source: Source, at point: CGPoint) {
        self.source = source
        location = point
        favoriteDrop = nil
        outsideWindow = false
        preview = nil
        target = nil
        spaceTarget = nil
        willLand = true
        peekSlidOut = false
        #if DEBUG
        Self.debugCurrent = self
        #endif
        escapeWatch?.cancel()
        escapeWatch = Task { [weak self] in
            while !Task.isCancelled, let self {
                if Self.isEscapeDown { return self.cancel() }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    /// Looks for Escape while a drag is on. macOS drops every key press then
    /// (NSApplication's run loop does, for as long as a gesture is), so no
    /// event ever says it was pressed.
    @ObservationIgnored private var escapeWatch: Task<Void, Never>?

    private static var isEscapeDown: Bool {
        #if DEBUG
        if let debugEscapeKey { return debugEscapeKey() }
        #endif
        return CGEventSource.keyState(.combinedSessionState, key: 53)
    }

    /// Checks whether the pointer is over another space's dot (with a generous
    /// 6pt hit halo) and updates `spaceTarget`.
    @discardableResult
    func aimAtSpaces(excluding currentSpaceID: UUID, allowed: Bool = true) -> UUID? {
        // (Not once it's called off: the pointer can still move before the drag ends.)
        guard isActive, allowed, !peekSlidOut else {
            if spaceTarget != nil { spaceTarget = nil }
            return nil
        }
        // Only dots on screen: a hidden sidebar keeps its dots, out of sight.
        let hit = spaceDots
            .filter { $0.key != currentSpaceID && sidebarFrame.intersects($0.value)
                && $0.value.insetBy(dx: -6, dy: -6).contains(location) }
            .min { abs($0.value.midX - location.x) < abs($1.value.midX - location.x) }?
            .key
        if spaceTarget != hit { spaceTarget = hit }
        return hit
    }

    /// A tab from the list over the favorites (or over the top of the
    /// sidebar, while there are none): the place it would take, which the
    /// grid holds open.
    func aimAtFavorites(with tab: BrowserTab?, in browser: Browser) {
        var drop: Int?
        if isActive, let tab, !peekSlidOut, browser.canBeFavorite(tab) {
            if let slots = favoriteSlots {
                if slots.zone.contains(location) { drop = slots.index(at: location) }
            } else if sidebarFrame.width > 0 {
                // None yet: the address bar above the list opens a place. Not
                // the strip just above the list, which is its top.
                let zone = CGRect(x: sidebarFrame.minX, y: listTop - 46, width: sidebarFrame.width, height: 34)
                if zone.contains(location) { drop = 0 }
            }
        }
        if favoriteDrop != drop { withAnimation(.snappy(duration: 0.2)) { favoriteDrop = drop } }
    }

    /// Whether the pointer is out of the window, where a tab that can go to
    /// a window of its own would.
    @discardableResult
    func aimOutside(allowed: Bool) -> Bool {
        var outside = false
        if isActive, allowed, let size = window?.contentView?.bounds.size {
            outside = location.x < -4 || location.y < -4 || location.x > size.width + 4 || location.y > size.height + 4
        }
        if outsideWindow != outside { outsideWindow = outside }
        return outside
    }

    /// The pointer on screen: where a tab let go outside opens its window.
    var screenLocation: NSPoint? {
        guard let window, let content = window.contentView else { return nil }
        let inWindow = content.convert(NSPoint(x: location.x, y: content.isFlipped ? location.y : content.bounds.height - location.y), to: nil)
        return window.convertPoint(toScreen: inWindow)
    }

    /// Over the pages, where a carried tab would land, shown as a preview.
    func aimAtContent(dragging id: UUID?) {
        if isActive, isOverContent, let id, let found = SplitDropZones(session: self).preview(at: location, dragging: id) {
            target = found.0
            if preview != found.1 { preview = found.1 }
        } else {
            target = nil
            if preview != nil { preview = nil }
        }
    }

    /// A drag carried out of a peeking sidebar slides it away (still there,
    /// so the drag that started in it goes on), and back at the window's edge.
    func followPeek(in browser: Browser) {
        guard !browser.sidebarVisible, browser.sidebarPeeking else { return }
        if location.x > browser.settings.sidebarWidth + 40, !peekSlidOut {
            withAnimation(.snappy(duration: 0.22)) { peekSlidOut = true }
        } else if location.x <= 10, peekSlidOut {
            withAnimation(.snappy(duration: 0.22)) { peekSlidOut = false }
        }
    }

    /// Once let go (or called off): a sidebar that slid away stays away.
    func settlePeek(in browser: Browser) {
        guard peekSlidOut else { return }
        withAnimation(.snappy(duration: 0.22)) { browser.sidebarPeeking = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, !self.isActive else { return }
            self.peekSlidOut = false
        }
    }

    /// Over the sidebar (a peeking one too, unless it slid away).
    var isOverSidebar: Bool { !peekSlidOut && sidebarFrame.contains(location) }

    /// Over the pages, not over a sidebar covering them.
    var isOverContent: Bool { contentFrame.contains(location) && !isOverSidebar }

    func end() {
        escapeWatch?.cancel()
        source = nil
        favoriteDrop = nil
        outsideWindow = false
        preview = nil
        target = nil
        spaceTarget = nil
        ghost = .none
        willLand = true
    }

    /// Escape: the drag is put back, nothing moves.
    func cancel() {
        guard isActive else { return }
        cancels += 1
        end()
    }

    /// Asked as the mouse comes up, before anything lands: whether the drag was
    /// called off, by an Escape pressed just now too.
    func wasCalledOff() -> Bool {
        if Self.isEscapeDown { cancel() }
        return !isActive
    }

    /// The pane under a point, for the mouse's side buttons.
    func pane(at point: CGPoint) -> UUID? {
        panes.first { $0.frame.contains(point) }?.id
    }
}

/// Where letting go over the content would put a dragged tab.
enum SplitDropTarget: Equatable {
    /// A new pane, at this slot (0 = leading).
    case insert(index: Int)
    /// In place of this pane.
    case replace(UUID)
}

/// Where a tab dragged over the pages would land, worked out from the
/// pages' frames alone. One page: its left or right half splits it. Fewer
/// panes than the most: the outer edges add a pane there, the band around
/// each gap adds one between, the rest of a pane replaces it. A full split:
/// only replacing.
struct SplitDropZones {
    struct Pane: Equatable {
        let id: UUID
        let frame: CGRect
    }

    let content: CGRect
    let panes: [Pane]
    let maxPanes: Int

    /// Just past the sidebar's edge nothing happens yet.
    static let deadzone: CGFloat = 16
    /// The outer edge of the first and last pane that adds a pane there.
    static let edgeShare: CGFloat = 0.22
    /// The band around a gap that adds a pane there, as a share of the content.
    static let bandShare: CGFloat = 0.18

    init(content: CGRect, panes: [Pane], maxPanes: Int = SplitRecord.maxPanes) {
        self.content = content
        self.panes = panes
        self.maxPanes = maxPanes
    }

    init(session: TabDragSession) {
        self.init(content: session.contentFrame, panes: session.panes.map { Pane(id: $0.id, frame: $0.frame) })
    }

    /// `dragging`: the tab being carried, or nil for something that can't
    /// open in a split (a folder, a whole split). Nothing that would leave
    /// things as they are: the page alone onto itself, a pane onto its own
    /// place.
    func target(at point: CGPoint, dragging: UUID?) -> SplitDropTarget? {
        guard let dragging, !panes.isEmpty, content.contains(point),
              point.x >= content.minX + Self.deadzone, let target = rawTarget(at: point) else { return nil }
        if let own = panes.firstIndex(where: { $0.id == dragging }) {
            guard panes.count > 1 else { return nil }
            switch target {
            case .replace(let id) where id == dragging: return nil
            case .insert(let index) where index == own || index == own + 1: return nil
            default: break
            }
        }
        return target
    }

    private func rawTarget(at point: CGPoint) -> SplitDropTarget? {
        let x = point.x
        if panes.count == 1 {
            return x < content.midX ? .insert(index: 0) : .insert(index: 1)
        }
        if panes.count < maxPanes, let first = panes.first?.frame, let last = panes.last?.frame {
            if x < first.minX + first.width * Self.edgeShare { return .insert(index: 0) }
            if x > last.maxX - last.width * Self.edgeShare { return .insert(index: panes.count) }
            let reach = content.width * Self.bandShare / 2
            for index in 0..<(panes.count - 1) {
                let middle = (panes[index].frame.maxX + panes[index + 1].frame.minX) / 2
                if abs(x - middle) <= reach { return .insert(index: index + 1) }
            }
        }
        // A pane's body, or the gap beside it: the nearest pane.
        func distance(_ frame: CGRect) -> CGFloat { x < frame.minX ? frame.minX - x : x > frame.maxX ? x - frame.maxX : 0 }
        return panes.min { distance($0.frame) < distance($1.frame) }.map { .replace($0.id) }
    }

    /// Where the page would go: the pane it replaces, or the slot it would
    /// take with the panes evened out.
    func previewRect(for target: SplitDropTarget) -> CGRect? {
        switch target {
        case .replace(let id):
            return panes.first { $0.id == id }?.frame
        case .insert(let index):
            let frames = PaneGeometry.frames(widths: SplitRecord.normalizedWidths(nil, count: panes.count + 1), in: content)
            return frames.indices.contains(index) ? frames[index] : nil
        }
    }

    func label(for target: SplitDropTarget) -> String {
        switch target {
        case .replace: "Replace"
        case .insert(let index) where index == 0: "Split Left"
        case .insert(let index) where index == panes.count: "Split Right"
        case .insert: "Insert Here"
        }
    }

    /// The target and its preview at `point`, for the session.
    func preview(at point: CGPoint, dragging id: UUID) -> (SplitDropTarget, TabDragSession.Preview)? {
        guard let target = target(at: point, dragging: id), let rect = previewRect(for: target) else { return nil }
        return (target, TabDragSession.Preview(rect: rect, label: label(for: target), tabID: id))
    }
}

/// Keeps the session told where the sidebar is: nowhere while it's out of
/// sight, so nothing dropped lands in it.
struct ReportsSidebarFrame: ViewModifier {
    let shown: Bool
    @Environment(TabDragSession.self) private var session
    @State private var frame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                frame = $0
                if shown { session.sidebarFrame = $0 }
            }
            .onChange(of: shown, initial: true) { session.sidebarFrame = shown ? frame : .zero }
            .onDisappear { if session.sidebarFrame == frame { session.sidebarFrame = .zero } }
    }
}

/// Where a drop would land, over the content: a glass card tinted with the
/// space's color where the page would go, the rest veiled. Draws only; the
/// pages under it never resize while a drag hovers.
struct DropPreviewOverlay: View {
    @Environment(Browser.self) private var browser
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let preview: TabDragSession.Preview?

    /// As big as it's given, and measured here, as it's laid out. Never sized
    /// from a measurement kept from before: the pages around it could then
    /// never get smaller than they once were, and a window macOS shrinks
    /// (a monitor unplugged) showed its pages and sidebar cut off.
    var body: some View {
        GeometryReader { geometry in
            let origin = geometry.frame(in: .global).origin
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                if let preview {
                    let rect = preview.rect.offsetBy(dx: -origin.x, dy: -origin.y).insetBy(dx: 6, dy: 6)
                    Path { path in
                        path.addRect(CGRect(origin: .zero, size: size))
                        path.addRoundedRect(in: rect, cornerSize: CGSize(width: 10, height: 10), style: .continuous)
                    }
                    .fill(Color.black.opacity(0.06), style: FillStyle(eoFill: true))
                    .transition(.opacity)
                    card(preview)
                        .frame(width: max(0, rect.width), height: max(0, rect.height))
                        .glassEffect(.regular.tint(browser.currentSpace.tint.color.opacity(0.25)),
                                     in: .rect(cornerRadius: 10))
                        .offset(x: rect.minX, y: rect.minY)
                        .transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: preview)
    }

    private func card(_ preview: TabDragSession.Preview) -> some View {
        VStack(spacing: 8) {
            if let tab = browser.tabs[preview.tabID] {
                Favicon(tab: tab)
                    .scaleEffect(1.75)
                    .frame(width: 28, height: 28)
                Text(tab.displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 16)
            }
            Text(preview.label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
        .testLabel("drop-preview")
    }
}

/// The copy of what's being dragged, following the pointer above the
/// sidebar and the pages. Over the sidebar it's the row or tile itself;
/// over the pages, a tab becomes a small glass chip.
struct DragGhostLayer: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session

    var body: some View {
        GeometryReader { geometry in
            let origin = geometry.frame(in: .global).origin
            ZStack(alignment: .topLeading) {
                // Out of the window, it follows the pointer in a panel of its own (TearOffPanel).
                if let source = session.source, !session.outsideWindow {
                    ghost(for: source, origin: origin)
                }
                if let targetID = session.spaceTarget,
                   let targetSpace = browser.space(targetID),
                   let dot = session.spaceDots[targetID] {
                    spacePill(for: targetSpace, above: dot, origin: origin, width: geometry.size.width)
                }
            }
        }
        .allowsHitTesting(false)
        .onChange(of: session.outsideWindow) { tearOff() }
        .onChange(of: session.location) { if session.outsideWindow { TearOffPanel.move(to: session.screenLocation) } }
        .onDisappear { TearOffPanel.hide() }
    }

    private func tearOff() {
        if session.outsideWindow, let tab = session.source?.tabID.flatMap({ browser.tabs[$0] }) {
            TearOffPanel.show(tab, at: session.screenLocation)
        } else {
            TearOffPanel.hide()
        }
    }

    private func spacePill(for space: Space, above dot: CGRect, origin: CGPoint, width: CGFloat) -> some View {
        let x = min(max(dot.midX - origin.x, 70), max(70, width - 70))
        let y = max(24, dot.minY - origin.y - 22)
        return HStack(spacing: 6) {
            Circle().fill(space.tint.color).frame(width: 7, height: 7)
            Text("Move to \(space.name)")
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
        .fixedSize()
        .glassEffect(.regular.tint(space.tint.color.opacity(0.25)), in: .capsule)
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .testLabel("space-drop-pill")
        .position(x: x, y: y)
        .transition(.opacity)
    }

    @ViewBuilder
    private func ghost(for source: TabDragSession.Source, origin: CGPoint) -> some View {
        let point = CGPoint(x: session.location.x - origin.x, y: session.location.y - origin.y)
        let targetSpace = session.spaceTarget.flatMap { browser.space($0) }
        switch source {
        case .pane(let id):
            // Over a space dot it moves there; over the sidebar it separates.
            if let targetSpace, let tab = browser.tabs[id] {
                DragChip(tab: tab, detail: "Move to \(targetSpace.name)")
                    .position(x: point.x + chipOffset, y: point.y)
                    .transition(.opacity)
            } else if session.isOverSidebar, let tab = browser.tabs[id] {
                DragChip(tab: tab, detail: "Separate")
                    .position(x: point.x + chipOffset, y: point.y)
                    .transition(.opacity)
            }
        case .tab, .favorite, .folder, .split:
            let favoring = session.favoriteDrop != nil
            let chip = source.tabID != nil && (session.isOverContent || targetSpace != nil || favoring)
            morphing(source, chip: chip, detail: favoring ? "Add to Favorites" : targetSpace.map { "Move to \($0.name)" },
                     point: point, origin: origin)
        }
    }

    private let chipOffset: CGFloat = 70

    /// The row or tile, turning into a chip (and back) as it crosses into the pages or a space dot.
    @ViewBuilder
    private func morphing(_ source: TabDragSession.Source, chip: Bool, detail: String?, point: CGPoint, origin: CGPoint) -> some View {
        let frame = shape(chip: chip, point: point, origin: origin)
        ZStack(alignment: .leading) {
            if chip, let tab = source.tabID.flatMap({ browser.tabs[$0] }) {
                DragChip(tab: tab, detail: detail)
                    .transition(.opacity)
            } else {
                content(source)
                    .transition(.opacity)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .opacity(session.willLand || chip ? 1 : 0.55)
        .position(x: frame.midX, y: frame.midY)
        .animation(.snappy(duration: 0.2), value: chip)
    }

    private func shape(chip: Bool, point: CGPoint, origin: CGPoint) -> CGRect {
        if chip {
            return CGRect(x: point.x + 12, y: point.y - 16, width: 220, height: 32)
        }
        switch session.ghost {
        case .row(let leading, let width, let grab):
            return CGRect(x: leading - origin.x, y: point.y - grab, width: width, height: SidebarLayout.rowHeight - 1)
        case .tile(let size, let grab):
            return CGRect(x: point.x - grab.width, y: point.y - grab.height, width: size.width, height: size.height)
        case .none:
            return CGRect(x: point.x - 110, y: point.y - 15, width: 220, height: 30)
        }
    }

    @ViewBuilder
    private func content(_ source: TabDragSession.Source) -> some View {
        // Over the list, a favorite looks like the row it would become.
        let isRow = if case .row = session.ghost { true } else { false }
        switch source {
        case .favorite(let id) where !isRow:
            if let tab = browser.tabs[id] {
                FavoriteTile(tab: tab, lifted: true)
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                    .scaleEffect(1.04)
            }
        case .tab, .folder, .split, .pane, .favorite:
            LiftedRow(source: source)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.primary.opacity(0.08)))
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 4))
                .scaleEffect(1.02)
        }
    }
}

/// A sidebar row as it's carried.
private struct LiftedRow: View {
    @Environment(Browser.self) private var browser
    let source: TabDragSession.Source

    var body: some View {
        let space = browser.currentSpace
        switch source {
        case .folder(let id):
            if case .folder(let folder)? = space.pinned.node(id) {
                FolderRow(folder: folder, depth: 0, targeted: false, dragging: true, lifted: true)
            }
        case .split(let id):
            if let split = browser.split(id: id, in: space) {
                SplitRow(split: split, tabs: split.tabIDs.compactMap { browser.tabs[$0] }, depth: 0,
                         onScreen: browser.visibleSplit?.id == split.id, selectedTabID: space.selectedTabID,
                         dragging: true, lifted: true)
            }
        case .tab(let id), .pane(let id), .favorite(let id):
            if let tab = browser.tabs[id] {
                TabRow(tab: tab, depth: 0, selected: space.selectedTabID == tab.id, dragging: true, lifted: true)
            }
        }
    }
}

/// A tab as a small glass chip: what a drag looks like over the pages.
struct DragChip: View {
    let tab: BrowserTab
    let detail: String?

    var body: some View {
        // Hugs its title, never wider than 220pt.
        HStack(spacing: 7) {
            Favicon(tab: tab)
            Text(tab.displayTitle)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: detail == nil ? 160 : 100, alignment: .leading)
            if let detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .fixedSize()
        .glassEffect(.regular, in: .capsule)
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .testLabel("drag-chip")
    }
}

/// Where the favorites' tiles sit in the window, to tell which place a
/// tab carried over them would take.
struct FavoriteSlots: Equatable {
    /// The grid's tiles' area, in window coordinates (scrolled with it).
    var frame: CGRect
    /// The part of it on screen.
    var visible: CGRect
    var columns: Int
    var tileHeight: CGFloat
    /// Favorites there are, not counting a place held open.
    var count: Int

    /// Where a tab counts as over the favorites: the grid, a little around
    /// it, and, while it holds only a place opened for the first one, the
    /// address bar above it too (where that place was opened from).
    var zone: CGRect {
        var zone = visible.insetBy(dx: -4, dy: -6)
        if count == 0 { zone = zone.union(zone.offsetBy(dx: 0, dy: -44)) }
        return zone
    }

    /// The place under a point: its tile's, counting across then down.
    func index(at point: CGPoint) -> Int {
        let spacing = FavoritesGrid.spacing
        let tileWidth = max(1, (frame.width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        let column = min(max(0, Int((point.x - frame.minX + spacing / 2) / (tileWidth + spacing))), columns - 1)
        let row = max(0, Int((point.y - frame.minY + spacing / 2) / (tileHeight + spacing)))
        return min(row * columns + column, count)
    }
}

/// A tab carried out of its window: its chip follows the pointer over
/// whatever is there, saying a window opens where it's let go.
@MainActor enum TearOffPanel {
    private static var panel: NSPanel?
    /// Room around the chip for its shadow.
    private static let margin: CGFloat = 16

    static func show(_ tab: BrowserTab, at point: NSPoint?) {
        let panel = panel ?? make()
        self.panel = panel
        let host = NSHostingView(rootView: DragChip(tab: tab, detail: "New Window").padding(margin))
        host.frame.size = host.fittingSize
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        move(to: point)
        panel.orderFrontRegardless()
    }

    static func move(to point: NSPoint?) {
        guard let panel, let point else { return }
        // Beside the pointer, as the chip sits over the pages.
        panel.setFrameOrigin(NSPoint(x: point.x + 12 - margin, y: point.y - panel.frame.height / 2))
    }

    static func hide() {
        panel?.orderOut(nil)
        // Lets go of the tab it showed.
        panel?.contentView = nil
    }

    private static func make() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        return panel
    }
}

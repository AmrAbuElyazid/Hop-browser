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
    var ghost: Ghost = .none
    /// The drag would land somewhere (a slot in the sidebar, a split): the
    /// ghost shows at full strength.
    var willLand = true
    /// Carried out of a peeking sidebar: it slides away but stays, so the
    /// drag that started in it goes on.
    var peekSlidOut = false
    /// Counts drags called off (Escape): whoever is dragging puts it back.
    private(set) var cancels = 0

    // Where things are; read during a drag, never drawn from.
    @ObservationIgnored var contentFrame: CGRect = .zero
    @ObservationIgnored var panes: [PaneFrame] = []
    @ObservationIgnored var sidebarFrame: CGRect = .zero

    var isActive: Bool { source != nil }

    func begin(_ source: Source, at point: CGPoint) {
        self.source = source
        location = point
        preview = nil
        target = nil
        willLand = true
    }

    /// Over the sidebar (a peeking one too, unless it slid away).
    var isOverSidebar: Bool { !peekSlidOut && sidebarFrame.contains(location) }

    /// Over the pages, not over a sidebar covering them.
    var isOverContent: Bool { contentFrame.contains(location) && !isOverSidebar }

    func end() {
        source = nil
        preview = nil
        target = nil
        ghost = .none
        willLand = true
    }

    /// Escape: the drag is put back, nothing moves.
    func cancel() {
        guard isActive else { return }
        cancels += 1
        end()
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

/// Keeps the session told where a sidebar is. A sidebar that goes away
/// takes its frame with it, unless another one has replaced it already.
struct ReportsSidebarFrame: ViewModifier {
    @Environment(TabDragSession.self) private var session
    @State private var frame: CGRect = .zero

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                frame = $0
                session.sidebarFrame = $0
            }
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
    /// The overlay's own place in the window.
    let origin: CGPoint
    let size: CGSize

    var body: some View {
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
            if let source = session.source {
                ghost(for: source, origin: origin)
            }
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func ghost(for source: TabDragSession.Source, origin: CGPoint) -> some View {
        let point = CGPoint(x: session.location.x - origin.x, y: session.location.y - origin.y)
        switch source {
        case .pane(let id):
            // Over the pages the pane lifts itself; over the sidebar it's let go there.
            if session.isOverSidebar, let tab = browser.tabs[id] {
                DragChip(tab: tab, detail: "Separate")
                    .position(x: point.x + chipOffset, y: point.y)
                    .transition(.opacity)
            }
        case .tab, .favorite, .folder, .split:
            let chip = source.tabID != nil && session.isOverContent
            morphing(source, chip: chip, point: point, origin: origin)
        }
    }

    private let chipOffset: CGFloat = 70

    /// The row or tile, turning into a chip (and back) as it crosses into the pages.
    @ViewBuilder
    private func morphing(_ source: TabDragSession.Source, chip: Bool, point: CGPoint, origin: CGPoint) -> some View {
        let frame = shape(chip: chip, point: point, origin: origin)
        ZStack {
            if chip, let tab = source.tabID.flatMap({ browser.tabs[$0] }) {
                DragChip(tab: tab, detail: nil)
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
        switch source {
        case .favorite(let id):
            if let tab = browser.tabs[id] {
                FavoriteTile(tab: tab)
                    .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
                    .scaleEffect(1.04)
            }
        case .tab, .folder, .split, .pane:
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
                FolderRow(folder: folder, depth: 0, targeted: false, lifted: true)
            }
        case .split:
            EmptyView()
        case .tab(let id), .pane(let id), .favorite(let id):
            if let tab = browser.tabs[id] {
                TabRow(tab: tab, depth: 0, lifted: true)
            }
        }
    }
}

/// A tab as a small glass chip: what a drag looks like over the pages.
struct DragChip: View {
    let tab: BrowserTab
    let detail: String?

    var body: some View {
        HStack(spacing: 7) {
            Favicon(tab: tab)
            Text(tab.displayTitle)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.tail)
            if let detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .frame(maxWidth: 220)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: 220)
        .glassEffect(.regular, in: .capsule)
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        .testLabel("drag-chip")
    }
}

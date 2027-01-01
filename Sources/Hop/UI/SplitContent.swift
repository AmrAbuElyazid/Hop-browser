import AppKit
import SwiftUI
import WebKit

/// The panes' places side by side, a gap between each, from their shares
/// of the width. The layout, the dividers, the grabbers and the drop zones
/// all work from this, so they always agree.
enum PaneGeometry {
    static let gap: CGFloat = 8

    static func frames(widths: [Double], in bounds: CGRect, gap: CGFloat = gap) -> [CGRect] {
        guard !widths.isEmpty else { return [] }
        let space = available(width: bounds.width, count: widths.count, gap: gap)
        var frames: [CGRect] = []
        var x = bounds.minX
        for (index, share) in widths.enumerated() {
            // Whole points, so pages are never drawn half a pixel off; the
            // last pane takes what's left.
            let width = index == widths.count - 1 ? bounds.maxX - x : (space * share).rounded()
            frames.append(CGRect(x: x, y: bounds.minY, width: max(0, width), height: bounds.height))
            x += width + gap
        }
        return frames
    }

    /// The width the panes share, gaps taken out.
    static func available(width: CGFloat, count: Int, gap: CGFloat = gap) -> CGFloat {
        max(1, width - gap * CGFloat(max(0, count - 1)))
    }
}

/// Which slot a mounted page shows in; nil keeps it mounted out of sight.
nonisolated struct PaneSlot: LayoutValueKey {
    static let defaultValue: Int? = nil
}

/// Lays the mounted pages out in their slots. Pages keep their place in the
/// list whatever slot they're in, so going from one page to two or three,
/// swapping or reordering only moves frames: each page keeps the one view
/// holding it, and nothing is taken out of the window and put back.
struct PaneRow: Layout {
    var widths: [Double]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = PaneGeometry.frames(widths: widths, in: bounds)
        for subview in subviews {
            let frame = subview[PaneSlot.self].flatMap { frames.indices.contains($0) ? frames[$0] : nil } ?? bounds
            subview.place(at: frame.origin, anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

/// Which pane each card over a page goes on.
struct PaneOverlays: Equatable {
    var reader: UUID?
    var source: UUID?
    var find: UUID?
    var password: UUID?
}

/// A pane being carried by its grabber.
struct PaneLift: Equatable {
    let id: UUID
    let from: Int
    var offset: CGFloat = 0
    /// The slot it would move to.
    var slot: Int?
    /// Over the sidebar: letting go takes it out of the split.
    var separating = false
}

/// The pages on screen: the selected tab alone, or its split side by side,
/// with dividers between and a grabber above each pane.
struct PaneStage: View {
    @Environment(Browser.self) private var browser
    @Environment(TabDragSession.self) private var session
    let shown: [BrowserTab]
    let split: VisibleSplit?
    let overlays: PaneOverlays
    @State private var liveWidths: [Double]?
    @State private var resizing = false
    @State private var lift: PaneLift?
    /// A pane drag called off (Escape): ignored until the mouse comes up.
    @State private var ignoringLift = false
    @State private var stageFrame: CGRect = .zero
    /// The pages told to ignore the pointer, to tell them back however
    /// the layout changed meanwhile.
    @State private var ignoring = NSHashTable<WKWebView>.weakObjects()

    private var widths: [Double] {
        if let liveWidths, liveWidths.count == shown.count { return liveWidths }
        if let split, split.widths.count == shown.count { return split.widths }
        return shown.isEmpty ? [] : SplitRecord.normalizedWidths(nil, count: shown.count)
    }

    var body: some View {
        let widths = widths
        let mounted = mountedTabs
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            let frames = PaneGeometry.frames(widths: widths, in: bounds)
            ZStack(alignment: .topLeading) {
                PaneRow(widths: widths) {
                    ForEach(mounted, id: \.id) { tab in
                        let slot = shown.firstIndex { $0 === tab }
                        let lifted = lift?.id == tab.id
                        PaneView(tab: tab, visible: slot != nil, inSplit: split != nil, lifted: lifted, overlays: overlays)
                            .offset(x: lifted ? lift?.offset ?? 0 : 0)
                            .layoutValue(key: PaneSlot.self, value: slot)
                    }
                }
                if resizing {
                    // Over the pages while a divider is dragged, however fast:
                    // no page shows a hover or a cursor of its own.
                    Color.clear
                        .contentShape(Rectangle())
                        .pointerStyle(.columnResize)
                }
                if let split, frames.count == split.tabs.count, split.tabs.count >= 2 {
                    let available = PaneGeometry.available(width: bounds.width, count: frames.count)
                    if lift == nil {
                        ForEach(0..<(frames.count - 1), id: \.self) { index in
                            SplitDivider(splitID: split.id, index: index, frames: frames, widths: widths, available: available,
                                         liveWidths: $liveWidths, resizing: $resizing, ignorePointer: ignorePointer)
                        }
                    }
                    ForEach(Array(split.tabs.enumerated()), id: \.element.id) { index, tab in
                        if lift == nil || lift?.id == tab.id {
                            let frame = frames[index].offsetBy(dx: lift?.id == tab.id ? lift?.offset ?? 0 : 0, dy: 0)
                            PaneGrabber(tab: tab, split: split, index: index,
                                        dragging: lift?.id == tab.id,
                                        onDrag: { paneDragged(tab, index: index, frames: frames, value: $0) },
                                        onEnd: { paneDropped(tab) },
                                        onPressEnd: panePressEnded)
                                .frame(width: frame.width, height: 40, alignment: .top)
                                .offset(x: frame.minX, y: frame.minY - 8)
                        }
                    }
                }
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stageFrame = $0 }
        .onChange(of: PaneSnapshot(stage: stageFrame, ids: shown.map(\.id), widths: split?.widths ?? []), initial: true) {
            publishFrames()
        }
        .onChange(of: split?.tabs.map(\.id)) {
            // The split changed under a drag (a pane closed): put it all back.
            liveWidths = nil
            if resizing {
                resizing = false
                ignorePointer(false)
            }
            if lift != nil { endLift() }
        }
        .onChange(of: session.cancels) {
            guard lift != nil else { return }
            ignoringLift = true
            endLift()
        }
        // Anything carried over the pages: they show no hovers meanwhile.
        .onChange(of: session.isActive) { ignorePointer(session.isActive) }
        .onDisappear { if lift != nil { endLift() } }
    }

    /// Maximum number of recently used awake tabs kept warm in the window
    /// (with `isHidden = true` for zero GPU cost) so switching back is instant.
    static let warmPoolLimit = 6

    /// The pages to keep in the window: those on screen, the LRU warm pool of
    /// recent awake tabs in the current space, and any with their Web Inspector
    /// open, an active call (camera/mic), an element in HTML5 fullscreen (so
    /// WebKit's placeholder stays in place), or whose video may be about to float.
    /// Kept in a stable order (see PaneRow).
    private var mountedTabs: [BrowserTab] {
        var keep = Set(shown.map(\.id))
        var result = shown

        // LRU warm pool: recent awake tabs in the current space stay mounted hidden
        // so returning to them skips WKWebView view-hierarchy teardown/re-attach.
        var warmCount = 0
        for id in browser.currentSpace.recent where !keep.contains(id) {
            guard warmCount < Self.warmPoolLimit, let tab = browser.tabs[id],
                  tab.webView != nil, !tab.videoFloating else { continue }
            keep.insert(id)
            result.append(tab)
            warmCount += 1
        }

        // Always keep special tabs mounted across all spaces.
        for tab in browser.tabs.values where !keep.contains(tab.id) {
            guard let webView = tab.webView else { continue }
            if tab.awaitsFloat || tab.isFullscreen || webView.fullscreenState != .notInFullscreen
                || tab.usingCamera || tab.usingMicrophone || browser.isAgentControlled(tab) || Self.hasVisibleInspector(tab) {
                keep.insert(tab.id)
                result.append(tab)
            }
        }
        return result.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    private static func hasVisibleInspector(_ tab: BrowserTab) -> Bool {
        guard let page = tab.webView, let inspector = Browser.inspector(of: page) else { return false }
        return Browser.isVisible(inspector)
    }

    private struct PaneSnapshot: Equatable {
        let stage: CGRect
        let ids: [UUID]
        let widths: [Double]
    }

    private func publishFrames() {
        session.contentFrame = stageFrame
        let local = PaneGeometry.frames(widths: widths, in: CGRect(origin: .zero, size: stageFrame.size))
        session.panes = zip(shown, local).map { tab, frame in
            PaneFrame(id: tab.id, frame: frame.offsetBy(dx: stageFrame.minX, dy: stageFrame.minY))
        }
    }

    /// Pages ignore the pointer while something is dragged over them, so
    /// none shows hovers or sets its own cursor. A peek's cover stays.
    private func ignorePointer(_ ignores: Bool) {
        if ignores {
            for page in shown.compactMap(\.webView) {
                WebFactory.ignoresPointer(page, true)
                ignoring.add(page)
            }
        } else {
            for page in ignoring.allObjects {
                WebFactory.ignoresPointer(page, browser.coveredPages.contains(page))
            }
            ignoring.removeAllObjects()
        }
    }

    // MARK: Carrying a pane by its grabber

    private func paneDragged(_ tab: BrowserTab, index: Int, frames: [CGRect], value: DragGesture.Value) {
        guard !ignoringLift else { return }
        if lift?.id != tab.id {
            guard !session.isActive else {
                ignoringLift = true
                return
            }
            lift = PaneLift(id: tab.id, from: index)
            session.begin(.pane(tab.id), at: value.location)
            ignorePointer(true)
        }
        session.location = value.location
        let spaceHit = session.aimAtSpaces(excluding: browser.currentSpaceID, allowed: !browser.isPrivate)
        // A gentle give without reordering views: past a neighbor's middle it moves there on drop.
        let offset = 24 * tanh(value.translation.width / 120)
        let x = value.location.x - stageFrame.minX
        let right = frames.indices.filter { $0 > index && x > frames[$0].midX }.max()
        let left = frames.indices.filter { $0 < index && x < frames[$0].midX }.min()
        let separating = spaceHit == nil && session.isOverSidebar
        let slot = (spaceHit != nil || separating) ? nil : right ?? left
        lift?.offset = offset
        lift?.slot = slot
        lift?.separating = separating
        session.preview = slot.map { slot in
            TabDragSession.Preview(rect: frames[slot].offsetBy(dx: stageFrame.minX, dy: stageFrame.minY),
                                   label: frames.count == 2 ? "Swap" : "Move Here", tabID: tab.id)
        }
    }

    private func paneDropped(_ tab: BrowserTab) {
        if ignoringLift {
            ignoringLift = false
            return
        }
        guard let done = lift, done.id == tab.id else { return }
        if session.wasCalledOff() { return endLift() }
        let spaceTarget = session.spaceTarget
        endLift()
        if let destID = spaceTarget, let dest = browser.space(destID) {
            browser.moveToSpace(.tab(tab.id), to: dest)
        } else if done.separating {
            browser.separatePane(tab)
        } else if let slot = done.slot {
            browser.movePane(tab, to: slot)
        }
    }

    /// The press is over. A pane still carried wasn't let go but called off
    /// (macOS cut the drag short): it goes back.
    private func panePressEnded() {
        ignoringLift = false
        if lift != nil { endLift() }
    }

    private func endLift() {
        withAnimation(Motion.slide(0.25)) { lift = nil }
        if case .pane? = session.source { session.end() }
        ignorePointer(false)
    }
}

/// One page in its pane: on its own card in a split, with its loading line
/// and whichever cards are over it (Reader, Source, Find, passwords).
struct PaneView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorScheme) private var scheme
    let tab: BrowserTab
    /// On screen; otherwise kept mounted out of sight (its inspector is
    /// open, or its video may be about to float).
    let visible: Bool
    let inSplit: Bool
    let lifted: Bool
    let overlays: PaneOverlays

    var body: some View {
        let focused = browser.selectedTab === tab
        let covered = overlays.reader == tab.id || overlays.source == tab.id
        ZStack(alignment: .top) {
            if visible {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
                    .shadow(color: .black.opacity(lifted ? 0.3 : 0.16), radius: lifted ? 18 : 5, y: lifted ? 8 : 1)
            }
            // A page whose video floats is in the floating window, not here.
            let keepAlive = tab.usingCamera || tab.usingMicrophone || tab.isFullscreen
                || browser.isAgentControlled(tab)
                || (tab.webView?.fullscreenState ?? .notInFullscreen) != .notInFullscreen
            WebContent(webView: tab.videoFloating ? nil : tab.webView, isFocused: visible && focused && !covered,
                       visible: visible, keepAliveHidden: keepAlive)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            if visible, !tab.videoFloating, let picture = tab.wakePicture, let image = picture.image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
            if visible, tab.videoFloating {
                FloatPlaceholder(tab: tab)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if visible {
                ProgressLine(tab: tab, tint: browser.currentSpace.tint.color)
                if !covered {
                    ViewerChrome(tab: tab)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                if !covered {
                    LinkStatus(tab: tab)
                }
                if let page = browser.reader, overlays.reader == tab.id {
                    ReaderCard(page: page)
                }
                if let page = browser.source, overlays.source == tab.id {
                    SourceCard(page: page)
                }
                let agents = covered ? nil : browser.agents(on: tab)
                if let agents {
                    AgentTakeoverBanner(tab: tab, agents: agents)
                        .padding(.top, tab.viewerBarHeight)
                }
                PageNotices(tab: tab, find: overlays.find == tab.id, password: overlays.password == tab.id,
                            top: (covered ? CardWebView.headingHeight : tab.viewerBarHeight)
                                + (agents != nil ? AgentTakeoverBanner.height + 10 : 0))
            }
        }
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(visible)
        .overlay {
            if visible, let agents = browser.agents(on: tab), !agents.paused {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.purple.opacity(0.65), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            // Outside the card, in the gap: never covers the page or the divider.
            // Boosted in dark mode and kept legible when inactive so the focused
            // pane stays unmistakable against a same-hue space backdrop.
            if inSplit, visible, focused {
                let dark = scheme == .dark
                let tint = browser.currentSpace.tint.color
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(tint.opacity(appearsActive ? 0.95 : 0.55), lineWidth: 2)
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(appearsActive ? (dark ? 0.35 : 0) : (dark ? 0.2 : 0.12)), lineWidth: 1.5)
                }
                .padding(-2)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: appearsActive)
        // For its outline, but the whole pane moves with it.
        .animation(Motion.reduced ? nil : .easeInOut(duration: 0.15), value: focused)
        // Clicks land in the page, not in SwiftUI; this notices them pass.
        // Only ones on this pane's page count, not on a card over it.
        .background {
            if inSplit, visible {
                ClickWatch(target: { tab.webView }) { if browser.selectedTab !== tab { browser.select(tab) } }
            }
        }
        .testLabel(inSplit && visible ? "pane:" + tab.displayTitle : "")
        // A pane that's on screen always has its page.
        .task(id: PaneWake(asleep: tab.webView == nil, shown: inSplit && visible)) {
            guard inSplit, visible, tab.webView == nil else { return }
            browser.wake(tab)
        }
    }

    private struct PaneWake: Equatable {
        let asleep: Bool
        let shown: Bool
    }
}

/// Between two panes: drag to share the width between them, double-click
/// to even them all out.
struct SplitDivider: View {
    @Environment(Browser.self) private var browser
    let splitID: UUID
    let index: Int
    let frames: [CGRect]
    let widths: [Double]
    /// The width the panes share.
    let available: CGFloat
    @Binding var liveWidths: [Double]?
    @Binding var resizing: Bool
    let ignorePointer: (Bool) -> Void
    @State private var hovering = false
    @State private var start: [Double]?
    @State private var snapped: Double?
    /// Resets on its own if macOS cuts the drag short, with no end to it.
    @GestureState private var pressing = false

    /// The narrowest a pane gets, as a share: 300pt, or less in a narrow
    /// window, and never under what the model keeps.
    private var minShare: Double {
        let count = Double(widths.count)
        let points = min(300, Double(available) * 0.6 / count)
        return max(points / Double(available), min(0.2, 0.5 / count))
    }

    var body: some View {
        if frames.indices.contains(index + 1), widths.indices.contains(index + 1) {
            divider
        }
    }

    private var divider: some View {
        let leading = frames[index]
        let gap = max(0, frames[index + 1].minX - leading.maxX)
        let dragging = start != nil
        let atMin = widths[index] <= minShare + 0.002
        let atMax = widths[index + 1] <= minShare + 0.002
        let pointer: PointerStyle = atMin ? .columnResize(directions: .trailing)
            : atMax ? .columnResize(directions: .leading) : .columnResize
        let tint = browser.currentSpace.tint.color
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(dragging ? tint.opacity(0.9) : Color.primary.opacity(hovering ? 0.35 : 0.12))
                .frame(width: 3, height: dragging || hovering ? 44 : 32)
                .padding(.leading, max(0, (gap - 3) / 2))
        }
        // The gap and a little of the trailing pane, never the leading
        // pane's edge, where its scroll bar is.
        .frame(width: gap + 3, height: leading.height, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } }
        .pointerStyle(pointer)
        .gesture(drag)
        .simultaneousGesture(TapGesture(count: 2).onEnded { browser.equalizeSplit(splitID) })
        .accessibilityElement()
        .accessibilityLabel("Split View Divider")
        .accessibilityValue("\(Int((widths[index] * 100).rounded())) percent")
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.05 : direction == .decrement ? -0.05 : 0
            guard step != 0 else { return }
            browser.setSplitWidths(adjusted(from: widths, by: step), for: splitID)
        }
        .animation(.snappy(duration: 0.15), value: dragging)
        .testLabel(index == 0 ? "split-divider" : "split-divider-\(index)")
        .offset(x: leading.maxX, y: leading.minY)
        .onChange(of: pressing) { if !pressing, start != nil { finish() } }
        .onDisappear { if start != nil { finish(committing: false) } }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($pressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                if start == nil {
                    start = widths
                    snapped = nil
                    resizing = true
                    ignorePointer(true)
                }
                guard let start else { return }
                var next = adjusted(from: start, by: Double(value.translation.width) / Double(available))
                // Magnetic halves and thirds of the pair (and even thirds of three).
                let pair = start[index] + start[index + 1]
                var candidates = [pair / 2, pair / 3, pair * 2 / 3]
                if start.count == 3 { candidates.append(1.0 / 3) }
                let tolerance = 6 / Double(available)
                let lead = next[index]
                let snap = candidates
                    .filter { $0 >= minShare && $0 <= pair - minShare && abs($0 - lead) <= tolerance }
                    .min { abs($0 - lead) < abs($1 - lead) }
                if let snap {
                    next[index] = snap
                    next[index + 1] = pair - snap
                    if snapped.map({ abs($0 - snap) > 0.0001 }) ?? true {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                }
                snapped = snap
                liveWidths = next
            }
            .onEnded { _ in finish() }
    }

    /// `base` with the pane before this divider grown by `delta` (a share),
    /// taken from the pane after it; the rest stay as they are.
    private func adjusted(from base: [Double], by delta: Double) -> [Double] {
        var next = base
        let pair = base[index] + base[index + 1]
        let lead = min(max(base[index] + delta, minShare), pair - minShare)
        next[index] = lead
        next[index + 1] = pair - lead
        return next
    }

    /// Written to the split only once let go (and only if it still has as
    /// many panes as when the drag began).
    private func finish(committing: Bool = true) {
        if committing, let liveWidths, liveWidths.count == widths.count {
            browser.setSplitWidths(liveWidths, for: splitID)
        }
        liveWidths = nil
        start = nil
        snapped = nil
        resizing = false
        ignorePointer(false)
    }
}

/// Calls back on a click anywhere inside this view's area of the window,
/// whatever view takes it.
struct ClickWatch: NSViewRepresentable {
    /// The view a click must land in (anything inside it counts).
    let target: () -> NSView?
    let clicked: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let coordinator = context.coordinator
        coordinator.view = view
        coordinator.clicked = clicked
        coordinator.target = target
        coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak coordinator] event in
            guard let coordinator, let view = coordinator.view, let window = view.window, event.window === window,
                  view.bounds.contains(view.convert(event.locationInWindow, from: nil)),
                  let target = coordinator.target(), let frame = window.contentView?.superview,
                  let hit = frame.hitTest(frame.convert(event.locationInWindow, from: nil)),
                  hit === target || hit.isDescendant(of: target) else { return event }
            coordinator.clicked()
            return event
        }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.clicked = clicked
        context.coordinator.target = target
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator {
        weak var view: NSView?
        var clicked: () -> Void = {}
        var target: () -> NSView? = { nil }
        var monitor: Any?
    }
}

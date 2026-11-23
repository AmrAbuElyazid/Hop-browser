import AppKit
import SwiftUI

/// Two tabs side by side. The one you last clicked is the selected tab: the
/// sidebar and address pill follow it.
struct SplitContent: View {
    let first: BrowserTab
    let second: BrowserTab
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            let gap: CGFloat = 6
            let width = max(1, geometry.size.width - gap)
            HStack(spacing: 0) {
                SplitPane(tab: first).frame(width: width * fraction)
                SplitDivider(total: width, gap: gap)
                SplitPane(tab: second)
            }
            .coordinateSpace(.named("split"))
        }
    }
}

struct SplitPane: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab

    var body: some View {
        let focused = browser.selectedTab === tab
        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
                .shadow(color: .black.opacity(0.16), radius: 5, y: 1)
            if let webView = tab.webView {
                WebContent(webView: webView)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if tab.isLoading {
                ProgressLine(progress: tab.progress, tint: browser.currentSpace.tint.color)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(Color.accentColor.opacity(focused ? 0.55 : 0), lineWidth: 2)
            .allowsHitTesting(false))
        // Clicks land in the page, not in SwiftUI; this notices them pass.
        // Only ones on this pane's page count, not on a card over it.
        .background(ClickWatch(target: { tab.webView }) { if browser.selectedTab !== tab { browser.select(tab) } })
        .testLabel("pane:" + tab.displayTitle)
        // A half that's on screen always has its page.
        .task(id: tab.webView == nil) {
            guard tab.webView == nil, let split = browser.visibleSplit, split.first === tab || split.second === tab else { return }
            browser.wake(tab)
        }
    }
}

struct SplitDivider: View {
    @Environment(Browser.self) private var browser
    let total: CGFloat
    let gap: CGFloat

    var body: some View {
        Capsule()
            .fill(Color.primary.opacity(0.18))
            .frame(width: 3, height: 36)
            .frame(width: gap)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .pointerStyle(.frameResize(position: .trailing))
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("split"))
                .onChanged { value in browser.setSplitFraction(value.location.x / total) })
            .testLabel("split-divider")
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

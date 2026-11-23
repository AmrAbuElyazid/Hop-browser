import AppKit
import SwiftUI

/// Above each pane in a split: a small capsule in the margin. Hovered a
/// moment (or clicked) it becomes a glass pill naming the page, with the
/// pane's menu; dragged sideways it carries the pane to another slot, or
/// into the sidebar to take it out of the split.
struct PaneGrabber: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    let split: VisibleSplit
    let index: Int
    /// This pane is being carried.
    let dragging: Bool
    let onDrag: (DragGesture.Value) -> Void
    let onEnd: () -> Void
    @State private var hovering = false
    @State private var expanded = false
    @State private var expanding: Task<Void, Never>?
    @State private var collapsing: Task<Void, Never>?
    @Namespace private var glass

    var body: some View {
        let raised = hovering || dragging
        GlassEffectContainer {
            ZStack(alignment: .top) {
                if expanded, !dragging {
                    pill
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("handle", in: glass)
                        .glassEffectTransition(.matchedGeometry)
                        .padding(.top, 2)
                } else {
                    Capsule()
                        .fill(Color.primary.opacity(raised ? 0.4 : 0.16))
                        .frame(width: raised ? 44 : 32, height: raised ? 5 : 4)
                        .padding(.top, raised ? 1.5 : 2)
                        .frame(width: 64, height: 14, alignment: .top)
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in hovered(inside) }
        .pointerStyle(dragging ? .grabActive : .grabIdle)
        .onTapGesture {
            if expanded { showMenu() } else { expand(after: .zero) }
        }
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                expanding?.cancel()
                if expanded { expanded = false }
                onDrag(value)
            }
            .onEnded { _ in onEnd() })
        .animation(.snappy(duration: 0.2), value: raised)
        .animation(.snappy(duration: 0.24), value: expanded)
        .help(tab.displayTitle)
        .testLabel("pane-handle:" + tab.displayTitle)
    }

    private var pill: some View {
        HStack(spacing: 6) {
            Favicon(tab: tab)
            Text(host)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .frame(height: 26)
        .frame(maxWidth: 260)
        .fixedSize(horizontal: true, vertical: false)
        .frame(maxWidth: 260)
    }

    private var host: String {
        tab.url.map { URLInput.display($0, hostOnly: true) } ?? tab.displayTitle
    }

    private func hovered(_ inside: Bool) {
        hovering = inside
        if inside {
            collapsing?.cancel()
            collapsing = nil
            if !expanded { expand(after: .milliseconds(450)) }
        } else {
            expanding?.cancel()
            expanding = nil
            collapsing?.cancel()
            collapsing = Task {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, !hovering else { return }
                expanded = false
            }
        }
    }

    private func expand(after delay: Duration) {
        expanding?.cancel()
        expanding = Task {
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, !dragging, hovering || delay == .zero else { return }
            expanded = true
        }
    }

    // MARK: The pane's menu

    private func showMenu() {
        let space = browser.currentSpace
        let count = split.tabs.count
        var entries: [ActionMenu.Entry] = []
        if count == 2 {
            entries.append(.item("Swap Panes") { browser.swapPanes(in: split.id) })
        } else {
            entries.append(.item("Move Left", enabled: index > 0) { browser.movePane(tab, to: index - 1) })
            entries.append(.item("Move Right", enabled: index < count - 1) { browser.movePane(tab, to: index + 1) })
        }
        if count == 2 {
            entries.append(.item("Separate Tabs") { browser.separateSplit(split.id) })
        } else {
            entries.append(.item("Separate Tab") { browser.separatePane(tab) })
        }
        entries.append(.item("Replace With…") { browser.showCommandBar(.split(replacing: tab.id)) })
        let shared = space.sharedTabIDs.contains(tab.id)
        entries.append(.item(shared ? "Unload" : "Close Tab") {
            withAnimation(.snappy(duration: 0.22)) { browser.close(tab) }
        })
        entries.append(.divider)
        entries.append(.item("Copy Link", enabled: tab.url != nil) {
            guard let url = tab.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        })
        entries.append(.item("Reload") {
            if let page = tab.webView { page.reload() } else { browser.wake(tab) }
        })
        ActionMenu.popUp(entries)
        if !hovering { expanded = false }
    }
}

/// A menu of closures, popped up where the pointer is. For views that need
/// both a click (the menu) and a drag, which a SwiftUI Menu can't share.
@MainActor
enum ActionMenu {
    enum Entry {
        case item(String, enabled: Bool = true, () -> Void)
        case divider
    }

    private final class Target: NSObject {
        let actions: [() -> Void]
        init(_ actions: [() -> Void]) { self.actions = actions }
        @objc func run(_ item: NSMenuItem) {
            guard actions.indices.contains(item.tag) else { return }
            actions[item.tag]()
        }
    }

    /// Shows the menu and returns once it's closed (and the chosen action has run).
    static func popUp(_ entries: [Entry]) {
        var actions: [() -> Void] = []
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            switch entry {
            case .divider:
                menu.addItem(.separator())
            case .item(let title, let enabled, let action):
                let item = NSMenuItem(title: title, action: #selector(Target.run(_:)), keyEquivalent: "")
                item.tag = actions.count
                item.isEnabled = enabled
                menu.addItem(item)
                actions.append(action)
            }
        }
        let target = Target(actions)
        for item in menu.items where item.action != nil { item.target = target }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        withExtendedLifetime(target) {}
    }
}

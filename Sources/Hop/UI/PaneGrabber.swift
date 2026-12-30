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
    /// The press is over, whether let go or cut short by macOS.
    let onPressEnd: () -> Void
    @GestureState private var pressing = false
    @State private var hovering = false
    @State private var expanded = false
    @State private var menuOpen = false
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
                    // Resting hit area stays strictly inside the 8pt top margin
                    // so clicks at the top center of the page always reach the page,
                    // and the capsule sits 1pt clear of the focus ring below it.
                    Capsule()
                        .fill(Color.primary.opacity(raised ? 0.45 : 0.22))
                        .frame(width: raised ? 44 : 32, height: raised ? 5 : 4)
                        .padding(.top, raised ? 0.5 : 1)
                        .frame(width: 64, height: 8, alignment: .top)
                }
            }
        }
        .contentShape(Rectangle())
        .onHover { inside in hovered(inside) }
        .pointerStyle(dragging ? .grabActive : .grabIdle)
        .onTapGesture {
            if !expanded { expanded = true }
            showMenu()
        }
        .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($pressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                expanding?.cancel()
                if expanded { expanded = false }
                onDrag(value)
            }
            .onEnded { _ in onEnd() })
        .onChange(of: pressing) { if !pressing { onPressEnd() } }
        .animation(.snappy(duration: 0.2), value: raised)
        .animation(.snappy(duration: 0.24), value: expanded)
        .help(expanded ? "" : tab.displayTitle)
        .testLabel("pane-handle:" + tab.displayTitle)
    }

    private var pill: some View {
        // Hugs the host (or title when two panes share a host), never wider than 260pt.
        HStack(spacing: 6) {
            Favicon(tab: tab)
            Text(pillLabel)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 200)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .frame(height: 26)
        .fixedSize()
    }

    private var pillLabel: String {
        let host = Self.host(of: tab)
        let duplicate = split.tabs.contains { $0.id != tab.id && Self.host(of: $0) == host }
        return duplicate ? tab.displayTitle : host
    }

    private static func host(of tab: BrowserTab) -> String {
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
            guard !menuOpen else { return }
            collapsing?.cancel()
            collapsing = Task {
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, !hovering, !menuOpen else { return }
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
        let record = browser.split(id: split.id, in: space)
        let allPinned = record.map { browser.isAllPinned($0, in: space) } ?? false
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
        if allPinned, let record {
            entries.append(.item("Unload Split View", help: TabMenu.unloadSplitHelp) {
                browser.askToUnload(record, in: space)
            })
        } else {
            let shared = space.sharedTabIDs.contains(tab.id)
            entries.append(.item(shared ? "Unload" : "Close Tab", help: shared ? TabMenu.unloadHelp : nil) {
                browser.askToClose(tab)
            })
        }
        entries.append(.divider)
        entries.append(.item("Copy Link", enabled: tab.url != nil) {
            guard let url = tab.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        })
        entries.append(.item("Reload") {
            if let page = tab.webView { Browser.reload(page, of: tab, byYou: true) } else { browser.wake(tab) }
        })
        collapsing?.cancel()
        collapsing = nil
        menuOpen = true
        ActionMenu.popUp(entries)
        menuOpen = false
        if !hovering { expanded = false }
    }
}

/// A menu of closures, popped up where the pointer is or under a view. For
/// views that need both a click (the menu) and a drag, which a SwiftUI Menu
/// can't share, and buttons with a menu of their own (see HoldMenu).
@MainActor
enum ActionMenu {
    enum Entry {
        case item(String, image: NSImage? = nil, enabled: Bool = true, help: String? = nil, () -> Void)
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
    static func popUp(_ entries: [Entry], under view: NSView? = nil) {
        let (menu, target) = menu(of: entries)
        menu.popUp(positioning: nil, at: view.map { NSPoint(x: 0, y: $0.bounds.minY - 4) } ?? NSEvent.mouseLocation, in: view)
        withExtendedLifetime(target) {}
    }

    /// The menu, and what its items act on, which they don't keep alive themselves.
    static func menu(of entries: [Entry]) -> (menu: NSMenu, target: AnyObject) {
        var actions: [() -> Void] = []
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            switch entry {
            case .divider:
                menu.addItem(.separator())
            case .item(let title, let image, let enabled, let help, let action):
                let item = NSMenuItem(title: title, action: #selector(Target.run(_:)), keyEquivalent: "")
                item.tag = actions.count
                item.isEnabled = enabled
                item.toolTip = help
                if let image {
                    item.image = image
                    item.preferredImageVisibility = .visible // macOS hides it otherwise
                }
                menu.addItem(item)
                actions.append(action)
            }
        }
        let target = Target(actions)
        for item in menu.items where item.action != nil { item.target = target }
        return (menu, target)
    }
}

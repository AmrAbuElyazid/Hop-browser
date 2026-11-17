import SwiftUI

struct Sidebar: View {
    var body: some View {
        VStack(spacing: 8) {
            SidebarTopBar()
            AddressPill()
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 1) {
                    PinnedSection()
                    TodaySection()
                }
                .padding(.bottom, 16)
            }
            .scrollIndicators(.never)
            SidebarBottomBar()
        }
        .padding(.horizontal, 8)
        .padding(.top, 1)   // centers the top buttons on the traffic lights
        .padding(.bottom, 8)
        // Empty parts of the sidebar move the window, as a title bar would.
        .background { Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture()) }
    }
}

struct SidebarTopBar: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let tab = browser.selectedTab
        let loading = tab?.isLoading == true
        HStack(spacing: 2) {
            Spacer()
            SidebarIconButton(symbol: "sidebar.left", help: "Hide Sidebar (⌘S)") { browser.toggleSidebar() }
            SidebarIconButton(symbol: "arrow.left", help: "Back (⌘[)", disabled: !(tab?.canGoBack ?? false)) {
                browser.goBack()
            }
            SidebarIconButton(symbol: "arrow.right", help: "Forward (⌘])", disabled: !(tab?.canGoForward ?? false)) {
                browser.goForward()
            }
            SidebarIconButton(symbol: loading ? "xmark" : "arrow.clockwise", help: loading ? "Stop" : "Reload (⌘R)",
                              disabled: tab == nil) {
                if loading { browser.stopLoading() } else { browser.reload() }
            }
        }
        .padding(.leading, 72)   // the window's traffic lights sit here
        .frame(height: 30)
    }
}

struct AddressPill: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let url = browser.selectedTab?.url
        Button { browser.showCommandBar(.editCurrent) } label: {
            HStack(spacing: 7) {
                if let url {
                    Image(systemName: url.scheme == "https" ? "lock.fill" : "globe")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Text(URLInput.display(url))
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    Text("Search or enter address")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 10)
            .frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 10))
        .help("Open Location (⌘L)")
        .contextMenu {
            Button("Copy URL") { browser.copySelectedURL() }
        }
    }
}

struct PinnedSection: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let space = browser.currentSpace
        VStack(alignment: .leading, spacing: 1) {
            SpaceHeader(space: space)
            if space.pinned.isEmpty {
                Text("Drag tabs here to pin them")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 30)
                    .contentShape(Rectangle())
                    .onDrop(of: [.arkSidebarItem], delegate: SectionDropDelegate(browser: browser, target: .pinnedEnd))
            } else {
                NodeList(nodes: space.pinned, depth: 0)
            }
        }
    }
}

struct SpaceHeader: View {
    @Environment(Browser.self) private var browser
    let space: Space
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(space.tint.color).frame(width: 7, height: 7)
            Text(space.name)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            Menu {
                Button("New Folder") { browser.newFolder() }
                Button("Edit Space…") { browser.editingSpaceID = space.id }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .opacity(hovering ? 1 : 0)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .onHover { hovering = $0 }
    }
}

/// A level of the pinned tree; folders show their contents one level deeper.
struct NodeList: View {
    @Environment(Browser.self) private var browser
    let nodes: [PinnedNode]
    let depth: Int

    var body: some View {
        ForEach(nodes) { node in
            switch node {
            case .tab(let id):
                if let tab = browser.tabs[id] { TabRow(tab: tab, depth: depth) }
            case .folder(let folder):
                FolderRow(folder: folder, depth: depth)
                if folder.isOpen {
                    AnyView(NodeList(nodes: folder.children, depth: depth + 1))
                }
            }
        }
    }
}

struct TodaySection: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        let space = browser.currentSpace
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                Rectangle().fill(.primary.opacity(0.12)).frame(height: 1)
                if !space.today.isEmpty {
                    Button("Clear") { browser.clearToday() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .help("Archive today’s tabs")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
            NewTabRow()
            ForEach(space.today, id: \.self) { id in
                if let tab = browser.tabs[id] { TabRow(tab: tab, depth: 0) }
            }
        }
    }
}

struct NewTabRow: View {
    @Environment(Browser.self) private var browser
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus").frame(width: 16)
            Text("New Tab")
            Spacer()
        }
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(RowBackground(selected: false, hovering: hovering))
        .contentShape(Rectangle())
        .onTapGesture { browser.showCommandBar(.newTab) }
        .onHover { hovering = $0 }
        .onDrop(of: [.arkSidebarItem], delegate: SectionDropDelegate(browser: browser, target: .todayStart))
    }
}

struct SidebarBottomBar: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        HStack(spacing: 4) {
            DownloadsButton()
            Spacer()
            ForEach(browser.spaces) { space in
                SpaceDot(space: space)
            }
            SidebarIconButton(symbol: "plus", help: "New Space") { browser.creatingSpace = true }
        }
        .frame(height: 28)
    }
}

struct SpaceDot: View {
    @Environment(Browser.self) private var browser
    let space: Space

    var body: some View {
        let current = browser.currentSpaceID == space.id
        Button { browser.switchToSpace(space) } label: {
            Circle()
                .fill(space.tint.color.opacity(current ? 1 : 0.45))
                .frame(width: current ? 10 : 8, height: current ? 10 : 8)
                .frame(width: 18, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(space.name)
        .contextMenu {
            Button("Edit Space…") { browser.editingSpaceID = space.id }
            if browser.spaces.count > 1 {
                Button("Delete Space", role: .destructive) { browser.delete(space) }
            }
        }
    }
}

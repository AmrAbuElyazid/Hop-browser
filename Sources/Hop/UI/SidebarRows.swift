import SwiftUI

private let rowHeight: CGFloat = 30

struct TabRow: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    let depth: Int
    /// The copy that follows the pointer during a drag.
    var lifted = false
    @State private var hovering = false

    var body: some View {
        let selected = browser.currentSpace.selectedTabID == tab.id
        let hovered = hovering && !browser.sidebarDragging
        HStack(spacing: 8) {
            Favicon(tab: tab)
            Text(tab.displayTitle)
                .font(.system(size: 13))
                .lineLimit(1)
                .foregroundStyle(selected || tab.isAwake ? .primary : .secondary)
            Spacer(minLength: 0)
            if tab.usingCamera || tab.usingMicrophone {
                Image(systemName: tab.usingCamera ? "video.fill" : "mic.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .help(tab.usingCamera ? "Using the camera" : "Using the microphone")
            }
            if hovered, tab.hasLeftPinnedHome {
                RowButton(symbol: "arrow.uturn.backward", help: "Back to the pinned page") { browser.returnHome(tab) }
            }
            if hovered {
                RowButton(symbol: tab.isPinned ? "minus" : "xmark", help: tab.isPinned ? "Unload" : "Close Tab") {
                    browser.close(tab)
                }
            }
        }
        .padding(.leading, 8 + CGFloat(depth) * SidebarLayout.indent)
        .padding(.trailing, 4)
        .frame(height: rowHeight)
        .background(RowBackground(selected: selected, hovering: hovered))
        .contentShape(Rectangle())
        .onTapGesture { browser.select(tab) }
        .onHover { hovering = $0 }
        .contextMenu { TabMenu(tab: tab) }
        .testLabel(lifted ? "lifted" : "tab:" + tab.displayTitle)
    }
}

struct TabMenu: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab

    var body: some View {
        Button(tab.isPinned ? "Unpin" : "Pin") { browser.togglePin(tab) }
            .disabled(tab.url == nil)
        if !browser.isPrivate {
            Button("Add to Favorites") { browser.addToFavorites(tab) }
                .disabled(tab.url == nil && tab.pinnedURL == nil)
        }
        if tab.hasLeftPinnedHome {
            Button("Back to Pinned Page") { browser.returnHome(tab) }
        }
        Menu("Move to Folder") {
            ForEach(browser.currentSpace.pinned.folders) { entry in
                Button(String(repeating: "    ", count: entry.depth) + entry.folder.name) {
                    browser.move(tab.id, to: .into(entry.folder.id))
                }
            }
            if !browser.currentSpace.pinned.folders.isEmpty { Divider() }
            Button("New Folder…") { browser.newFolder(containing: tab) }
        }
        .disabled(tab.url == nil)
        Button("Copy Link") {
            guard let url = tab.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
        Button("Duplicate") { if let url = tab.url { browser.newTab(url) } }
        if let split = browser.split(of: tab) {
            Button("Separate from Split View") { browser.separatePane(tab) }
            Button("Separate Tabs") { browser.separateSplit(split.id) }
        } else {
            Button("Open in Split View") { browser.openInSplit(tab) }
                .disabled(browser.selectedTab == nil || browser.selectedTab === tab)
        }
        Divider()
        if tab.isAwake, !browser.shownTabs(in: browser.currentSpace).contains(tab.id) {
            Button("Put to Sleep") { browser.sleep(tab) }
        }
        Button(tab.isPinned ? "Unload" : "Close Tab") { browser.close(tab) }
        if tab.isPinned {
            Button("Remove from Pinned", role: .destructive) { browser.remove(tab) }
        }
    }
}

/// A split as one row: a segment per pane, in pane order, the one you're in
/// lit while the split is on screen. It sits where its host tab would.
struct SplitRow: View {
    @Environment(Browser.self) private var browser
    let split: SplitRecord
    let tabs: [BrowserTab]
    let depth: Int
    var lifted = false
    @State private var hovering = false

    /// The segments start after this (the row's leading padding, before depth).
    static let leadingPadding: CGFloat = 4
    static let trailingPadding: CGFloat = 4

    var body: some View {
        let space = browser.currentSpace
        let onScreen = browser.visibleSplit?.id == split.id
        let hovered = hovering && !browser.sidebarDragging && !lifted
        let allPinned = browser.isAllPinned(split, in: space)
        let compact = tabs.count >= 3
        HStack(spacing: 0) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                if index > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 1, height: 14)
                }
                SplitSegment(tab: tab, split: split, focused: onScreen && space.selectedTabID == tab.id,
                             compact: compact, closable: hovered && !allPinned, lifted: lifted)
            }
            if hovered, allPinned {
                RowButton(symbol: "minus", help: "Unload Split View") {
                    withAnimation(.snappy(duration: 0.22)) { browser.unloadPinnedSplit(split, in: space) }
                }
            }
        }
        .padding(.leading, Self.leadingPadding + CGFloat(depth) * SidebarLayout.indent)
        .padding(.trailing, Self.trailingPadding)
        .frame(height: rowHeight)
        .background(RowBackground(selected: onScreen, hovering: hovered))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        // Between segments: about the pane you're in, else the first.
        .contextMenu {
            if let tab = tabs.first(where: { $0.id == space.selectedTabID }) ?? tabs.first {
                SplitRowMenu(split: split, tab: tab)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Split View: " + tabs.map(\.displayTitle).joined(separator: ", "))
        .testLabel(lifted ? "lifted" : "split:" + tabs.map(\.displayTitle).joined(separator: "|"))
    }

    /// Which segment an x (from the row's leading edge, depth included) is
    /// in, for clicks that don't come through SwiftUI (the middle button).
    static func segment(at x: CGFloat, width: CGFloat, depth: Int, count: Int) -> Int {
        let start = leadingPadding + CGFloat(depth) * SidebarLayout.indent
        let usable = max(1, width - start - trailingPadding)
        return min(max(Int(((x - start) / usable) * CGFloat(count)), 0), max(0, count - 1))
    }
}

/// One pane's part of a split row.
private struct SplitSegment: View {
    @Environment(Browser.self) private var browser
    @Environment(\.colorScheme) private var scheme
    let tab: BrowserTab
    let split: SplitRecord
    let focused: Bool
    let compact: Bool
    /// Hovering a Today (or mixed) split: each segment can close its tab.
    let closable: Bool
    let lifted: Bool

    var body: some View {
        let dark = scheme == .dark
        HStack(spacing: compact ? 5 : 6) {
            Favicon(tab: tab)
                .overlay(alignment: .topTrailing) {
                    if tab.usingCamera || tab.usingMicrophone {
                        Circle().fill(.red).frame(width: 5, height: 5).offset(x: 2, y: -2)
                    }
                }
            Text(tab.displayTitle)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(focused || tab.isAwake ? .primary : .secondary)
                .layoutPriority(-1)
            Spacer(minLength: 0)
            if closable {
                Button { withAnimation(.snappy(duration: 0.22)) { browser.close(tab) } } label: {
                    Image(systemName: tab.isPinned ? "minus" : "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(tab.isPinned ? "Unload" : "Close Tab")
            }
        }
        .padding(.leading, compact ? 5 : 6)
        .padding(.trailing, closable ? 2 : (compact ? 4 : 6))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            if focused {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(dark ? 0.14 : 0.55))
                    .padding(.vertical, 3)
                    .padding(.horizontal, 1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { browser.select(tab) }
        .contextMenu { SplitRowMenu(split: split, tab: tab) }
        .help(tab.displayTitle)
        .testLabel(lifted ? "lifted-seg" : "tab:" + tab.displayTitle)
    }
}

/// Right-clicking a split row: about the segment you clicked, then the split.
struct SplitRowMenu: View {
    @Environment(Browser.self) private var browser
    let split: SplitRecord
    let tab: BrowserTab

    var body: some View {
        let space = browser.currentSpace
        let allPinned = browser.isAllPinned(split, in: space)
        let members = split.tabIDs.compactMap { browser.tabs[$0] }
        let title = tab.displayTitle
        Button("Remove “\(title)” from Split View") { browser.separatePane(tab) }
        Button(tab.isPinned ? "Unload “\(title)”" : "Close “\(title)”") {
            withAnimation(.snappy(duration: 0.22)) { browser.close(tab) }
        }
        Divider()
        Button("Swap Panes") { browser.swapPanes(in: split.id) }
        Button("Separate Tabs") { browser.separateSplit(split.id) }
        Button(allPinned ? "Unpin Split View" : "Pin Split View") { browser.togglePinSplit(split.id) }
            .keyboardShortcut("d")
        Menu("Move to Folder") {
            ForEach(space.pinned.folders) { entry in
                Button(String(repeating: "    ", count: entry.depth) + entry.folder.name) {
                    withAnimation(.snappy(duration: 0.25)) { browser.moveSplit(split.id, to: .into(entry.folder.id)) }
                }
            }
        }
        .disabled(space.pinned.folders.isEmpty)
        Button("Copy Links") {
            let links = members.compactMap { $0.url?.absoluteString }
            guard !links.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
        }
        Divider()
        if allPinned {
            Button("Unload Split View") {
                withAnimation(.snappy(duration: 0.22)) { browser.unloadPinnedSplit(split, in: space) }
            }
        } else {
            Button("Close Tabs") {
                withAnimation(.snappy(duration: 0.22)) { members.forEach(browser.close) }
            }
        }
    }
}

struct FolderRow: View {
    @Environment(Browser.self) private var browser
    let folder: Folder
    let depth: Int
    /// A dragged row is over it, and would go inside.
    let targeted: Bool
    var lifted = false
    @State private var hovering = false
    @State private var draft = ""

    var body: some View {
        let renaming = browser.renamingFolderID == folder.id
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(folder.isOpen ? 90 : 0))
                .frame(width: 10)
            Image(systemName: folder.isOpen ? "folder" : "folder.fill")
                .font(.system(size: 12))
                .foregroundStyle(targeted ? Color.accentColor : .secondary)
                .frame(width: 16)
            if renaming {
                FocusField(name: "rename", text: folder.name, placeholder: "Folder name", fontSize: 13,
                           endsOnClickElsewhere: true,
                           onChange: { typed, _ in draft = typed },
                           onCommand: { selector in
                               switch selector {
                               case #selector(NSResponder.insertNewline(_:)): commit()
                               case #selector(NSResponder.cancelOperation(_:)): browser.renamingFolderID = nil
                               default: return false
                               }
                               return true
                           },
                           onEnd: { commit() })
                    .onAppear { draft = folder.name }
            } else {
                Text(folder.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if folder.children.isEmpty, !renaming {
                Text("Empty").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 4 + CGFloat(depth) * SidebarLayout.indent)
        .padding(.trailing, 6)
        .frame(height: rowHeight)
        .background(RowBackground(selected: false, hovering: hovering && !browser.sidebarDragging, targeted: targeted))
        .contentShape(Rectangle())
        .onTapGesture {
            guard !renaming else { return }
            browser.toggleFolder(folder.id)
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Rename") { browser.renamingFolderID = folder.id }
            Button("New Folder Inside") { browser.newFolder(parent: folder.id) }
            Divider()
            Button("Delete Folder", role: .destructive) { browser.deleteFolder(folder.id) }
        }
        .testLabel(lifted ? "lifted" : "folder:" + folder.name)
    }

    /// Saves the name being typed, once: Return and losing focus both get here.
    private func commit() {
        guard browser.renamingFolderID == folder.id else { return }
        browser.renameFolder(folder.id, to: draft)
    }
}

struct Favicon: View {
    let tab: BrowserTab

    var body: some View {
        Group {
            if let image = tab.favicon {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            } else {
                let letter = tab.url.flatMap { URLInput.display($0, hostOnly: true).first }.map { String($0).uppercased() }
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(.primary.opacity(0.1))
                    .overlay {
                        if let letter {
                            Text(letter).font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        } else {
                            Image(systemName: "globe").font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .frame(width: 16, height: 16)
        .opacity(tab.isAwake ? 1 : 0.7)
    }
}

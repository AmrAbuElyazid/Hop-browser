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
            if browser.split(of: tab) != nil {
                Image(systemName: "rectangle.split.2x1")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .help("In split view")
            }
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
        if browser.split(of: tab) != nil {
            Button("Close Split View") { browser.closeSplit() }
        } else if let current = browser.selectedTab, current !== tab, current.spaceID == tab.spaceID {
            Button("Split with Current Tab") { browser.splitWithCurrent(tab) }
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

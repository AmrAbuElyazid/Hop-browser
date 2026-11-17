import SwiftUI
import UniformTypeIdentifiers

private let rowHeight: CGFloat = 30
private let indent: CGFloat = 14

struct TabRow: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    let depth: Int
    @State private var hovering = false

    var body: some View {
        let selected = browser.currentSpace.selectedTabID == tab.id
        let drop = browser.dropIndicator
        HStack(spacing: 8) {
            Favicon(tab: tab)
            Text(tab.displayTitle)
                .font(.system(size: 13))
                .lineLimit(1)
                .foregroundStyle(selected || tab.isAwake ? .primary : .secondary)
            Spacer(minLength: 0)
            if hovering, tab.hasLeftPinnedHome {
                RowButton(symbol: "arrow.uturn.backward", help: "Back to the pinned page") { browser.returnHome(tab) }
            }
            if hovering {
                RowButton(symbol: tab.isPinned ? "minus" : "xmark", help: tab.isPinned ? "Unload" : "Close Tab") {
                    browser.close(tab)
                }
            }
        }
        .padding(.leading, 8 + CGFloat(depth) * indent)
        .padding(.trailing, 4)
        .frame(height: rowHeight)
        .background(RowBackground(selected: selected, hovering: hovering))
        .overlay(alignment: .top) { InsertionLine(visible: drop == .init(anchor: tab.id, position: .before)) }
        .overlay(alignment: .bottom) { InsertionLine(visible: drop == .init(anchor: tab.id, position: .after)) }
        .contentShape(Rectangle())
        .onTapGesture { browser.select(tab) }
        .onHover { hovering = $0 }
        .onDrag {
            browser.draggingID = tab.id
            return SidebarDrag.provider(for: tab.id)
        }
        .onDrop(of: [.arkSidebarItem], delegate: RowDropDelegate(browser: browser, anchor: tab.id, isFolder: false))
        .contextMenu { TabMenu(tab: tab) }
    }
}

struct TabMenu: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab

    var body: some View {
        Button(tab.isPinned ? "Unpin" : "Pin") { browser.togglePin(tab) }
            .disabled(tab.url == nil)
        if tab.hasLeftPinnedHome {
            Button("Back to Pinned Page") { browser.returnHome(tab) }
        }
        Menu("Move to Folder") {
            ForEach(browser.currentSpace.pinned.folders) { entry in
                Button(String(repeating: "    ", count: entry.depth) + entry.folder.name) {
                    browser.move(tab.id, to: .into(entry.folder.id))
                }
            }
            Divider()
            Button("New Folder") { browser.newFolder(containing: tab) }
        }
        .disabled(tab.url == nil)
        Button("Copy Link") {
            guard let url = tab.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
        Button("Duplicate") { if let url = tab.url { browser.newTab(url) } }
        Divider()
        if tab.isAwake, browser.selectedTab?.id != tab.id {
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
    @State private var hovering = false
    @State private var draft = ""
    @FocusState private var editing: Bool

    var body: some View {
        let drop = browser.dropIndicator
        let renaming = browser.renamingFolderID == folder.id
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(folder.isOpen ? 90 : 0))
                .frame(width: 10)
            Image(systemName: folder.isOpen ? "folder" : "folder.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16)
            if renaming {
                TextField("Folder name", text: $draft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .focused($editing)
                    .onSubmit { browser.renameFolder(folder.id, to: draft) }
                    .onExitCommand { browser.renamingFolderID = nil }
                    .onAppear {
                        draft = folder.name
                        editing = true
                    }
                    .onChange(of: editing) {
                        if !editing, browser.renamingFolderID == folder.id { browser.renameFolder(folder.id, to: draft) }
                    }
            } else {
                Text(folder.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 4 + CGFloat(depth) * indent)
        .padding(.trailing, 6)
        .frame(height: rowHeight)
        .background(RowBackground(selected: false, hovering: hovering,
                                  targeted: drop == .init(anchor: folder.id, position: .into)))
        .overlay(alignment: .top) { InsertionLine(visible: drop == .init(anchor: folder.id, position: .before)) }
        .overlay(alignment: .bottom) { InsertionLine(visible: drop == .init(anchor: folder.id, position: .after)) }
        .contentShape(Rectangle())
        .onTapGesture {
            guard !renaming else { return }
            withAnimation(.easeOut(duration: 0.15)) { browser.toggleFolder(folder.id) }
        }
        .onHover { hovering = $0 }
        .onDrag {
            browser.draggingID = folder.id
            return SidebarDrag.provider(for: folder.id)
        }
        .onDrop(of: [.arkSidebarItem], delegate: RowDropDelegate(browser: browser, anchor: folder.id, isFolder: true))
        .contextMenu {
            Button("Rename") { browser.renamingFolderID = folder.id }
            Button("New Folder Inside") { browser.newFolder(parent: folder.id) }
            Divider()
            Button("Delete Folder", role: .destructive) { browser.deleteFolder(folder.id) }
        }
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

// MARK: - Dragging

extension UTType {
    /// A tab or folder dragged within the sidebar. Visible to Ark only, so
    /// nothing dragged in from elsewhere can pass for one.
    static let arkSidebarItem = UTType(exportedAs: "com.amrabuelyazid.ark.sidebar-item")
}

enum SidebarDrag {
    static func provider(for id: UUID) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: UTType.arkSidebarItem.identifier,
                                            visibility: .ownProcess) { completion in
            completion(Data(id.uuidString.utf8), nil)
            return nil
        }
        return provider
    }
}

/// Drops onto a row: above or below it, or into it for a folder's middle.
struct RowDropDelegate: DropDelegate {
    let browser: Browser
    let anchor: UUID
    let isFolder: Bool

    private func position(_ info: DropInfo) -> DropIndicator.Position {
        let y = info.location.y
        if isFolder {
            if y < rowHeight * 0.3 { return .before }
            if y > rowHeight * 0.7 { return .after }
            return .into
        }
        return y < rowHeight / 2 ? .before : .after
    }

    func validateDrop(info: DropInfo) -> Bool {
        guard info.hasItemsConforming(to: [.arkSidebarItem]), let id = browser.draggingID else { return false }
        return id != anchor
    }

    func dropEntered(info: DropInfo) { show(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        show(info)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if browser.dropIndicator?.anchor == anchor { browser.dropIndicator = nil }
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            browser.dropIndicator = nil
            browser.draggingID = nil
        }
        guard let id = browser.draggingID, id != anchor else { return false }
        switch position(info) {
        case .before: browser.move(id, to: .before(anchor))
        case .after: browser.move(id, to: .after(anchor))
        case .into: browser.move(id, to: .into(anchor))
        }
        return true
    }

    private func show(_ info: DropInfo) {
        let indicator = DropIndicator(anchor: anchor, position: position(info))
        if browser.dropIndicator != indicator { browser.dropIndicator = indicator }
    }
}

/// Drops onto a section as a whole: the end of Pinned, the top of Today.
struct SectionDropDelegate: DropDelegate {
    let browser: Browser
    let target: DropTarget

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.arkSidebarItem]) && browser.draggingID != nil
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            browser.draggingID = nil
            browser.dropIndicator = nil
        }
        guard let id = browser.draggingID else { return false }
        browser.move(id, to: target)
        return true
    }
}

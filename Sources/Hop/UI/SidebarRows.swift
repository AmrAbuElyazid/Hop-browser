import SwiftUI

private let rowHeight = SidebarLayout.rowHeight - 1

struct TabRow: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    let depth: Int
    var selected = false
    var dragging = false
    /// The copy that follows the pointer during a drag.
    var lifted = false
    @State private var hovering = false

    var body: some View {
        let hovered = hovering && !dragging
        HStack(spacing: 8) {
            SidebarTabIcon(tab: tab, lifted: lifted)
            SweepingTitle(text: tab.displayTitle, font: .system(size: 13, weight: selected ? .semibold : .regular),
                          hovering: hovered && !lifted)
            if let agentSession = browser.controllingAgentSession(for: tab) {
                Image(systemName: agentSession.paused ? "pause.circle.fill" : "sparkles")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(agentSession.paused ? .orange : .purple)
                    .help(agentSession.paused
                          ? "\(agentSession.clientName) (Paused)"
                          : "Controlled by \(agentSession.clientName)")
            }
            if tab.usingCamera || tab.usingMicrophone {
                Image(systemName: tab.usingCamera ? "video.fill" : "mic.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .help(tab.usingCamera ? "Using the camera" : "Using the microphone")
            }
            Group {
                if tab.isPlayingAudio || tab.isMuted {
                    TabSpeakerButton(isMuted: tab.isMuted,
                                     tint: browser.currentSpace.tint.color,
                                     help: tab.isMuted ? "Unmute Tab" : "Mute Tab") {
                        browser.toggleMute(tab)
                    }
                } else if tab.isLoading, tab.isAwake, !hovered {
                    LoadingRing(size: 12)
                        .frame(width: 12, height: 12)
                        .allowsHitTesting(false)
                        .transition(.asymmetric(
                            insertion: .opacity.animation(.easeOut(duration: 0.14).delay(0.25)),
                            removal: .opacity.animation(.easeOut(duration: 0.12))
                        ))
                }
            }
            .animation(Motion.quick, value: tab.isLoading)
            if hovered { HStack(spacing: 2) { tabControls } }
        }
        .padding(.leading, 8 + CGFloat(depth) * SidebarLayout.indent)
        .padding(.trailing, 4)
        .frame(height: rowHeight)
        .background(RowBackground(selected: lifted && selected, hovering: hovered && !selected))
        .contentShape(Rectangle())
        .onTapGesture { browser.select(tab) }
        .pressGive(Motion.Give.row, enabled: !dragging && !lifted)
        .onHover { hovering = $0 }
        .contextMenu { TabMenu(tab: tab) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tab.displayTitle)
        .accessibilityValue(tab.spokenState)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { browser.select(tab) }
        .accessibilityActions { if !hovered { tabControls } }
        .testLabel(lifted ? "lifted" : "tab:" + tab.displayTitle)
    }

    @ViewBuilder private var tabControls: some View {
        if tab.url != nil {
            RowButton(symbol: tab.isPinned ? "pin.slash" : "pin", help: tab.isPinned ? "Unpin" : "Pin") {
                browser.togglePin(tab)
            }
            .testLabel("pin:" + tab.displayTitle)
        }
        if tab.canClose {
            RowButton(symbol: tab.isPinned ? "minus" : "xmark", help: tab.isPinned ? "Unload" : "Close Tab") {
                browser.askToClose(tab)
            }
        }
    }
}

/// Only a pin away from home needs a button and hover tracking. Keep the
/// favicon's layout slot fixed, including in a compact split segment.
private struct SidebarTabIcon: View {
    let tab: BrowserTab
    let lifted: Bool

    var body: some View {
        if !lifted, tab.hasLeftPinnedHome {
            ReturnToPinButton(tab: tab)
                .frame(width: 16, height: 16)
        } else {
            RingedFavicon(tab: tab, plated: !lifted)
        }
    }
}

/// A sleeping tab's icon, made smaller, has a ring of dots around it.
private struct RingedFavicon: View {
    let tab: BrowserTab
    let plated: Bool

    var body: some View {
        Favicon(tab: tab, plated: plated)
            .scaleEffect(tab.isAwake ? 1 : 0.7)
            .overlay {
                if !tab.isAwake {
                    // Dashes of no length with round ends are dots: 18 of them.
                    let size: CGFloat = 18
                    Circle()
                        .stroke(.secondary, style: StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [0, .pi * size / 18]))
                        .frame(width: size, height: size)
                }
            }
    }
}

private struct ReturnToPinButton: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    @State private var hovering = false

    var body: some View {
        Button { browser.returnHome(tab) } label: {
            ZStack {
                if hovering {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                } else {
                    RingedFavicon(tab: tab, plated: true)
                        .overlay(alignment: .bottomTrailing) {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                                .background(Circle().fill(.background).padding(-1.25))
                                .offset(x: 2, y: 2)
                        }
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
            .animation(Motion.quick, value: hovering)
        }
        .buttonStyle(PressableIconStyle(scale: Motion.Give.icon))
        .onHover { hovering = $0 }
        .help("Back to Pinned Page")
        .accessibilityLabel("Back to Pinned Page")
        .testLabel("return-pin:" + tab.displayTitle)
    }
}

struct TabMenu: View {
    static let sleepHelp = "Frees memory and keeps your place"
    static let unloadHelp = "Frees memory and goes back to the pinned page"
    /// A split's pages each go back to their own.
    static let unloadSplitHelp = "Frees memory and goes back to the pinned pages"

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
        MoveToSpaceMenu(item: .tab(tab.id), excluding: tab.spaceID)
        Button("Copy Link") {
            guard let url = tab.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
        Button("Duplicate") { browser.duplicate(tab) }
            .disabled(tab.url == nil && tab.pinnedURL == nil)
        if tab.isAwake || tab.isMuted {
            Button(tab.isMuted ? "Unmute Tab" : "Mute Tab") { browser.toggleMute(tab) }
        }
        if let split = browser.split(of: tab) {
            // Of two, one out ends the split.
            if split.tabIDs.count > 2 { Button("Separate Tab") { browser.separatePane(tab) } }
            Button("Separate Tabs") { browser.separateSplit(split.id) }
        } else {
            Button("Open in Split View") { browser.openInSplit(tab) }
                .disabled(browser.selectedTab == nil || browser.selectedTab === tab)
        }
        Divider()
        if tab.isAwake, !browser.shownTabs(in: browser.currentSpace).contains(tab.id) {
            Button("Put to Sleep") { browser.sleepGracefully(tab, byHand: true) }
                .help(Self.sleepHelp)
        }
        if tab.canClose {
            Button(tab.isPinned ? "Unload" : "Close Tab") { browser.askToClose(tab) }
                .help(tab.isPinned ? Self.unloadHelp : "")
        }
        if !tab.isPinned, tab.spaceID == browser.currentSpaceID {
            Button("Close Other Tabs") { browser.closeOtherTabs(than: tab) }
                .disabled(browser.otherTabs(than: tab).isEmpty)
        }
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
    var onScreen = false
    var selectedTabID: UUID? = nil
    var dragging = false
    var lifted = false
    @State private var hovering = false
    @State private var hoveredSegmentID: UUID?

    /// The segments start after this (2pt + 6pt segment padding = 8pt, aligned with TabRow).
    static let leadingPadding: CGFloat = 2
    static let trailingPadding: CGFloat = 4
    /// Width of a collapsed favicon-only segment in a 3-pane row.
    static let compactSegmentWidth: CGFloat = 28

    var body: some View {
        let space = browser.currentSpace
        let hovered = hovering && !dragging && !lifted
        let activeHoverID = hovered ? hoveredSegmentID : nil
        let allPinned = browser.isAllPinned(split, in: space)
        let unloads = allPinned && tabs.contains(where: \.canClose)
        let compact = tabs.count >= 3
        // In a 3-pane row, keep unfocused/unhovered segments compact (favicon only)
        // so the focused or hovered segment always gets a readable title.
        let expandedID: UUID? = compact ? (activeHoverID ?? (onScreen ? selectedTabID : nil) ?? tabs.first?.id) : nil
        HStack(spacing: 0) {
            ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                if index > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.12))
                        .frame(width: 1, height: 14)
                }
                let showTitle = !compact || tab.id == expandedID
                let segHovered = activeHoverID == tab.id
                SplitSegment(tab: tab, split: split, focused: onScreen && selectedTabID == tab.id,
                             showTitle: showTitle, closable: segHovered && !allPinned && tab.canClose, lifted: lifted,
                             onHoverChanged: { inside in
                                 if inside { hoveredSegmentID = tab.id }
                                 else if hoveredSegmentID == tab.id { hoveredSegmentID = nil }
                             })
            }
            if hovered, unloads {
                RowButton(symbol: "minus", help: "Unload Split View") {
                    browser.askToUnload(split, in: space)
                }
            }
        }
        .padding(.leading, Self.leadingPadding + CGFloat(depth) * SidebarLayout.indent)
        .padding(.trailing, Self.trailingPadding)
        .frame(height: rowHeight)
        .background(RowBackground(selected: lifted && onScreen, hovering: hovered && !onScreen))
        .contentShape(Rectangle())
        .pressGive(Motion.Give.row, enabled: !dragging && !lifted)
        .onHover { inside in
            hovering = inside
            if !inside { hoveredSegmentID = nil }
        }
        .animation(Motion.snap, value: expandedID)
        // Between segments: about the pane you're in, else the first.
        .contextMenu {
            if let tab = tabs.first(where: { $0.id == space.selectedTabID }) ?? tabs.first {
                SplitRowMenu(split: split, tab: tab)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Split View: " + tabs.map(\.displayTitle).joined(separator: ", "))
        .accessibilityActions {
            if unloads { Button("Unload Split View") { browser.askToUnload(split, in: space) } }
        }
        .testLabel(lifted ? "lifted" : "split:" + tabs.map(\.displayTitle).joined(separator: "|"))
    }

    /// Which segment an x (from the row's leading edge, depth included) is
    /// in, for clicks that don't come through SwiftUI (the middle button).
    static func segment(at x: CGFloat, width: CGFloat, depth: Int, count: Int, expandedIndex: Int = 0) -> Int {
        guard count > 1 else { return 0 }
        let start = leadingPadding + CGFloat(depth) * SidebarLayout.indent
        let usable = max(1, width - start - trailingPadding)
        if count < 3 {
            return min(max(Int(((x - start) / usable) * CGFloat(count)), 0), count - 1)
        }
        let collapsed = compactSegmentWidth
        let expanded = max(collapsed, usable - collapsed * CGFloat(count - 1) - CGFloat(count - 1))
        var cursor = start
        for index in 0..<count {
            let segWidth = index == expandedIndex ? expanded : collapsed
            if x < cursor + segWidth + 0.5 || index == count - 1 { return index }
            cursor += segWidth + 1
        }
        return count - 1
    }
}

/// One pane's part of a split row.
private struct SplitSegment: View {
    @Environment(Browser.self) private var browser
    @Environment(\.colorScheme) private var scheme
    let tab: BrowserTab
    let split: SplitRecord
    let focused: Bool
    /// False in a 3-pane row for unfocused, unhovered segments (favicon only).
    let showTitle: Bool
    /// Hovering this segment in a Today or mixed split: show its close button.
    let closable: Bool
    let lifted: Bool
    let onHoverChanged: (Bool) -> Void
    @State private var hovering = false

    var body: some View {
        let dark = scheme == .dark
        HStack(spacing: 6) {
            SidebarTabIcon(tab: tab, lifted: lifted)
                .overlay(alignment: .topTrailing) {
                    if let agentSession = browser.controllingAgentSession(for: tab) {
                        Circle()
                            .fill(agentSession.paused ? Color.orange : Color.purple)
                            .frame(width: 6, height: 6)
                            .offset(x: 2, y: -2)
                    } else if tab.usingCamera || tab.usingMicrophone {
                        Circle().fill(.red).frame(width: 5, height: 5).offset(x: 2, y: -2)
                    } else if !showTitle, tab.isPlayingAudio || tab.isMuted {
                        Image(systemName: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(tab.isMuted ? AnyShapeStyle(.secondary) : AnyShapeStyle(browser.currentSpace.tint.color))
                            .offset(x: 3, y: -3)
                    }
                }
            if showTitle {
                SweepingTitle(text: tab.displayTitle, hovering: hovering && !lifted)
                    .layoutPriority(-1)
            }
            if showTitle, tab.isPlayingAudio || tab.isMuted {
                Button { browser.toggleMute(tab) } label: {
                    Image(systemName: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(tab.isMuted ? AnyShapeStyle(.secondary) : AnyShapeStyle(browser.currentSpace.tint.color))
                .help(tab.isMuted ? "Unmute Tab" : "Mute Tab")
            }
            if closable, showTitle {
                Button { browser.askToClose(tab) } label: {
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
        .padding(.leading, showTitle ? 6 : 0)
        .padding(.trailing, showTitle ? (closable ? 2 : 6) : 0)
        .frame(width: showTitle ? nil : SplitRow.compactSegmentWidth, alignment: .center)
        .frame(maxWidth: showTitle ? .infinity : nil, maxHeight: .infinity)
        .layoutPriority(showTitle ? 1 : 0)
        .background {
            if focused {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(dark ? 0.14 : 0.55))
                    .shadow(color: .black.opacity(dark ? 0 : 0.06), radius: 1, y: 0.5)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { browser.select(tab) }
        .onHover { inside in
            hovering = inside
            onHoverChanged(inside)
        }
        .contextMenu { SplitRowMenu(split: split, tab: tab) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tab.displayTitle)
        .accessibilityValue(tab.spokenState)
        .accessibilityAddTraits(focused ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { browser.select(tab) }
        // Its own buttons, which only show under the pointer.
        .accessibilityActions {
            if tab.isMuted || tab.isPlayingAudio {
                Button(tab.isMuted ? "Unmute Tab" : "Mute Tab") { browser.toggleMute(tab) }
            }
            if tab.canClose, !browser.isAllPinned(split, in: browser.currentSpace) {
                Button(tab.isPinned ? "Unload" : "Close Tab") { browser.askToClose(tab) }
            }
        }
        // Its title slides along to show itself (see SweepingTitle); a
        // segment showing only its icon says it here.
        .help(showTitle ? "" : tab.displayTitle)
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
        let closing = members.filter(\.canClose)
        let title = tab.displayTitle
        let index = split.tabIDs.firstIndex(of: tab.id)
        let movable = members.filter { !space.favorites.contains($0.id) }
        let canPinIntoFolder = !movable.isEmpty && movable.allSatisfy { $0.pinnedURL != nil || $0.url != nil }

        if tab.hasLeftPinnedHome {
            Button("Back to Pinned Page") { browser.returnHome(tab) }
        }
        // Of two, one out ends the split: that's Separate Tabs, below.
        if members.count > 2 { Button("Separate “\(title)”") { browser.separatePane(tab) } }
        if tab.isAwake || tab.isMuted {
            Button(tab.isMuted ? "Unmute “\(title)”" : "Mute “\(title)”") { browser.toggleMute(tab) }
        }
        MoveToSpaceMenu(title: "Move “\(title)” to Space", item: .tab(tab.id), excluding: space.id)
        if !allPinned, tab.canClose {
            Button(tab.isPinned ? "Unload “\(title)”" : "Close “\(title)”") {
                browser.askToClose(tab)
            }
            .help(tab.isPinned ? TabMenu.unloadHelp : "")
        }
        Divider()
        if members.count == 2 {
            Button("Swap Panes") { browser.swapPanes(in: split.id) }
        } else if let index {
            Button("Move Left") { browser.movePane(tab, to: index - 1) }
                .disabled(index == 0)
            Button("Move Right") { browser.movePane(tab, to: index + 1) }
                .disabled(index >= members.count - 1)
        }
        Button("Separate Tabs") { browser.separateSplit(split.id) }
        Button(allPinned ? "Unpin Split View" : "Pin Split View") { browser.togglePinSplit(split.id) }
            .keyboardShortcut("d")
        Menu("Move to Folder") {
            ForEach(space.pinned.folders) { entry in
                Button(String(repeating: "    ", count: entry.depth) + entry.folder.name) {
                    withAnimation(.snappy(duration: 0.25)) { browser.moveSplit(split.id, to: .into(entry.folder.id)) }
                }
            }
            if !space.pinned.folders.isEmpty { Divider() }
            Button("New Folder…") {
                withAnimation(.snappy(duration: 0.25)) { browser.newFolder(containingSplit: split.id) }
            }
        }
        .disabled(!canPinIntoFolder)
        MoveToSpaceMenu(title: "Move Split View to Space", item: .split(split.id), excluding: space.id)
        Button("Copy Links") {
            let links = members.compactMap { $0.url?.absoluteString }
            guard !links.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
        }
        .disabled(members.allSatisfy { $0.url == nil })
        if allPinned ? !closing.isEmpty : closing.count > 1 || !tab.isPinned { Divider() }
        if allPinned {
            if !closing.isEmpty {
                Button("Unload Split View") {
                    browser.askToUnload(split, in: space)
                }
                .help(TabMenu.unloadSplitHelp)
            }
        } else if closing.count > 1 {
            Button(closing.contains(where: \.isPinned) ? "Close & Unload" : "Close Tabs") {
                browser.askToClose(closing)
            }
        }
        if !tab.isPinned {
            Button("Close Other Tabs") { browser.closeOtherTabs(than: tab) }
                .disabled(browser.otherTabs(than: tab).isEmpty)
        }
    }
}

struct FolderRow: View {
    @Environment(Browser.self) private var browser
    let folder: Folder
    let depth: Int
    /// A dragged row is over it, and would go inside.
    let targeted: Bool
    /// The current tab when this folder hides its row.
    var activeTab: BrowserTab? = nil
    var dragging = false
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
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(targeted ? Color.accentColor : browser.currentSpace.tint.color)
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
                    .font(.system(size: 13, weight: activeTab == nil ? .medium : .semibold))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if !renaming {
                if let activeTab {
                    Favicon(tab: activeTab, plated: true)
                        .help(activeTab.displayTitle)
                        .testLabel("active-folder:" + folder.name)
                }
                Text(folder.children.isEmpty ? "Empty" : String(folder.children.count))
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .help("Items in this folder")
            }
        }
        .padding(.leading, 4 + CGFloat(depth) * SidebarLayout.indent)
        .padding(.trailing, 6)
        .frame(height: rowHeight)
        .background(RowBackground(selected: false, hovering: hovering && !dragging && activeTab == nil, targeted: targeted))
        .contentShape(Rectangle())
        .onTapGesture {
            guard !renaming else { return }
            browser.toggleFolder(folder.id)
        }
        .pressGive(Motion.Give.row, enabled: !dragging && !lifted && !renaming)
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Rename") { browser.renamingFolderID = folder.id }
            Button("New Folder Inside") { browser.newFolder(parent: folder.id) }
            MoveToSpaceMenu(title: "Move Folder to Space", item: .folder(folder.id), excluding: browser.currentSpaceID)
            Divider()
            Button("Delete Folder", role: .destructive) { browser.deleteFolder(folder.id) }
        }
        .accessibilityElement(children: renaming ? .contain : .combine)
        .accessibilityAddTraits(renaming ? [] : activeTab == nil ? .isButton : [.isButton, .isSelected])
        .accessibilityValue((folder.isOpen ? "Open" : "Closed") + (activeTab.map { ", contains current tab, \($0.displayTitle)" } ?? ""))
        .accessibilityAction { if !renaming { browser.toggleFolder(folder.id) } }
        .testLabel(lifted ? "lifted" : "folder:" + folder.name)
    }

    /// Saves the name being typed, once: Return and losing focus both get here.
    private func commit() {
        guard browser.renamingFolderID == folder.id else { return }
        browser.renameFolder(folder.id, to: draft)
    }
}

struct Favicon: View {
    @Environment(\.colorScheme) private var scheme
    let tab: BrowserTab
    var plated = false

    var body: some View {
        let plate: IconContrast.Kind? = plated ? tab.favicon.flatMap { IconContrast.plate(for: $0, dark: scheme == .dark) } : nil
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
        .background {
            if let plate {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(plate == .light ? Color.white.opacity(0.92) : Color(white: 0.16).opacity(0.9))
                    .padding(-2)
                    .allowsHitTesting(false)
            }
        }
        .opacity(tab.isAwake ? 1 : 0.7)
    }
}

/// Submenu listing every other space, with a colored dot beside each name.
struct MoveToSpaceMenu: View {
    @Environment(Browser.self) private var browser
    var title = "Move to Space"
    let item: SpaceMoveItem
    let excluding: UUID

    var body: some View {
        if !browser.isPrivate {
            let targets = browser.spaces.filter { $0.id != excluding }
            Menu(title) {
                ForEach(targets) { space in
                    Button { browser.moveToSpace(item, to: space) } label: {
                        Label { Text(space.name) } icon: { Image(nsImage: space.tint.menuDotImage) }
                    }
                }
            }
            .disabled(targets.isEmpty)
        }
    }
}

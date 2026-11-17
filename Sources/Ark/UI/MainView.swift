import SwiftUI

struct MainView: View {
    @Environment(Browser.self) private var browser

    var body: some View {
        @Bindable var browser = browser
        HStack(spacing: 0) {
            if browser.sidebarVisible {
                Sidebar()
                    .frame(width: 256)
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            ContentPane()
                .padding(.vertical, 8)
                .padding(.trailing, 8)
                .padding(.leading, browser.sidebarVisible ? 0 : 8)
        }
        .background(SpaceBackdrop(tint: browser.currentSpace.tint))
        .ignoresSafeArea()
        .overlay {
            if let mode = browser.commandBar {
                CommandBar(mode: mode).id(mode)
            }
        }
        .sheet(isPresented: $browser.creatingSpace) { SpaceEditor(space: nil) }
        .sheet(item: editingSpace) { SpaceEditor(space: $0) }
    }

    private var editingSpace: Binding<Space?> {
        Binding(get: { browser.editingSpaceID.flatMap(browser.space) },
                set: { browser.editingSpaceID = $0?.id })
    }
}

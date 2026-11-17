import SwiftUI

@main
struct ArkApp: App {
    @State private var browser = Browser.load()

    init() {
        #if DEBUG
        DebugSnapshot.scheduleIfAsked()
        #endif
    }

    var body: some Scene {
        Window("Ark", id: "main") {
            MainView()
                .environment(browser)
                .frame(minWidth: 760, minHeight: 480)
                .onOpenURL { browser.openExternal($0) }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands { ArkCommands(browser: browser) }

        Settings {
            SettingsView()
                .environment(browser)
        }
    }
}

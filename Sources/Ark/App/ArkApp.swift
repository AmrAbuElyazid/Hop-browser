import SwiftUI

@main
struct ArkApp: App {
    @State private var browser = Browser.load()

    init() {
        #if DEBUG
        DebugSnapshot.scheduleIfAsked()
        DebugDriver.runIfAsked()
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
        .commands { ArkCommands(main: browser) }

        WindowGroup("Private", id: "private") {
            PrivateWindow(main: browser)
                .frame(minWidth: 760, minHeight: 480)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)

        Settings {
            SettingsView()
                .environment(browser)
        }
    }
}

/// A private window: its own browser, made once when the window opens and
/// emptied when it closes.
struct PrivateWindow: View {
    let main: Browser
    @State private var browser: Browser?

    var body: some View {
        if let browser {
            MainView()
                .environment(browser)
                .onDisappear { browser.closeEverything() }
        } else {
            Color.clear.onAppear { browser = Browser.makePrivate(settings: main.settings) }
        }
    }
}

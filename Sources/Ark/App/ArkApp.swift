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
                .modifier(OpensExternalLinks(browser: browser))
        }
        // Links from other apps come here, never to a private or small window.
        .handlesExternalEvents(matching: ["*"])
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands { ArkCommands(main: browser) }

        WindowGroup("Private", id: "private") {
            PrivateWindow(main: browser)
                .frame(minWidth: 760, minHeight: 480)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)
        .handlesExternalEvents(matching: [])

        WindowGroup("Little Ark", id: "little", for: UUID.self) { $id in
            LittleArkWindow(id: id)
                .environment(browser)
                .frame(minWidth: 420, minHeight: 300)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 860, height: 620)
        .windowResizability(.contentMinSize)
        .handlesExternalEvents(matching: [])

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

/// A link from another app: in a Little Ark window, or as a new tab.
struct OpensExternalLinks: ViewModifier {
    let browser: Browser
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onOpenURL { url in
            guard browser.settings.littleArk, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return browser.openExternal(url)
            }
            openWindow(id: "little", value: browser.openLittle(url))
        }
    }
}

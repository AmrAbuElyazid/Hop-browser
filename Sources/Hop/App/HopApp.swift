import SwiftUI

@main
struct HopApp: App {
    static let mainWindowSize = CGSize(width: 1280, height: 820)
    @State private var browser = Browser.load()

    init() {
        // Disable macOS AppKit AutoFill heuristics that walk accessibility/view
        // hierarchies on every focus change and keystroke in non-Safari browsers.
        UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])
        // Hop's windows are never macOS's own tabs (System Settings' "Prefer
        // tabs"): its tabs are in the sidebar.
        NSWindow.allowsAutomaticWindowTabbing = false
        #if DEBUG
        TestScreen.keepWindowsHere()
        DebugSnapshot.scheduleIfAsked()
        DebugDriver.runIfAsked()
        #endif
        // Starts checking for updates, in builds that update themselves.
        _ = Updates.shared
    }

    var body: some Scene {
        Window("Hop", id: "main") {
            MainView()
                .environment(browser)
                .frame(minWidth: 760, minHeight: 480)
                .modifier(OpensExternalLinks(browser: browser))
        }
        // Links from other apps come here, never to a private or small window.
        .handlesExternalEvents(matching: ["*"])
        .windowStyle(.hiddenTitleBar)
        .defaultSize(Self.mainWindowSize)
        .commands { HopCommands(main: browser) }

        // More main windows (⌘N), over the first one's library (see Library).
        // Saved at quit and opened again by the first window, not by SwiftUI.
        WindowGroup("Hop", id: "window", for: UUID.self) { $id in
            ExtraWindow(main: browser, id: id)
                .frame(minWidth: 760, minHeight: 480)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(Self.mainWindowSize)
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)

        // Opened empty, or for a link (its id in Browser.privateLinks). Not
        // brought back after Hop restarts: there'd be nothing in it.
        WindowGroup("Private", id: "private", for: UUID.self) { $link in
            PrivateWindow(main: browser, link: link)
                .frame(minWidth: 760, minHeight: 480)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 780)
        .handlesExternalEvents(matching: [])
        .restorationBehavior(.disabled)

        WindowGroup("Little Hop", id: "little", for: UUID.self) { $id in
            LittleHopWindow(id: id)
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
    /// The link it was opened for, if any.
    let link: UUID?
    @State private var browser: Browser?

    var body: some View {
        if let browser {
            MainView()
                .environment(browser)
                .onDisappear { browser.closeEverything() }
        } else {
            Color.clear.onAppear {
                let browser = Browser.makePrivate(settings: main.settings)
                if let url = link.flatMap({ Browser.privateLinks.removeValue(forKey: $0) }) { browser.newTab(url) }
                self.browser = browser
            }
        }
    }
}

/// Another main window: a browser of its own over the first window's
/// library, made as the window opens. Closing it archives its unpinned tabs.
struct ExtraWindow: View {
    let main: Browser
    let id: UUID?
    @State private var browser: Browser?

    var body: some View {
        if let browser {
            MainView()
                .environment(browser)
                .onDisappear { browser.closeWindow() }
        } else {
            Color.clear.onAppear { browser = Browser.makeWindow(id: id ?? UUID(), library: main.library) }
        }
    }
}

/// A link from another app: in a Little Hop window, or as a new tab.
struct OpensExternalLinks: ViewModifier {
    let browser: Browser
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onOpenURL { url in
            guard browser.settings.littleHop, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                return browser.openExternal(url)
            }
            openWindow(id: "little", value: browser.openLittle(url))
        }
    }
}

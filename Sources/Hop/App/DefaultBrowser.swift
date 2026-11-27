import AppKit
import UniformTypeIdentifiers

/// Whether Hop opens the links other apps open, and making it so.
@Observable
final class DefaultBrowser {
    static let shared = DefaultBrowser()

    /// Whether links from other apps open in this Hop.
    private(set) var isDefault = false
    /// The app that opens them now ("Safari"), if it isn't Hop.
    private(set) var current: String?

    private init() {
        refresh()
        // Changed in System Settings, or in macOS's own question, while away.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DefaultBrowser.shared.refresh() }
        }
    }

    func refresh() {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!) else {
            isDefault = false
            current = nil
            return
        }
        let mine = Bundle(url: app)?.bundleIdentifier == Bundle.main.bundleIdentifier
        if isDefault != mine { isDefault = mine }
        let name = mine ? nil : FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
        if current != name { current = name }
    }

    /// Asks macOS to make Hop the default browser. macOS checks with the
    /// person first ("Use Hop or keep Safari?"), then hands Hop web links
    /// and web pages.
    func makeDefault() {
        let app = Bundle.main.bundleURL
        NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: "http") { error in
            Task { @MainActor in
                DefaultBrowser.shared.refresh()
                guard error == nil, DefaultBrowser.shared.isDefault else { return }
                // Web pages saved on the Mac too, as other browsers take them.
                for type in [UTType.html, UTType(filenameExtension: "xhtml")].compactMap({ $0 }) {
                    try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type)
                }
            }
        }
    }
}

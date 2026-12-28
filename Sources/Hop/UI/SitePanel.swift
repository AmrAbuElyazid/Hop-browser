import SwiftUI

/// What Hop does on the site in front: the blocker, zoom, what it may use or
/// do without asking, and its stored data. Opened from the lock in the address pill.
struct SitePanel: View {
    @Environment(Browser.self) private var browser
    let url: URL
    @State private var confirmingClear = false
    @State private var cleared = false

    var body: some View {
        let key = Browser.siteKey(url) ?? ""
        let prefs = browser.prefs(for: url)
        let secure = browser.isSecure(url)
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Label(key, systemImage: secure ? "lock.fill" : "globe")
                    .font(.headline)
                Text(secure ? "The connection is encrypted."
                     : url.scheme == "https" ? "Opened anyway: Hop can’t check who’s answering."
                     : "The connection isn’t encrypted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            Toggle("Block ads and trackers", isOn: Binding(
                get: { browser.blocksAds(on: url) },
                set: { browser.setBlocker($0, for: key) }))
                .disabled(browser.isPrivate || !browser.settings.blockAds)
            if browser.isPrivate {
                Text("Always on in private windows.").font(.caption).foregroundStyle(.secondary)
            } else if !browser.settings.blockAds {
                Text("Off for every site in Settings.").font(.caption).foregroundStyle(.secondary)
            } else if let trouble = Blocker.shared.trouble {
                Text("Not blocking: \(trouble)").font(.caption).foregroundStyle(.red)
            }
            // A PDF zooms itself, not as its site does.
            if browser.pageTab?.pdfName == nil {
                let document = documentZoomPercent
                let percent = document ?? Int(((prefs.zoom ?? browser.settings.defaultZoom) * 100).rounded())
                HStack {
                    Text("Zoom")
                    Spacer()
                    Button { browser.zoom(by: -0.1) } label: { Image(systemName: "minus") }
                    Text("\(percent)%")
                        .monospacedDigit()
                        .frame(width: 44)
                    Button { browser.zoom(by: 0.1) } label: { Image(systemName: "plus") }
                    Button("Reset") { browser.zoom(to: nil) }
                        .disabled(document.map { $0 == 100 } ?? (prefs.zoom == nil))
                }
                .buttonStyle(.borderless)
            }
            permission("Camera", value: prefs.camera) { value in browser.setCapture(camera: value, for: key) }
            permission("Microphone", value: prefs.microphone) { value in browser.setCapture(microphone: value, for: key) }
            permission("Location", value: prefs.location) { value in browser.setLocation(value, for: key) }
            permission("Automatic downloads", value: prefs.downloads) { value in browser.setDownloads(value, for: key) }
                .help("Files a page starts saving by itself, without a click")
            Divider()
            Button(cleared ? "Cookies and Site Data Cleared" : "Clear Cookies and Site Data…") { confirmingClear = true }
                .disabled(cleared)
        }
        .padding(16)
        .frame(width: 290)
        .confirmationDialog("Clear cookies and data for “\(key)”?", isPresented: $confirmingClear) {
            Button("Clear", role: .destructive) {
                Task {
                    await browser.clearData(for: key)
                    cleared = true
                }
            }
        } message: {
            Text("You’ll be signed out of it in this space’s profile, and its page reloads.")
        }
    }

    /// Reader, Page Source and JSON trees zoom independently of the site.
    private var documentZoomPercent: Int? {
        guard let tab = browser.pageTab else { return nil }
        if let view = browser.frontWebView, view !== tab.webView {
            return tab.zoomPercent ?? Int((view.pageZoom * 100).rounded())
        }
        if let json = tab.jsonViewer, json.mode == .tree, json.document != nil {
            return Int((json.fontSize / JSONViewerModel.defaultFontSize * 100).rounded())
        }
        return nil
    }

    private func permission(_ title: String, value: Bool?, set: @escaping (Bool?) -> Void) -> some View {
        Picker(title, selection: Binding(get: { value.map { $0 ? 1 : 2 } ?? 0 },
                                         set: { set($0 == 0 ? nil : $0 == 1) })) {
            Text("Ask").tag(0)
            Text("Allow").tag(1)
            Text("Block").tag(2)
        }
    }
}

import AppKit
import WebKit

/// Site icons, by host: in memory, on disk in Caches, refreshed weekly.
enum Favicons {
    private static var memory: [String: NSImage] = [:]
    nonisolated private static let maxBytes = 512 * 1024

    nonisolated private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    private static let folder: URL = {
        let folder = Store.caches.appendingPathComponent("favicons", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    /// Run in Ark's own script world, never the page's.
    private static let finder = """
        const links = [...document.querySelectorAll('link[rel~="icon"], link[rel="apple-touch-icon"], link[rel="shortcut icon"]')];
        const best = links.find(l => /apple-touch-icon/.test(l.rel)) || links.find(l => /svg/.test(l.type || '')) || links[0];
        return best ? best.href : new URL('/favicon.ico', location.href).href;
        """

    static func cached(host: String) -> NSImage? {
        if let image = memory[host] { return image }
        guard let data = try? Data(contentsOf: file(for: host)), !data.isEmpty, let image = NSImage(data: data) else { return nil }
        memory[host] = image
        return image
    }

    static func refresh(for tab: BrowserTab, webView: WKWebView) {
        guard let host = webView.url?.host() else { return }
        if let image = cached(host: host) {
            tab.favicon = image
            if isFresh(host) { return }
        }
        // Holds the page only while asking it; a closed tab or deleted profile
        // isn't kept alive by an icon on its way.
        Task { [weak webView, weak tab] in
            guard let found = try? await webView?.callAsyncJavaScript(finder, contentWorld: .defaultClient),
                  let href = found as? String, let url = URL(string: href), url.scheme == "https",
                  let data = await fetch(url), let image = NSImage(data: data), image.isValid
            else { return }
            memory[host] = image
            Store.write(data, to: file(for: host))
            if let tab, tab.url?.host() == host { tab.favicon = image }
        }
    }

    /// An icon for a site no page has shown yet (a pin brought over from
    /// another browser): its usual places, tried in turn. A miss is noted
    /// (an empty file), so the site isn't asked again for a week.
    static func prefetch(host: String) async -> NSImage? {
        if let image = cached(host: host) { return image }
        guard !isFresh(host) else { return nil }   // tried lately, nothing there
        for path in ["/apple-touch-icon.png", "/favicon.ico"] {
            guard let url = URL(string: "https://\(host)\(path)"), let data = await fetch(url),
                  let image = NSImage(data: data), image.isValid, image.size.width >= 16 else { continue }
            memory[host] = image
            Store.write(data, to: file(for: host))
            return image
        }
        Store.write(Data(), to: file(for: host))
        return nil
    }

    /// Streams, and gives up as soon as the icon is bigger than an icon should be.
    nonisolated private static func fetch(_ url: URL) async -> Data? {
        guard let (bytes, response) = try? await session.bytes(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= Int64(maxBytes)
        else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes { return nil }
            }
        } catch {
            return nil
        }
        return data
    }

    private static func isFresh(_ host: String) -> Bool {
        guard let date = (try? file(for: host).resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return false }
        return Date.now.timeIntervalSince(date) < 7 * 24 * 3600
    }

    private static func file(for host: String) -> URL {
        let safe = String(host.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        return folder.appendingPathComponent(safe)
    }
}

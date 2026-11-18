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

    /// An icon from another browser's cache, kept unless Ark already has
    /// one of its own for the site.
    static func adopt(_ data: Data, host: String) {
        let host = host.lowercased()
        guard cached(host: host) == nil, let image = NSImage(data: data), image.isValid else { return }
        memory[host] = image
        Store.write(data, to: file(for: host))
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
                  let (data, _) = await fetch(url, limit: maxBytes), let image = NSImage(data: data), image.isValid
            else { return }
            memory[host] = image
            Store.write(data, to: file(for: host))
            if let tab, tab.url?.host() == host { tab.favicon = image }
        }
    }

    /// An icon for a site no page has shown yet (a pin brought over from
    /// another browser): its usual places and what its home page names,
    /// tried in turn. A miss is noted, so the site isn't asked again for a week.
    static func prefetch(host: String) async -> NSImage? {
        if let image = cached(host: host) { return image }
        guard !isFresh(host) else { return nil }   // tried lately, nothing there
        var candidates = ["/apple-touch-icon.png", "/favicon.ico"].compactMap { URL(string: "https://\(host)\($0)") }
        // Then whatever the site's home page names (notion.so's and gmail.com's are elsewhere).
        if let home = URL(string: "https://\(host)/"), let (page, at) = await fetch(home, limit: 384 * 1024),
           let html = String(data: page, encoding: .utf8) ?? String(data: page, encoding: .isoLatin1) {
            candidates = iconLinks(in: html, base: at) + candidates
            // Sent elsewhere (gmail.com to Google's sign-in): that site's own icon, last.
            if let other = at.host(), other != host, let url = URL(string: "https://\(other)/favicon.ico") { candidates.append(url) }
        }
        for url in candidates where url.scheme == "https" {
            guard let (data, _) = await fetch(url, limit: maxBytes),
                  let image = NSImage(data: data), image.isValid, image.size.width >= 16 else { continue }
            memory[host] = image
            Store.write(data, to: file(for: host))
            return image
        }
        Store.write(miss, to: file(for: host))
        return nil
    }

    /// Marks a site with no icon to be found, for a week.
    nonisolated private static let miss = Data("none".utf8)

    /// The icons a page's <link> tags name, best first: Apple's touch icon,
    /// then the largest by its stated size.
    nonisolated static func iconLinks(in html: String, base: URL) -> [URL] {
        guard let tag = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: .caseInsensitive) else { return [] }
        func attribute(_ name: String, in text: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: "\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: .caseInsensitive),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            for group in 1...3 { if let range = Range(match.range(at: group), in: text) { return String(text[range]) } }
            return nil
        }
        var found: [(url: URL, rank: Int)] = []
        for match in tag.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            let text = String(html[range])
            guard let rel = attribute("rel", in: text)?.lowercased(), rel.contains("icon"), !rel.contains("mask"),
                  let href = attribute("href", in: text)?.replacingOccurrences(of: "&amp;", with: "&"),
                  let url = URL(string: href, relativeTo: base)?.absoluteURL else { continue }
            let size = attribute("sizes", in: text).flatMap { Int($0.lowercased().split(separator: "x").first ?? "") } ?? 16
            found.append((url, rel.contains("apple-touch-icon") ? 1000 : min(size, 512)))
        }
        return found.sorted { $0.rank > $1.rank }.map(\.url)
    }

    /// Streams, and gives up as soon as it's bigger than `limit`. Also
    /// says where it ended up, after redirects.
    nonisolated private static func fetch(_ url: URL, limit: Int) async -> (Data, URL)? {
        guard let (bytes, response) = try? await session.bytes(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit { return limit == maxBytes ? nil : (data, response.url ?? url) }
            }
        } catch {
            return nil
        }
        return (data, response.url ?? url)
    }

    private static func isFresh(_ host: String) -> Bool {
        guard let values = try? file(for: host).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = values.contentModificationDate,
              // An empty file is a miss from before Ark read home pages: worth another look.
              values.fileSize ?? 0 > 0
        else { return false }
        return Date.now.timeIntervalSince(date) < 7 * 24 * 3600
    }

    private static func file(for host: String) -> URL {
        let safe = String(host.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        return folder.appendingPathComponent(safe)
    }
}

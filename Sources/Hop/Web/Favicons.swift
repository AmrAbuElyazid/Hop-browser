import AppKit
import WebKit

/// Site icons, by host: in memory, on disk in Caches, refreshed weekly.
enum Favicons {
    private static let memory: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 300
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    nonisolated private static let maxBytes = 512 * 1024

    /// Icons a site said it doesn't have, and when: by address, as its pages
    /// can name different ones. (NSCache is safe from any thread.)
    nonisolated(unsafe) private static let misses: NSCache<NSURL, NSDate> = {
        let cache = NSCache<NSURL, NSDate>()
        cache.countLimit = 1000
        return cache
    }()

    nonisolated private static func noteMiss(_ url: URL) {
        misses.setObject(Date.now as NSDate, forKey: url as NSURL)
    }

    /// Whether a site said so in the last day.
    nonisolated static func isMissing(_ url: URL) -> Bool {
        guard let noted = misses.object(forKey: url as NSURL) else { return false }
        return Date.now.timeIntervalSince(noted as Date) < 24 * 3600
    }

    /// Precompiled HTML link-tag regexes (avoid recompiling per tag/prefetch).
    nonisolated private static let linkTagRegex = try! NSRegularExpression(pattern: "<link\\b[^>]*>", options: .caseInsensitive)
    nonisolated private static let relAttrRegex = try! NSRegularExpression(pattern: "\\brel\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: .caseInsensitive)
    nonisolated private static let hrefAttrRegex = try! NSRegularExpression(pattern: "\\bhref\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: .caseInsensitive)
    nonisolated private static let sizesAttrRegex = try! NSRegularExpression(pattern: "\\bsizes\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: .caseInsensitive)

    nonisolated private static let sessionConfiguration: URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.timeoutIntervalForRequest = 10
        return configuration
    }()

    /// Single shared session across favicon fetches for TLS & HTTP/2 connection reuse.
    nonisolated private static let session = URLSession(configuration: sessionConfiguration)
    #if DEBUG
    /// Asked instead in tests, so that their icons don't come from the internet.
    nonisolated(unsafe) static var sessionForTests: URLSession?
    #endif

    private static let folder: URL = {
        let folder = Store.caches.appendingPathComponent("favicons", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        recheckOnce(folder)
        return folder
    }()

    /// Icons brought over before Hop 0.2.6 could be another site's (see
    /// ImportIcons.read): every icon kept then is asked for again, once,
    /// the next time its site's page shows. Each still shows meanwhile.
    private static func recheckOnce(_ folder: URL) {
        let marker = folder.appendingPathComponent(".rechecked-1")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where !file.lastPathComponent.hasPrefix(".") { markStale(file) }
        Store.write(Data(), to: marker)
    }

    /// An icon kept, or a miss noted, to be fresh for one more day.
    private static func retryLater(_ host: String) {
        let path = file(for: host).path
        guard FileManager.default.fileExists(atPath: path) else { return }
        try? FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-6 * 24 * 3600)], ofItemAtPath: path)
    }

    /// Kept, but no longer fresh: the site's own page is asked for its icon.
    private static func markStale(_ file: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: 0)], ofItemAtPath: file.path)
    }

    /// Run in Hop's own script world, never the page's. The icons the page
    /// names, best first (Apple's touch icon, a drawing, then the largest),
    /// and the host it's on: the page may have moved on since Hop asked.
    static let finder = """
        const rank = l => /apple-touch-icon/.test(l.rel) ? 1000 : /svg/.test(l.type || '') || /\\.svg(\\?|$)/.test(l.href) ? 600
            : Math.min(512, parseInt(((l.sizes && l.sizes.value) || '').split(/x/i)[0], 10) || 16);
        const links = [...document.querySelectorAll('link[rel~="icon"], link[rel~="apple-touch-icon"], link[rel~="apple-touch-icon-precomposed"]')]
            .filter(l => l.href && !/mask/.test(l.rel)).sort((a, b) => rank(b) - rank(a));
        const hrefs = links.map(l => l.href).slice(0, 3);
        hrefs.push(new URL('/favicon.ico', location.href).href);
        return { host: location.hostname, hrefs: [...new Set(hrefs)] };
        """

    private static func cacheImage(_ image: NSImage, for host: String, bytes: Int = 0) {
        let cost = bytes > 0 ? bytes : Int(image.size.width * image.size.height * 4)
        memory.setObject(image, forKey: host as NSString, cost: max(1, cost))
    }

    static func cached(host: String) -> NSImage? {
        let host = host.lowercased()
        if let image = memory.object(forKey: host as NSString) { return image }
        guard let data = try? Data(contentsOf: file(for: host)), !data.isEmpty, let image = NSImage(data: data) else { return nil }
        cacheImage(image, for: host, bytes: data.count)
        return image
    }

    /// An icon from another browser's cache, kept unless Hop already has
    /// one of its own for the site.
    static func adopt(_ data: Data, host: String) {
        let host = host.lowercased()
        guard cached(host: host) == nil, let image = NSImage(data: data), image.isValid else { return }
        cacheImage(image, for: host, bytes: data.count)
        let target = file(for: host)
        Store.writeAsync(data, to: target) {
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceReferenceDate: 0)], ofItemAtPath: target.path)
        }
    }

    @discardableResult
    static func refresh(for tab: BrowserTab, webView: WKWebView) -> Task<Void, Never>? {
        guard let host = webView.url?.host()?.lowercased() else { return nil }
        if let image = cached(host: host) {
            tab.favicon = image
            if isFresh(host) { return nil }
        }
        // Holds the page only while asking it; a closed tab or deleted profile
        // isn't kept alive by an icon on its way.
        return Task { [weak webView, weak tab] in
            // Only a page still on this host speaks for it.
            guard let found = try? await webView?.callAsyncJavaScript(finder, contentWorld: .defaultClient) as? [String: Any],
                  (found["host"] as? String)?.lowercased() == host.lowercased(),
                  let hrefs = found["hrefs"] as? [String] else { return }
            for href in hrefs {
                guard let url = URL(string: href), url.scheme == "https", !isMissing(url),
                      let (data, _) = await fetch(url, limit: maxBytes) else { continue }
                guard let image = NSImage(data: data), image.isValid else {
                    noteMiss(url)
                    continue
                }
                cacheImage(image, for: host, bytes: data.count)
                Store.writeAsync(data, to: file(for: host))
                if let tab, tab.url?.host()?.lowercased() == host { tab.favicon = image }
                return
            }
            // None to be had (behind a sign-in, say): the icon Hop has stays,
            // and each is asked for again in a day, not on every page.
            retryLater(host)
        }
    }

    /// An icon for a site no page has shown yet (a pin brought over from
    /// another browser): its usual places and what its home page names,
    /// tried in turn. A miss is noted, so the site isn't asked again for a week.
    static func prefetch(host: String) async -> NSImage? {
        let host = host.lowercased()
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
        for url in candidates where url.scheme == "https" && !isMissing(url) {
            guard let (data, _) = await fetch(url, limit: maxBytes),
                  let image = NSImage(data: data), image.isValid, image.size.width >= 16 else { continue }
            cacheImage(image, for: host, bytes: data.count)
            Store.writeAsync(data, to: file(for: host))
            return image
        }
        Store.writeAsync(miss, to: file(for: host))
        return nil
    }

    /// Marks a site with no icon to be found, for a week.
    nonisolated private static let miss = Data("none".utf8)

    /// The icons a page's <link> tags name, best first: Apple's touch icon,
    /// then the largest by its stated size.
    nonisolated static func iconLinks(in html: String, base: URL) -> [URL] {
        func attribute(_ regex: NSRegularExpression, in text: String) -> String? {
            guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            for group in 1...3 { if let range = Range(match.range(at: group), in: text) { return String(text[range]) } }
            return nil
        }
        var found: [(url: URL, rank: Int)] = []
        for match in linkTagRegex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            let text = String(html[range])
            guard let rel = attribute(relAttrRegex, in: text)?.lowercased(), rel.contains("icon"), !rel.contains("mask"),
                  let href = attribute(hrefAttrRegex, in: text)?.replacingOccurrences(of: "&amp;", with: "&"),
                  let url = URL(string: href, relativeTo: base)?.absoluteURL else { continue }
            let size = attribute(sizesAttrRegex, in: text).flatMap { Int($0.lowercased().split(separator: "x").first ?? "") } ?? 16
            found.append((url, rel.contains("apple-touch-icon") ? 1000 : min(size, 512)))
        }
        return found.sorted { $0.rank > $1.rank }.map(\.url)
    }

    /// Streams in network chunks over the shared `URLSession` rather than
    /// byte-by-byte, cancels early as soon as `limit` is exceeded, and honors
    /// Swift `Task` cancellation. Also returns the final URL after redirects.
    nonisolated static func fetch(_ url: URL, limit: Int) async -> (Data, URL)? {
        #if DEBUG
        let session = sessionForTests ?? session
        #endif
        return await ChunkedFetch.run(url: url, limit: limit, dropOnOverflow: limit == maxBytes, session: session)
    }

    nonisolated private final class ChunkedFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let url: URL
        private let limit: Int
        private let dropOnOverflow: Bool
        private var data = Data()
        private var finalURL: URL
        private var overflowed = false
        private var failed = false
        private var refused = false
        private var cancelled = false
        private var continuation: CheckedContinuation<(Data, URL)?, Never>?
        private var task: URLSessionDataTask?

        init(url: URL, limit: Int, dropOnOverflow: Bool) {
            self.url = url
            self.finalURL = url
            self.limit = limit
            self.dropOnOverflow = dropOnOverflow
        }

        static func run(url: URL, limit: Int, dropOnOverflow: Bool, session: URLSession) async -> (Data, URL)? {
            guard !Task.isCancelled else { return nil }
            let fetcher = ChunkedFetch(url: url, limit: limit, dropOnOverflow: dropOnOverflow)
            let task = session.dataTask(with: url)
            task.delegate = fetcher
            fetcher.attach(task)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if fetcher.start(with: continuation) {
                        task.resume()
                    }
                }
            } onCancel: {
                fetcher.cancel()
            }
        }

        private func attach(_ task: URLSessionDataTask) {
            lock.lock()
            self.task = task
            let shouldCancel = cancelled
            lock.unlock()
            if shouldCancel { task.cancel() }
        }

        private func start(with continuation: CheckedContinuation<(Data, URL)?, Never>) -> Bool {
            lock.lock()
            if cancelled {
                lock.unlock()
                continuation.resume(returning: nil)
                return false
            }
            self.continuation = continuation
            lock.unlock()
            return true
        }

        private func cancel() {
            lock.lock()
            cancelled = true
            let task = self.task
            self.task = nil
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            task?.cancel()
            continuation?.resume(returning: nil)
        }

        private func finish(_ result: (Data, URL)?) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            self.task = nil
            lock.unlock()
            continuation?.resume(returning: result)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                lock.lock()
                failed = true
                refused = (400..<500).contains(status) && status != 408 && status != 429
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.lock()
            if let url = response.url { finalURL = url }
            if dropOnOverflow, response.expectedContentLength > Int64(limit) {
                overflowed = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            var shouldCancel = false
            lock.lock()
            data.append(chunk)
            if data.count > limit {
                overflowed = true
                if !dropOnOverflow { data = Data(data.prefix(limit)) }
                shouldCancel = true
            }
            lock.unlock()
            if shouldCancel { dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let result: (Data, URL)?
            if failed || cancelled {
                result = nil
            } else if overflowed {
                result = dropOnOverflow ? nil : (data, finalURL)
            } else if error != nil {
                result = nil
            } else {
                result = (data, finalURL)
            }
            // Only the site's own answer counts: a busy server or no connection
            // (just after waking, say) tells nothing about the icon.
            let isMiss = !cancelled && (refused || (overflowed && dropOnOverflow))
            lock.unlock()
            if isMiss { Favicons.noteMiss(url) }
            finish(result)
        }
    }

    static func isFresh(_ host: String) -> Bool {
        guard let values = try? file(for: host).resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let date = values.contentModificationDate,
              // An empty file is a miss from before Hop read home pages: worth another look.
              values.fileSize ?? 0 > 0
        else { return false }
        return Date.now.timeIntervalSince(date) < 7 * 24 * 3600
    }

    /// Hosts are the same whatever their case; a name of only dots ("..")
    /// would be a folder, not a file.
    private static func file(for host: String) -> URL {
        var safe = String(host.lowercased().map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        if safe.allSatisfy({ $0 == "." }) { safe = "_" + safe }
        return folder.appendingPathComponent(safe)
    }
}

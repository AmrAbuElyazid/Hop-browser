import AppKit
import SQLite3
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Which icon a site gets: its own, never another site's.
    @MainActor @Suite(.serialized) struct SiteIconTests {
        init() { _ = Scratch.folder }

        private func page(_ html: String, base: String) async throws -> WKWebView {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: .forTests)
            try await PageLoader.load(html, base: base, in: webView)
            return webView
        }

        private func png() throws -> Data {
            try #require(NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                NSColor.systemRed.setFill(); rect.fill(); return true
            }.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) })
        }

        /// The icons a page names, best first, and the host it's on: Hop
        /// files an icon under a host only if the page is still there.
        @Test func pagesNameTheirIconsBestFirstWithTheirHost() async throws {
            let webView = try await page("""
                <!doctype html><html><head>
                <link rel="icon" href="/small.png" sizes="16x16">
                <link rel="shortcut icon" href="/favicon.ico">
                <link rel="icon" href="/big.png" sizes="192x192">
                <link rel="mask-icon" href="/mask.svg">
                <link rel="apple-touch-icon" href="/touch.png">
                </head><body></body></html>
                """, base: "https://www.example.com/watch?v=1")
            defer { webView.closePage() }
            let found = try #require(try await webView.callAsyncJavaScript(Favicons.finder, contentWorld: .defaultClient) as? [String: Any])
            #expect(found["host"] as? String == "www.example.com")
            #expect(found["hrefs"] as? [String] == ["https://www.example.com/touch.png", "https://www.example.com/big.png",
                                                     "https://www.example.com/small.png", "https://www.example.com/favicon.ico"])
        }

        /// An icon brought from another browser shows at once, but the site's
        /// own page is asked again the first time it shows.
        @Test func adoptedIconsAreAskedForAgain() throws {
            let host = "adopted-\(UUID().uuidString.prefix(8)).example".lowercased()
            Favicons.adopt(try png(), host: host)
            Store.flushSavesForTests()
            #expect(Favicons.cached(host: host) != nil)
            #expect(!Favicons.isFresh(host))
        }

        private func show(_ icon: String, on host: String, in tab: BrowserTab) async throws {
            let webView = try await page("""
                <!doctype html><link rel="icon" href="/\(icon)"><link rel="apple-touch-icon" href="/touch.png"><p>Hi
                """, base: "https://\(host)/")
            defer { webView.closePage() }
            tab.url = webView.url
            await Favicons.refresh(for: tab, webView: webView)?.value
        }

        /// Icons a site doesn't have are asked for once, not with every page of
        /// the site, while an icon only another page names still is.
        @Test func iconsASiteDoesNotHaveAreNotAskedForWithEveryPage() async throws {
            let site = IconSite()
            defer { site.stop() }
            let tab = BrowserTab(spaceID: UUID(), url: nil)
            // Neither an answer that there's none nor a page in its place is an icon.
            site.answer("/one.png", with: .status(200, Data("<p>Not found".utf8)))
            for _ in 0..<5 { try await show("one.png", on: site.host, in: tab) }
            #expect(site.asked == ["/touch.png", "/one.png", "/favicon.ico"])
            try await show("two.png", on: site.host, in: tab)
            #expect(site.asked == ["/touch.png", "/one.png", "/favicon.ico", "/two.png"])
        }

        /// A site that can't answer just now is asked again with the next page.
        @Test(arguments: [IconSite.Answer.status(503, Data()), .failure(.cannotFindHost)])
        func iconsThatFailForAMomentAreAskedForAgain(_ failure: IconSite.Answer) async throws {
            let site = IconSite()
            defer { site.stop() }
            let tab = BrowserTab(spaceID: UUID(), url: nil)
            site.answer("/one.png", with: failure)
            try await show("one.png", on: site.host, in: tab)
            #expect(tab.favicon == nil)
            site.answer("/one.png", with: .status(200, try png()))
            try await show("one.png", on: site.host, in: tab)
            #expect(tab.favicon != nil)
        }

        /// Only the site's own answer says there's no icon.
        @Test func onlyTheSitesAnswerMakesAnIconMissing() async throws {
            let site = IconSite()
            defer { site.stop() }
            let limit = 512 * 1024
            func isMissing(after answer: IconSite.Answer) async throws -> Bool {
                let path = "/\(UUID().uuidString).png"
                site.answer(path, with: answer)
                let url = try #require(URL(string: "https://\(site.host)\(path)"))
                _ = await Favicons.fetch(url, limit: limit)
                return Favicons.isMissing(url)
            }
            for status in [400, 401, 403, 404, 410] {
                #expect(try await isMissing(after: .status(status, Data())), "\(status)")
            }
            #expect(try await isMissing(after: .status(200, Data(count: limit + 1))))
            #expect(try await !isMissing(after: .status(200, png())))
            for status in [408, 429, 500, 502, 503, 504] {
                #expect(try await !isMissing(after: .status(status, Data())), "\(status)")
            }
            for code in [URLError.Code.cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed,
                         .serverCertificateUntrusted, .notConnectedToInternet, .networkConnectionLost, .timedOut] {
                #expect(try await !isMissing(after: .failure(code)), "\(code.rawValue)")
            }
        }

        /// Chromium maps a redirect to where it led: youtube.com/redirect
        /// pages carry GitHub's icon. The site's own icon wins anyway.
        @Test func importedIconsAreTheSitesOwnNotARedirectsDestination() throws {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("hop-favicons-\(UUID().uuidString).sqlite").path
            defer { try? FileManager.default.removeItem(atPath: path) }
            var db: OpaquePointer?
            #expect(sqlite3_open(path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            func exec(_ sql: String) { #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(sql)") }
            exec("CREATE TABLE icon_mapping (id INTEGER PRIMARY KEY, page_url TEXT, icon_id INTEGER)")
            exec("CREATE TABLE favicon_bitmaps (id INTEGER PRIMARY KEY, icon_id INTEGER, image_data BLOB, width INTEGER)")
            // Icons: 1 YouTube (16 and 32), 2 GitHub (64), 3 an old YouTube with no image left, 4 Twitch (32).
            exec("INSERT INTO favicon_bitmaps (icon_id, image_data, width) VALUES (1, X'0101', 16), (1, X'0132', 32), (2, X'0264', 64), (4, X'0432', 32)")
            exec("""
                INSERT INTO icon_mapping (page_url, icon_id) VALUES
                ('https://www.youtube.com/', 1),
                ('https://www.youtube.com/watch?v=a', 1),
                ('https://www.youtube.com/redirect?q=https%3A%2F%2Fgithub.com%2Fa', 2),
                ('https://www.youtube.com/redirect?q=https%3A%2F%2Fgithub.com%2Fb', 2),
                ('https://www.youtube.com/redirect?q=https%3A%2F%2Fgithub.com%2Fc', 2),
                ('https://github.com/', 2),
                ('https://t.example/x1', 4), ('https://t.example/x2', 4), ('https://t.example/x3', 3),
                ('https://t.example/x4', 3), ('https://t.example/x5', 3)
                """)
            let picks = ImportIcons.picks(in: try #require(db), hosts: ["www.youtube.com", "github.com", "t.example"])
            // YouTube: its home page's icon, at its largest, though more pages and a bigger image say GitHub.
            #expect(picks["www.youtube.com"]?.data == Data([0x01, 0x32]))
            #expect(picks["github.com"]?.data == Data([0x02, 0x64]))
            // No home page: the icon most pages used, or the next if it has no image left.
            #expect(picks["t.example"]?.data == Data([0x04, 0x32]))
        }
    }
}

/// A made-up site that Hop's icon requests go to while it lasts, with a 404
/// for anything it wasn't told to answer.
nonisolated final class IconSite: @unchecked Sendable {
    enum Answer: Sendable {
        case status(Int, Data)
        case failure(URLError.Code)
    }

    let host = "icons-\(UUID().uuidString.prefix(8)).example".lowercased()
    private let lock = NSLock()
    private var answers: [String: Answer] = [:]
    private var paths: [String] = []
    nonisolated(unsafe) private static var current: IconSite?

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Requests.self]
        Self.current = self
        Favicons.sessionForTests = URLSession(configuration: configuration)
    }

    func stop() {
        Favicons.sessionForTests?.invalidateAndCancel()
        Favicons.sessionForTests = nil
        Self.current = nil
    }

    /// The addresses asked for, in order.
    var asked: [String] { lock.withLock { paths } }

    func answer(_ path: String, with answer: Answer) { lock.withLock { answers[path] = answer } }

    private func take(_ path: String) -> Answer {
        lock.withLock {
            paths.append(path)
            return answers[path] ?? .status(404, Data())
        }
    }

    private final class Requests: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let site = IconSite.current else { return }
            switch site.take(url.path) {
            case .failure(let code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case .status(let status, let body):
                guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else { return }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }
}

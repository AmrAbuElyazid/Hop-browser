import AppKit
import SQLite3
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Which icon a site gets: its own, never another site's.
    @MainActor @Suite(.serialized) struct SiteIconTests {
        init() { _ = Scratch.folder }

        private final class LoadWaiter: NSObject, WKNavigationDelegate {
            var continuation: CheckedContinuation<Void, Never>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                continuation?.resume()
                continuation = nil
            }
        }

        private func page(_ html: String, base: String) async -> (WKWebView, LoadWaiter) {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: .forTests)
            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                webView.loadHTMLString(html, baseURL: URL(string: base))
            }
            return (webView, waiter)
        }

        /// The icons a page names, best first, and the host it's on: Hop
        /// files an icon under a host only if the page is still there.
        @Test func pagesNameTheirIconsBestFirstWithTheirHost() async throws {
            let (webView, waiter) = await page("""
                <!doctype html><html><head>
                <link rel="icon" href="/small.png" sizes="16x16">
                <link rel="shortcut icon" href="/favicon.ico">
                <link rel="icon" href="/big.png" sizes="192x192">
                <link rel="mask-icon" href="/mask.svg">
                <link rel="apple-touch-icon" href="/touch.png">
                </head><body></body></html>
                """, base: "https://www.example.com/watch?v=1")
            _ = waiter
            let found = try #require(try await webView.callAsyncJavaScript(Favicons.finder, contentWorld: .defaultClient) as? [String: Any])
            #expect(found["host"] as? String == "www.example.com")
            #expect(found["hrefs"] as? [String] == ["https://www.example.com/touch.png", "https://www.example.com/big.png",
                                                     "https://www.example.com/small.png", "https://www.example.com/favicon.ico"])
        }

        /// An icon brought from another browser shows at once, but the site's
        /// own page is asked again the first time it shows.
        @Test func adoptedIconsAreAskedForAgain() throws {
            let host = "adopted-\(UUID().uuidString.prefix(8)).example".lowercased()
            let png = try #require(NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                NSColor.systemRed.setFill(); rect.fill(); return true
            }.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) })
            Favicons.adopt(png, host: host)
            #expect(Favicons.cached(host: host) != nil)
            #expect(!Favicons.isFresh(host))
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

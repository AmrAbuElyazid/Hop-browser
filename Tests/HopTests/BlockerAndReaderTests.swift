import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Content blocker compilation/policy and Reader article detection/extraction/sanitization.
    @MainActor @Suite(.serialized) struct BlockerAndReaderTests {
        init() { _ = Scratch.folder }

        @Test func blockerCompilesRulesAndAppliesPerSiteAndPrivatePolicy() async throws {
            // `WKContentRuleListStore.default()` inside the test runner is isolated from
            // Hop.app's WebKit container, so compiling here never disturbs user data.
            let blocker = Blocker.shared
            blocker.compile()
            await withCheckedContinuation { cont in
                blocker.whenReady(timeout: 10.0) { cont.resume() }
            }
            #expect(blocker.trouble == nil)
            #expect(blocker.list != nil)

            // Network filter regex escapes dots and matches subdomains + exact host only.
            let pattern = Blocker.networkFilter(for: "doubleclick.net")
            let regex = try NSRegularExpression(pattern: pattern)
            func matches(_ url: String) -> Bool {
                regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil
            }
            #expect(matches("https://doubleclick.net/ad.js"))
            #expect(matches("https://pubads.g.doubleclick.net/gampad/ads"))
            #expect(matches("http://doubleclick.net:8080/x"))
            #expect(!matches("https://notdoubleclick.net/ad.js"))
            #expect(!matches("https://doubleclickXnet/ad.js"))

            // Browser.blocksAds: global toggle, per-site opt-out, and Private always-on.
            let browser = Scratch.browser()
            let site = URL(string: "https://news.example/article")!
            #expect(browser.blocksAds(on: site))

            browser.setBlocker(false, for: "news.example")
            #expect(!browser.blocksAds(on: site))
            #expect(browser.blocksAds(on: URL(string: "https://other.example/")!))

            browser.settings.blockAds = false
            #expect(!browser.blocksAds(on: URL(string: "https://other.example/")!))

            let privateBrowser = Browser.makePrivate(settings: browser.settings)
            defer { privateBrowser.library.teardownForTests() }
            #expect(privateBrowser.blocksAds(on: site))
        }

        @Test func readerDetectsExtractsSanitizesAndEscapesArticles() async throws {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            defer { webView.closePage() }

            // Non-article short page is rejected.
            try await PageLoader.load("<html><body><p>Hello world.</p></body></html>",
                                      base: "https://example.com/", in: webView)
            #expect(await Reader.looksLikeArticle(webView) == false)

            // Article page with prose, script/nav/share noise, and lazy image.
            let p1 = String(repeating: "Swift and WebKit make native macOS browsing crisp, fast, and dependable, ", count: 8)
            let p2 = String(repeating: "Reader mode pulls the story out cleanly, drops scripts and sidebars, and keeps images, ", count: 8)
            let p3 = String(repeating: "Everything runs inside an isolated script world, never touching page globals, ", count: 8)
            let articleHTML = """
            <!doctype html><html><head>
              <title>Fallback Title</title>
              <meta property="og:title" content="Deep Dive &lt;Safe&gt;">
              <meta name="author" content="Ada &amp; Bob">
              <meta property="og:site_name" content="Tech Journal">
            </head><body>
              <nav><a href="/a">Home</a><a href="/b">About</a></nav>
              <article>
                <h1>Headline</h1>
                <script>window.__evil = 1;</script>
                <div class="share-toolbar">Share this post</div>
                <p>\(p1)</p>
                <p>\(p2)</p>
                <p>\(p3)</p>
                <img data-src="https://example.com/photo.jpg" alt="Photo" onclick="alert(1)">
              </article>
            </body></html>
            """
            try await PageLoader.load(articleHTML, base: "https://www.example.com/post/1", in: webView)
            #expect(await Reader.looksLikeArticle(webView) == true)

            let tab = BrowserTab(spaceID: UUID(), url: URL(string: "https://www.example.com/post/1")!, title: "Post")
            let extracted = try #require(await Reader.page(for: tab, in: webView))
            #expect(extracted.title == "Deep Dive <Safe>")
            #expect(extracted.byline == "Ada & Bob")
            #expect(extracted.site == "Tech Journal")
            #expect(!extracted.html.contains("<script"))
            #expect(!extracted.html.contains("Share this post"))
            #expect(!extracted.html.contains("onclick"))
            #expect(extracted.html.contains("src=\"https://example.com/photo.jpg\""))

            let doc = Reader.document(for: extracted, fontSize: 18)
            #expect(doc.contains("script-src 'none'; object-src 'none'"))
            #expect(doc.contains("<h1>Deep Dive &lt;Safe&gt;</h1>"))
            #expect(doc.contains("Tech Journal · Ada &amp; Bob"))
        }
    }
}

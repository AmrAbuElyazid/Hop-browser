import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// The page zoom every site starts at, and the zoom set for one site over it.
    @MainActor @Suite(.serialized) struct PageZoomTests {
        private func open(_ address: String, in browser: Browser) async throws -> (BrowserTab, WKWebView) {
            let tab = browser.newTab(URL(string: "about:blank"))
            let webView = try #require(tab.webView)
            // The tab's own page first: on a cold start it would land on top of this one.
            try await arrive(URL(string: "about:blank"), in: webView)
            try await load(address, in: webView)
            return (tab, webView)
        }

        /// Made-up content under a real address: nothing is fetched.
        private func load(_ address: String, in webView: WKWebView) async throws {
            let url = try #require(URL(string: address))
            webView.loadHTMLString("<p>hi</p>", baseURL: url)
            try await arrive(url, in: webView)
        }

        private func arrive(_ url: URL?, in webView: WKWebView) async throws {
            for _ in 0..<500 where webView.url != url || webView.isLoading {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(webView.url == url && !webView.isLoading)
        }

        private func isAt(_ zoom: CGFloat, _ webView: WKWebView) -> Bool { abs(webView.pageZoom - zoom) < 0.001 }

        @Test func sitesWithoutAZoomOfTheirOwnOpenAtTheDefault() async throws {
            let browser = Scratch.browser()
            browser.settings.defaultZoom = 0.8
            let (_, webView) = try await open("https://one.test/", in: browser)
            #expect(isAt(0.8, webView))
            #expect(browser.sites["one.test"] == nil)
        }

        @Test func changingTheDefaultMovesOpenPagesButNotSitesWithTheirOwnZoom() async throws {
            let browser = Scratch.browser()
            let (_, own) = try await open("https://own.test/", in: browser)
            browser.zoom(to: 1.5)
            let (_, plain) = try await open("https://plain.test/", in: browser)
            browser.settings.defaultZoom = 0.9
            #expect(isAt(0.9, plain))
            #expect(isAt(1.5, own))
        }

        @Test func aSiteCanStayAtFullSizeUnderASmallerDefault() async throws {
            let browser = Scratch.browser()
            browser.settings.defaultZoom = 0.9
            let (_, webView) = try await open("https://full.test/", in: browser)
            browser.zoom(by: 0.1)
            #expect(browser.sites["full.test"]?.zoom == 1)
            try await load("https://elsewhere.test/", in: webView)
            #expect(isAt(0.9, webView))
            try await load("https://full.test/", in: webView)
            #expect(isAt(1, webView))
        }

        @Test func actualSizeGoesBackToTheDefaultAndForgetsTheSitesZoom() async throws {
            let browser = Scratch.browser()
            browser.settings.defaultZoom = 0.9
            let (_, webView) = try await open("https://reset.test/", in: browser)
            browser.zoom(to: 1.5)
            browser.zoom(to: nil)
            #expect(isAt(0.9, webView))
            #expect(browser.sites["reset.test"] == nil)
        }

        @Test func aNewDefaultTakesOverSitesAlreadyAtItAndKeepsTheirOtherChoices() async throws {
            let browser = Scratch.browser()
            browser.updateSite("same.test") { $0.zoom = 0.9 }
            browser.updateSite("blocker.test") { $0.zoom = 0.9; $0.blockerOff = true }
            browser.updateSite("other.test") { $0.zoom = 1.5 }
            let (_, webView) = try await open("https://same.test/", in: browser)
            browser.settings.defaultZoom = 0.9
            #expect(browser.sites["same.test"] == nil)
            #expect(browser.sites["blocker.test"]?.zoom == nil)
            #expect(browser.sites["blocker.test"]?.blockerOff == true)
            #expect(browser.sites["other.test"]?.zoom == 1.5)
            // It follows the default from here on.
            browser.settings.defaultZoom = 0.8
            #expect(isAt(0.8, webView))
        }

        /// Zoom In and Out go by 10 points: a default between those steps would never pass 100%.
        @Test func everyDefaultOfferedCanBeZoomedToFullSize() {
            #expect(AppSettings.zoomLevels.contains(1))
            for level in AppSettings.zoomLevels {
                #expect(Int((level * 100).rounded()) % 10 == 0, "\(level)")
                #expect(AppSettings.zoomRange.contains(level))
            }
        }

        @Test func theDefaultIsSavedAndOlderFilesStartAtFullSize() throws {
            func decode(_ json: String) throws -> AppSettings {
                try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
            }
            #expect(try decode("{}").defaultZoom == 1)
            #expect(try decode(#"{"defaultZoom": 40}"#).defaultZoom == 3)
            var settings = AppSettings()
            settings.defaultZoom = 0.8
            let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            #expect(saved.defaultZoom == 0.8)
        }
    }
}

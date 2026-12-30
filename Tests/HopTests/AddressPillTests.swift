import AppKit
import HopJSON
import SwiftUI
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// The signs beside the address: "Not Secure", the blocker's shield and the zoom.
    @MainActor @Suite(.serialized) struct AddressPillTests {
        init() { _ = Scratch.folder }

        // MARK: - What the signs say

        @Test(arguments: [
            "http://old-forum.example/", "HTTP://OLD-FORUM.EXAMPLE/", "http://8.8.8.8/", "http://172.32.0.1/", "http://192.169.0.1/",
            "http://[2001:db8::1]/", "http://intranet/",
            // Names that only start like a local address.
            "http://192.168.1.1.example/", "http://10.example.com/", "http://localhost.example/", "http://mylocal/",
        ])
        func plainHTTPIsNotSecure(address: String) throws {
            #expect(URLInput.isNotSecure(try #require(URL(string: address))))
        }

        @Test(arguments: [
            "https://old-forum.example/", "HTTPS://OLD-FORUM.EXAMPLE/", "https://8.8.8.8/", "about:blank", "file:///tmp/a.html",
            "http://localhost:3000/", "http://LOCALHOST/", "http://app.localhost/", "http://printer.local/status",
            "http://127.0.0.1:8080/", "http://127.8.8.8/", "http://0.0.0.0:8000/", "http://10.1.2.3/", "http://172.16.0.1/",
            "http://172.31.255.1/", "http://192.168.1.1/", "http://169.254.10.1/",
            "http://[::1]:3000/", "http://[::]:8000/", "http://[fe80::1]/", "http://[fd12:3456::1]/",
        ])
        func httpsAndLocalAddressesDontNag(address: String) throws {
            #expect(!URLInput.isNotSecure(try #require(URL(string: address))))
        }

        @Test func theZoomSignFollowsTheSiteAndTheDefault() async throws {
            let browser = Scratch.browser()
            #expect(browser.frontZoom == nil)
            let tab = try await open("https://zoomed.test/", in: browser)
            defer { browser.close(tab) }
            #expect(browser.frontZoom?.isChanged == false)

            // A default of your own is the normal size: it's not a sign on every page.
            browser.settings.defaultZoom = 0.9
            #expect(browser.frontZoom.map { $0 == (90, false) } == true)
            browser.zoom(to: 1.25)
            #expect(browser.frontZoom.map { $0 == (125, true) } == true)
            browser.zoom(to: 1)
            #expect(browser.frontZoom.map { $0 == (100, true) } == true)
            browser.zoom(to: nil)
            #expect(browser.frontZoom.map { $0 == (90, false) } == true)
            #expect(browser.sites["zoomed.test"] == nil)
        }

        /// A file has no site to remember a zoom for, but its page zooms all the same.
        @Test func aZoomedFileSaysSo() async throws {
            let browser = Scratch.browser()
            let file = Scratch.folder.appendingPathComponent("page.html")
            try Data("<p>hi".utf8).write(to: file)
            let tab = browser.newTab(file)
            defer { browser.close(tab) }
            try #require(await until { tab.webView?.isLoading == false && tab.url == file })
            #expect(browser.frontZoom?.isChanged == false)
            browser.zoom(to: 1.5)
            #expect(browser.frontZoom.map { $0 == (150, true) } == true)
            browser.zoom(to: nil)
            #expect(browser.frontZoom?.isChanged == false)
        }

        @Test func whatZoomsByItselfShowsItsOwnZoom() async throws {
            let browser = Scratch.browser()
            let tab = try await open("https://zoomed.test/", in: browser)
            defer { browser.close(tab) }
            browser.zoom(to: 1.5)

            // Page Source, from before its view is there. Reader goes the same way.
            browser.source = SourcePage(tabID: tab.id, url: tab.url, text: "", truncated: false, live: false)
            #expect(browser.frontZoom.map { $0 == (100, false) } == true)
            let source = WKWebView(frame: .zero, configuration: .forTests)
            defer { source.closePage() }
            browser.sourceWebView = source
            browser.zoom(to: 0.8)
            #expect(browser.frontZoom.map { $0 == (80, true) } == true)
            browser.source = nil
            #expect(browser.frontZoom.map { $0 == (150, true) } == true)

            let data = Data(#"{"a": 1}"#.utf8)
            let size = JSONViewerModel.preferredFontSize
            defer { JSONViewerModel.preferredFontSize = size }
            JSONViewerModel.preferredFontSize = JSONViewerModel.defaultFontSize
            let json = JSONViewerModel(prepared: JSONViewerModel.prepare(data: data), data: data, fileName: "a.json", sourceURL: nil)
            tab.jsonViewer = json
            #expect(browser.frontZoom.map { $0 == (100, false) } == true)
            browser.zoom(to: 1.5)
            #expect(browser.frontZoom.map { $0 == (150, true) } == true)
            browser.zoom(to: nil)
            #expect(browser.frontZoom?.isChanged == false)
            // Raw is the site's page.
            json.mode = .raw
            #expect(browser.frontZoom.map { $0 == (150, true) } == true)
            tab.jsonViewer = nil

            // A PDF has its own controls, and Site Settings shows no zoom for it.
            tab.pdfName = "a.pdf"
            #expect(browser.frontZoom == nil)
        }

        // MARK: - The signs in the field

        @Test func theShieldIsTheSwitchInSiteSettings() async throws {
            let browser = Scratch.browser()
            // The switch reloads the page, so it's one that a server on this Mac has.
            let http = try LiveTestHTTPServer(routes: ["/": (200, "text/html", Data("<p>hi".utf8), 0)])
            defer { http.stop() }
            let site = "127.0.0.1"
            let tab = browser.newTab(try #require(URL(string: http.baseURL + "/")))
            defer { browser.close(tab) }
            let name = "Block ads and trackers"
            try await hosting(AddressPill().environment(browser)) { window in
                // On: no picture without the pointer, but VoiceOver finds it and can press it.
                try #require(await until { element(name, in: window) != nil })
                #expect(spokenValue(name, in: window) == "On")
                try press(name, in: window)
                #expect(browser.sites[site]?.blockerOff == true)
                #expect(await until { spokenValue(name, in: window) == "Off" })
                try press(name, in: window)
                #expect(!browser.prefs(for: tab.url).blockerOff)
                #expect(await until { spokenValue(name, in: window) == "On" })

                // Switched in Site Settings instead.
                browser.setBlocker(false, for: site)
                #expect(await until { spokenValue(name, in: window) == "Off" })

                // Off for every site: the shield could do nothing.
                browser.settings.blockAds = false
                #expect(await until { element(name, in: window) == nil })
            }
        }

        @Test func privateWindowsHaveNoShield() async throws {
            let browser = Browser.makePrivate(settings: Scratch.browser().settings)
            #expect(!browser.canSwitchBlocker)
            let tab = try await open("https://news.test/", in: browser)
            defer { browser.close(tab) }
            try await hosting(AddressPill().environment(browser)) { window in
                try #require(await until { element("Site Settings", in: window) != nil })
                #expect(element("Block ads and trackers", in: window) == nil)
            }
        }

        @Test func clickingTheZoomResetsIt() async throws {
            let browser = Scratch.browser()
            let tab = try await open("https://zoomed.test/", in: browser)
            defer { browser.close(tab) }
            try await hosting(AddressPill().environment(browser)) { window in
                try #require(await until { element("Site Settings", in: window) != nil })
                #expect(element("Reset Zoom", in: window) == nil)
                browser.zoom(to: 1.25)
                try #require(await until { spokenValue("Reset Zoom", in: window) == "125%" })
                try press("Reset Zoom", in: window)
                #expect(browser.sites["zoomed.test"] == nil)
                #expect(await until { element("Reset Zoom", in: window) == nil })
            }
        }

        /// Reloading brings a file back to its normal size, as nothing remembers its zoom.
        @Test func aReloadedFileLosesItsZoomSign() async throws {
            let browser = Scratch.browser()
            let file = Scratch.folder.appendingPathComponent("reload.html")
            try Data("<p>hi".utf8).write(to: file)
            let tab = browser.newTab(file)
            defer { browser.close(tab) }
            try #require(await until { tab.webView?.isLoading == false && tab.url == file })
            try await hosting(AddressPill().environment(browser)) { window in
                browser.zoom(to: 1.5)
                try #require(await until { spokenValue("Reset Zoom", in: window) == "150%" })
                // The readout on the page is gone, so it isn't what brings the sign up to date.
                try #require(await until { tab.zoomPercent == nil })
                browser.reload()
                try #require(await until { tab.webView.map { abs($0.pageZoom - 1) < 0.001 } == true })
                #expect(await until { element("Reset Zoom", in: window) == nil })
            }
        }

        @Test func plainHTTPSaysSoOnTheSiteButton() async throws {
            let browser = Scratch.browser()
            for (address, name) in [("http://old-forum.test/", "Not Secure, Site Settings"), ("https://news.test/", "Site Settings"),
                                    ("http://localhost:1/", "Site Settings")] {
                let tab = try await open(address, in: browser)
                defer { browser.close(tab) }
                try await hosting(AddressPill().environment(browser)) { window in
                    #expect(await until { element(name, in: window) != nil }, "\(address)")
                }
            }
        }

        /// The plain shield comes with the pointer, over the end of a long
        /// address: what's before it stays put, to the pixel.
        @Test func pointingAtTheFieldShowsTheShieldWithoutMovingTheAddress() async throws {
            let browser = Scratch.browser()
            let tab = try await open("https://a-rather-long-name.for-a-site.test/with/a/path", in: browser)
            defer { browser.close(tab) }
            // The address from where it starts to where the shield's fade does.
            let start = 30, end = 170
            func address(in window: NSWindow) async throws -> [Int] {
                try #require(await until { ink(in: window, from: start, to: end).contains { $0 > 200 } })
                return ink(in: window, from: start, to: end)
            }
            var before: [Int] = []
            try await hosting(AddressPill().environment(browser)) { window in
                before = try await address(in: window)
                #expect(DebugLabels.frames["blocker-sign"] == nil)
            }
            try await hosting(AddressPill(hovering: true).environment(browser)) { window in
                let after = try await address(in: window)
                #expect(after == before)
                #expect(try #require(DebugLabels.frames["blocker-sign"]).minX - 14 > CGFloat(end))
            }
        }

        // MARK: - Looking at the field

        /// A tab on made-up content under a real address: nothing is fetched.
        private func open(_ address: String, in browser: Browser) async throws -> BrowserTab {
            let url = try #require(URL(string: address))
            let tab = browser.newTab(.blank)
            let webView = try #require(tab.webView)
            // The tab's own page first: on a cold start it would land on top of this one.
            try #require(await until { webView.url == .blank && !webView.isLoading })
            webView.loadHTMLString("<p>hi</p>", baseURL: url)
            try #require(await until { tab.url == url && !webView.isLoading })
            return tab
        }

        private func until(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        /// `view` in a window of its own, out of sight, as an assistive app reads it.
        private func hosting<Content: View>(_ view: Content, _ body: (NSWindow) async throws -> Void) async rethrows {
            // SwiftUI only names things once an assistive app is there, as this flag says.
            func assisted(_ on: Bool) {
                _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                                  with: NSNumber(value: on), with: "AXEnhancedUserInterface")
            }
            assisted(true)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 60),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view.frame(width: 240, height: 60))
            window.alphaValue = 0
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
                assisted(false)
            }
            try await body(window)
        }

        /// How dark what's drawn is between two points across the field, pixel by pixel.
        private func ink(in window: NSWindow, from start: Int, to end: Int) -> [Int] {
            guard let view = window.contentView, let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return [] }
            view.cacheDisplay(in: view.bounds, to: picture)
            let scale = picture.pixelsWide / Int(view.bounds.width)
            return (start * scale..<end * scale).flatMap { x in
                (0..<picture.pixelsHigh).map { y in Int((picture.colorAt(x: x, y: y)?.alphaComponent ?? 0) * 255) }
            }
        }

        private func value(_ element: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }

        private func element(_ label: String, in window: NSWindow) -> NSObject? {
            func find(_ element: NSObject, _ depth: Int) -> NSObject? {
                guard depth < 40 else { return nil }
                if value(element, "accessibilityLabel") as? String == label { return element }
                for child in value(element, "accessibilityChildren") as? [NSObject] ?? [] {
                    if let found = find(child, depth + 1) { return found }
                }
                return nil
            }
            return window.contentView.flatMap { find($0, 0) }
        }

        private func spokenValue(_ label: String, in window: NSWindow) -> String? {
            element(label, in: window).flatMap { value($0, "accessibilityValue") as? String }
        }

        private func press(_ label: String, in window: NSWindow) throws {
            _ = try #require(element(label, in: window)).perform(NSSelectorFromString("accessibilityPerformPress"))
        }
    }
}

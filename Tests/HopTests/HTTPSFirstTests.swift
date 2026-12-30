import Darwin
import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// An http address is tried over HTTPS first, and opens as it was when
    /// that doesn't work. `localhost.` is this Mac without asking DNS, and
    /// stands for a site on the internet here; WebKit leaves plain
    /// `localhost` and IP addresses as they are.
    @MainActor @Suite(.serialized) struct HTTPSFirstTests {
        init() {
            _ = Scratch.folder
            TabController.hostWithHTTPS = "localhost."
        }

        /// A site with no HTTPS: it notes how each connection starts, and
        /// closes the secure ones. `/file.csv` is a file to save.
        nonisolated private final class PlainSite: @unchecked Sendable {
            private let listener: LoopbackListener
            private let queue = DispatchQueue(label: "sh.amr.hop.tests.plain", attributes: .concurrent)
            private let lock = NSLock()
            private var lines: [String] = []

            /// "TLS", or a request's first line.
            var seen: [String] { lock.withLock { lines } }
            var baseURL: String { "http://localhost.:\(listener.port)" }

            init() throws {
                listener = try LoopbackListener()
                listener.start(on: queue) { [weak self] client in
                    defer { Darwin.close(client) }
                    var buffer = [UInt8](repeating: 0, count: 8192)
                    let count = Darwin.read(client, &buffer, buffer.count)
                    guard let self, count > 0 else { return }
                    let isSecure = buffer[0] == 0x16
                    let line = isSecure ? "TLS" : String(decoding: buffer[0..<count], as: UTF8.self).components(separatedBy: "\r\n")[0]
                    lock.withLock { self.lines.append(line) }
                    if isSecure { return }
                    // Long enough to look at the tab while the page is on its way.
                    if line.contains("/slow") { usleep(700_000) }
                    let isFile = line.contains(".csv")
                    let body = isFile ? "a,b\n" : "<!doctype html><title>Plain</title><form method=post action=/sent><input name=a value=1></form>"
                    let reply = "HTTP/1.1 200 OK\r\nContent-Type: \(isFile ? "text/csv\r\nContent-Disposition: attachment" : "text/html")\r\n"
                        + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                    _ = reply.withCString { Darwin.write(client, $0, strlen($0)) }
                }
            }

            func stop() { listener.stop() }
        }

        private func until(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        private func close(_ browser: Browser) {
            for tab in Array(browser.tabs.values) { browser.close(tab) }
        }

        @Test func aSiteWithoutHTTPSStillOpens() async throws {
            let site = try PlainSite(), browser = Scratch.browser()
            defer { close(browser); site.stop() }
            let address = try #require(URL(string: site.baseURL + "/page"))
            let tab = browser.newTab(address)
            #expect(await until { tab.title == "Plain" })
            #expect(tab.url == address)
            #expect(site.seen.first == "TLS")
            #expect(site.seen.last == "GET /page HTTP/1.1")
        }

        /// One that never answers over HTTPS would take four seconds each time.
        @Test func aServerOnYourNetworkIsntTriedOverHTTPS() async throws {
            TabController.hostWithHTTPS = nil
            let site = try PlainSite(), browser = Scratch.browser()
            defer { close(browser); site.stop() }
            let tab = browser.newTab(try #require(URL(string: site.baseURL + "/page")))
            #expect(await until { tab.title == "Plain" })
            #expect(site.seen == ["GET /page HTTP/1.1"])
        }

        @Test func onlySitesOnTheInternetAreTriedOverHTTPS() throws {
            TabController.hostWithHTTPS = nil
            for address in ["http://example.com", "http://example.com:80/a", "http://WWW.Example.co.uk/", "http://local.example.com"] {
                #expect(TabController.mayHaveHTTPS(try #require(URL(string: address))), "\(address)")
            }
            for address in ["http://router/", "http://nas.local", "http://NAS.LOCAL/", "http://printer.lan", "http://wiki.corp.internal",
                            "http://pi.home.arpa", "http://nas.local.", "http://example.com:8080", "http://localhost", "http://app.localhost."] {
                #expect(!TabController.mayHaveHTTPS(try #require(URL(string: address))), "\(address)")
            }
        }

        /// WebKit opens it again as a load of its own, still the one you asked for.
        @Test func anAddressYouTypedStaysYoursWithoutHTTPS() async throws {
            let site = try PlainSite(), pages = try LinkTestServer(pages: ["/page.html": "<!doctype html><title>Page</title>"])
            let browser = Scratch.browser()
            defer { close(browser); pages.stop(); site.stop() }
            let tab = browser.newTab(try #require(URL(string: pages.baseURL + "/page.html")))
            try #require(await until { tab.title == "Page" })

            let typed = try #require(URL(string: site.baseURL + "/slow"))
            browser.load(typed, in: tab)
            try #require(await until { site.seen.last == "GET /slow HTTP/1.1" })
            #expect(tab.webView?.shownURL?.path() == "/page.html")
            #expect(tab.url == typed)
            #expect(await until { tab.title == "Plain" })
        }

        /// You stop it before WebKit's second try, and the page goes there itself.
        @Test func anAddressYouStoppedIsntYoursWhenThePageGoesThere() async throws {
            let pages = try LinkTestServer(pages: ["/page.html": "<!doctype html><title>Page</title>"])
            // Takes connections and never answers.
            let (silent, port) = try LoopbackListener.listen(on: AF_INET, port: 0)
            let browser = Scratch.browser()
            defer { close(browser); pages.stop(); Darwin.close(silent) }
            let page = try #require(URL(string: pages.baseURL + "/page.html"))
            let tab = browser.newTab(page)
            try #require(await until { tab.title == "Page" })

            let typed = try #require(URL(string: "http://localhost.:\(port)/typed"))
            browser.load(typed, in: tab)
            try #require(await until { tab.webView?.url?.scheme == "https" })
            #expect(tab.url == typed)
            tab.webView?.stopLoading()
            try #require(await until { tab.url == page })

            _ = try await tab.webView?.evaluateJavaScript("location.href = '\(typed)'; 1")
            try #require(await until { tab.webView?.url?.host() == "localhost." })
            // Through the second try as well.
            for _ in 0..<60 {
                #expect(tab.url == page)
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(tab.webView?.url?.scheme == "http")
        }

        @Test func aFileYouTypedTheAddressOfIsSavedWithoutHTTPS() async throws {
            let site = try PlainSite(), pages = try LinkTestServer(pages: ["/page.html": "<!doctype html><title>Page</title>"])
            let browser = Scratch.browser()
            defer { close(browser); pages.stop(); site.stop() }
            let tab = browser.newTab(try #require(URL(string: pages.baseURL + "/page.html")))
            try #require(await until { tab.title == "Page" })

            browser.load(try #require(URL(string: site.baseURL + "/file.csv")), in: tab)
            #expect(await until { browser.downloads.items.first?.state == .finished || browser.pageQuestion != nil })
            #expect(browser.pageQuestion == nil)
            #expect(site.seen.first == "TLS")
        }

        /// WebKit's second try would leave out what you filled in.
        @Test func aFormIsSentOnceWithWhatYouFilledIn() async throws {
            let site = try PlainSite(), pages = try LinkTestServer(pages: [
                "/form.html": "<!doctype html><title>Form</title>",
            ])
            let browser = Scratch.browser()
            defer { close(browser); pages.stop(); site.stop() }
            let tab = browser.newTab(try #require(URL(string: pages.baseURL + "/form.html")))
            try #require(await until { tab.title == "Form" })
            _ = try await tab.webView?.evaluateJavaScript("""
                document.body.innerHTML = '<form method=post action="\(site.baseURL)/sent"><input name=a value=1></form>'
                document.forms[0].submit()
                """)
            #expect(await until { tab.title == "Plain" })
            #expect(site.seen == ["POST /sent HTTP/1.1"])
        }
    }
}

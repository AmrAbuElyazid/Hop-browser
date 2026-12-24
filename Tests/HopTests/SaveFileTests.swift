import AppKit
import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// ⇧⌘S on a file the browser shows, rather than a web page.
    @MainActor @Suite struct SaveFileTests {
        private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return true
        }

        /// Bytes that decoding, drawing or serializing would change.
        nonisolated static let files = [
            ("codelist_v2.csv", "text/csv", Data([0xEF, 0xBB, 0xBF]) + Data("id,name\r\n1,Caf".utf8) + Data([0xE9]) + Data("\r\n".utf8)),
            ("dot.png", "image/png", Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!),
            ("dot.svg", "image/svg+xml", Data("<svg  xmlns='http://www.w3.org/2000/svg'><!-- a --></svg>\r\n".utf8)),
        ]

        @Test(arguments: files) func aShownFileIsSavedAsItselfUnderItsOwnName(name: String, type: String, body: Data) async throws {
            let path = "/dataset/download/\(name)"
            let server = try LinkTestServer(pages: [:], shown: [path: .init(type: type, body: body)])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + path)!, rows: ["a", "b", "c"])
            defer { page.window.close() }
            let target = Store.folder.appendingPathComponent("saved-\(UUID().uuidString.prefix(6))-\(name)")
            defer { try? FileManager.default.removeItem(at: target) }
            let downloads = page.browser.downloads
            let choose = downloads.choose
            defer { downloads.choose = choose }
            var asked: [String] = []
            downloads.choose = { name, _, _ in
                asked.append(name)
                return target
            }

            // It asks where, wherever downloads go.
            #expect(downloads.location != .ask)
            page.browser.savePage(page.tab)
            #expect(await waitUntil { downloads.items.first?.state == .finished })
            #expect(asked == [name])
            #expect(try Data(contentsOf: target) == body)
            #expect(server.hits(path) == 1)
        }

        @Test func aWebPageAfterAFileIsAPageAgain() async throws {
            let server = try LinkTestServer(pages: ["/page.html": "<!doctype html><title>Page</title>here"],
                                            shown: ["/notes.txt": .init(type: "text/plain", body: Data("notes".utf8))])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + "/notes.txt")!, rows: ["a", "b", "c"])
            defer { page.window.close() }
            #expect(page.tab.fileName == "notes.txt")
            #expect(page.tab.fileLoaded)
            page.webView.load(URLRequest(url: URL(string: server.baseURL + "/page.html")!))
            #expect(await waitUntil { page.webView.title == "Page" && !page.webView.isLoading })
            #expect(page.tab.fileName == nil)
            page.webView.goBack()
            #expect(await waitUntil { page.tab.fileName == "notes.txt" && page.tab.fileLoaded })
        }

        /// An export can answer at its page's own address, and the page stays.
        @Test func aPageThatSentADownloadIsStillAPage() async throws {
            let html = { (title: String) in "<!doctype html><title>\(title)</title>here" }
            let server = try LinkTestServer(pages: ["/page.html": html("Page"), "/other.html": html("Other")])
            defer { server.stop() }
            let url = URL(string: server.baseURL + "/page.html")!
            let page = try await LinkPage(url, rows: ["a", "b", "c"])
            defer { page.window.close() }
            server.turnIntoFile("/page.html")
            page.webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
            #expect(await waitUntil { page.browser.downloads.items.first?.state == .finished })
            #expect(page.webView.title == "Page")
            page.webView.load(URLRequest(url: URL(string: server.baseURL + "/other.html")!))
            #expect(await waitUntil { page.webView.title == "Other" && !page.webView.isLoading })
            page.webView.goBack()
            #expect(await waitUntil { page.webView.title == "Page" && !page.webView.isLoading })
            #expect(server.hits("/page.html") == 2)
            #expect(page.tab.fileName == nil)
        }

        @Test func aFileCutShortIsNotWhole() async throws {
            let server = try LinkTestServer(pages: [:], shown: ["/cut.csv": .init(type: "text/csv", body: Data("a,b\n1,".utf8), missing: 100)])
            defer { server.stop() }
            let page = try await LinkPage(URL(string: server.baseURL + "/cut.csv")!, rows: ["a", "b", "c"])
            defer { page.window.close() }
            #expect(page.tab.fileName == "cut.csv")
            #expect(!page.tab.fileLoaded)
        }

        @Test func filesAreToldFromWebPages() {
            for type in ["text/csv", "TEXT/CSV", "text/plain", "text/tab-separated-values", "text/x-anything", "text/xml", "image/png",
                         "image/svg+xml", "application/json", "application/geo+json", "application/xml", "application/javascript"] {
                #expect(TabController.isFile(mimeType: type), "\(type)")
            }
            // A web archive's main resource is the page in it, and a video's isn't kept.
            for type in [nil, "", "text/html", "Text/HTML", "application/xhtml+xml", "application/x-webarchive", "video/mp4", "audio/mpeg"] {
                #expect(!TabController.isFile(mimeType: type), "\(type ?? "nil")")
            }
        }
    }
}

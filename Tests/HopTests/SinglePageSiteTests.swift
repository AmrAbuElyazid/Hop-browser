import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Sites that change their address without loading a page.
    @MainActor @Suite(.serialized) struct SinglePageSiteTests {
        init() { _ = Scratch.folder }

        /// A server of its own gives each test addresses nobody else has visited.
        private final class Fixture {
            let server: LinkTestServer
            let browser: Browser
            let tab: BrowserTab
            private let regular = Scratch.browser()

            init(_ path: String = "/home", isPrivate: Bool = false) async throws {
                let paragraph = "<p>" + String(repeating: "Lemons keep for a month in the fridge, and longer in a jar. ", count: 8) + "</p>"
                server = try LinkTestServer(pages: [
                    "/home": "<!doctype html><title>Home</title><p>Pick one",
                    "/framed": "<!doctype html><title>Home</title><iframe src='/home'></iframe>",
                    // They change their address by themselves: while loading, and
                    // long after anyone touched them.
                    "/hasty": "<!doctype html><title>Home</title><script>history.pushState(0, '', '/hasty-home')</script>",
                    "/scripted": "<!doctype html><title>Scripted</title><script>onload = () => setTimeout(() => {"
                        + "history.pushState(0, '', '#section'); history.pushState(0, '', '#next'); history.pushState(0, '', '/home')"
                        + "}, 100)</script>",
                    "/article": "<!doctype html><title>Home</title><article><h1>Lemons</h1><a id='contents' href='#storing'>Storing</a>"
                        + String(repeating: paragraph, count: 4) + "<h2 id='storing'>Storing</h2>" + paragraph + "</article>",
                ])
                browser = isPrivate ? Browser.makePrivate(settings: regular.settings) : regular
                tab = browser.newTab(try #require(URL(string: server.baseURL + path)))
                try #require(await until { tab.title == "Home" && tab.webView?.isLoading == false })
            }

            /// The pages of this test's site in the history: path, title and visits.
            var visited: [String: String] {
                let entries = browser.history(for: browser.currentSpace.profileID).recent(limit: .max)
                    .filter { $0.url.absoluteString.hasPrefix(server.baseURL) }
                return Dictionary(uniqueKeysWithValues: entries.map { ($0.url.path(), "\($0.title) \($0.visits)") })
            }

            func script(_ source: String) async throws {
                _ = try await #require(tab.webView).callAsyncJavaScript(source, contentWorld: .page)
            }

            func until(_ condition: () -> Bool) async -> Bool {
                let deadline = ContinuousClock.now + .seconds(10)
                while !condition() {
                    if ContinuousClock.now >= deadline { return false }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return true
            }

            func close() {
                if browser.isPrivate { browser.closeEverything() }
                regular.library.teardownForTests()
                server.stop()
            }
        }

        @Test func pagesInsideASinglePageSiteAreInTheHistory() async throws {
            let fixture = try await Fixture()
            defer { fixture.close() }
            try await fixture.script("history.pushState(0, '', '/watch-one'); document.title = 'One'")
            #expect(await fixture.until { fixture.visited["/watch-one"] == "One 1" })
            try await fixture.script("history.pushState(0, '', '/watch-two'); document.title = 'Two'")
            #expect(await fixture.until { fixture.visited["/watch-two"] == "Two 1" })
            // Back at the first by a link, not by Back.
            try await fixture.script("history.pushState(0, '', '/watch-one'); document.title = 'One'")
            #expect(await fixture.until { fixture.visited["/watch-one"] == "One 2" })
            #expect(fixture.visited == ["/home": "Home 1", "/watch-one": "One 2", "/watch-two": "Two 1"])
        }

        /// Maps and searches that keep their address current, sections of
        /// a page, and frames aren't pages you went to.
        @Test func onlyNewPagesAreVisits() async throws {
            let fixture = try await Fixture("/framed")
            defer { fixture.close() }
            try await fixture.script("""
                history.replaceState(0, '', '/framed-moved')
                history.pushState(0, '', '#section')
                history.pushState(1, '')
                location.hash = 'other'
                frames[0].history.pushState(0, '', '/inside')
                """)
            try await fixture.script("history.pushState(0, '', '/last'); document.title = 'Last'")
            #expect(await fixture.until { fixture.visited["/last"] == "Last 1" })
            #expect(fixture.visited == ["/framed": "Home 1", "/last": "Last 1"])
        }

        @Test func aPagePushedWhileLoadingIsOneVisit() async throws {
            let fixture = try await Fixture("/hasty")
            defer { fixture.close() }
            #expect(await fixture.until { fixture.visited["/hasty-home"]?.hasPrefix("Home") == true })
            #expect(fixture.visited == ["/hasty-home": "Home 1"])
        }

        /// WebKit's back list leaves out what a page added by itself.
        @Test func pagesAScriptMovesToAreComparedWithTheOneBefore() async throws {
            let fixture = try await Fixture()
            defer { fixture.close() }
            fixture.browser.load(try #require(URL(string: fixture.server.baseURL + "/scripted")), in: fixture.tab)
            #expect(await fixture.until { fixture.visited["/home"]?.hasSuffix("2") == true })
            #expect(fixture.visited["/scripted"] == "Scripted 1")
        }

        /// WebKit already gives the next site's address by then.
        @Test func aPageOnItsWayElsewhereRecordsItsOwnAddress() async throws {
            let fixture = try await Fixture()
            defer { fixture.close() }
            let (socket, port) = try LoopbackListener.listen(on: AF_INET, port: 0)
            defer { Darwin.close(socket) }
            let silent = "http://127.0.0.1:\(port)/silent"
            try await fixture.script("location.href = '\(silent)'")
            try #require(await fixture.until { fixture.tab.webView?.url?.absoluteString == silent })
            try await fixture.script("history.pushState(0, '', '/mine')")
            #expect(await fixture.until { fixture.visited["/mine"] != nil })
            let history = fixture.browser.history(for: fixture.browser.currentSpace.profileID)
            #expect(!history.recent(limit: .max).contains { $0.url.absoluteString == silent })
        }

        @Test func aPrivateWindowRecordsNone() async throws {
            let fixture = try await Fixture(isPrivate: true)
            defer { fixture.close() }
            try await fixture.script("history.pushState(0, '', '/watch-one'); document.title = 'One'")
            #expect(await fixture.until { fixture.tab.url?.path() == "/watch-one" && fixture.tab.title == "One" })
            #expect(fixture.visited.isEmpty)
        }

        @Test func aSectionOfAnArticleKeepsReader() async throws {
            let fixture = try await Fixture("/article")
            defer { fixture.close() }
            try #require(await fixture.until { fixture.tab.readerAvailable })
            try await fixture.script("document.getElementById('contents').click()")
            #expect(await fixture.until { fixture.tab.url?.fragment() == "storing" })
            #expect(fixture.tab.readerAvailable)
            // Another page of the site may not be an article.
            try await fixture.script("history.pushState(0, '', '/list')")
            #expect(await fixture.until { fixture.tab.url?.path() == "/list" })
            #expect(!fixture.tab.readerAvailable)
        }

        /// Some sites keep their pages after the #.
        @Test func anotherPageAfterTheHashLosesReader() async throws {
            let fixture = try await Fixture("/article")
            defer { fixture.close() }
            try #require(await fixture.until { fixture.tab.readerAvailable })
            try await fixture.script("location.hash = '#/settings'")
            #expect(await fixture.until { fixture.tab.url?.fragment() == "/settings" })
            #expect(!fixture.tab.readerAvailable)
        }
    }
}

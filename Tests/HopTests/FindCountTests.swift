import AppKit
import PDFKit
import SwiftUI
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// "2 of 5" in the find bar: on pages, in Reader, in PDFs and in JSON.
    @MainActor @Suite(.serialized) struct FindCountTests {
        init() { _ = Scratch.folder }

        private func waitUntil(_ seconds: Double = 10, _ condition: () async -> Bool) async -> Bool {
            let end = Date.now.addingTimeInterval(seconds)
            while Date.now < end {
                if await condition() { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return await condition()
        }

        /// Loads `html` once the page's own first load, which can start late, is over.
        private func show(_ html: String, in page: WKWebView) async throws {
            try #require(await waitUntil {
                (try? await page.callAsyncJavaScript("return location.hash !== '' && document.readyState === 'complete'",
                                                     contentWorld: .defaultClient) as? Bool) == true && !page.isLoading
            })
            try await PageLoader.load(html, in: page)
        }

        /// A tab showing `html`, with the find bar open over it.
        private func finding(in html: String, _ body: (Browser, BrowserTab, WKWebView) async throws -> Void) async throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let tab = browser.newTab(URL(string: "about:blank#start"))
            defer { browser.close(tab) }
            let page = try #require(tab.webView)
            try await show(html, in: page)
            browser.showFind()
            try await body(browser, tab, page)
        }

        /// Searches, and gives what the bar says once this search is answered.
        private func says(_ browser: Browser, _ query: String, backwards: Bool = false) async -> String? {
            browser.findQuery = query
            browser.find(backwards: backwards)
            let search = browser.findGeneration
            _ = await waitUntil { browser.countedSearch == search || browser.findMissed }
            return browser.findMissed ? "Not found" : browser.findCount?.text
        }

        private let five = (1...5).map { "<p id=p\($0) style='margin-bottom:900px'>\($0) ferry</p>" }.joined()

        // MARK: - Pages

        @Test func typingStaysOnTheSameMatchAndNextStepsThroughThemAll() async throws {
            try await finding(in: five) { browser, _, _ in
                for typed in ["f", "fe", "fer", "ferr", "ferry"] { #expect(await says(browser, typed) == "1 of 5") }
                for place in [2, 3, 4, 5, 1, 2] { #expect(await says(browser, "ferry") == "\(place) of 5") }
                for place in [1, 5, 4] { #expect(await says(browser, "ferry", backwards: true) == "\(place) of 5") }
                #expect(await says(browser, "bus") == "Not found")
                #expect(browser.findCount == nil)
            }
        }

        @Test func aSearchFromTheMiddleOfThePageSaysWhereItIs() async throws {
            try await finding(in: five) { browser, _, page in
                func click(_ id: String) async throws {
                    _ = try await page.callAsyncJavaScript("getSelection().setPosition(document.getElementById(id).firstChild, 0)",
                                                           arguments: ["id": id], contentWorld: .defaultClient)
                }
                try await click("p3")
                #expect(await says(browser, "ferry") == "3 of 5")
                try await click("p5")
                #expect(await says(browser, "ferry") == "5 of 5")
                try await click("p2")
                #expect(await says(browser, "ferry", backwards: true) == "1 of 5")
                // The page loses one: counted afresh.
                _ = try await page.callAsyncJavaScript("document.getElementById('p5').remove()", contentWorld: .defaultClient)
                #expect(await says(browser, "ferry") == "2 of 4")
            }
        }

        @Test func matchesThatTouchAndMatchesInFramesAreEachCounted() async throws {
            try await finding(in: "<p>hello, all llll</p>") { browser, _, _ in
                for place in [1, 2, 3, 4, 5, 6, 7, 8, 1] { #expect(await says(browser, "l") == "\(place) of 8") }
                for place in [8, 7, 6, 5, 4, 3, 2, 1] { #expect(await says(browser, "l", backwards: true) == "\(place) of 8") }
            }
            try await finding(in: "<p>ferry</p><iframe srcdoc='<p>ferry and ferry</p>'></iframe><p>ferry</p>") { browser, _, _ in
                for place in [1, 2, 3, 4, 1] { #expect(await says(browser, "ferry") == "\(place) of 4") }
                for place in [4, 3, 2, 1] { #expect(await says(browser, "ferry", backwards: true) == "\(place) of 4") }
            }
        }

        @Test func pressesFasterThanTheCountStillLandOnTheRightOne() async throws {
            try await finding(in: "<p>llllllll</p>") { browser, _, _ in
                #expect(await says(browser, "l") == "1 of 8")
                for _ in 1...3 { browser.find(backwards: false) }
                #expect(await says(browser, "l") == "5 of 8")
            }
        }

        @Test func aSelectionLostWhileCountingLeavesTheMatchTheSearchWasOn() {
            // The page lets go of it as the find field takes the keyboard: WebKit
            // then calls the first match the next one, and the last the previous.
            #expect(FindCounter.index(total: 5, next: 0, previous: 4, expected: nil, backwards: false) == 0)
            #expect(FindCounter.index(total: 5, next: 0, previous: 4, expected: nil, backwards: true) == 4)
            #expect(FindCounter.index(total: 5, next: 0, previous: 4, expected: 2, backwards: false) == 2)
        }

        @Test func aPageThatLosesMatchesWhileCountingStillGetsAPlaceItHas() {
            // Between WebKit's two answers: the next one was the fifth, and now there are two.
            for expected in [nil, 0, 3, 4] {
                for backwards in [false, true] {
                    let index = FindCounter.index(total: 2, next: 4, previous: nil, expected: expected, backwards: backwards)
                    #expect((0..<2).contains(index))
                }
            }
            #expect(FindCounter.index(total: 2, next: nil, previous: 4, expected: 5, backwards: false) == 1)
        }

        @Test func pastAThousandItOnlySaysThereAreMore() async throws {
            try await finding(in: String(repeating: "<i>ferry</i> ", count: 1000)) { browser, _, _ in
                #expect(await says(browser, "ferry") == "1 of \(1000.formatted())")
                #expect(await says(browser, "ferry", backwards: true) == "\(1000.formatted()) of \(1000.formatted())")
            }
            try await finding(in: String(repeating: "<i>ferry</i> ", count: 1001)) { browser, _, _ in
                #expect(await says(browser, "ferry") == "More than \(1000.formatted())")
                #expect(await says(browser, "ferry", backwards: true) == "More than \(1000.formatted())")
            }
        }

        @Test func theCountGoesWithThePageItWasFor() async throws {
            try await finding(in: five) { browser, tab, page in
                #expect(await says(browser, "ferry") == "1 of 5")
                // Another page in the same tab.
                page.loadHTMLString("<p>ferry</p>", baseURL: URL(string: "https://example.test/next"))
                #expect(await waitUntil { browser.findCount == nil })
                #expect(browser.findVisible)
                #expect(await waitUntil { !page.isLoading })
                #expect(await says(browser, "ferry") == "1 of 1")
                // Reader opens over it, and closes.
                browser.reader = ReaderPage(tabID: tab.id, title: "A", byline: "", site: "", html: "", baseURL: nil)
                #expect(browser.findCount == nil)
                browser.closePageViews(of: tab)
                #expect(await says(browser, "ferry") == "1 of 1")
                // The words go, and the bar.
                browser.findQuery = ""
                browser.find(backwards: false)
                #expect(browser.findCount == nil)
                #expect(await says(browser, "ferry") == "1 of 1")
                browser.findVisible = false
                #expect(browser.findCount == nil)
            }
        }

        @Test func aSearchStillRunningAsTheBarClosesSaysNothingOnceItsBack() async throws {
            try await finding(in: five) { browser, _, _ in
                browser.findQuery = "ferry"
                browser.find(backwards: false)
                browser.findVisible = false
                browser.showFind()
                #expect(await waitUntil(0.5) { browser.findCount != nil } == false)
                #expect(await says(browser, "ferry") != nil)
            }
        }

        @Test func theCountGoesAsAPageIsTranslatedAndAsAPDFChangesViewer() async throws {
            try await finding(in: five) { browser, tab, _ in
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = NSHostingView(rootView: PageNotices(tab: tab, find: true).environment(browser))
                window.contentView?.layoutSubtreeIfNeeded()
                defer {
                    window.contentView = nil
                    window.close()
                }
                func goes(after change: () -> Void) async -> Bool {
                    guard await says(browser, "ferry")?.contains(" of ") == true else { return false }
                    change()
                    return await waitUntil(2) { browser.findCount == nil }
                }
                #expect(await goes { tab.translation = .init(from: .init(identifier: "pt"), to: .init(identifier: "en")) })
                // Searched while the words were still being replaced.
                #expect(await goes { tab.translation?.finished = true })
                tab.pdfViewer = try pdf(["A ferry"])
                _ = await waitUntil(0.3) { false }
                #expect(await goes { tab.pdfViewer = nil })
            }
        }

        @Test func theCountStaysAsThePageNotesHowFarYouScrolled() async throws {
            try await finding(in: five) { browser, tab, page in
                func go(to address: String) async throws {
                    _ = try await page.callAsyncJavaScript("history.replaceState(null, '', address)", arguments: ["address": address], contentWorld: .defaultClient)
                    #expect(await waitUntil { tab.url?.absoluteString.hasSuffix(address) == true })
                }
                try await go(to: "#top")
                #expect(await says(browser, "ferry") == "1 of 5")
                try await go(to: "#p1")
                #expect(browser.findCount?.text == "1 of 5")
                #expect(await says(browser, "ferry") == "2 of 5")
                // Another address is another page, even without a load.
                try await go(to: "/next")
                #expect(browser.findCount == nil)
            }
        }

        @Test func aSearchInAnotherWindowLeavesTheCountAlone() async throws {
            try await finding(in: five) { browser, main, _ in
                let id = browser.openLittle(try #require(URL(string: "about:blank#little")))
                let little = try #require(browser.littleTab(id)?.webView)
                try await show("<p>ferry ferry</p>", in: little)
                browser.activeLittleID = nil
                #expect(await says(browser, "ferry") == "1 of 5")
                browser.activeLittleID = id
                browser.find(backwards: false)
                // Searches answer in turn: one more, seen to finish, comes after it.
                var isAnswered = false
                little.find("ferry", configuration: WKFindConfiguration()) { _ in isAnswered = true }
                #expect(await waitUntil { isAnswered })
                #expect(browser.showsFind(over: main))
                #expect(browser.findCount?.text == "1 of 5")
                // The bar moves there, and starts afresh.
                browser.showFind()
                #expect(browser.findCount == nil)
                #expect(await says(browser, "ferry")?.hasSuffix(" of 2") == true)
            }
        }

        /// Puts a card up in a window and goes through its two ferries.
        @MainActor private func countsTwo(in card: some View, of browser: Browser, _ view: () -> WKWebView?) async throws {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: card.environment(browser))
            window.contentView?.layoutSubtreeIfNeeded()
            defer {
                window.contentView = nil
                window.close()
            }
            let view = try #require(view())
            #expect(await waitUntil {
                (try? await view.callAsyncJavaScript("return document.body.innerText.includes('another')", contentWorld: .defaultClient) as? Bool) == true
            })
            #expect(await says(browser, "ferry") == "1 of 2")
            #expect(await says(browser, "ferry") == "2 of 2")
        }

        @Test func readerAndPageSourceAreCountedOnTheirOwn() async throws {
            try await finding(in: five) { browser, tab, _ in
                let text = "<p>One ferry, another ferry.</p>"
                let article = ReaderPage(tabID: tab.id, title: "Trip", byline: "", site: "", html: text, baseURL: nil)
                browser.reader = article
                try await countsTwo(in: ReaderCard(page: article), of: browser) { browser.readerWebView }
                browser.reader = nil
                let source = SourcePage(tabID: tab.id, url: nil, text: text, truncated: false, live: false)
                browser.source = source
                try await countsTwo(in: SourceCard(page: source), of: browser) { browser.sourceWebView }
                browser.source = nil
                #expect(await says(browser, "ferry") == "1 of 5")
            }
        }

        // MARK: - PDFs and JSON

        private func pdf(_ pages: [String]) throws -> PDFViewerModel {
            let data = NSMutableData()
            var box = CGRect(x: 0, y: 0, width: 600, height: 500)
            let consumer = try #require(CGDataConsumer(data: data as CFMutableData))
            let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
            for text in pages {
                context.beginPDFPage(nil)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                (text as NSString).draw(in: CGRect(x: 20, y: 20, width: 560, height: 460), withAttributes: [.font: NSFont.systemFont(ofSize: 10)])
                NSGraphicsContext.restoreGraphicsState()
                context.endPDFPage()
            }
            context.closePDF()
            let document = try #require(PDFDocument(data: data as Data))
            return PDFViewerModel(document: document, originalData: data as Data, fileName: "trip.pdf", sourceURL: nil)
        }

        @Test func aPDFSaysWhichMatchOfHowMany() async throws {
            let model = try pdf(["A ferry, then a Ferry", "Nothing", "ferry aaaa aaa"])
            func says(_ query: String, backwards: Bool = false) async -> String? {
                var count: FindCount?
                guard model.find(query, backwards: backwards, counted: { count = $0 }) else { return "Not found" }
                _ = await waitUntil { count != nil }
                return count?.text
            }
            for place in [1, 2, 3, 1] { #expect(await says("ferry") == "\(place) of 3") }
            for place in [3, 2, 1] { #expect(await says("ferry", backwards: true) == "\(place) of 3") }
            #expect(await says("bus") == "Not found")
            for place in [1, 2, 3] { #expect(await says("aa") == "\(place) of 3") }

            // A search while the last one is still being counted finds its match,
            // and only the new one's count comes.
            var old: FindCount?
            #expect(model.find("e", backwards: false) { old = $0 })
            #expect(model.find("ferry", backwards: false))
            #expect(await says("ferry") == "2 of 3")
            #expect(old == nil)
        }

        @Test func aPDFThatClosesStopsCounting() throws {
            var model: PDFViewerModel? = try pdf(Array(repeating: "A ferry", count: 50))
            let document = try #require(model?.document)
            #expect(model?.find("ferry", backwards: false) == true)
            #expect(document.isFinding)
            model = nil
            #expect(!document.isFinding)
        }

        @Test func aPDFPastAThousandSaysThereAreMore() async throws {
            let model = try pdf(Array(repeating: String(repeating: "ferry ", count: 300), count: 4))
            var count: FindCount?
            #expect(model.find("ferry", backwards: false) { count = $0 })
            #expect(await waitUntil { count != nil })
            #expect(count?.text == "More than \(1000.formatted())")
            // Counting has stopped: the next search still finds.
            #expect(model.find("ferry", backwards: true))
        }

        @Test func aJSONTreeSaysWhichMatchOfHowMany() async throws {
            let data = Data(#"{"ferry": "Ferry to Lisbon", "stops": ["bus", "ferry"], "many": "aaa"}"#.utf8)
            let model = JSONViewerModel(prepared: JSONViewerModel.prepare(data: data), data: data, fileName: "trip.json", sourceURL: nil)
            func says(_ query: String, backwards: Bool = false) async -> String? {
                var count: FindCount?, found: Bool?
                model.find(query, backwards: backwards, counted: { count = $0 }, done: { found = $0 })
                _ = await waitUntil { found == false || count != nil }
                return found == true ? count?.text : "Not found"
            }
            for place in [1, 2, 3, 1] { #expect(await says("ferry") == "\(place) of 3") }
            for place in [3, 2, 1] { #expect(await says("ferry", backwards: true) == "\(place) of 3") }
            #expect(await says("tram") == "Not found")
            model.clearFind()
            #expect(Set([await says("aa"), await says("aa")]) == ["1 of 2", "2 of 2"])
        }
    }
}

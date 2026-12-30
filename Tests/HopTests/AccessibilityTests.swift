import AppKit
import HopJSON
import PDFKit
import SwiftUI
import Testing
@testable import Hop

extension AllTests {
    /// What VoiceOver says, and what still moves with Reduce Motion on.
    @MainActor @Suite(.serialized) struct AccessibilityTests {
        init() { _ = Scratch.folder }

        private func waitUntil(_ seconds: Double = 3, _ condition: @MainActor () -> Bool) async -> Bool {
            let end = Date.now.addingTimeInterval(seconds)
            while Date.now < end {
                if condition() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return condition()
        }

        /// `view` in a window of its own, out of sight, for as long as `body` runs.
        private func hosting<Content: View>(_ view: Content, width: CGFloat = 900,
                                            _ body: @MainActor (NSWindow) async throws -> Void) async rethrows {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 300),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.alphaValue = 0
            window.orderBack(nil)
            defer {
                window.contentView = nil
                window.close()
            }
            try await body(window)
        }

        /// Waits for `condition` to hold two looks in a row, as a change made
        /// before SwiftUI is done with the last one joins its animation.
        private func settles(in window: NSWindow, _ condition: @MainActor () -> Bool) async -> Bool {
            var held = 0
            return await waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                held = condition() ? held + 1 : 0
                return held > 1
            }
        }

        // MARK: - Spoken names

        /// SwiftUI only names things once an assistive app is there, as this flag says.
        private func assisted(_ on: Bool) {
            _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                              with: NSNumber(value: on), with: "AXEnhancedUserInterface")
        }

        /// The names VoiceOver reads for the buttons in `window`.
        private func spokenButtons(in window: NSWindow) -> [String] {
            func value(_ element: NSObject, _ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
            }
            func names(in element: NSObject, depth: Int = 0) -> [String] {
                guard depth < 40 else { return [] }
                let children = (value(element, "accessibilityChildren") as? [NSObject] ?? []).flatMap { names(in: $0, depth: depth + 1) }
                guard let role = value(element, "accessibilityRole") as? String,
                      [NSAccessibility.Role.button, .menuButton, .popUpButton].map(\.rawValue).contains(role) else { return children }
                // A menu's name is its title.
                let spoken = ["accessibilityLabel", "accessibilityTitle"].compactMap { value(element, $0) as? String }
                return [spoken.first { !$0.isEmpty } ?? ""] + children
            }
            return window.contentView.map { names(in: $0) } ?? []
        }

        /// Checks every button has its name, and none a symbol's own.
        private func expectSpoken<Content: View>(_ names: [String], not symbols: [String] = [], in view: Content, width: CGFloat = 900,
                                                 sourceLocation: SourceLocation = #_sourceLocation) async {
            assisted(true)
            defer { assisted(false) }
            await hosting(view, width: width) { window in
                _ = await waitUntil(1) { Set(names).isSubset(of: spokenButtons(in: window)) }
                let spoken = spokenButtons(in: window)
                for name in names { #expect(spoken.contains(name), "\(spoken)", sourceLocation: sourceLocation) }
                for symbol in symbols { #expect(!spoken.contains(symbol), "\(spoken)", sourceLocation: sourceLocation) }
            }
        }

        @Test func sidebarButtonsAreNamedForWhatTheyDo() async {
            let browser = Scratch.browser()
            for (address, site) in [("https://example.test/", "Site Settings"), ("http://example.test/", "Not Secure, Site Settings")] {
                let tab = browser.newTab(nil)
                tab.url = URL(string: address)
                await expectSpoken([site, "Downloads"], not: ["Lock", "Globe", "Arrow Down Circle"],
                                   in: HStack { AddressPill(); DownloadsButton() }.environment(browser))
                browser.close(tab)
            }
        }

        @Test func aFinishedDownloadOffersToShowItInFinder() async {
            let item = DownloadItem(filename: "list.pdf")
            item.state = .finished
            item.destination = Scratch.folder.appendingPathComponent("list.pdf")
            await expectSpoken(["Show in Finder"], in: DownloadRow(downloads: Scratch.browser().downloads, item: item))
        }

        @Test func pdfToolbarButtonsAreNamedForWhatTheyDo() async {
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            defer { browser.close(tab) }
            let document = PDFDocument()
            document.insert(PDFPage(), at: 0)
            let pdf = PDFViewerModel(document: document, originalData: Data(), fileName: "a.pdf", sourceURL: nil)
            await expectSpoken(["Previous Page", "Next Page", "Zoom Out (⌘−)", "Zoom In (⌘+)", "Fit Width", "Rotate Clockwise",
                                "Download PDF", "Open in Preview"], in: PDFChrome(tab: tab, pdf: pdf).environment(browser))
        }

        @Test func jsonToolbarButtonsAreNamedForWhatTheyDo() async {
            let browser = Scratch.browser()
            let tab = browser.newTab(nil)
            defer { browser.close(tab) }
            let data = Data(#"{"a": [1, 2]}"#.utf8)
            let json = JSONViewerModel(prepared: JSONViewerModel.prepare(data: data), data: data, fileName: "a.json", sourceURL: nil)
            await expectSpoken(["Collapse All", "Expand All", "Copy", "Download JSON"], in: JSONChrome(tab: tab, json: json).environment(browser))
        }

        @Test func aProfilesTrashButtonSaysWhichProfileItDeletes() async {
            let row = ProfileRow(profile: Profile(id: UUID(), name: "Work")) {}
            await expectSpoken(["Delete Work"], not: ["Trash", "Delete"], in: row.environment(Scratch.browser()))
        }

        @Test func aPagesQuestionIsReadOut() async {
            let browser = Scratch.browser()
            defer { Spoken.heard = nil }
            var said: [String] = []
            Spoken.heard = { said.append($0) }
            let kinds: [(PageQuestion.Kind, String)] = [
                (.capture(.camera), "Allow example.test to use your camera?"),
                (.download(name: "list.pdf"), "Allow example.test to download files?"),
            ]
            for (kind, title) in kinds {
                said = []
                let question = PageQuestion(tabID: UUID(), site: "example.test", kind: kind, remembers: true)
                await hosting(QuestionCard(question: question).environment(browser)) { _ in
                    #expect(await waitUntil { !said.isEmpty })
                    #expect(said == [title])
                }
            }
        }

        // MARK: - Reduce Motion

        /// Notes the animation each change arrives with.
        private struct Probe: View {
            final class Turns { var count = 0 }
            let browser: Browser
            let turns = Turns()
            let ready: () -> Void
            let seen: (Animation?) -> Void

            var body: some View {
                let shown = browser.visibleSplit?.tabs.map(\.id) ?? []
                let state = "\(browser.sidebarVisible) \(browser.sidebarPeeking) \(browser.peek?.id.uuidString ?? "") \(shown)"
                // Another size each time, so there's always something to move.
                let _ = turns.count += 1
                Color.clear
                    .frame(width: CGFloat(turns.count))
                    .transaction(value: state) { seen($0.animation) }
                    .onAppear(perform: ready)
            }
        }

        /// The animations `change` runs with.
        private func animations(in browser: Browser, _ change: () -> Void) async -> [Animation?] {
            var seen: [Animation?] = [], isUp = false
            await hosting(Probe(browser: browser, ready: { isUp = true }) { seen.append($0) }) { window in
                _ = await waitUntil(1) {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return isUp
                }
                seen = []
                change()
                _ = await waitUntil(1) {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return !seen.isEmpty
                }
            }
            return seen
        }

        @Test(arguments: [false, true]) func theSidebarPeekAndSplitsOnlySlideWithoutReduceMotion(reduced: Bool) async throws {
            defer { Motion.testReduceMotion = nil; Motion.testLowPower = nil }
            Motion.testReduceMotion = reduced
            Motion.testLowPower = false
            let browser = Scratch.browser()
            let first = browser.newTab(URL(string: "about:blank#1"))
            let second = browser.newTab(URL(string: "about:blank#2"))
            let third = browser.newTab(URL(string: "about:blank#3"))
            defer { browser.library.teardownForTests() }
            browser.select(first)

            func check(_ name: String, _ durations: Double..., reducedTo calm: Animation? = nil, _ change: () -> Void) async {
                let seen = await animations(in: browser, change)
                #expect(!seen.isEmpty, "\(name) changed nothing")
                let expected = reduced ? [calm] : durations.map { .snappy(duration: $0) }
                #expect(seen.allSatisfy(expected.contains), "\(name): \(seen)")
            }
            await check("hide the sidebar", 0.25) { browser.toggleSidebar() }
            await check("peek the sidebar", 0.22) { browser.peekSidebar() }
            await check("keep the sidebar", 0.25) { browser.toggleSidebar() }
            await check("open a peek", 0.22, reducedTo: Motion.fade) { browser.peek(URL(string: "about:blank#peek")!, from: first) }
            // One inside the other: either may be the one a view arrives with.
            await check("keep a peek in a split", 0.22, 0.25) { browser.keepPeekInSplit() }
            await check("add a pane", 0.25) { browser.openInSplit(second, placement: .trailing) }
            await check("swap panes", 0.22) { browser.swapPanes() }
            await check("take a pane out", 0.25) { browser.separatePane(second) }
            browser.select(first)
            await check("end a split", 0.25) { browser.separateSplit() }
        }

        /// The panes themselves, whatever animations of their own they have.
        @Test func panesDontPassThroughAnywhereWithReduceMotion() async throws {
            defer { Motion.testReduceMotion = nil }
            Motion.testReduceMotion = true
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let first = browser.newTab(URL(string: "about:blank#1")), second = browser.newTab(URL(string: "about:blank#2"))
            browser.select(first)
            try await hosting(ContentPane().environment(browser).environment(TabDragSession())) { window in
                @MainActor func place(_ tab: BrowserTab) -> CGRect {
                    tab.webView.map { $0.convert($0.bounds, to: nil) } ?? .zero
                }
                // The widths `pane` has from here on, but for its first and last.
                @MainActor func passes(_ pane: BrowserTab, _ change: @MainActor () -> Void) async -> [CGFloat] {
                    let before = place(pane).width
                    change()
                    var widths: [CGFloat] = []
                    _ = await waitUntil {
                        window.contentView?.layoutSubtreeIfNeeded()
                        widths.append(place(pane).width)
                        return widths.count > 15
                    }
                    let after = place(pane).width
                    #expect(after != before)
                    return widths.filter { abs($0 - before) >= 1 && abs($0 - after) >= 1 }
                }
                try #require(await settles(in: window) { place(first).width > 0 })
                #expect(await passes(first) { browser.openInSplit(second, beside: first, placement: .trailing) } == [])

                // A peek kept as a tab of its own takes the split's place.
                browser.peek(URL(string: "about:blank#peek")!, from: first)
                try #require(await settles(in: window) { browser.peek?.webView?.window === window })
                #expect(await passes(first) { browser.keepPeek() } == [])
            }
        }

        // MARK: - Naming a folder

        /// Hears each change of name in the same pass as the sidebar does.
        private struct NamingListener: View {
            let browser: Browser
            let heard: (UUID?) -> Void

            var body: some View {
                Color.clear.onChange(of: browser.renamingFolderID) { heard($1) }
            }
        }

        @Test func aHiddenSidebarShowsWhileAFolderIsNamed() async throws {
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let session = TabDragSession()
            var heard: UUID?
            let sidebar = PlacedSidebar(liveWidth: .constant(nil))
                .background { NamingListener(browser: browser) { heard = $0 } }
                .environment(browser).environment(session)
            try await hosting(sidebar) { window in
                // Its frame is reported only while it's in view, as drops into it need.
                @MainActor func shows(_ inView: Bool) async -> Bool {
                    await settles(in: window) { inView ? session.sidebarFrame.minX == 0 && session.sidebarFrame.width > 0 : session.sidebarFrame == .zero }
                }
                @MainActor func startNaming() async throws {
                    browser.newFolder()
                    try #require(browser.renamingFolderID != nil)
                    try #require(await settles(in: window) { heard == browser.renamingFolderID })
                }
                @MainActor func stopNaming() async throws {
                    browser.renamingFolderID = nil
                    try #require(await settles(in: window) { heard == nil })
                }
                try #require(await shows(true))

                // One that was there all along stays.
                try await startNaming()
                try await stopNaming()
                #expect(browser.sidebarVisible)

                // A hidden one comes back, and hides once it's named or called off.
                browser.toggleSidebar()
                try #require(await shows(false))
                try await startNaming()
                #expect(browser.sidebarVisible)
                #expect(await shows(true))
                browser.renameFolder(try #require(browser.renamingFolderID), to: "Trips")
                #expect(await shows(false))
                #expect(!browser.sidebarVisible)
                try await startNaming()
                #expect(browser.sidebarVisible)
                try await stopNaming()
                #expect(!browser.sidebarVisible)

                // Hidden and shown by you meanwhile, it stays.
                try await startNaming()
                browser.toggleSidebar()
                try #require(await shows(false))
                browser.toggleSidebar()
                try #require(await shows(true))
                try await stopNaming()
                #expect(browser.sidebarVisible)

                // One that's already out over the page stays as it is.
                browser.toggleSidebar()
                try #require(await shows(false))
                browser.peekSidebar()
                try #require(await shows(true))
                try await startNaming()
                #expect(!browser.sidebarVisible)
                #expect(browser.sidebarPeeking)
                try await stopNaming()

                // Unless something carried out of it slid it away.
                session.peekSlidOut = true
                try #require(await shows(false))
                try await startNaming()
                #expect(await shows(true))
            }
        }
    }
}

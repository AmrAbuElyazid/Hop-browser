import AppKit
import PDFKit
import SwiftUI
import Testing
@testable import Hop

extension AllTests {
    /// The bars over a PDF and a JSON file, drawn in a window off screen.
    @MainActor @Suite(.serialized) struct ViewerBarTests {
        /// Waits for SwiftUI to catch up, up to five seconds.
        private func eventually(_ holds: () -> Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(5)
            while !holds() {
                guard ContinuousClock.now < deadline else { return false }
                try await Task.sleep(for: .milliseconds(10))
            }
            return true
        }

        /// Waits until SwiftUI has drawn what changed: it does so as the main
        /// run loop is about to wait, before an observer ordered last.
        private static func redraw() async {
            await withCheckedContinuation { done in
                let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, .max) { _, _ in
                    done.resume()
                }
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }

        // MARK: PDF

        /// A 20-page PDF in Hop's viewer.
        private final class PDF {
            let model: PDFViewerModel
            let window: NSWindow
            private let browser = Scratch.browser()
            private let page: PageView

            init() throws {
                let document = PDFDocument()
                for index in 0..<20 {
                    let image = NSImage(size: NSSize(width: 400, height: 500), flipped: false) { rect in
                        NSColor.white.setFill()
                        rect.fill()
                        return true
                    }
                    document.insert(try #require(PDFPage(image: image)), at: index)
                }
                model = PDFViewerModel(document: document, originalData: Data(), fileName: "long.pdf", sourceURL: nil)
                let bounds = NSRect(x: 0, y: 0, width: 800, height: 600)
                window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                page = PageView(frame: bounds, configuration: .forTests)
                let content = NSView(frame: bounds)
                let tab = BrowserTab(spaceID: browser.currentSpace.id, url: nil)
                // Held by the tab, or PageLife would sweep it away.
                tab.webView = page
                browser.tabs[tab.id] = tab
                let chrome = NSHostingView(rootView: PDFChrome(tab: tab, pdf: model).environment(browser))
                chrome.frame = bounds
                content.addSubview(page)
                page.addSubview(PDFViewerContainer(model: model, host: page))
                content.addSubview(chrome)
                window.contentView = content
            }

            /// Partway down page 10.
            func open(_ test: ViewerBarTests) async throws {
                // As Hop does every so often, and soon after a window closes.
                PageLife.sweep()
                #expect(try await test.eventually { self.model.pdfView?.frame.width == 800 && self.field != nil })
                model.pdfView?.go(to: PDFDestination(page: try #require(model.document.page(at: 9)), at: NSPoint(x: 0, y: 250)))
                #expect(try await test.eventually { self.model.pageIndex == 9 && self.field?.stringValue == "10" })
            }

            var field: FocusTextField? {
                func search(_ view: NSView) -> FocusTextField? {
                    if let field = view as? FocusTextField { return field }
                    return view.subviews.lazy.compactMap(search).first
                }
                return window.contentView.flatMap(search)
            }

            /// How far down the file the view is.
            var place: CGFloat? { model.pdfView?.documentView?.visibleRect.minY }

            func edit() throws -> NSTextView {
                let field = try #require(field)
                #expect(window.makeFirstResponder(field))
                return try #require(field.currentEditor() as? NSTextView)
            }

            /// Types over the page number, then lets SwiftUI see it, as it
            /// does between one key and the next.
            func type(_ text: String) async throws -> NSTextView {
                let editor = try edit()
                editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                await ViewerBarTests.redraw()
                #expect(editor.string == text)
                return editor
            }

            func close() {
                model.container?.detach()
                page.closePage()
                window.close()
                browser.library.teardownForTests()
            }
        }

        @Test func leavingThePageNumberUntouchedKeepsYourPlace() async throws {
            let pdf = try PDF()
            defer { pdf.close() }
            try await pdf.open(self)
            let place = try #require(pdf.place)
            _ = try pdf.edit()
            #expect(pdf.window.makeFirstResponder(nil))
            #expect(pdf.model.pageIndex == 9)
            #expect(pdf.place == place)
            try pdf.edit().doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(pdf.model.pageIndex == 9)
            #expect(pdf.place == place)
        }

        @Test func typingThePageYouAreOnGoesToItsTop() async throws {
            let pdf = try PDF()
            defer { pdf.close() }
            try await pdf.open(self)
            let place = try #require(pdf.place)
            let editor = try await pdf.type("10")
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(pdf.model.pageIndex == 9)
            let typed = try #require(pdf.place)
            #expect(typed != place)
            pdf.model.go(toPage: 9)
            #expect(pdf.place == typed)
        }

        @Test func arrowKeysInThePageNumberTurnItWithThePages() async throws {
            let pdf = try PDF()
            defer { pdf.close() }
            try await pdf.open(self)
            let editor = try pdf.edit()
            for _ in 0..<3 { editor.doCommand(by: #selector(NSResponder.moveDown(_:))) }
            #expect(pdf.model.pageIndex == 12)
            #expect(try await eventually { editor.string == "13" })
            editor.doCommand(by: #selector(NSResponder.moveUp(_:)))
            #expect(pdf.model.pageIndex == 11)
            #expect(try await eventually { editor.string == "12" })
            // A number half typed isn't lost to the page moving by itself.
            editor.insertText("4", replacementRange: NSRange(location: 0, length: 2))
            pdf.model.go(toPage: 14)
            await Self.redraw()
            #expect(editor.string == "4")
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(pdf.model.pageIndex == 3)
            #expect(try await eventually { pdf.field?.stringValue == "4" })
        }

        @Test func undoAfterAnArrowKeyBringsBackWhatWasTyped() async throws {
            let pdf = try PDF()
            defer { pdf.close() }
            try await pdf.open(self)
            let editor = try pdf.edit()
            editor.insertText("7", replacementRange: NSRange(location: 2, length: 0))
            await Self.redraw()
            editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
            #expect(try await eventually { editor.string == "11" })
            await Self.redraw()
            let undo = try #require(editor.undoManager)
            undo.undo()
            await Self.redraw()
            #expect(editor.string == "107")
            undo.undo()
            await Self.redraw()
            #expect(editor.string == "10")
        }

        @Test func escapeDropsTheNumberBeingTyped() async throws {
            let pdf = try PDF()
            defer { pdf.close() }
            try await pdf.open(self)
            let place = try #require(pdf.place)
            let editor = try await pdf.type("3")
            editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            #expect(pdf.window.firstResponder === pdf.model.pdfView)
            #expect(try await eventually { pdf.field?.stringValue == "10" })
            #expect(pdf.model.pageIndex == 9)
            #expect(pdf.place == place)
        }

        @Test func arrowKeysPastEitherEndKeepYourPlace() async throws {
            let pdf = try PDF()
            defer { pdf.close() }
            try await pdf.open(self)
            for (page, key) in [(0, #selector(NSResponder.moveUp(_:))), (19, #selector(NSResponder.moveDown(_:)))] {
                pdf.model.pdfView?.go(to: PDFDestination(page: try #require(pdf.model.document.page(at: page)), at: NSPoint(x: 0, y: 250)))
                #expect(try await eventually { pdf.model.pageIndex == page })
                let place = try #require(pdf.place)
                try pdf.edit().doCommand(by: key)
                #expect(pdf.model.pageIndex == page)
                #expect(pdf.place == place)
                #expect(pdf.window.makeFirstResponder(nil))
            }
        }

        @Test func aPageNumberThatIsNoneGoesBackToTheRealOne() async throws {
            let pdf = try PDF()
            defer { pdf.close() }
            try await pdf.open(self)
            for typed in ["abc", "0", ""] {
                _ = try await pdf.type(typed)
                #expect(pdf.window.makeFirstResponder(nil))
                #expect(try await eventually { pdf.field?.stringValue == "10" }, "after typing “\(typed)”")
                #expect(pdf.model.pageIndex == 9)
            }
            // Past the end is the last page, and says so.
            for _ in 0..<2 {
                let editor = try await pdf.type("99")
                editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                #expect(try await eventually { pdf.field?.stringValue == "20" })
                #expect(pdf.model.pageIndex == 19)
            }
        }

        @Test func thumbnailsOpenAtThePageYouAreOn() async throws {
            let pdf = try PDF()
            defer { pdf.close() }
            try await pdf.open(self)
            pdf.model.setSidebar(.pages)
            let sidebar = CGRect(x: 0, y: PDFViewerModel.barHeight, width: PDFViewerModel.sidebarWidth, height: 600 - PDFViewerModel.barHeight)
            #expect(try await eventually { DebugLabels.frames["pdf-thumb:10"].map(sidebar.contains) ?? false })
        }

        // MARK: JSON

        @Test func aDeepPathLeavesTheButtonsInView() async throws {
            let data = Data(#"""
            {"trip": {"days": [{"bookings": {"restaurants": [{"reservation": {"confirmation": {"reference": "LX-2048"}}}]}}]}}
            """#.utf8)
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let json = JSONViewerModel(prepared: JSONViewerModel.prepare(data: data), data: data, fileName: "trip.json", sourceURL: nil)
            json.select(json.node(atPath: "trip/days/0/bookings/restaurants/0/reservation/confirmation/reference"))
            #expect(json.crumbs.count == 10)
            let tab = BrowserTab(spaceID: browser.currentSpace.id, url: nil)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 752, height: 400),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = NSHostingView(rootView: JSONChrome(tab: tab, json: json).environment(browser))
            // A page at the default width, the smallest window's, and panes of a split.
            var namesShown: [Int] = []
            for width in [752, 512, 380, 260] as [CGFloat] {
                window.setContentSize(NSSize(width: width, height: 400))
                let bar = CGRect(x: 0, y: 0, width: width, height: JSONViewerModel.barHeight)
                let isAllInView = try await eventually {
                    DebugLabels.frames["json-chrome"]?.width == width
                        && ["json-mode", "json-crumb-last", "json-actions"].allSatisfy { label in
                            DebugLabels.frames[label].map { bar.contains($0) && $0.width > 20 } ?? false
                        }
                }
                #expect(isAllInView, "\(width): \(DebugLabels.frames.filter { $0.key.hasPrefix("json-") })")
                await Self.redraw()
                namesShown.append(DebugLabels.frames.keys.count { $0.hasPrefix("json-crumb:") } + 1)
            }
            // The root and the last four, then fewer, then the last alone.
            #expect(namesShown.first == 5)
            #expect(namesShown.last == 1)
            #expect(namesShown == namesShown.sorted(by: >), "\(namesShown)")
        }
    }
}

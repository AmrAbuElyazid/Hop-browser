import AppKit
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Who may give a page the keyboard: Hop, never the page itself. (And you,
    /// with a click, which only a window on screen takes: page-focus.hop.)
    @MainActor @Suite(.serialized) struct PageFocusTests {
        init() { _ = Scratch.folder }

        /// A window with a text field of Hop's above a page that focuses its
        /// own field as it loads, and again whenever it's asked to.
        private struct Fixture {
            let window: NSWindow
            let field = NSTextField(frame: NSRect(x: 0, y: 370, width: 600, height: 30))
            let page: WKWebView

            init() throws {
                window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                // Not a PageView: with no tab to own it, PageLife would sweep it away.
                page = WebFactory.prepare(WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 370), configuration: .forTests))
                let content = try #require(window.contentView)
                content.addSubview(page)
                content.addSubview(field)
            }

            func load() async throws {
                page.loadHTMLString("""
                    <input id="own" autofocus style="position: fixed; inset: 0; width: 100%; height: 100%">
                    <script>onload = () => { own.focus(); document.title = "ready" }</script>
                    """, baseURL: nil)
                let end = Date.now.addingTimeInterval(10)
                while page.title != "ready", Date.now < end { try await Task.sleep(for: .milliseconds(30)) }
                try #require(page.title == "ready")
                try await settle()
            }

            /// Asks the page to answer, twice: what it asked of the window
            /// before that has arrived by then.
            func settle() async throws {
                for _ in 0..<2 { _ = try await page.evaluateJavaScript("1") }
                try await Task.sleep(for: .milliseconds(100))
            }

            func close() {
                page.removeFromSuperview()
                page.closePage()
                window.close()
            }
        }

        @Test func aPageCantTakeTheKeyboard() async throws {
            let fixture = try Fixture()
            defer { fixture.close() }
            #expect(fixture.window.makeFirstResponder(fixture.field))
            // As it loads, and at any time later.
            try await fixture.load()
            #expect(fixture.field.currentEditor() != nil)
            _ = try await fixture.page.evaluateJavaScript("own.blur(); own.focus(); own.select(); 1")
            try await fixture.settle()
            #expect(fixture.field.currentEditor() != nil)
        }

        @Test func hopGivesItToThePage() async throws {
            let fixture = try Fixture()
            defer { fixture.close() }
            #expect(fixture.window.makeFirstResponder(fixture.field))
            try await fixture.load()

            // Hop, as it does when the command bar closes.
            #expect(fixture.window.makeFirstResponder(fixture.page))
            #expect(fixture.window.firstResponder === fixture.page)
            // It keeps it, whatever it focuses, and that's where typing goes.
            _ = try await fixture.page.evaluateJavaScript("own.blur(); own.focus(); 1")
            try await fixture.settle()
            #expect(fixture.window.firstResponder === fixture.page)
            #expect(try await fixture.page.evaluateJavaScript("document.activeElement.id") as? String == "own")
        }
    }
}

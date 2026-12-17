import AppKit
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Which presses on a page count as selecting text, with real mouse events.
    @MainActor @Suite(.serialized) struct CopyOnSelectTests {
        private final class Ear: NSObject, WKScriptMessageHandler {
            var heard = 0
            /// The mouse event the page handled last.
            var handled: String?
            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
                if message.name == "handled" { handled = message.body as? String } else { heard += 1 }
            }
        }

        /// A page in a window off screen, one 40-point row per element.
        private final class Page {
            let ear = Ear()
            let webView: WKWebView
            let window: NSWindow
            private var eventNumber = 0
            private var timestamp = 0.0

            init(_ rows: String) async throws {
                _ = Scratch.browser()
                let configuration = WKWebViewConfiguration.forTests
                // A window that's never on screen is a hidden one to WebKit, which would
                // stop the page after some seconds, with a slow test's events unheard.
                configuration.preferences.inactiveSchedulingPolicy = .none
                configuration.userContentController.add(ear, contentWorld: .defaultClient, name: CopyOnSelect.handlerName)
                configuration.userContentController.addUserScript(CopyOnSelect.script)
                // After Hop's script, so what that says about an event arrives first.
                configuration.userContentController.add(ear, contentWorld: .defaultClient, name: "handled")
                configuration.userContentController.addUserScript(WKUserScript(source: """
                    for (const type of ['mousedown', 'mousemove', 'mouseup'])
                      window.addEventListener(type, () => webkit.messageHandlers.handled.postMessage(type), true);
                    """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
                webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
                window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = webView
                webView.loadHTMLString("""
                    <style>body { margin: 0; font: 16px monospace }
                    body > * { display: block; box-sizing: border-box; width: 600px; height: 40px; margin: 0; border: 0; padding: 0 }</style>
                    \(rows)<script>window.ready = true</script>
                    """, baseURL: URL(string: "https://select.test/"))
                for _ in 0..<500 where webView.isLoading { try await Task.sleep(for: .milliseconds(20)) }
                try #require(!webView.isLoading)
                // Drawn once, so a press finds what's under it.
                _ = try await webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 100))", contentWorld: .defaultClient)
            }

            /// Sends a mouse event, and waits until the page has handled it. However slow
            /// that is, events say they're 50 ms apart from the press on: pressing on
            /// selected text for 150 ms before moving drags the text instead of selecting.
            /// A press is never stamped before the event ahead of it, which a quick one
            /// sent straight after the last would otherwise be.
            private func send(_ type: NSEvent.EventType, _ x: Double, row: Int, count: Int) async throws {
                eventNumber += 1
                timestamp = type == .leftMouseDown
                    ? max(ProcessInfo.processInfo.systemUptime, timestamp + 0.05) : timestamp + 0.05
                ear.handled = nil
                let event = try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: 400 - Double(row) * 40 - 10), modifierFlags: [],
                    timestamp: timestamp, windowNumber: window.windowNumber, context: nil,
                    eventNumber: eventNumber, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1))
                let name: String
                switch type {
                case .leftMouseDown: name = "mousedown"; webView.mouseDown(with: event)
                case .leftMouseUp: name = "mouseup"; webView.mouseUp(with: event)
                default: name = "mousemove"; webView.mouseDragged(with: event)
                }
                for _ in 0..<1000 where ear.handled != name { try await Task.sleep(for: .milliseconds(10)) }
                try #require(ear.handled == name)
            }

            /// How many times a drag along a row was heard as selecting.
            func drag(row: Int, from start: Double = 12, to end: Double = 90) async throws -> Int {
                let before = ear.heard
                try await send(.leftMouseDown, start, row: row, count: 1)
                try await send(.leftMouseDragged, (start + end) / 2, row: row, count: 1)
                try await send(.leftMouseDragged, end, row: row, count: 1)
                try await send(.leftMouseUp, end, row: row, count: 1)
                return ear.heard - before
            }

            /// The same, for clicks in one place.
            func click(row: Int, times: Int = 1, at x: Double = 20) async throws -> Int {
                let before = ear.heard
                for count in 1...times {
                    try await send(.leftMouseDown, x, row: row, count: count)
                    try await send(.leftMouseUp, x, row: row, count: count)
                }
                return ear.heard - before
            }
        }

        @Test func draggingOverTextAndDoubleClickingAWordCount() async throws {
            let page = try await Page("<p>alpha beta gamma</p>")
            defer { page.window.close() }
            // Checked together, so a failure says what each one counted: one that's
            // missed, counted twice or heard late. An awaited call in #expect doesn't.
            let heard = try await [
                page.drag(row: 0),
                // The same text again, from just outside it.
                page.drag(row: 0, from: 8),
                page.click(row: 0, times: 2),
                // The word, then the paragraph.
                page.click(row: 0, times: 3),
            ]
            #expect(heard == [1, 1, 1, 2])
        }

        @Test func aPlainClickNeverCounts() async throws {
            let page = try await Page("""
                <p>alpha beta gamma</p>
                <p onmousedown="getSelection().selectAllChildren(this); event.preventDefault()">selected by the page</p>
                """)
            defer { page.window.close() }
            #expect(try await page.click(row: 0) == 0)
            _ = try await page.drag(row: 0)
            // Inside what's selected, which is still selected as the button comes up.
            #expect(try await page.click(row: 0) == 0)
            #expect(try await page.click(row: 1) == 0)
        }

        @Test func anOldSelectionIsNotCopiedAgainByADragElsewhere() async throws {
            let page = try await Page("""
                <p>alpha beta gamma</p>
                <p onmousedown="event.preventDefault()">a slider</p>
                """)
            defer { page.window.close() }
            #expect(try await page.drag(row: 0) == 1)
            #expect(try await page.drag(row: 1) == 0)
        }

        @Test func selectingNoTextDoesNotCount() async throws {
            let page = try await Page("<p style='white-space: pre'>alpha          </p>")
            defer { page.window.close() }
            #expect(try await page.drag(row: 0, from: 70, to: 120) == 0)
        }

        @Test func textFieldsAndEditorsAreLeftAlone() async throws {
            let page = try await Page("""
                <input value="alpha beta gamma">
                <textarea>alpha beta gamma</textarea>
                <div contenteditable>alpha beta gamma</div>
                """)
            defer { page.window.close() }
            for row in 0...2 {
                #expect(try await page.drag(row: row) == 0)
                #expect(try await page.click(row: row, times: 2) == 0)
            }
        }

        @Test func aCodeEditorWithItsTextInAHiddenFieldIsLeftAlone() async throws {
            // As Monaco and CodeMirror 5 do: the lines are drawn, and what's
            // selected in them goes into a field out of sight.
            let page = try await Page("""
                <p onmousedown="event.preventDefault(); buffer.focus()" onmousemove="buffer.select()">let alpha = beta</p>
                <textarea id="buffer" style="position: absolute; left: -999px">let alpha = beta</textarea>
                <div id="host"></div>
                <script>
                  const root = host.attachShadow({ mode: 'open' })
                  root.innerHTML = '<span>let alpha = beta</span><textarea style="position: absolute; left: -999px">let alpha = beta</textarea>'
                  const [line, field] = root.children
                  line.onmousedown = (event) => { event.preventDefault(); field.focus() }
                  line.onmousemove = () => field.select()
                </script>
                """)
            defer { page.window.close() }
            #expect(try await page.drag(row: 0) == 0)
            #expect(try await page.webView.evaluateJavaScript("document.activeElement.id") as? String == "buffer")
            // The same inside a web component.
            #expect(try await page.drag(row: 1) == 0)
            #expect(try await page.webView.evaluateJavaScript("host.shadowRoot.activeElement?.tagName") as? String == "TEXTAREA")
        }

        @Test func textInFramesAndWebComponentsCounts() async throws {
            let page = try await Page("""
                <iframe srcdoc="<body style='margin:0;font:16px monospace'>alpha beta gamma</body>"></iframe>
                <div id="host"></div>
                <script>host.attachShadow({ mode: 'open' }).innerHTML = '<span>alpha beta gamma</span> <input value="alpha beta">'</script>
                """)
            defer { page.window.close() }
            #expect(try await page.drag(row: 0) == 1)
            #expect(try await page.drag(row: 1) == 1)
            #expect(try await page.drag(row: 1, from: 190, to: 260) == 0)
        }

        @Test func itIsOffUntilTurnedOnAndThenKept() throws {
            func decode(_ json: String) throws -> AppSettings { try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8)) }
            #expect(try decode("{}").copyOnSelect == false)
            var settings = AppSettings()
            settings.copyOnSelect = true
            #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).copyOnSelect)
        }
    }
}

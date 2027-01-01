import AppKit
import Darwin
import Foundation
import PDFKit
import Testing
import WebKit
@testable import HopAgent

// MARK: - Minimal Loopback HTTP Test Server

private nonisolated final class LoopbackHTTPServer: @unchecked Sendable {
    struct Response: Sendable {
        let status: Int
        let contentType: String
        let extraHeaders: [String: String]
        let delayMs: Int
        let body: Data

        static func html(_ text: String, status: Int = 200, headers: [String: String] = [:], delayMs: Int = 0) -> Response {
            Response(status: status, contentType: "text/html; charset=utf-8", extraHeaders: headers, delayMs: delayMs, body: Data(text.utf8))
        }

        static func json(_ text: String, status: Int = 200) -> Response {
            Response(status: status, contentType: "application/json; charset=utf-8", extraHeaders: [:], delayMs: 0, body: Data(text.utf8))
        }

        static func redirect(to location: String) -> Response {
            Response(status: 302, contentType: "text/plain", extraHeaders: ["Location": location], delayMs: 0, body: Data())
        }
    }

    private let listenFD: Int32
    let port: UInt16
    private let queue = DispatchQueue(label: "sh.amr.hop.test.http", attributes: .concurrent)
    private let routes: @Sendable (String) -> Response
    private var source: DispatchSourceRead?

    init(routes: @escaping @Sendable (String) -> Response) throws {
        self.routes = routes
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AgentError.internalError("test http socket failed") }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            throw AgentError.internalError("test http bind failed")
        }

        var assigned = sockaddr_in()
        var assignedLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &assigned) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &assignedLen)
            }
        }
        self.port = UInt16(bigEndian: assigned.sin_port)
        self.listenFD = fd

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw AgentError.internalError("test http listen failed")
        }

        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptAll() }
        src.setCancelHandler { Darwin.close(fd) }
        self.source = src
        src.resume()
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    func stop() {
        source?.cancel()
        source = nil
    }

    private func acceptAll() {
        while true {
            var peer = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listenFD, $0, &len) }
            }
            if cfd < 0 { break }
            // On macOS, accept() inherits O_NONBLOCK from listenFD; clear it for blocking HTTP read/write.
            let cflags = fcntl(cfd, F_GETFL, 0)
            if cflags >= 0 { _ = fcntl(cfd, F_SETFL, cflags & ~O_NONBLOCK) }
            var one: Int32 = 1
            _ = setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            queue.async { [routes] in
                defer { Darwin.close(cfd) }
                var buf = [UInt8](repeating: 0, count: 8192)
                let n = Darwin.read(cfd, &buf, buf.count)
                guard n > 0 else { return }
                let req = String(decoding: buf[0..<n], as: UTF8.self)
                let firstLine = req.split(separator: "\r\n", maxSplits: 1).first ?? ""
                let parts = firstLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : "/"
                let resp = routes(path)
                if resp.delayMs > 0 {
                    usleep(useconds_t(resp.delayMs * 1000))
                }
                let reason = resp.status == 200 ? "OK" : (resp.status == 302 ? "Found" : (resp.status == 500 ? "Internal Server Error" : "Status"))
                var header = "HTTP/1.1 \(resp.status) \(reason)\r\n"
                header += "Content-Type: \(resp.contentType)\r\n"
                for (k, v) in resp.extraHeaders {
                    header += "\(k): \(v)\r\n"
                }
                header += "Content-Length: \(resp.body.count)\r\n"
                header += "Connection: close\r\n\r\n"
                var payload = Data(header.utf8)
                payload.append(resp.body)
                payload.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var sent = 0
                    while sent < raw.count {
                        let w = Darwin.write(cfd, base.advanced(by: sent), raw.count - sent)
                        if w <= 0 { break }
                        sent += w
                    }
                }
            }
        }
    }
}

// MARK: - End-to-End Headless WebKit Tests

@MainActor @Suite(.serialized)
struct HeadlessDriverTests {
    private static func waitUntil(
        timeout: Duration = .seconds(3),
        _ check: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await check() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return await check()
    }

    private static func makeFixtureServer(
        onSlowRequest: (@Sendable () -> Void)? = nil
    ) throws -> LoopbackHTTPServer {
        try LoopbackHTTPServer { path in
            switch path {
            case "/":
                return .html("""
                <!doctype html>
                <html>
                <head><title>Hop Fixture Home</title></head>
                <body>
                  <h1>Welcome to Hop Agent</h1>
                  <form id="login-form">
                    <label for="email">Email</label>
                    <input id="email" type="email" placeholder="you@example.com">
                    <label for="pw">Password</label>
                    <input id="pw" type="password" value="topsecret">
                    <label for="plan">Plan</label>
                    <select id="plan">
                      <option value="free">Free</option>
                      <option value="pro">Pro Plan</option>
                    </select>
                    <label><input id="agree" type="checkbox"> Agree to terms</label>
                    <button id="submit-btn" type="button">Sign In</button>
                  </form>
                  <div id="shadow-host"></div>
                  <iframe id="child-frame" src="/frame"></iframe>
                  <div id="status">idle</div>
                  <input id="file-input" type="file">
                  <div id="file-status">no-file</div>
                  <a id="next-link" href="/next">Go Next</a>
                  <button id="alert-btn" type="button">Trigger Alert</button>
                  <button id="confirm-btn" type="button">Trigger Confirm</button>
                  <button id="prompt-btn" type="button">Trigger Prompt</button>
                  <button id="fetch-btn" type="button">Run Fetches</button>
                  <div id="dialog-result">none</div>
                  <script>
                    console.log('fixture-loaded');
                    console.warn('fixture-warning');
                    console.error('fixture-error');

                    const status = document.getElementById('status');
                    let inputEvents = 0, changeEvents = 0;
                    const email = document.getElementById('email');
                    email.addEventListener('input', () => { inputEvents++; });
                    email.addEventListener('change', () => { changeEvents++; });
                    document.getElementById('submit-btn').addEventListener('click', () => {
                      const plan = document.getElementById('plan').value;
                      const agree = document.getElementById('agree').checked;
                      status.textContent = `submitted:${email.value}:${plan}:${agree}:in=${inputEvents}:ch=${changeEvents}`;
                    });

                    // Open Shadow DOM button
                    const host = document.getElementById('shadow-host');
                    const sr = host.attachShadow({ mode: 'open' });
                    sr.innerHTML = '<button id="shadow-btn">Shadow Action</button>';
                    sr.getElementById('shadow-btn').addEventListener('click', () => {
                      status.textContent = 'shadow-clicked';
                    });

                    // File upload
                    document.getElementById('file-input').addEventListener('change', (e) => {
                      const f = e.target.files && e.target.files[0];
                      document.getElementById('file-status').textContent = f ? f.name : 'empty';
                    });

                    // Dialogs
                    const dr = document.getElementById('dialog-result');
                    document.getElementById('alert-btn').addEventListener('click', () => {
                      alert('hello-alert');
                      dr.textContent = 'alert-done';
                    });
                    document.getElementById('confirm-btn').addEventListener('click', () => {
                      dr.textContent = 'confirm:' + String(confirm('are-you-sure'));
                    });
                    document.getElementById('prompt-btn').addEventListener('click', () => {
                      dr.textContent = 'prompt:' + String(prompt('your-name', 'anon'));
                    });

                    // Fetch traffic
                    document.getElementById('fetch-btn').addEventListener('click', async () => {
                      await fetch('/api/ok');
                      await fetch('/api/fail');
                      status.textContent = 'fetches-done';
                    });
                  </script>
                </body>
                </html>
                """)

            case "/frame":
                return .html("""
                <!doctype html>
                <html><body><p>Iframe body paragraph</p><button id="frame-btn">Inside Iframe</button></body></html>
                """)

            case "/frameset":
                return .html("""
                <!doctype html>
                <html><head><title>Frameset Host</title></head>
                <frameset rows="50%,50%">
                  <frame name="top-frame" src="/frame-top">
                  <frame name="bottom-frame" src="/frame-bottom">
                </frameset>
                </html>
                """)

            case "/frame-top":
                return .html("""
                <!doctype html><html><body><p>Top frame text</p><button id="top-btn">Top Action</button></body></html>
                """)

            case "/frame-bottom":
                return .html("""
                <!doctype html><html><body><p>Bottom frame text</p></body></html>
                """)

            case "/hidden-frame":
                return .html("""
                <!doctype html><html><body><p>Hidden iframe secret</p><script>const hiddenScriptToken = 'leak-check';</script></body></html>
                """)

            case "/feedback":
                return .html("""
                <!doctype html>
                <html>
                <head><title>Feedback Regression Fixture</title></head>
                <body>
                  <button id="tbtn" style="padding:12px 24px;">Trusted Button</button>
                  <span id="tlog">none</span>
                  <label><input id="tcb" type="checkbox"> Trusted Box</label>
                  <input id="kinput" type="text" aria-label="Synthetic Keys">
                  <div id="klog"></div>
                  <a id="slow-link" href="/slow-dest">Slow Dest</a>
                  <div id="shadow-slot-host">
                    <ul slot="items">
                      <li>First slotted item</li>
                      <li>Second slotted item</li>
                    </ul>
                  </div>
                  <ul id="nav-links"><li><a href="/next">Nav Link</a></li></ul>
                  <iframe id="hidden-frame" src="/hidden-frame" style="display:none"></iframe>
                  <div id="depth-outer"><div><div><div><button id="deep-btn">Deep Button</button></div></div></div></div>
                  <button id="shallow-btn">Shallow Button</button>
                  <button id="throw-btn" type="button">Throw Uncaught</button>
                  <script>
                    let tc = 0;
                    document.getElementById('tbtn').addEventListener('click', (e) => {
                      tc++;
                      document.getElementById('tlog').textContent = `clicks=${tc}:trusted=${e.isTrusted}`;
                    });
                    const klog = document.getElementById('klog');
                    for (const t of ['keydown', 'keypress', 'keyup']) {
                      document.getElementById('kinput').addEventListener(t, (e) => {
                        klog.textContent += `${t}:${e.key}:${e.code}:${e.keyCode}:${e.which}|`;
                      });
                    }
                    const slotHost = document.getElementById('shadow-slot-host');
                    const sr = slotHost.attachShadow({ mode: 'open' });
                    sr.innerHTML = '<div class="wrap"><slot name="items"><p>Unrendered slot fallback</p></slot></div>';
                    document.getElementById('throw-btn').addEventListener('click', () => {
                      setTimeout(() => { throw new Error('uncaught-boom-42'); }, 0);
                    });
                  </script>
                </body>
                </html>
                """)

            case "/slow-dest":
                return .html(
                    "<!doctype html><html><head><title>Slow Destination</title></head><body><div id='dest-banner'>Arrived cleanly</div></body></html>",
                    delayMs: 350
                )

            case "/next":
                return .html("""
                <!doctype html>
                <html>
                <head><title>Second Page</title></head>
                <body>
                  <article>
                    <h1>Long Reader Article</h1>
                    <p>First detailed paragraph with plenty of commas, clauses, and rich prose so Hop's Reader heuristic recognizes it cleanly as an article worth extracting for an agent.</p>
                    <p>Second detailed paragraph with even more structured content, examples, and commentary that mirrors real technical documentation and news articles on the web today.</p>
                    <p>Third detailed paragraph concluding the discussion, verifying that navigation chrome, boilerplate, and unrelated widgets are stripped when Reader mode runs cleanly.</p>
                    <p>Fourth detailed paragraph providing additional length above the article threshold so the extractor scores this container highest without ambiguity.</p>
                  </article>
                </body>
                </html>
                """)

            case "/m3":
                return .html("""
                <!doctype html>
                <html>
                <head><title>Milestone 3 Fixture</title></head>
                <body>
                  <div id="rich" contenteditable="true" style="min-height:24px;border:1px solid #ccc;">initial</div>
                  <div id="lexical" contenteditable="true" style="min-height:24px;border:1px solid #ccc;">old</div>
                  <input id="first-field" type="text" value="">
                  <input id="second-field" type="text" value="">
                  <input id="del-field" type="text" value="abcd">
                  <textarea id="notes"></textarea>
                  <textarea id="ro-notes" readonly>locked</textarea>
                  <textarea id="max-notes" maxlength="4">abcd</textarea>
                  <form id="doc-form" toolname="search_docs" tooldescription="Search local docs" toolautosubmit>
                    <input type="hidden" name="csrf" value="secret-csrf-token">
                    <input type="file" name="attachment">
                    <label for="q">Query</label>
                    <input id="q" name="q" type="text" required>
                    <select name="scope"><option value="all">All</option><option value="api">API</option></select>
                    <input type="radio" name="mode" value="fuzzy" checked>
                    <input type="radio" name="mode" value="exact">
                    <input type="checkbox" name="archived" checked>
                  </form>
                  <form id="manual-form" toolname="draft_note" tooldescription="Draft a note without autosubmit">
                    <input name="body" type="text" required>
                  </form>
                  <div id="form-out">none</div>
                  <div id="manual-out">not-submitted</div>
                  <script>
                    window.__beforeInputs = [];
                    document.getElementById('rich').addEventListener('beforeinput', (e) => {
                      window.__beforeInputs.push({ type: e.inputType, data: e.data });
                    });
                    // Lexical-like controlled editor: cancels beforeinput and updates DOM asynchronously.
                    const lex = document.getElementById('lexical');
                    window.__lexicalCount = 0;
                    lex.addEventListener('beforeinput', (e) => {
                      e.preventDefault();
                      window.__lexicalCount++;
                      const data = e.data || '';
                      setTimeout(() => { lex.textContent = data; }, 10);
                    });
                    window.__trustedKeys = [];
                    document.addEventListener('keydown', (e) => {
                      window.__trustedKeys.push({ key: e.key, code: e.code, shiftKey: e.shiftKey, metaKey: e.metaKey, trusted: e.isTrusted });
                    }, true);
                    document.getElementById('doc-form').addEventListener('submit', (e) => {
                      e.preventDefault();
                      const q = e.target.querySelector('[name="q"]').value;
                      const s = e.target.querySelector('[name="scope"]').value;
                      const m = e.target.querySelector('[name="mode"]:checked').value;
                      const arch = e.target.querySelector('[name="archived"]').checked;
                      const csrf = e.target.querySelector('[name="csrf"]').value;
                      document.getElementById('form-out').textContent = `searched:${q}:${s}:${m}:${arch}:${csrf}`;
                    });
                    document.getElementById('manual-form').addEventListener('submit', (e) => {
                      e.preventDefault();
                      document.getElementById('manual-out').textContent = 'submitted';
                    });
                    window.__oversizeSchemaError = null;
                    if (navigator.modelContext) {
                      navigator.modelContext.registerTool({
                        name: 'add_numbers',
                        description: 'Add two numbers together',
                        inputSchema: { type: 'object', properties: { a: { type: 'number' }, b: { type: 'number' } }, required: ['a', 'b'] },
                        execute: async ({ a, b }) => ({ sum: Number(a) + Number(b) })
                      });
                      navigator.modelContext.registerTool({
                        name: 'hang_forever',
                        description: 'Never resolves',
                        execute: () => new Promise(() => {})
                      });
                      try {
                        navigator.modelContext.registerTool({
                          name: 'too_big',
                          inputSchema: { type: 'object', description: 'x'.repeat(20000) },
                          execute: () => ({})
                        });
                      } catch (err) {
                        window.__oversizeSchemaError = String(err.message || err);
                      }
                    }
                  </script>
                </body>
                </html>
                """)

            case "/api/ok":
                return .json("{\"ok\":true}", status: 200)

            case "/api/fail":
                return .json("{\"error\":\"boom\"}", status: 500)

            case "/csp":
                return .html(
                    "<!doctype html><html><head><title>Strict CSP</title></head><body><div id='v'>csp-ok</div></body></html>",
                    headers: ["Content-Security-Policy": "script-src 'none'"]
                )

            case "/redirect-denied":
                return .redirect(to: "https://blocked.test/secret")

            case "/slow":
                onSlowRequest?()
                return .html("<!doctype html><html><head><title>Slow Page</title></head><body>slow</body></html>", delayMs: 600)

            case "/subframe-denied":
                return .html("<!doctype html><html><head><title>Frame Host</title></head><body><iframe id='bad' src='https://blocked.test/'></iframe></body></html>")

            default:
                return .html("<h1>Not Found</h1>", status: 404)
            }
        }
    }

    @Test func snapshotInteractionsStaleRefsAndPageWorldCleanliness() async throws {
        let server = try Self.makeFixtureServer()
        defer { server.stop() }

        let session = HeadlessSession(sessionName: "unit-interact", policy: .headlessDefault)
        defer { session.stop() }

        // Open fixture page.
        let openResp = await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/")]))
        #expect(openResp.ok)
        #expect(openResp.result?["status"]?.intValue == 200)
        #expect(openResp.result?["tab"]?["title"]?.stringValue == "Hop Fixture Home")

        // Verify zero WKScriptMessageHandler / window.webkit footprint in .page world.
        let webkitCheck = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("typeof window.webkit")]))
        #expect(webkitCheck.ok)
        #expect(webkitCheck.result?["value"]?.stringValue == "undefined")

        // Snapshot (interactive only) should see light DOM, Shadow DOM, and same-origin iframe, and mask password!
        let snapResp = await session.handle(AgentRequest(method: "snapshot", params: ["interactiveOnly": .bool(true)]))
        #expect(snapResp.ok)
        let tree = snapResp.result?["tree"]?.stringValue ?? ""
        #expect(tree.contains("textbox \"Email\""))
        #expect(tree.contains("value=\"••••\""))
        #expect(!tree.contains("topsecret"))
        #expect(tree.contains("button \"Shadow Action\""))
        #expect(tree.contains("button \"Inside Iframe\""))

        // Helper to extract @eN ref for a line containing a substring.
        func refFor(_ needle: String) -> String? {
            for line in tree.split(separator: "\n") where line.contains(needle) {
                if let start = line.range(of: "[@e"), let end = line[start.upperBound...].firstIndex(of: "]") {
                    return "@e" + String(line[start.upperBound..<end])
                }
            }
            return nil
        }

        let emailRef = try #require(refFor("textbox \"Email\""))
        let planRef = try #require(refFor("combobox \"Plan\""))
        let agreeRef = try #require(refFor("checkbox \"Agree to terms\""))
        let submitRef = try #require(refFor("button \"Sign In\""))
        let shadowRef = try #require(refFor("button \"Shadow Action\""))

        #expect((await session.handle(AgentRequest(method: "fill", params: ["target": .string(emailRef), "value": .string("amr@hop.sh")]))).ok)
        #expect((await session.handle(AgentRequest(method: "select", params: ["target": .string(planRef), "value": .string("Pro Plan")]))).ok)
        #expect((await session.handle(AgentRequest(method: "check", params: ["target": .string(agreeRef), "checked": .bool(true)]))).ok)
        #expect((await session.handle(AgentRequest(method: "click", params: ["target": .string(submitRef)]))).ok)

        let statusVal = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('status').textContent")]))
        #expect(statusVal.result?["value"]?.stringValue == "submitted:amr@hop.sh:pro:true:in=1:ch=1")

        // Click inside open Shadow DOM using its @ref!
        #expect((await session.handle(AgentRequest(method: "click", params: ["target": .string(shadowRef)]))).ok)
        let afterShadow = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('status').textContent")]))
        #expect(afterShadow.result?["value"]?.stringValue == "shadow-clicked")

        // Navigate to /next and verify old @ref cleanly fails with stale_ref.
        let gotoResp = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/next")]))
        #expect(gotoResp.ok)
        let staleClick = await session.handle(AgentRequest(method: "click", params: ["target": .string(submitRef)]))
        #expect(!staleClick.ok)
        #expect(staleClick.error?.code == "stale_ref")

        // Reader text extraction on /next article.
        let readerResp = await session.handle(AgentRequest(method: "text", params: ["reader": .bool(true)]))
        #expect(readerResp.ok)
        #expect(readerResp.result?["mode"]?.stringValue == "reader")
        let readerText = readerResp.result?["text"]?.stringValue ?? ""
        #expect(readerText.contains("Long Reader Article"))
    }

    @Test func consoleNetworkDialogsUploadScreenshotAndPDF() async throws {
        let server = try Self.makeFixtureServer()
        defer { server.stop() }

        let session = HeadlessSession(sessionName: "unit-media", policy: .headlessDefault)
        defer { session.stop() }

        #expect((await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/")]))).ok)

        // Console capture
        let errOnly = await session.handle(AgentRequest(method: "console", params: ["level": .string("error")]))
        #expect(errOnly.ok)
        let errEntries = errOnly.result?["entries"]?.arrayValue ?? []
        #expect(errEntries.contains { ($0["text"]?.stringValue ?? "").contains("fixture-error") })
        #expect(!errEntries.contains { ($0["text"]?.stringValue ?? "").contains("fixture-loaded") })

        // Network capture
        #expect((await session.handle(AgentRequest(method: "click", params: ["target": .string("#fetch-btn")]))).ok)
        #expect((await session.handle(AgentRequest(method: "wait", params: ["kind": .string("text"), "value": .string("fetches-done"), "timeout": .double(5)]))).ok)
        let failedNet = await session.handle(AgentRequest(method: "network", params: ["failedOnly": .bool(true)]))
        #expect(failedNet.ok)
        let netEntries = failedNet.result?["entries"]?.arrayValue ?? []
        #expect(netEntries.contains { ($0["url"]?.stringValue ?? "").contains("/api/fail") && $0["status"]?.intValue == 500 })

        // Non-blocking JS dialogs (alert, confirm dismiss, confirm accept, prompt with text)
        #expect((await session.handle(AgentRequest(method: "click", params: ["target": .string("#alert-btn")]))).ok)
        #expect((await session.handle(AgentRequest(method: "click", params: ["target": .string("#confirm-btn")]))).ok)
        let dismissed = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('dialog-result').textContent")]))
        #expect(dismissed.result?["value"]?.stringValue == "confirm:false")

        #expect((await session.handle(AgentRequest(method: "dialog", params: ["action": .string("accept"), "text": .string("Amr")]))).ok)
        #expect((await session.handle(AgentRequest(method: "click", params: ["target": .string("#prompt-btn")]))).ok)
        let prompted = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('dialog-result').textContent")]))
        #expect(prompted.result?["value"]?.stringValue == "prompt:Amr")
        // The words a live session uses.
        let kept = await session.handle(AgentRequest(method: "dialog")).result?["dialogs"]?.arrayValue ?? []
        #expect(kept.map { $0["handled"]?.stringValue } == ["accepted", "dismissed", "accepted"])

        // File upload via WKUIDelegate
        let tmpUpload = FileManager.default.temporaryDirectory.appendingPathComponent("hop-upload-\(UUID().uuidString.prefix(6)).txt")
        try Data("hello-hop".utf8).write(to: tmpUpload)
        defer { try? FileManager.default.removeItem(at: tmpUpload) }
        let upResp = await session.handle(AgentRequest(method: "upload", params: ["target": .string("#file-input"), "path": .string(tmpUpload.path)]))
        #expect(upResp.ok)
        let fileStatus = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('file-status').textContent")]))
        #expect(fileStatus.result?["value"]?.stringValue == tmpUpload.lastPathComponent)

        // Screenshot writes valid PNG with non-transparent rendered pixels (even with alphaValue=0 offscreen window).
        let pngURL = FileManager.default.temporaryDirectory.appendingPathComponent("hop-shot-\(UUID().uuidString.prefix(6)).png")
        defer { try? FileManager.default.removeItem(at: pngURL) }
        let shotResp = await session.handle(AgentRequest(method: "screenshot", params: ["path": .string(pngURL.path)]))
        #expect(shotResp.ok)
        let pngData = try Data(contentsOf: pngURL)
        #expect(pngData.starts(with: [0x89, 0x50, 0x4E, 0x47])) // PNG magic bytes
        #expect((shotResp.result?["width"]?.intValue ?? 0) > 0)
        let rep = try #require(NSBitmapImageRep(data: pngData))
        let midColor = try #require(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2))
        #expect(midColor.alphaComponent > 0.9)

        // Headless page sees visibilityState === "visible" and runs requestAnimationFrame.
        let vis = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.visibilityState")]))
        #expect(vis.result?["value"]?.stringValue == "visible")
        let rafFired = await session.handle(AgentRequest(method: "eval", params: [
            "expression": .string("await Promise.race([new Promise(r => requestAnimationFrame(() => r(true))), new Promise(r => setTimeout(() => r(false), 3000))])"),
        ]))
        #expect(rafFired.result?["value"]?.boolValue == true)

        // PDF text extraction
        let pdfResp = await session.handle(AgentRequest(method: "pdf", params: ["mode": .string("text")]))
        #expect(pdfResp.ok)
        let pdfText = pdfResp.result?["text"]?.stringValue ?? ""
        #expect(pdfText.contains("Welcome to Hop Agent"))
    }

    @Test func policyBlocksFileURLAndEvalWhenDisabled() async throws {
        let server = try Self.makeFixtureServer()
        defer { server.stop() }

        let strictPolicy = AgentPolicy(deniedDomains: ["blocked.test"], allowEval: false)
        let session = HeadlessSession(sessionName: "unit-policy", policy: strictPolicy)
        defer { session.stop() }

        // file:// blocked by default
        let fileResp = await session.handle(AgentRequest(method: "open", params: ["url": .string("file:///etc/hosts")]))
        #expect(!fileResp.ok)
        #expect(fileResp.error?.code == "policy_blocked")

        // Denied domain blocked
        let deniedResp = await session.handle(AgentRequest(method: "open", params: ["url": .string("https://blocked.test/")]))
        #expect(!deniedResp.ok)
        #expect(deniedResp.error?.code == "policy_blocked")

        // Allowed localhost succeeds, but eval is blocked by policy
        let okResp = await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/")]))
        #expect(okResp.ok)
        let evalResp = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("1 + 1")]))
        #expect(!evalResp.ok)
        #expect(evalResp.error?.code == "policy_blocked")

        // Redirect from allowed host to denied domain must be blocked by WKNavigationDelegate.
        let redirResp = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/redirect-denied")]))
        #expect(!redirResp.ok)
        #expect(redirResp.error?.code == "policy_blocked")

        // Denied subframe must not load; host page still loads cleanly without polluting main-frame policy error.
        let subframeResp = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/subframe-denied")]))
        #expect(subframeResp.ok)
        #expect(subframeResp.result?["tab"]?["title"]?.stringValue == "Frame Host")
    }

    @Test func evalStatementsDoubleExecGuardCSPAndErrorMessages() async throws {
        let server = try Self.makeFixtureServer()
        defer { server.stop() }

        let session = HeadlessSession(sessionName: "unit-eval", policy: .headlessDefault)
        defer { session.stop() }

        // Bare host:port without scheme (`127.0.0.1:<port>/csp`) must work!
        let bareURL = "127.0.0.1:\(server.port)/csp"
        let openResp = await session.handle(AgentRequest(method: "open", params: ["url": .string(bareURL)]))
        #expect(openResp.ok)
        #expect(openResp.result?["tab"]?["title"]?.stringValue == "Strict CSP")

        // Single-expression and multi-statement eval both work under `script-src 'none'`.
        let exprResp = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('v').textContent")]))
        #expect(exprResp.ok)
        #expect(exprResp.result?["value"]?.stringValue == "csp-ok")

        let stmtResp = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("const a = 20; const b = 22; return a + b;")]))
        #expect(stmtResp.ok)
        #expect(stmtResp.result?["value"]?.intValue == 42)

        // Trailing line comment in a single expression must still evaluate cleanly.
        let commentResp = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("21 + 21 // answer")]))
        #expect(commentResp.ok)
        #expect(commentResp.result?["value"]?.intValue == 42)

        // A runtime SyntaxError inside an expression must NOT execute twice AND must report the real JS error text!
        _ = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("window.__hits = 0;")]))
        let runtimeErr = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("(window.__hits++, JSON.parse('<bad>'))")]))
        #expect(!runtimeErr.ok)
        let errMsg = runtimeErr.error?.message ?? ""
        #expect(errMsg.contains("JSON") || errMsg.contains("Unexpected") || errMsg.contains("SyntaxError"))
        let hits = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("window.__hits")]))
        #expect(hits.result?["value"]?.intValue == 1)
    }

    private nonisolated final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    @Test func supersededNavigationFragmentJumpXHRThrowAndNonFileUpload() async throws {
        let slowHits = AtomicCounter()
        let server = try Self.makeFixtureServer { slowHits.increment() }
        defer { server.stop() }

        let session = HeadlessSession(sessionName: "unit-nav", policy: .headlessDefault)
        defer { session.stop() }

        // Start a slow navigation, wait until the server actually receives /slow, then supersede it with `/next`:
        // the second navigation must succeed cleanly without the first one's `-999 cancelled` corrupting it.
        let slowTask = Task { @MainActor in
            await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/slow")]))
        }
        try #require(await Self.waitUntil(timeout: .seconds(5)) { slowHits.count >= 1 })
        let fastResp = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/next")]))
        _ = await slowTask.value
        #expect(fastResp.ok)
        #expect(fastResp.result?["tab"]?["title"]?.stringValue == "Second Page")

        // Same-document fragment navigation (different fragment AND same fragment) must return promptly without hanging.
        let fragResp = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/next#section-2"), "timeout": .double(3)]))
        #expect(fragResp.ok)
        let sameFragResp = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/next#section-2"), "timeout": .double(3)]))
        #expect(sameFragResp.ok)
        // Stripping the fragment (`page#section-2` -> `page`) performs a full reload and completes cleanly.
        let stripFragResp = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/next"), "timeout": .double(3)]))
        #expect(stripFragResp.ok)

        // XHR throwing in send() before open() must not leak inflight count (wait --idle succeeds quickly).
        _ = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("try { new XMLHttpRequest().send(); } catch (_) {} return 'ok';")]))
        let idleResp = await session.handle(AgentRequest(method: "wait", params: ["kind": .string("idle"), "timeout": .double(3)]))
        #expect(idleResp.ok)

        // Upload targeting a non-file element must fail rather than falsely reporting ok.
        let tmpUpload = FileManager.default.temporaryDirectory.appendingPathComponent("hop-nonfile-\(UUID().uuidString.prefix(6)).txt")
        try Data("x".utf8).write(to: tmpUpload)
        defer { try? FileManager.default.removeItem(at: tmpUpload) }
        let badUpload = await session.handle(AgentRequest(method: "upload", params: ["target": .string("h1"), "path": .string(tmpUpload.path)]))
        #expect(!badUpload.ok)
    }

    /// A page can put its own object over the debug observer's; the number
    /// it gives can't stop the session.
    @Test func anIdleWaitSurvivesAPagesOwnCount() async throws {
        let page = """
        <!doctype html><title>Trap</title><script>
        Object.defineProperty(window, Symbol.for('sh.amr.hop.agentDiag'), { value: { inflightCount: () => 1e300 } })
        </script>
        """
        let server = try LoopbackHTTPServer { _ in .html(page) }
        defer { server.stop() }
        let session = HeadlessSession(sessionName: "unit-idle", policy: .headlessDefault)
        defer { session.stop() }
        #expect(await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/")])).ok)
        #expect(await session.handle(AgentRequest(method: "wait", params: ["kind": .string("idle"), "timeout": .double(3)])).ok)
    }

    /// Three pages, each with its own word.
    private static func threePagePDF(password: String? = nil) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let options = password.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0 + "-owner"] as CFDictionary }
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, options))
        for word in ["alpha", "bravo", "charlie"] {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 72, y: 700)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(
                string: word, attributes: [.font: NSFont.systemFont(ofSize: 24)])), context)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    @Test func aPDFIsReadAndSavedWhole() async throws {
        let file = try Self.threePagePDF(), locked = try Self.threePagePDF(password: "pw")
        let server = try LoopbackHTTPServer { path in
            .init(status: 200, contentType: "application/pdf", extraHeaders: [:], delayMs: 0, body: path == "/locked.pdf" ? locked : file)
        }
        defer { server.stop() }
        let session = HeadlessSession(sessionName: "unit-pdf", policy: .headlessDefault)
        defer { session.stop() }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("hop-pdf-\(UUID().uuidString.prefix(6)).pdf")
        defer { try? FileManager.default.removeItem(at: out) }
        let save = AgentRequest(method: "pdf", params: ["mode": .string("save"), "path": .string(out.path)])

        #expect(await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/file.pdf")])).ok)
        let read = await session.handle(AgentRequest(method: "pdf"))
        #expect(read.result?["pageCount"]?.intValue == 3)
        #expect(read.result?["text"]?.stringValue == "alpha\n\nbravo\n\ncharlie")
        #expect(await session.handle(save).ok)
        #expect(try Data(contentsOf: out) == file)

        // One with a password can't be read, and what's on screen says so.
        #expect(await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/locked.pdf")])).ok)
        let shut = await session.handle(AgentRequest(method: "pdf"))
        #expect(shut.result?["text"]?.stringValue?.contains("password") == true)
        #expect(await session.handle(save).ok)
        #expect(try Data(contentsOf: out) == locked)
    }

    /// Opens `html` in a session of its own.
    private static func withPage(_ html: String, policy: AgentPolicy = .headlessDefault,
                                 onRequest: @escaping @Sendable (String) -> Void = { _ in },
                                 _ body: (HeadlessSession, LoopbackHTTPServer) async throws -> Void) async throws {
        let server = try LoopbackHTTPServer { path in
            onRequest(path)
            return path.hasPrefix("/framed") ? .html("<p>From the server</p>") : .html(html, headers: ["Set-Cookie": "who=me; Path=/"])
        }
        defer { server.stop() }
        let session = HeadlessSession(sessionName: "unit-page", policy: policy)
        defer { session.stop() }
        #expect(await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/")])).ok)
        try await body(session, server)
    }

    private static func eval(_ expression: String, in session: HeadlessSession) async -> JSONValue? {
        await session.handle(AgentRequest(method: "eval", params: ["expression": .string(expression)])).result?["value"]
    }

    @Test func typingNeedsAFieldThatTakesText() async throws {
        try await Self.withPage("""
        <!doctype html><input id="fixed" readonly value="keep"><input id="off" value="keep"><input id="open">
        <div id="rich" contenteditable></div><iframe id="frame" srcdoc="<p>Nothing to type in</p>"></iframe>
        <button class="other">Go</button><a class="other" href="#">Link</a><select class="other"><option>One</option></select>
        <input class="other" type="checkbox" value="keep"><input class="other" type="submit" value="keep"><input class="other" type="date">
        <div id="keys" tabindex="0" onkeydown="this.dataset.keys = (this.dataset.keys || '') + event.key"></div>
        """) { session, _ in
            let type = AgentRequest(method: "type", params: ["text": .string("new")])
            let nowhere = await session.handle(type)
            #expect(nowhere.error?.code == "not_found")

            _ = await Self.eval("document.getElementById('fixed').focus()", in: session)
            let readOnly = await session.handle(type)
            #expect(readOnly.error?.code == "invalid_params")
            #expect(await Self.eval("document.getElementById('fixed').value", in: session) == .string("keep"))

            _ = await Self.eval("document.getElementById('open').focus()", in: session)
            #expect(await session.handle(type).ok)
            #expect(await Self.eval("document.getElementById('open').value", in: session) == .string("new"))

            _ = await Self.eval("document.getElementById('rich').focus()", in: session)
            #expect(await session.handle(type).ok)
            #expect(await Self.eval("document.getElementById('rich').textContent", in: session) == .string("new"))

            for index in 0..<6 {
                let other = "document.getElementsByClassName('other')[\(index)]"
                let before = await Self.eval("\(other).focus(), \(other).value", in: session)
                #expect(await session.handle(type).error?.code == "invalid_params", "\(index)")
                #expect(await Self.eval("\(other).value", in: session) == before, "\(index)")
            }

            // A page can read the keys itself, in an element of its own.
            _ = await Self.eval("document.getElementById('keys').focus()", in: session)
            #expect(await session.handle(type).ok)
            #expect(await Self.eval("document.getElementById('keys').dataset.keys", in: session) == .string("new"))
        }
    }

    @Test func snapshotsShowWhatSpillsOutOfAnEmptyWrapper() async throws {
        try await Self.withPage("""
        <!doctype html><button>Under</button>
        <div style="position:absolute;width:0;height:0"><div>
          <div role="dialog" aria-label="Notice" style="position:fixed;inset:0"><button id="over">Accept all</button></div>
        </div></div>
        <div style="width:0;height:0;overflow:hidden"><button>Clipped</button></div>
        <div style="position:absolute;width:0;height:0;opacity:0"><button style="position:fixed">Unseen</button></div>
        <a id="empty" href="/framed" style="position:absolute"></a>
        """) { session, _ in
            let tree = await session.handle(AgentRequest(method: "snapshot")).result?["tree"]?.stringValue ?? ""
            #expect(tree.contains("dialog \"Notice\""))
            #expect(tree.contains("button \"Accept all\""))
            for gone in ["Clipped", "Unseen", "/framed"] { #expect(!tree.contains(gone)) }
            let waited = await session.handle(AgentRequest(method: "wait", params: [
                "kind": .string("selector"), "value": .string("#over"), "timeout": .double(3)]))
            #expect(waited.ok)
        }
    }

    @Test func framesWrittenInThePageLoadAndKeepToThePolicy() async throws {
        nonisolated final class Requests: @unchecked Sendable {
            private let lock = NSLock()
            private var paths: [String] = []
            func note(_ path: String) { lock.withLock { paths.append(path) } }
            var all: [String] { lock.withLock { paths } }
        }
        let asked = Requests()
        try await Self.withPage("""
        <!doctype html><body><script>
        for (const host of ['127.0.0.1', 'localhost']) {
          const frame = document.createElement('iframe');
          frame.title = host;
          frame.srcdoc = `<p>Written for ${host}</p><iframe src="http://${host}:${location.port}/framed/${host}"></iframe>`;
          document.body.append(frame);
        }
        </script>
        """, policy: AgentPolicy(deniedDomains: ["localhost"]), onRequest: asked.note) { session, _ in
            #expect(await session.handle(AgentRequest(method: "wait", params: ["kind": .string("idle"), "timeout": .double(5)])).ok)
            let text = await session.handle(AgentRequest(method: "text")).result?["text"]?.stringValue ?? ""
            #expect(text.contains("Written for 127.0.0.1"))
            #expect(text.contains("Written for localhost"))
            #expect(text.contains("From the server"))
            // The denied host is never asked for its frame.
            #expect(asked.all.filter { $0.hasPrefix("/framed") } == ["/framed/127.0.0.1"])
            let alone = await session.handle(AgentRequest(method: "open", params: ["url": .string("about:srcdoc")]))
            #expect(!alone.ok)
        }
    }

    @Test func aMiddleClickHoldsTheMiddleButton() async throws {
        try await Self.withPage("""
        <!doctype html><button id="b">Go</button><script>
        window.held = [];
        for (const t of ['pointerdown', 'mousedown', 'mouseup', 'auxclick', 'contextmenu'])
          document.getElementById('b').addEventListener(t, e => held.push(`${e.type}:${e.button}:${e.buttons}`));
        </script>
        """) { session, _ in
            for (button, down) in [("left", "0:1"), ("middle", "1:4"), ("right", "2:2")] {
                _ = await Self.eval("held.length = 0", in: session)
                #expect(await session.handle(AgentRequest(method: "click", params: ["target": .string("#b"), "button": .string(button)])).ok)
                let held = await Self.eval("held.join(' ')", in: session)?.stringValue ?? ""
                #expect(held.hasPrefix("pointerdown:\(down) mousedown:\(down) mouseup:"))
            }
        }
    }

    @Test func clearingCookiesKeepsOtherSites() async throws {
        try await Self.withPage("<!doctype html><title>Cookies</title>") { session, server in
            #expect(await session.handle(AgentRequest(method: "goto", params: ["url": .string("http://localhost:\(server.port)/")])).ok)
            let cleared = await session.handle(AgentRequest(method: "cookies", params: ["action": .string("clear")]))
            #expect(cleared.result?["cleared"]?.intValue == 1)
            #expect(cleared.result?["host"]?.stringValue == "localhost")
            let left = await session.handle(AgentRequest(method: "cookies")).result?["cookies"]?.arrayValue ?? []
            #expect(left.map { $0["domain"]?.stringValue } == ["127.0.0.1"])
        }
    }

    @Test func aSitesOwnCookiesArentItsSubdomains() async throws {
        let data = WKWebsiteDataStore.nonPersistent()
        defer { withExtendedLifetime(data) {} }
        let store = data.httpCookieStore
        // Without the dot, a cookie is for that host alone.
        for (name, domain) in [("shared", ".example.com"), ("parent", "example.com"), ("own", "shop.example.com"), ("other", ".notexample.com")] {
            await store.setCookie(try #require(HTTPCookie(properties: [.name: name, .value: "1", .domain: domain, .path: "/"])))
        }
        let all = await store.allCookies()
        #expect(all.count == 4)
        #expect(Set(AgentPageDriver.cookies(all, for: "shop.example.com").map(\.name)) == ["shared", "own"])
        #expect(Set(AgentPageDriver.cookies(all, for: "example.com").map(\.name)) == ["shared", "parent"])
        #expect(AgentPageDriver.cookies(all, for: nil).isEmpty)
    }

    /// An upload whose button opens no picker, and another field to pick for.
    private static func withWaitingUpload(_ body: (HeadlessSession, URL, AgentCancellation, Task<AgentResponse, Error>, AgentSocketClient) async throws -> Void) async throws {
        let dir = URL(fileURLWithPath: "/tmp/hop-up-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("mine.txt")
        try Data("mine".utf8).write(to: file)
        try await withPage("""
        <!doctype html><title>Page</title><button id="slow" onclick="document.title = 'Clicked'">Choose</button><input id="file" type="file">
        """, policy: AgentPolicy(allowedFileRoots: [dir.path])) { session, _ in
            let socket = AgentSocketServer(socketURL: dir.appendingPathComponent("up.sock")) { request, _ in await session.handle(request) }
            try socket.start()
            defer { socket.stop() }
            let client = AgentSocketClient(socketURL: socket.socketURL)
            let cancellation = AgentCancellation()
            let request = upload(file, to: "#slow")
            let waiting = Task.detached { try client.send(request, timeout: 10, cancellation: cancellation) }
            let deadline = ContinuousClock.now + .seconds(5)
            while await eval("document.title", in: session)?.stringValue != "Clicked", ContinuousClock.now < deadline {}
            #expect(await eval("document.title", in: session)?.stringValue == "Clicked")
            try await body(session, file, cancellation, waiting, client)
        }
    }

    private static func upload(_ file: URL, to target: String) -> AgentRequest {
        AgentRequest(method: "upload", params: ["target": .string(target), "path": .string(file.path)])
    }

    @Test func aCancelledUploadGivesItsFileToNoOne() async throws {
        try await Self.withWaitingUpload { session, file, cancellation, waiting, client in
            cancellation.cancel()
            // Thrown, where one that ran out of time answers.
            await #expect(throws: AgentError.self) { try await waiting.value }
            let other = try await client.sendAsync(AgentRequest(method: "click", params: ["target": .string("#file")]))
            #expect(other.ok)
            #expect(await Self.eval("document.getElementById('file').files.length", in: session)?.intValue == 0)
            // Nor does it hold up the next.
            let next = await session.handle(Self.upload(file, to: "#file"))
            #expect(next.ok, "\(next.error?.message ?? "")")
        }
    }

    @Test func uploadsToATabDontSwapFiles() async throws {
        try await Self.withWaitingUpload { session, file, _, waiting, _ in
            let second = await session.handle(Self.upload(file, to: "#file"))
            #expect(second.error?.message.contains("Another upload") == true)
            #expect(await Self.eval("document.getElementById('file').files.length", in: session)?.intValue == 0)
            let first = try await waiting.value
            #expect(!first.ok)
        }
    }

    @Test func fileSymlinkEscapeBlockedThroughWebKit() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("hop-wk-file-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let allowed = base.appendingPathComponent("allowed", isDirectory: true)
        let secret = base.appendingPathComponent("secret", isDirectory: true)
        try fm.createDirectory(at: allowed, withIntermediateDirectories: true)
        try fm.createDirectory(at: secret, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let okHTML = allowed.appendingPathComponent("ok.html")
        let secretHTML = secret.appendingPathComponent("secret.html")
        let escapeLink = allowed.appendingPathComponent("link.html")
        try Data("<!doctype html><html><head><title>Allowed File</title></head><body>ok</body></html>".utf8).write(to: okHTML)
        try Data("<!doctype html><html><head><title>Secret File</title></head><body>secret</body></html>".utf8).write(to: secretHTML)
        try fm.createSymbolicLink(at: escapeLink, withDestinationURL: secretHTML)

        let session = HeadlessSession(sessionName: "unit-file", policy: AgentPolicy(allowedFileRoots: [allowed.path]))
        defer { session.stop() }

        let okResp = await session.handle(AgentRequest(method: "open", params: ["url": .string(okHTML.absoluteString)]))
        #expect(okResp.ok)
        #expect(okResp.result?["tab"]?["title"]?.stringValue == "Allowed File")

        let escapeResp = await session.handle(AgentRequest(method: "goto", params: ["url": .string(escapeLink.absoluteString)]))
        #expect(!escapeResp.ok)
        #expect(escapeResp.error?.code == "policy_blocked")
    }

    @Test func contentEditableExecCommandTrustedKeysAndWebMCP() async throws {
        let server = try Self.makeFixtureServer()
        defer { server.stop() }

        let session = HeadlessSession(sessionName: "test-m3")
        defer { session.stop() }

        let opened = await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/m3")]))
        #expect(opened.ok)

        // 1. Headless screenshot enforces output path safety (blocks ~/.zshrc).
        let badShot = await session.handle(AgentRequest(method: "screenshot", params: ["path": .string("~/.zshrc")]))
        #expect(!badShot.ok)
        #expect(badShot.error?.code == "policy_blocked")

        // 2. contenteditable fill + type uses execCommand('insertText'), firing genuine beforeinput events.
        let filled = await session.handle(AgentRequest(method: "fill", params: ["target": .string("#rich"), "value": .string("Hello")]))
        #expect(filled.ok)
        let typed = await session.handle(AgentRequest(method: "type", params: ["text": .string(" World")]))
        #expect(typed.ok)
        let richText = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('rich').textContent")]))
        #expect(richText.result?["value"]?.stringValue == "Hello World")
        let beforeCount = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("window.__beforeInputs.length")]))
        #expect((beforeCount.result?["value"]?.intValue ?? 0) >= 2)

        // Lexical-style controlled contenteditable (cancels beforeinput and updates asynchronously) must not double-insert.
        let lexFill = await session.handle(AgentRequest(method: "fill", params: ["target": .string("#lexical"), "value": .string("LexicalText")]))
        #expect(lexFill.ok)
        let lexUpdated = await Self.waitUntil(timeout: .seconds(2)) {
            let resp = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('lexical').textContent")]))
            return resp.result?["value"]?.stringValue == "LexicalText"
        }
        #expect(lexUpdated)

        // 3. Synthetic press edge cases: Shift+Enter, forward Delete, textarea readOnly & maxLength.
        _ = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("const el = document.getElementById('del-field'); el.focus(); el.setSelectionRange(1, 1); true")]))
        let delPress = await session.handle(AgentRequest(method: "press", params: ["key": .string("Delete")]))
        #expect(delPress.ok)
        let delVal = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('del-field').value")]))
        #expect(delVal.result?["value"]?.stringValue == "acd")

        _ = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('ro-notes').focus(); true")]))
        _ = await session.handle(AgentRequest(method: "press", params: ["key": .string("Enter")]))
        let roVal = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('ro-notes').value")]))
        #expect(roVal.result?["value"]?.stringValue == "locked")

        _ = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('max-notes').focus(); true")]))
        _ = await session.handle(AgentRequest(method: "press", params: ["key": .string("Enter")]))
        let maxVal = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('max-notes').value")]))
        #expect(maxVal.result?["value"]?.stringValue == "abcd")

        // 4. Trusted native Tab moves focus, Enter inserts newline, Shift+1 -> '!', uppercase 'A' sets shiftKey, Cmd++ parses, non-ASCII rejected.
        _ = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('first-field').focus(); window.__trustedKeys = []; true")]))
        let tabPress = await session.handle(AgentRequest(method: "press", params: ["key": .string("Tab"), "trusted": .bool(true)]))
        #expect(tabPress.ok)
        #expect(tabPress.result?["trusted"]?.boolValue == true)
        let activeAfterTab = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.activeElement && document.activeElement.id")]))
        #expect(activeAfterTab.result?["value"]?.stringValue == "second-field")
        let sawTrustedTab = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("window.__trustedKeys.some(k => k.key === 'Tab' && k.trusted === true)")]))
        #expect(sawTrustedTab.result?["value"]?.boolValue == true)

        let shiftOne = await session.handle(AgentRequest(method: "press", params: ["key": .string("Shift+1"), "trusted": .bool(true)]))
        #expect(shiftOne.ok)
        #expect(shiftOne.result?["pressed"]?.stringValue == "!")
        let upperA = await session.handle(AgentRequest(method: "press", params: ["key": .string("A"), "trusted": .bool(true)]))
        #expect(upperA.ok)
        let sawShiftEvents = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("window.__trustedKeys.some(k => k.key === '!' && k.shiftKey) && window.__trustedKeys.some(k => k.key === 'A' && k.shiftKey)")]))
        #expect(sawShiftEvents.result?["value"]?.boolValue == true)

        let cmdPlus = await session.handle(AgentRequest(method: "press", params: ["key": .string("Cmd++"), "trusted": .bool(true)]))
        #expect(cmdPlus.ok)

        let nonASCII = await session.handle(AgentRequest(method: "press", params: ["key": .string("é"), "trusted": .bool(true)]))
        #expect(!nonASCII.ok)
        #expect(nonASCII.error?.code == "invalid_params")

        _ = await session.handle(AgentRequest(method: "fill", params: ["target": .string("#notes"), "value": .string("line1")]))
        let enterPress = await session.handle(AgentRequest(method: "press", params: ["key": .string("Enter"), "trusted": .bool(true)]))
        #expect(enterPress.ok)
        _ = await session.handle(AgentRequest(method: "type", params: ["text": .string("line2")]))
        let notesVal = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('notes').value")]))
        #expect(notesVal.result?["value"]?.stringValue == "line1\nline2")

        // 5. Experimental WebMCP: imperative tools, schema size cap, timeout race, and hardened declarative forms.
        let oversizeErr = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("window.__oversizeSchemaError")]))
        let oversizeMsg = oversizeErr.result?["value"]?.stringValue ?? ""
        #expect(oversizeMsg.contains("limit"))

        let listResp = await session.handle(AgentRequest(method: "list_tools"))
        #expect(listResp.ok)
        let tools = listResp.result?["tools"]?.arrayValue ?? []
        let toolNames = Set(tools.compactMap { $0["name"]?.stringValue })
        #expect(toolNames.contains("add_numbers"))
        #expect(toolNames.contains("search_docs"))
        #expect(toolNames.contains("draft_note"))
        #expect(!toolNames.contains("too_big"))

        let impCall = await session.handle(AgentRequest(method: "call_tool", params: [
            "name": .string("add_numbers"),
            "arguments": .object(["a": .int(7), "b": .int(5)]),
        ]))
        #expect(impCall.ok)
        #expect(impCall.result?["kind"]?.stringValue == "imperative")
        #expect(impCall.result?["result"]?["sum"]?.intValue == 12)

        // Hanging execute() promise times out cleanly instead of hanging.
        let hangCall = await session.handle(AgentRequest(method: "call_tool", params: [
            "name": .string("hang_forever"),
            "timeout": .double(0.6),
        ]))
        #expect(!hangCall.ok)
        #expect(hangCall.error?.code == "timeout")

        // Declarative form WITHOUT `toolautosubmit` fills fields without submitting.
        let manualCall = await session.handle(AgentRequest(method: "call_tool", params: [
            "name": .string("draft_note"),
            "arguments": .object(["body": .string("hello draft")]),
        ]))
        #expect(manualCall.ok)
        #expect(manualCall.result?["result"]?["submitted"]?.boolValue == false)
        let manualOut = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('manual-out').textContent")]))
        #expect(manualOut.result?["value"]?.stringValue == "not-submitted")

        // Declarative form rejects hidden CSRF fields and file inputs.
        let csrfAttempt = await session.handle(AgentRequest(method: "call_tool", params: [
            "name": .string("search_docs"),
            "arguments": .object(["q": .string("x"), "csrf": .string("evil")]),
        ]))
        #expect(!csrfAttempt.ok)
        #expect(csrfAttempt.error?.code == "invalid_params")

        let fileAttempt = await session.handle(AgentRequest(method: "call_tool", params: [
            "name": .string("search_docs"),
            "arguments": .object(["q": .string("x"), "attachment": .string("/etc/passwd")]),
        ]))
        #expect(!fileAttempt.ok)
        #expect(fileAttempt.error?.code == "invalid_params")

        // Declarative form fails checkValidity() when required `q` is empty and does not submit.
        let invalidCall = await session.handle(AgentRequest(method: "call_tool", params: [
            "name": .string("search_docs"),
            "arguments": .object(["q": .string(""), "scope": .string("api")]),
        ]))
        #expect(!invalidCall.ok)
        #expect(invalidCall.error?.code == "invalid_params")
        let formOutBefore = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('form-out').textContent")]))
        #expect(formOutBefore.result?["value"]?.stringValue == "none")

        // Valid declarative form call selects radio by value, parses "false" checkbox properly, preserves CSRF, and submits.
        let declCall = await session.handle(AgentRequest(method: "call_tool", params: [
            "name": .string("search_docs"),
            "arguments": .object([
                "q": .string("webkit"),
                "scope": .string("api"),
                "mode": .string("exact"),
                "archived": .string("false"),
            ]),
        ]))
        #expect(declCall.ok)
        #expect(declCall.result?["kind"]?.stringValue == "declarative")
        #expect(declCall.result?["result"]?["submitted"]?.boolValue == true)
        let formOut = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('form-out').textContent")]))
        #expect(formOut.result?["value"]?.stringValue == "searched:webkit:api:exact:false:secret-csrf-token")
    }

    @Test func trustedClickWaitUrlSyntheticKeysSlotsFramesDepthAnd1xScreenshots() async throws {
        let server = try Self.makeFixtureServer()
        defer { server.stop() }

        let session = HeadlessSession(
            sessionName: "test-feedback",
            viewport: ViewportSize(width: 800, height: 600)
        )
        defer { session.stop() }

        let openResp = await session.handle(AgentRequest(method: "open", params: ["url": .string(server.baseURL + "/feedback")]))
        #expect(openResp.ok)

        // 1. `click --trusted` delivers a genuine `isTrusted === true` click and toggles checkboxes.
        let trustedBtn = await session.handle(AgentRequest(method: "click", params: ["target": .string("#tbtn"), "trusted": .bool(true)]))
        #expect(trustedBtn.ok)
        let tlog = await session.handle(AgentRequest(method: "text", params: ["selector": .string("#tlog")]))
        #expect(tlog.result?["text"]?.stringValue == "clicks=1:trusted=true")

        let trustedCB = await session.handle(AgentRequest(method: "click", params: ["target": .string("#tcb"), "trusted": .bool(true)]))
        #expect(trustedCB.ok)
        let cbChecked = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("document.getElementById('tcb').checked")]))
        #expect(cbChecked.result?["value"]?.boolValue == true)

        // 2. Synthetic `press` and `type` populate code, keyCode, which, and dispatch keypress.
        _ = await session.handle(AgentRequest(method: "click", params: ["target": .string("#kinput")]))
        _ = await session.handle(AgentRequest(method: "press", params: ["key": .string("Enter")]))
        _ = await session.handle(AgentRequest(method: "type", params: ["text": .string("a")]))
        let klog = await session.handle(AgentRequest(method: "text", params: ["selector": .string("#klog")]))
        let klogText = klog.result?["text"]?.stringValue ?? ""
        #expect(klogText.contains("keydown:Enter:Enter:13:13"))
        #expect(klogText.contains("keypress:Enter:Enter:13:13"))
        #expect(klogText.contains("keydown:a:KeyA:65:65"))
        #expect(klogText.contains("keypress:a:KeyA:97:97"))

        // 3. Shadow DOM `<slot>` omits unrendered fallback text when slotted, plain-text `<li>` elements appear,
        //    link-only `<li><a>...</a></li>` doesn't double up with an extra `listitem` line, and hidden iframes stay out of `text`.
        let fullSnap = await session.handle(AgentRequest(method: "snapshot"))
        #expect(fullSnap.ok)
        let fullTree = fullSnap.result?["tree"]?.stringValue ?? ""
        #expect(fullTree.contains("First slotted item"))
        #expect(fullTree.contains("Second slotted item"))
        #expect(!fullTree.contains("Unrendered slot fallback"))
        #expect(fullTree.contains("link \"Nav Link\""))
        let hasBareListItem = fullTree.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == "- listitem"
        }
        #expect(!hasBareListItem)

        // Full (non-interactive) snapshot `--depth` limits emitted semantic depth, not raw DOM wrapper depth.
        let fullDepth0 = await session.handle(AgentRequest(method: "snapshot", params: ["maxDepth": .int(0)]))
        #expect(fullDepth0.ok)
        let depth0Tree = fullDepth0.result?["tree"]?.stringValue ?? ""
        #expect(depth0Tree.contains("Deep Button"))
        #expect(!depth0Tree.contains("Nav Link"))

        let feedbackText = await session.handle(AgentRequest(method: "text"))
        #expect(feedbackText.ok)
        let fbTextStr = feedbackText.result?["text"]?.stringValue ?? ""
        #expect(!fbTextStr.contains("Hidden iframe secret"))
        #expect(!fbTextStr.contains("hiddenScriptToken"))

        // 4. `snapshot -i --depth N` respects maxDepth instead of ignoring it under `-i`.
        let shallowSnap = await session.handle(AgentRequest(method: "snapshot", params: ["interactiveOnly": .bool(true), "maxDepth": .int(1)]))
        #expect(shallowSnap.ok)
        let shallowTree = shallowSnap.result?["tree"]?.stringValue ?? ""
        #expect(shallowTree.contains("Shallow Button"))
        #expect(!shallowTree.contains("Deep Button"))

        let deepSnap = await session.handle(AgentRequest(method: "snapshot", params: ["interactiveOnly": .bool(true)]))
        #expect(deepSnap.ok)
        let deepTree = deepSnap.result?["tree"]?.stringValue ?? ""
        #expect(deepTree.contains("Deep Button"))

        // 5. Uncaught exceptions preserve `Error: message` in console capture (not just JSC stack frames).
        _ = await session.handle(AgentRequest(method: "click", params: ["target": .string("#throw-btn")]))
        let sawUncaught = await Self.waitUntil(timeout: .seconds(3)) {
            let resp = await session.handle(AgentRequest(method: "console", params: ["level": .string("error")]))
            let errTexts = (resp.result?["entries"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }
            return errTexts.contains { $0.contains("uncaught-boom-42") }
        }
        #expect(sawUncaught)

        // 6. `eval` errors omit bogus `(line 0, col 0)`.
        let evalErr = await session.handle(AgentRequest(method: "eval", params: ["expression": .string("throw new Error('clean-err')")]))
        #expect(!evalErr.ok)
        let errMsg = evalErr.error?.message ?? ""
        #expect(errMsg.contains("clean-err"))
        #expect(!errMsg.contains("line 0, col 0"))

        // 7. Screenshots default to 1x logical pixels (800x600 matching viewport) to save agent context.
        let shot1x = await session.handle(AgentRequest(method: "screenshot"))
        let shot1xPath = shot1x.result?["path"]?.stringValue
        defer { if let p = shot1xPath { try? FileManager.default.removeItem(atPath: p) } }
        #expect(shot1x.ok)
        #expect(shot1x.result?["width"]?.intValue == 800)
        #expect(shot1x.result?["height"]?.intValue == 600)

        // 8. `wait --url` waits until slow destination actually commits & parses so immediate `text` succeeds,
        //    and `back` returns cleanly to `/feedback` (never skipping it!).
        let clickLink = await session.handle(AgentRequest(method: "click", params: ["target": .string("#slow-link")]))
        #expect(clickLink.ok)
        let waitDest = await session.handle(AgentRequest(method: "wait", params: ["kind": .string("url"), "value": .string("*slow-dest*"), "timeout": .double(5.0)]))
        #expect(waitDest.ok)
        let destText = await session.handle(AgentRequest(method: "text", params: ["selector": .string("#dest-banner")]))
        #expect(destText.ok)
        #expect(destText.result?["text"]?.stringValue == "Arrived cleanly")

        let backResp = await session.handle(AgentRequest(method: "back"))
        #expect(backResp.ok)
        let backURL = backResp.result?["url"]?.stringValue ?? ""
        #expect(backURL.contains("/feedback"))

        // 9. `text` includes same-origin `<iframe>` content, and `<frameset>`/`<frame>` pages work in both `snapshot` & `text`.
        let homeOpen = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/")]))
        #expect(homeOpen.ok)
        let homeText = await session.handle(AgentRequest(method: "text"))
        #expect(homeText.ok)
        let homeTextStr = homeText.result?["text"]?.stringValue ?? ""
        #expect(homeTextStr.contains("Iframe body paragraph"))

        let framesetOpen = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/frameset")]))
        #expect(framesetOpen.ok)
        let framesetSnap = await session.handle(AgentRequest(method: "snapshot"))
        #expect(framesetSnap.ok)
        let fsTree = framesetSnap.result?["tree"]?.stringValue ?? ""
        #expect(fsTree.contains("Top Action"))
        #expect(fsTree.contains("Bottom frame text"))
        let framesetText = await session.handle(AgentRequest(method: "text"))
        #expect(framesetText.ok)
        let fsText = framesetText.result?["text"]?.stringValue ?? ""
        #expect(fsText.contains("Top frame text"))
        #expect(fsText.contains("Bottom frame text"))

        // 10. `dialog --clear` clears recorded dialog history.
        let backHome = await session.handle(AgentRequest(method: "goto", params: ["url": .string(server.baseURL + "/")]))
        #expect(backHome.ok)
        _ = await session.handle(AgentRequest(method: "click", params: ["target": .string("#alert-btn")]))
        let beforeClear = await session.handle(AgentRequest(method: "dialog"))
        #expect((beforeClear.result?["dialogs"]?.arrayValue?.count ?? 0) >= 1)
        let cleared = await session.handle(AgentRequest(method: "dialog", params: ["clear": .bool(true)]))
        #expect(cleared.ok)
        #expect((cleared.result?["cleared"]?.intValue ?? 0) >= 1)
        let afterClear = await session.handle(AgentRequest(method: "dialog"))
        let remainingDialogs = afterClear.result?["dialogs"]?.arrayValue ?? []
        #expect(remainingDialogs.isEmpty)
    }
}

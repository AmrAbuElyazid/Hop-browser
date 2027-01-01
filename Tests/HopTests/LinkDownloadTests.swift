import AppKit
import Darwin
import Foundation
import Testing
import WebKit
@testable import Hop

/// A loopback server for links: pages by path, files a browser shows by
/// path, and any other `.csv` as a file to save, whose body comes a moment
/// after its headers. A path in `redirects` sends you on, `/slow` keeps you
/// waiting, and one under `/private/` wants the name "hop" and the password
/// "secret". It keeps each request's path and `Referer`.
nonisolated final class LinkTestServer: @unchecked Sendable {
    struct ShownFile {
        var type: String
        var body: Data
        /// Bytes promised that never come.
        var missing = 0
    }

    var port: UInt16 { listener.port }
    private let listener: LoopbackListener
    private let queue = DispatchQueue(label: "sh.amr.hop.tests.links", attributes: .concurrent)
    private let pages: [String: String]
    private let shown: [String: ShownFile]
    private let redirects: [String: String]
    private let lock = NSLock()
    private var seen: [(path: String, referer: String?)] = []
    private var files: Set<String> = []

    init(pages: [String: String], shown: [String: ShownFile] = [:], redirects: [String: String] = [:]) throws {
        self.pages = pages
        self.shown = shown
        self.redirects = redirects
        listener = try LoopbackListener()
        listener.start(on: queue) { [weak self] client in
            guard let self else { return _ = Darwin.close(client) }
            serve(client)
        }
    }

    deinit { stop() }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    func stop() { listener.stop() }

    /// From now on `path` is a file to save.
    func turnIntoFile(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        files.insert(path)
    }

    func hits(_ path: String) -> Int { referers(for: path).count }

    func referers(for path: String) -> [String?] {
        lock.lock()
        defer { lock.unlock() }
        return seen.filter { $0.path == path }.map(\.referer)
    }

    private func serve(_ client: Int32) {
        defer { Darwin.close(client) }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.read(client, &buffer, buffer.count)
        guard count > 0 else { return }
        let lines = String(decoding: buffer[0..<count], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1].split(separator: "?").first ?? "/") : "/"
        let referer = lines.first { $0.lowercased().hasPrefix("referer:") }
            .map { String($0.dropFirst("referer:".count)).trimmingCharacters(in: .whitespaces) }
        let signedIn = lines.contains { $0.lowercased().hasPrefix("authorization:") && $0.hasSuffix(" aG9wOnNlY3JldA==") }
        lock.lock()
        seen.append((path, referer))
        let isFile = files.contains(path)
        lock.unlock()
        if path == "/nothing", !isFile {
            send(Data("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n".utf8), to: client)
        } else if let file = shown[path] {
            send(Data("HTTP/1.1 200 OK\r\nContent-Type: \(file.type)\r\nContent-Length: \(file.body.count + file.missing)\r\nConnection: close\r\n\r\n".utf8) + file.body, to: client)
        } else if path == "/slow" {
            // Answers too late to matter.
            usleep(2_000_000)
        } else if let target = redirects[path] {
            // "//localhost/x" is this server by its other name.
            let location = target.replacingOccurrences(of: "//localhost/", with: "http://localhost:\(port)/")
            send(Data("HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: client)
        } else if path.hasPrefix("/private/"), !signedIn {
            let body = Data("<title>Unauthorized</title>Unauthorized".utf8)
            send(Data(("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"Test\"\r\nContent-Type: text/html\r\n"
                + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8) + body, to: client)
        } else if path.hasSuffix(".csv") || isFile {
            let body = Data("a,b\n".utf8)
            send(Data(("HTTP/1.1 200 OK\r\nContent-Type: text/csv\r\nContent-Disposition: attachment; filename=\"\(path.dropFirst())\"\r\n"
                + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8), to: client)
            // The file arrives after the tab that asked for it has gone.
            usleep(400_000)
            send(body, to: client)
        } else if let page = pages[path] {
            let body = Data(page.utf8)
            send(Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body, to: client)
        } else {
            send(Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), to: client)
        }
    }

    private func send(_ data: Data, to client: Int32) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let written = Darwin.write(client, base.advanced(by: sent), raw.count - sent)
                if written <= 0 { break }
                sent += written
            }
        }
    }
}

/// Keeps the questions a page asks as clear as the window they come out of,
/// so none shows on the screen of whoever runs the tests.
private final class ClearWindow: NSWindow {
    override func beginSheet(_ sheet: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        // First, as the sheet is drawn from here on.
        sheet.alphaValue = 0
        super.beginSheet(sheet, completionHandler: completionHandler)
    }
}

/// A page of links, one 36-point row each, in a tab whose page is in a
/// window of its own, and real clicks on them, which go through WebKit to
/// TabController.
@MainActor final class LinkPage {
    let browser = AllTests.Scratch.browser()
    let tab: BrowserTab
    let webView: WKWebView
    let window: NSWindow
    private let rows: [String]
    private var eventNumber = 0
    /// Its own, as a file still arriving when a test ends can turn up after the
    /// clean-up, and the next test's file of that name would be numbered.
    private let downloads = AllTests.Scratch.folder.appendingPathComponent("downloads-\(UUID().uuidString)", isDirectory: true)

    /// `visible`: in a window on screen (clear, and out of the way), which a page needs to ask anything.
    init(_ url: URL, rows: [String], visible: Bool = false) async throws {
        self.rows = rows
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        browser.settings.downloadFolder = downloads.path
        browser.settings.downloadLocation = .folder
        tab = browser.newTab(url)
        webView = try #require(tab.webView)
        webView.frame = NSRect(x: 0, y: 0, width: 600, height: Double(rows.count) * 36 + 8)
        window = ClearWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        if visible {
            window.alphaValue = 0
            window.orderBack(nil)
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while webView.url != url || webView.isLoading {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
        // Drawn once, so a press finds what's under it.
        _ = try await webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 200))", contentWorld: .defaultClient)
    }

    /// `other`: another page in the same window, laid out the same.
    func click(_ id: String, flags: NSEvent.ModifierFlags = [], middle: Bool = false, on other: WKWebView? = nil) async throws {
        let webView = other ?? webView
        let row = try #require(rows.firstIndex(of: id))
        // WebKit lets a page that's never on screen doze off after a few
        // seconds, and clicks then go nowhere; asking it something wakes it.
        _ = try await webView.callAsyncJavaScript("return 1", contentWorld: .defaultClient)
        let point = NSPoint(x: 20, y: webView.frame.height - Double(row) * 36 - 18)
        for type in middle ? [NSEvent.EventType.otherMouseDown, .otherMouseUp] : [.leftMouseDown, .leftMouseUp] {
            eventNumber += 1
            var event = try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: eventNumber, clickCount: 1, pressure: type == .leftMouseDown || type == .otherMouseDown ? 1 : 0))
            // The middle button is button 2, which an event made this way doesn't say.
            if middle, let cgEvent = event.cgEvent {
                cgEvent.setIntegerValueField(.mouseEventButtonNumber, value: 2)
                event = NSEvent(cgEvent: cgEvent) ?? event
            }
            switch type {
            case .leftMouseDown: webView.mouseDown(with: event)
            case .leftMouseUp: webView.mouseUp(with: event)
            case .otherMouseDown: webView.otherMouseDown(with: event)
            default: webView.otherMouseUp(with: event)
            }
        }
    }

    func close() {
        browser.closePeek()
        for tab in Array(browser.tabs.values) { browser.close(tab) }
        window.close()
        try? FileManager.default.removeItem(at: downloads)
    }
}

extension AllTests {
    /// Links opened in a new tab, a split or a peek, with real clicks.
    @MainActor @Suite(.serialized) struct LinkDownloadTests {
        private func eventually(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        /// Links to "another site" go to the same server as localhost.
        private static let otherSite = """
            <script>
              const other = 'http://localhost:' + location.port;
              for (const a of document.querySelectorAll('[data-other]')) a.href = other + a.dataset.other;
            </script>
            """
        private static let style = "<style>body { margin: 0; font: 16px monospace } a { display: block; height: 36px; width: 600px }</style>"

        @Test func aTabOpenedOnlyForAFileToSaveGoes() async throws {
            let server = try LinkTestServer(pages: [
                "/": """
                    <!doctype html><title>Links</title>\(Self.style)
                    <a id="cmd" href="/cmd.csv">cmd</a>
                    <a id="middle" href="/middle.csv">middle</a>
                    <a id="opt" href="/opt.csv">opt</a>
                    <a id="shift" href="/shift.csv">shift</a>
                    <a id="cmdShift" href="/cmd-shift.csv">cmd shift</a>
                    <a id="blank" href="/blank.csv" target="_blank">blank</a>
                    <a id="ask" href="/ask.csv">asked where</a>
                    <a id="page" href="/page.html">page</a>
                    <a id="starts" href="/starts.html">starts a download once shown</a>
                    <a id="pinPeek" data-other="/pin-peek.csv">pinned: to another site</a>
                    <a id="pinBlank" data-other="/pin-blank.csv" target="_blank">pinned: target=_blank to another site</a>
                    <a id="pinOpen" href="#" onclick="window.open(other + '/pin-open.csv'); return false">pinned: window.open to another site</a>
                    \(Self.otherSite)
                    """,
                "/page.html": "<title>Page</title><p>A page",
                "/starts.html": """
                    <title>Starts</title><p>Your download starts in a moment.
                    <script>addEventListener('load', () => setTimeout(() => location = '/starts.csv', 50))</script>
                    """,
            ])
            defer { server.stop() }
            let links = try await LinkPage(URL(string: server.baseURL + "/")!, rows: [
                "cmd", "middle", "opt", "shift", "cmdShift", "blank", "ask", "page", "starts", "pinPeek", "pinBlank", "pinOpen",
            ])
            defer { links.close() }
            let browser = links.browser, opener = links.tab
            let space = try #require(browser.space(opener.spaceID))
            func click(_ id: String, flags: NSEvent.ModifierFlags = [], middle: Bool = false) async throws {
                try await links.click(id, flags: flags, middle: middle)
            }

            /// The click saves the file, and leaves nothing behind: no tab,
            /// pane or peek, and the page it came from in front, on its own.
            func savesAndLeavesNothing(_ label: String, file: String, _ act: () async throws -> Void) async throws {
                let tabsBefore = Set(browser.tabs.keys)
                try await act()
                #expect(await eventually { browser.downloads.items.contains { $0.filename == file && $0.state == .finished } }, "\(label): saved")
                #expect(await eventually(.seconds(3)) { Set(browser.tabs.keys) == tabsBefore && browser.peek == nil }, "\(label): nothing left")
                #expect(browser.split(containing: opener.id, in: space) == nil, "\(label): no split")
                #expect(browser.selectedTab === opener, "\(label): back where it was")
                let saved = browser.downloads.items.first { $0.filename == file }?.destination
                #expect(saved.flatMap { try? Data(contentsOf: $0) } == Data("a,b\n".utf8), "\(label): all of it, after the tab went")
                // What a failure leaves, tidied for the next click.
                browser.closePeek()
                browser.tabs.values.filter { !tabsBefore.contains($0.id) }.forEach { browser.close($0) }
                if browser.selectedTab !== opener { browser.select(opener) }
            }

            // A page stays, even one that starts a download once it's shown.
            for (id, title) in [("starts", "Starts"), ("page", "Page")] {
                let tabsBefore = Set(browser.tabs.keys)
                try await click(id, flags: .command)
                #expect(await eventually { browser.tabs.values.contains { $0.title == title } }, "\(id): shown")
                if id == "starts" {
                    #expect(await eventually { browser.downloads.items.contains { $0.filename == "starts.csv" && $0.state == .finished } })
                }
                try await Task.sleep(for: .milliseconds(300))
                let added = browser.tabs.values.filter { !tabsBefore.contains($0.id) }
                #expect(added.map(\.title) == [title], "\(id): kept")
                added.forEach { browser.close($0) }
            }

            try await savesAndLeavesNothing("⌘-click", file: "cmd.csv") { try await click("cmd", flags: .command) }
            try await savesAndLeavesNothing("middle-click", file: "middle.csv") { try await click("middle", middle: true) }
            try await savesAndLeavesNothing("⌥-click", file: "opt.csv") { try await click("opt", flags: .option) }
            try await savesAndLeavesNothing("⇧-click", file: "shift.csv") { try await click("shift", flags: .shift) }
            try await savesAndLeavesNothing("⇧⌘-click", file: "cmd-shift.csv") { try await click("cmdShift", flags: [.command, .shift]) }
            try await savesAndLeavesNothing("target=_blank", file: "blank.csv") { try await click("blank") }

            // Asked where to save it: the tab goes while the panel is up, and the file still comes.
            browser.settings.downloadLocation = .ask
            var asked: [String] = []
            browser.downloads.choose = { name, folder, _ in
                asked.append(name)
                try? await Task.sleep(for: .milliseconds(300))
                return folder.appendingPathComponent(name)
            }
            try await savesAndLeavesNothing("⌘-click, asked where", file: "ask.csv") { try await click("ask", flags: .command) }
            #expect(asked == ["ask.csv"])
            browser.settings.downloadLocation = .downloads

            // A pinned tab's links to another site open in a peek.
            browser.togglePin(opener)
            #expect(opener.isPinned)
            try await savesAndLeavesNothing("pinned: plain link", file: "pin-peek.csv") { try await click("pinPeek") }
            try await savesAndLeavesNothing("pinned: target=_blank", file: "pin-blank.csv") { try await click("pinBlank") }
            try await savesAndLeavesNothing("pinned: window.open", file: "pin-open.csv") { try await click("pinOpen") }

            // ⇧⌘T brings back the last page closed, not a tab that only saved a file.
            browser.reopenClosed()
            #expect(browser.selectedTab?.url?.path == "/page.html")
        }

        @Test func aLinkOpenedElsewhereSendsTheRefererItsClickWould() async throws {
            let targets = ["cmd", "middle", "opt", "shift", "cmd-shift", "no-referrer", "pin-peek", "pin-blank", "plain"]
            var pages = Dictionary(uniqueKeysWithValues: targets.map { ("/\($0).html", "<title>\($0)</title><p>\($0)") })
            pages["/links/page.html"] = """
                <!doctype html><title>Links</title>\(Self.style)
                <a id="cmd" href="/cmd.html">cmd</a>
                <a id="middle" href="/middle.html">middle</a>
                <a id="opt" href="/opt.html">opt</a>
                <a id="shift" href="/shift.html">shift</a>
                <a id="cmdShift" href="/cmd-shift.html">cmd shift</a>
                <a id="noReferrer" href="/no-referrer.html" rel="noreferrer">no referrer</a>
                <a id="pinPeek" data-other="/pin-peek.html">pinned: to another site</a>
                <a id="pinBlank" data-other="/pin-blank.html" target="_blank">pinned: target=_blank to another site</a>
                <a id="plain" href="/plain.html">plain</a>
                \(Self.otherSite)
                """
            let server = try LinkTestServer(pages: pages)
            defer { server.stop() }
            // Not just the site, so a full Referer and the site alone differ.
            let address = server.baseURL + "/links/page.html?from=links"
            let links = try await LinkPage(URL(string: address)!, rows: [
                "cmd", "middle", "opt", "shift", "cmdShift", "noReferrer", "pinPeek", "pinBlank", "plain",
            ])
            defer { links.close() }
            let browser = links.browser

            /// What the link's page was asked for with, once it was.
            func referer(after id: String, flags: NSEvent.ModifierFlags = [], middle: Bool = false, for path: String) async throws -> String?? {
                let tabsBefore = Set(browser.tabs.keys)
                try await links.click(id, flags: flags, middle: middle)
                _ = await eventually { !server.referers(for: path).isEmpty }
                browser.closePeek()
                browser.tabs.values.filter { !tabsBefore.contains($0.id) }.forEach { browser.close($0) }
                return server.referers(for: path).first
            }
            // Opened in a new tab, a split or a peek: what a plain click sends, by the
            // page's policy (WebKit's default: the whole address on the same site).
            #expect(try await referer(after: "cmd", flags: .command, for: "/cmd.html") == address)
            #expect(try await referer(after: "middle", middle: true, for: "/middle.html") == address)
            #expect(try await referer(after: "opt", flags: .option, for: "/opt.html") == address)
            #expect(try await referer(after: "shift", flags: .shift, for: "/shift.html") == address)
            #expect(try await referer(after: "cmdShift", flags: [.command, .shift], for: "/cmd-shift.html") == address)
            // A link that asks for none sends none.
            #expect(try await referer(after: "noReferrer", flags: .command, for: "/no-referrer.html") == .some(nil))
            // A pinned tab's links to another site, in a peek: only the site, by default.
            browser.togglePin(links.tab)
            #expect(try await referer(after: "pinPeek", for: "/pin-peek.html") == server.baseURL + "/")
            #expect(try await referer(after: "pinBlank", for: "/pin-blank.html") == server.baseURL + "/")
            // A plain click, which WebKit loads itself, for comparison.
            #expect(try await referer(after: "plain", for: "/plain.html") == address)
        }

        /// Pages that save files by themselves, and one with a link to them.
        fileprivate static let automatic = [
            "/quiet.html": "<!doctype html><title>Quiet</title><p>Nothing happens here.",
            "/links.html": """
                <!doctype html><title>Links</title>\(style)
                <a id="file" href="/clicked.csv">a file</a>
                <a id="soon" href="/soon.html">starts soon</a>
                <a id="many" href="#" onclick="for (let i = 1; i <= 4; i++) setTimeout(() => save('/many' + i + '.csv'), i * 200); return false">several</a>
                <a id="late" href="#" onclick="setTimeout(() => save('/late.csv'), 1500); return false">takes a while</a>
                <a id="elsewhere" data-other="/soon.html">another site's</a>
                <a id="burst" href="#" onclick="save('/burst1.csv'); window.open('/burst2.csv'); window.open('/burst3.csv'); return false">windows</a>
                <a id="lateElsewhere" href="#" onclick="setTimeout(() => { location = other + '/export.csv' }, 700); return false">another site's file</a>
                <a id="blank" href="#" onclick="return false">nothing</a>
                <a id="signIn" data-other="/sign-in.html">by way of a sign-in</a>
                \(otherSite)\(save)
                """,
            "/framing.html": "<!doctype html><title>Framing</title><style>body { margin: 0 }</style><iframe id=frame style='border: 0; width: 600px; height: 36px; display: block'></iframe><script>const other = 'http://localhost:' + location.port; frame.src = other + '/in-frame.html'</script>",
            "/in-frame-opens.html": "<!doctype html>\(style)<a href='#' onclick=\"window.open('/soon.html'); return false\">opens a window</a>",
            "/in-frame.html": "<!doctype html>\(style)<a href='/in-frame.csv' download>a file</a>",
            "/back.html": "<!doctype html><title>Back</title>\(save)<script>addEventListener('pageshow', () => setTimeout(() => save('/back.csv'), 30))</script>",
            "/sign-in.html": "<!doctype html><title>Sign in</title><script>setTimeout(() => { location = 'http://127.0.0.1:' + location.port + '/invoice.csv' }, 100)</script>",
            "/soon.html": "<!doctype html><title>Soon</title>\(save)<script>setTimeout(() => save('/soon.csv'), 100)</script>",
        ]
        private static let save = """
            <script>
              function save(path) {
                const a = Object.assign(document.createElement('a'), { href: path, download: '' });
                document.body.append(a); a.click(); a.remove();
              }
            </script>
            """

        @Test func aDownloadYouAskedForStarts() async throws {
            let server = try LinkTestServer(pages: Self.automatic)
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/links.html")), rows: ["file", "soon", "many", "late", "elsewhere", "burst", "lateElsewhere", "blank", "signIn"], visible: true)
            defer { page.close() }
            let downloads = page.browser.downloads
            func names() -> [String] { downloads.items.map(\.filename) }

            // A link clicked, and an export that arrives some time after its click.
            try await page.click("file")
            #expect(await eventually { names() == ["clicked.csv"] })
            try await page.click("late")
            #expect(await eventually { names() == ["late.csv", "clicked.csv"] })
            // A page on the same site that starts one, after a click on the page before.
            try await page.click("soon")
            #expect(await eventually { names() == ["soon.csv", "late.csv", "clicked.csv"] })
            #expect(page.browser.pageQuestion == nil)
            // An address you typed that turns out to be a file.
            page.browser.load(try #require(URL(string: server.baseURL + "/typed.csv")), in: page.tab)
            #expect(await eventually { names().first == "typed.csv" })
            #expect(await eventually { downloads.items.allSatisfy { $0.state == .finished } })
        }

        /// Pages saving files by themselves, in a window on screen: what was
        /// saved, and what was asked.
        @MainActor private final class Automatic {
            let server: LinkTestServer
            let page: LinkPage
            var browser: Browser { page.browser }
            var tab: BrowserTab { page.tab }
            var saved: [String] { browser.downloads.items.map(\.filename).sorted() }
            var here: String { server.baseURL }
            var elsewhere: String { "http://localhost:\(server.port)" }

            init() async throws {
                let rows = ["file", "soon", "many", "late", "elsewhere", "burst", "lateElsewhere", "blank", "signIn"]
                server = try LinkTestServer(pages: LinkDownloadTests.automatic)
                page = try await LinkPage(#require(URL(string: server.baseURL + "/links.html")), rows: rows, visible: true)
            }

            func close() {
                page.close()
                server.stop()
            }

            func open(_ address: String) throws { browser.load(try #require(URL(string: address)), in: tab) }

            /// The page's own script. WebKit takes what a test runs in a
            /// page for something you did, so it's as if just after a click
            /// that's been used, unless one is still good (`afterClick`).
            func script(_ source: String, afterClick: Bool = false) async throws {
                if !afterClick {
                    tab.downloads.input()
                    tab.downloads.wentBack()
                }
                _ = try await page.webView.evaluateJavaScript("setTimeout(() => { \(source) }, 0); 1", in: nil, contentWorld: .page)
            }

            func until(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
                let deadline = ContinuousClock.now + timeout
                while !condition() {
                    if ContinuousClock.now >= deadline { return false }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return true
            }

            /// The site a card asks about, once one is up.
            func asked() async -> String? {
                _ = await until { if case .download = browser.pageQuestion?.kind { true } else { false } }
                return browser.pageQuestion?.site
            }

            /// Nothing asked, for long enough to have been.
            func quiet() async -> Bool {
                try? await Task.sleep(for: .milliseconds(900))
                return browser.pageQuestion == nil
            }

            func answer(_ allowed: Bool, remember: Bool = false) {
                browser.answerQuestion(PageAnswer(allowed: allowed, remember: remember))
            }
        }

        @Test func aDownloadAPageStartsByItselfAsks() async throws {
            let auto = try await Automatic()
            defer { auto.close() }
            // One click is good for one file. The rest wait for one answer.
            try await auto.page.click("many")
            #expect(await auto.asked() == "127.0.0.1")
            #expect(auto.browser.pageQuestion?.remembers == true)
            #expect(await auto.until { auto.server.hits("/many4.csv") == 1 })
            #expect(auto.saved.count == 1)
            auto.answer(true)
            #expect(await auto.until { auto.saved == ["many1.csv", "many2.csv", "many3.csv", "many4.csv"] })

            // Another site's page starts one: the click was on this one. A no
            // stops it, unlisted, and holds without being asked again.
            try await auto.page.click("elsewhere")
            #expect(await auto.asked() == "localhost")
            auto.answer(false)
            try await auto.script("save('/again.csv')")
            #expect(await auto.until { auto.server.hits("/again.csv") == 1 })
            #expect(await auto.quiet())
            #expect(auto.saved.count == 4)
            #expect(await auto.until { !auto.browser.downloads.isDownloading(in: auto.page.webView) })

            // Opened by you again, or reloaded, it may ask again.
            for again in [{ try auto.open(auto.elsewhere + "/soon.html") }, { auto.browser.reload() }] {
                try again()
                #expect(await auto.asked() == "localhost")
                auto.answer(false)
            }
            // Remembered, it needn't. Set back to Ask in the site panel, it
            // does, whatever was said in this tab; and blocked, it's never asked.
            auto.browser.reload()
            _ = await auto.asked()
            auto.answer(true, remember: true)
            #expect(await auto.until { auto.saved.count == 5 })
            #expect(auto.browser.sites["localhost"]?.downloads == true)
            auto.browser.reload()
            #expect(await auto.until { auto.saved.count == 6 })
            auto.browser.setDownloads(nil, for: "localhost")
            try await auto.script("save('/asks.csv')")
            #expect(await auto.asked() == "localhost")
            auto.answer(true)
            #expect(await auto.until { auto.saved.count == 7 })
            auto.browser.setDownloads(nil, for: "localhost")
            try await auto.script("save('/asks-again.csv')")
            #expect(await auto.asked() == "localhost")
            auto.answer(false)
            auto.browser.setDownloads(false, for: "localhost")
            auto.browser.reload()
            #expect(await auto.quiet())
            #expect(auto.saved.count == 7)
        }

        /// The site asked about is the one behind the download, whatever
        /// address the file has, and no other site gets the use of your click.
        @Test func aDownloadIsPutDownToTheSiteThatStartedIt() async throws {
            let auto = try await Automatic()
            defer { auto.close() }
            // A page that goes to another site's file.
            try await auto.script("location = '\(auto.elsewhere)/cross.csv'")
            #expect(await auto.asked() == "127.0.0.1")
            auto.answer(false)
            // Not on the strength of what the other site may do.
            auto.browser.setDownloads(false, for: "127.0.0.1")
            auto.browser.setDownloads(true, for: "localhost")
            try await auto.script("location = '\(auto.elsewhere)/cross2.csv'")
            #expect(await auto.quiet())
            #expect(auto.saved.isEmpty)
            // A page it makes itself is still its own.
            try await auto.script("location = URL.createObjectURL(new Blob([`<a id=a download=made.txt href='data:text/plain,made'></a><script>a.click()</` + `script>`], { type: 'text/html' }))")
            #expect(await auto.quiet())
            #expect(auto.saved.isEmpty)
            auto.browser.setDownloads(nil, for: "127.0.0.1")
            auto.browser.setDownloads(nil, for: "localhost")

            // A click on the page isn't one for another site's frame in it...
            try auto.open(auto.here + "/links.html")
            #expect(await auto.until { auto.page.webView.url?.path() == "/links.html" && !auto.page.webView.isLoading })
            try await auto.page.click("blank")
            try await auto.script("document.body.append(Object.assign(document.createElement('iframe'), { src: '\(auto.elsewhere)/soon.html' }))", afterClick: true)
            #expect(await auto.asked() == "localhost")
            auto.answer(false)
            // ...but is for the page's own export, from wherever that comes.
            try await auto.page.click("lateElsewhere")
            #expect(await auto.until { auto.saved == ["export.csv"] })
            try await auto.page.click("blank")
            try await auto.script("document.body.append(Object.assign(document.createElement('iframe'), { src: '\(auto.elsewhere)/framed.csv' }))", afterClick: true)
            #expect(await auto.until { auto.saved == ["export.csv", "framed.csv"] })
            #expect(auto.browser.pageQuestion == nil)
        }

        /// Windows opened by one click share it, and what Hop opens for you
        /// is good only for that address.
        @Test func oneClickOrAddressIsGoodForOneDownload() async throws {
            let auto = try await Automatic()
            defer { auto.close() }
            let tabs = auto.browser.tabs.count
            try await auto.page.click("burst")
            #expect(await auto.asked() == "127.0.0.1")
            #expect(auto.saved.count == 1, "\(auto.saved)")
            #expect(await auto.until { auto.browser.tabs.count == tabs })
            auto.answer(false)
            #expect(await auto.quiet())
            #expect(auto.saved.count == 1)

            // A click before you went elsewhere is no click on the new page.
            try auto.open(auto.here + "/links.html")
            #expect(await auto.until { !auto.page.webView.isLoading && auto.tab.downloads.page > 1 })
            try await auto.page.click("blank")
            try auto.open(auto.here + "/soon.html")
            #expect(await auto.asked() == "127.0.0.1")
            // Opened again with the question up, the new page asks its own.
            let first = auto.browser.pageQuestion?.id
            try auto.open(auto.here + "/soon.html")
            #expect(await auto.until { auto.browser.pageQuestion != nil && auto.browser.pageQuestion?.id != first })
            auto.answer(false)

            // Addresses that show no page of their own.
            for (n, address) in ["/soon.html#part", "/nothing"].enumerated() {
                try auto.open(auto.here + address)
                try await Task.sleep(for: .milliseconds(300))
                #expect(await auto.until { !auto.page.webView.isLoading })
                auto.tab.downloads.answers = [:]
                try await auto.script("save('/after\(n).csv')")
                #expect(await auto.asked() == "127.0.0.1", "\(address)")
                auto.answer(false)
            }
            // A page that has become a file: Reload is asking for it.
            try auto.open(auto.here + "/links.html")
            #expect(await auto.until { auto.page.webView.url?.path() == "/links.html" && !auto.page.webView.isLoading })
            auto.server.turnIntoFile("/links.html")
            auto.browser.reload()
            #expect(await auto.until { auto.saved.count == 2 })
            #expect(auto.browser.pageQuestion == nil)
        }

        /// A tab opened by a click can go by way of a sign-in on another site.
        @Test func aClickGoesWithTheTabItOpens() async throws {
            let auto = try await Automatic()
            defer { auto.close() }
            try await auto.page.click("signIn", flags: .command)
            #expect(await auto.until { auto.saved == ["invoice.csv"] })
            try await auto.page.click("soon", middle: true)
            #expect(await auto.until { auto.saved == ["invoice.csv", "soon.csv"] })
            #expect(auto.browser.pageQuestion == nil)
        }

        /// The question goes with its page, and waits its turn.
        @Test func aDownloadQuestionLeavesNothingWaiting() async throws {
            let auto = try await Automatic()
            defer { auto.close() }
            let browser = auto.browser
            // After another question, which it doesn't take the place of.
            async let camera = browser.ask(.capture(.camera), site: "127.0.0.1", tab: auto.tab)
            #expect(await auto.until { browser.pageQuestion != nil })
            try await auto.script("save('/waits.csv')")
            #expect(await auto.until { auto.server.hits("/waits.csv") == 1 })
            try await Task.sleep(for: .milliseconds(500))
            #expect(browser.pageQuestion?.kind == .capture(.camera))
            auto.answer(true)
            #expect(await camera.allowed)
            #expect(await auto.asked() == "127.0.0.1")
            // One that does take its place: asked again after it.
            async let location = browser.ask(.location, site: "127.0.0.1", tab: auto.tab)
            #expect(await auto.until { browser.pageQuestion?.kind == .location })
            auto.answer(false)
            #expect(await location.allowed == false)
            #expect(await auto.asked() == "127.0.0.1")
            // The page goes out of sight: a no, and nothing holds it awake.
            #expect(browser.downloads.isDownloading(in: auto.page.webView))
            let other = browser.newTab(URL(string: "about:blank#other"))
            browser.select(other)
            #expect(browser.pageQuestion == nil)
            #expect(await auto.until(.seconds(3)) { !browser.downloads.isDownloading(in: auto.page.webView) })
            #expect(auto.saved.isEmpty)
            #expect(auto.tab.downloads.questions.isEmpty)

            // A pane that leaves its split does the same.
            browser.openInSplit(other, beside: auto.tab, focusIncoming: true)
            browser.select(auto.tab)
            browser.select(other)
            try await auto.script("save('/pane.csv')")
            #expect(await auto.asked() == "127.0.0.1")
            browser.separateSplit(try #require(browser.split(containing: other.id, in: browser.currentSpace)).id)
            #expect(await auto.until(.seconds(3)) { browser.pageQuestion == nil && !browser.downloads.isDownloading(in: auto.page.webView) })
        }

        @Test func whatCountsAsYours() {
            let gate = DownloadGate(), now = Date.now
            gate.showed(host: "www.example.com", nil, forLink: false)
            // VoiceOver's presses each count; a script's after a click don't.
            func takes(_ host: String = "example.com", file: String = "https://cdn.example/file", isPage: Bool = false) -> Bool {
                gate.takes(.init(url: URL(string: file)!, host: host, isPage: isPage), forLink: false)
            }
            gate.acted(in: "example.com", now: now)
            #expect(takes())
            gate.acted(in: "example.com", now: now + 0.5)
            #expect(!takes())
            gate.acted(in: "example.com", now: now + 2)
            #expect(takes())
            gate.input(now: now + 10)
            #expect(takes("files.example.com"))
            gate.acted(in: "example.com", now: now + 12)
            #expect(!takes())
            // A click in a frame is that frame's, which WebKit says.
            gate.input(now: now + 14)
            #expect(!takes("frame.test"))
            gate.acted(in: "frame.test", now: now + 14.1)
            #expect(!takes())
            #expect(takes("frame.test"))
            // Back from signing in elsewhere, but not for a frame, nor from here.
            gate.input(now: now + 15)
            #expect(!takes("frame.test", file: "https://example.com/file"))
            #expect(!takes("frame.test", file: "https://example.com/file", isPage: true))
            gate.showed(host: "sign-in.test", nil, forLink: false)
            #expect(!takes("sign-in.test", file: "https://example.com/file"))
            #expect(takes("sign-in.test", file: "https://example.com/file", isPage: true))
            // Asked for by two at once, each has its own; a page of many frames
            // doesn't push the last out.
            let shared = URL(string: "https://example.com/shared")!
            for host in ["one.test", "two.test"] { gate.asks(for: shared, from: host) }
            for n in 0..<150 { gate.asks(for: URL(string: "https://example.com/frame\(n)")!, from: "example.com") }
            #expect(Set([gate.answered(shared, isPage: false).host, gate.answered(shared, isPage: false).host]) == ["one.test", "two.test"])
            // A page with no site is only itself.
            gate.showed(host: "", nil, forLink: false)
            gate.input(now: now + 20)
            gate.showed(host: "", nil, forLink: false)
            #expect(!takes(""))
            gate.input(now: now + 30)
            #expect(takes(""))
            // Everyone on a shared host is a site of their own.
            #expect(Browser.site(of: "alice.github.io") != Browser.site(of: "evil.github.io"))
            #expect(Browser.site(of: "a.alice.github.io") == "alice.github.io")
            #expect(Browser.site(of: "bucket.s3.amazonaws.com") == "bucket.s3.amazonaws.com")
            #expect(Browser.site(of: "192.168.0.1") != Browser.site(of: "10.0.0.1"))
            #expect(Browser.siteKey(host: "WWW.Example.com") == "example.com")
        }

        /// What you'd call clicking on a file, however it's done.
        @Test func aFileYouPickInAnyWayIsYours() async throws {
            let auto = try await Automatic()
            defer { auto.close() }
            let browser = auto.browser
            func shows(_ path: String) async throws {
                let shown = auto.tab.downloads.page
                try auto.open(auto.here + path)
                try #require(await auto.until { auto.tab.downloads.page > shown && !auto.page.webView.isLoading })
                _ = try await auto.page.webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 200))", contentWorld: .defaultClient)
            }
            // In a frame from another site.
            try await shows("/framing.html")
            try await auto.page.click("file")
            #expect(await auto.until { auto.saved == ["in-frame.csv"] })

            // In a window such a frame opens, whose page then starts it.
            try await shows("/framing.html")
            _ = try await auto.page.webView.evaluateJavaScript("frame.src = other + '/in-frame-opens.html'; 1")
            #expect(await auto.until { auto.server.hits("/in-frame-opens.html") == 1 })
            try await Task.sleep(for: .milliseconds(300))
            try await auto.page.click("file")
            #expect(await auto.until { auto.saved.contains("soon.csv") })
            #expect(browser.pageQuestion == nil)
            for tab in Array(browser.tabs.values) where tab !== auto.tab { browser.close(tab) }

            // By keyboard into a new tab, just after another click.
            try await shows("/links.html")
            try await auto.page.click("blank")
            _ = try await auto.page.webView.callAsyncJavaScript("document.getElementById('file').focus()", contentWorld: .page)
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                                    windowNumber: auto.page.window.windowNumber, context: nil, characters: "\r",
                                                    charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            auto.page.window.makeFirstResponder(auto.page.webView)
            auto.page.webView.keyDown(with: key)
            #expect(await auto.until { auto.saved.contains("clicked.csv") })
            #expect(browser.pageQuestion == nil)

            // In Hop's own viewers, whose clicks the page never sees.
            let shift = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: .shift, timestamp: 0, windowNumber: 0,
                                                        context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
            browser.openPDFLink(try #require(URL(string: auto.here + "/viewer.csv")), from: auto.tab, in: auto.page.webView, event: shift)
            #expect(await auto.until { auto.saved.contains("viewer.csv") })

            // An address typed into a tab still waiting on its link.
            browser.openInNewTab(try #require(URL(string: auto.here + "/nothing")), from: auto.tab, background: false)
            let waiting = try #require(browser.selectedTab)
            #expect(waiting.followsLink && waiting !== auto.tab)
            try await Task.sleep(for: .milliseconds(200))
            browser.load(try #require(URL(string: auto.here + "/typed.csv")), in: waiting)
            #expect(await auto.until { auto.saved.contains("typed.csv") })
            #expect(browser.tabs[waiting.id] === waiting)
            #expect(browser.pageQuestion == nil)
        }

        /// Ways round the question, or round a no.
        @Test func aPageCantGetRoundTheQuestion() async throws {
            let auto = try await Automatic()
            defer { auto.close() }
            let browser = auto.browser
            // Another site's frame that goes by way of this one.
            try await auto.page.click("blank")
            try await auto.script("document.body.append(Object.assign(document.createElement('iframe'), { src: '\(auto.elsewhere)/sign-in.html' }))", afterClick: true)
            #expect(await auto.asked() == "localhost")
            auto.answer(false)
            // An address that showed nothing, and later has a file.
            try auto.open(auto.here + "/nothing")
            try await Task.sleep(for: .milliseconds(300))
            #expect(await auto.until { !auto.page.webView.isLoading })
            auto.server.turnIntoFile("/nothing")
            try await auto.script("location = '/nothing'")
            #expect(await auto.asked() == "127.0.0.1")
            // Said in the site panel while it waits behind another question.
            async let camera = browser.ask(.capture(.camera), site: "127.0.0.1", tab: auto.tab)
            #expect(await auto.until { browser.pageQuestion?.kind == .capture(.camera) })
            browser.setDownloads(false, for: "127.0.0.1")
            auto.answer(false)
            _ = await camera
            #expect(await auto.quiet())
            #expect(await auto.until { !browser.downloads.isDownloading(in: auto.page.webView) })

            // A frame cut off from the page's site, on a site you've blocked.
            try await auto.script("document.body.append(Object.assign(document.createElement('iframe'), { sandbox: 'allow-scripts allow-downloads', srcdoc: `<a id=a download=cut.txt href='data:text/plain,cut'></a><script>a.click()</` + `script>` }))")
            #expect(await auto.quiet())

            // Hop reloading a page that crashed isn't you opening it again.
            browser.setDownloads(nil, for: "127.0.0.1")
            auto.tab.downloads.answers["127.0.0.1"] = false
            let shown = auto.tab.downloads.page
            auto.tab.controller?.webViewWebContentProcessDidTerminate(auto.page.webView)
            #expect(await auto.until { auto.tab.downloads.page > shown })
            #expect(auto.tab.downloads.answers["127.0.0.1"] == false)

            // Back to a page that starts one: the click was on the page you left.
            try auto.open(auto.here + "/back.html")
            #expect(await auto.asked() == "127.0.0.1")
            auto.answer(false)
            #expect(await auto.until { auto.tab.downloads.answers["127.0.0.1"] == false })
            auto.tab.downloads.answers = [:]
            try await auto.script("location = '/links.html'")
            #expect(await auto.until { auto.page.webView.url?.path() == "/links.html" && !auto.page.webView.isLoading })
            try await auto.page.click("blank")
            browser.goBack()
            #expect(await auto.asked() == "127.0.0.1")
            // Opened again at once, the new page asks for itself.
            try auto.open(auto.here + "/back.html")
            let first = browser.pageQuestion?.id
            #expect(await auto.until { browser.pageQuestion != nil && browser.pageQuestion?.id != first })
            auto.answer(false)
            #expect(auto.saved.isEmpty)
        }

        /// A question in a Little Hop window is still there when the main
        /// window shows something else.
        @Test func aLittleHopQuestionStaysWithItsWindow() async throws {
            let browser = AllTests.Scratch.browser()
            let one = browser.newTab(URL(string: "about:blank#one")), two = browser.newTab(URL(string: "about:blank#two"))
            let id = browser.openLittle(try #require(URL(string: "about:blank#little")))
            let little = try #require(browser.littleTab(id))
            defer {
                browser.closeLittle(id)
                for tab in [one, two] { browser.close(tab) }
            }
            // A page asks once it's there: its arrival would drop the question.
            try #require(await eventually { little.webView?.url != nil && little.webView?.isLoading == false })
            async let answer = browser.ask(.download(name: "file.zip"), site: "example.test", tab: little)
            #expect(await eventually { browser.pageQuestion != nil })
            browser.select(one)
            browser.select(two)
            #expect(browser.pageQuestion?.tabID == little.id)
            browser.answerQuestion(PageAnswer(allowed: true))
            #expect(await answer.allowed)
        }

        @Test func aPageOutOfSightCantStartADownload() async throws {
            let server = try LinkTestServer(pages: Self.automatic)
            defer { server.stop() }
            let page = try await LinkPage(#require(URL(string: server.baseURL + "/quiet.html")), rows: ["none"])
            defer { page.close() }
            let hidden = page.browser.newTab(URL(string: server.baseURL + "/soon.html"), select: false)
            page.browser.wake(hidden)
            // Held while Hop sees whether the page can ask, then stopped.
            let webView = try #require(hidden.webView)
            #expect(await eventually { page.browser.downloads.isDownloading(in: webView) })
            #expect(await eventually { !page.browser.downloads.isDownloading(in: webView) })
            #expect(server.hits("/soon.csv") == 1)
            #expect(page.browser.downloads.items.isEmpty)
            #expect(page.browser.pageQuestion == nil)
        }
    }
}

import AppKit
import Darwin
import Foundation
import Testing
import WebKit
@testable import Hop

/// A loopback server for links: pages by path, and any `.csv` as a file to
/// save, whose body comes a moment after its headers. It keeps each
/// request's path and `Referer`.
nonisolated final class LinkTestServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "sh.amr.hop.tests.links", attributes: .concurrent)
    private let pages: [String: String]
    private let lock = NSLock()
    private var seen: [(path: String, referer: String?)] = []
    private var source: DispatchSourceRead?

    init(pages: [String: String]) throws {
        self.pages = pages
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "LinkTestServer", code: Int(errno)) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "LinkTestServer", code: Int(errno))
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        port = UInt16(bigEndian: actual.sin_port)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll() }
        source.setCancelHandler { Darwin.close(fd) }
        self.source = source
        source.resume()
    }

    deinit { stop() }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    func stop() {
        source?.cancel()
        source = nil
    }

    func referers(for path: String) -> [String?] {
        lock.lock()
        defer { lock.unlock() }
        return seen.filter { $0.path == path }.map(\.referer)
    }

    private func acceptAll() {
        while true {
            let client = Darwin.accept(listenFD, nil, nil)
            if client < 0 { break }
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL, 0) & ~O_NONBLOCK)
            var one: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            queue.async { [weak self] in self?.serve(client) }
        }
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
        lock.lock()
        seen.append((path, referer))
        lock.unlock()
        if path.hasSuffix(".csv") {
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

extension AllTests {
    /// Links opened in a new tab, a split or a peek, with real clicks that
    /// go through WebKit to TabController.
    @MainActor @Suite(.serialized) struct LinkDownloadTests {
        private func eventually(_ timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        /// The page's links, one 36-point row each, in a window of their own.
        struct Links {
            static let rows = ["cmd", "middle", "opt", "shift", "cmdShift", "blank", "ask", "page", "starts", "pinPeek", "pinBlank", "pinOpen"]
            static let height = 440.0

            /// Links to "another site" go to the same server as localhost.
            static let page = """
                <!doctype html><title>Links</title>
                <style>body { margin: 0; font: 16px monospace } a { display: block; height: 36px; width: 600px }</style>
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
                <script>
                  const other = 'http://localhost:' + location.port;
                  for (const a of document.querySelectorAll('[data-other]')) a.href = other + a.dataset.other;
                </script>
                """
        }

        @Test func aTabOpenedOnlyForAFileToSaveGoes() async throws {
            let server = try LinkTestServer(pages: [
                "/": Links.page,
                "/page.html": "<title>Page</title><p>A page",
                "/starts.html": """
                    <title>Starts</title><p>Your download starts in a moment.
                    <script>addEventListener('load', () => setTimeout(() => location = '/starts.csv', 50))</script>
                    """,
            ])
            defer { server.stop() }

            let browser = Scratch.browser()
            let opener = browser.newTab(URL(string: server.baseURL + "/")!)
            let webView = try #require(opener.webView)
            webView.frame = NSRect(x: 0, y: 0, width: 600, height: Links.height)
            let window = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = webView
            defer {
                browser.closePeek()
                for tab in Array(browser.tabs.values) { browser.close(tab) }
                window.close()
                browser.downloads.items.compactMap(\.destination).forEach { try? FileManager.default.removeItem(at: $0) }
            }
            #expect(await eventually { webView.url?.path == "/" && !webView.isLoading })
            // Drawn once, so a press finds what's under it.
            _ = try await webView.callAsyncJavaScript("await new Promise((done) => setTimeout(done, 200))", contentWorld: .defaultClient)
            let space = try #require(browser.space(opener.spaceID))

            var eventNumber = 0
            func click(_ id: String, flags: NSEvent.ModifierFlags = [], middle: Bool = false) async throws {
                let row = try #require(Links.rows.firstIndex(of: id))
                // WebKit lets a page that's never on screen doze off after a few
                // seconds, and clicks then go nowhere; asking it something wakes it.
                _ = try await webView.callAsyncJavaScript("return 1", contentWorld: .defaultClient)
                let point = NSPoint(x: 20, y: Links.height - Double(row) * 36 - 18)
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
    }
}

import AppKit
import Darwin
import Foundation
import HopAgent
import Testing
import WebKit
@testable import Hop

/// A loopback server of files that don't all arrive. `/cut/NAME` sends part
/// of its file and drops the connection, `/slow/NAME` sends part and waits
/// until it's released, and `/empty/NAME` drops after its headers. Any of
/// them is whole once `mend()` is called.
nonisolated private final class PartialFileServer: @unchecked Sendable {
    static let whole = Data(repeating: 7, count: 400_000)
    static let part = 100_000

    private let listener: LoopbackListener
    private let queue = DispatchQueue(label: "sh.amr.hop.tests.partial", attributes: .concurrent)
    private let lock = NSLock()
    private var mended = false, stopped = false
    private var page: String?
    private var asked: [String] = []

    init() throws {
        listener = try LoopbackListener()
        listener.start(on: queue) { [weak self] client in
            guard let self else { return _ = Darwin.close(client) }
            serve(client)
        }
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port)\(path)")! }

    /// What each request said, headers and all.
    var requests: [String] { lock.withLock { asked } }

    /// Everything from now on is whole, and what's waiting gets the rest.
    func mend(_ mended: Bool = true) { lock.withLock { self.mended = mended } }

    /// Everything from now on is a web page, with this status.
    func answerWithPage(_ status: String) { lock.withLock { page = status } }

    /// Everything but `/signin` from now on sends you to this address.
    func redirect(to address: String) { answerWithPage("302 Found\r\nLocation: \(address)") }

    func stop() {
        lock.withLock { stopped = true }
        listener.stop()
    }

    private func serve(_ client: Int32) {
        defer { Darwin.close(client) }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let count = Darwin.read(client, &buffer, buffer.count)
        guard count > 0 else { return }
        let request = String(decoding: buffer[0..<count], as: UTF8.self)
        let path = String(request.split(separator: " ").dropFirst().first ?? "/")
        let isWhole = lock.withLock { asked.append(request); return mended }
        let status = ["/", "/signin"].contains(path) ? "200 OK" : lock.withLock { page }
        if let status {
            let page = "<title>Files</title>"
            return send(Data("HTTP/1.1 \(status)\r\nContent-Type: text/html\r\nSet-Cookie: who=me\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)".utf8), to: client)
        }
        send(Data(("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n"
            + "Content-Disposition: attachment; filename=\"\((path as NSString).lastPathComponent)\"\r\n"
            + "Content-Length: \(Self.whole.count)\r\nConnection: close\r\n\r\n").utf8), to: client)
        if isWhole { return send(Self.whole, to: client) }
        if !path.hasPrefix("/empty/") { send(Self.whole.prefix(Self.part), to: client) }
        guard path.hasPrefix("/slow/") else { return _ = usleep(300_000) }
        while !lock.withLock({ mended || stopped }) { usleep(20_000) }
        if lock.withLock({ mended }) { send(Self.whole.dropFirst(Self.part), to: client) }
    }

    private func send(_ data: Data, to client: Int32) {
        data.withUnsafeBytes { raw in
            var sent = 0
            while let base = raw.baseAddress, sent < raw.count {
                let written = Darwin.write(client, base.advanced(by: sent), raw.count - sent)
                if written <= 0 { break }
                sent += written
            }
        }
    }
}

extension AllTests {
    /// What's on disk while a download runs, and once it stops.
    @MainActor @Suite(.serialized) final class DownloadFileTests {
        private let server: PartialFileServer
        private let browser = Scratch.browser()
        private let tab: BrowserTab
        private let folder: URL
        private var downloads: DownloadManager { browser.downloads }

        init() throws {
            server = try PartialFileServer()
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("hop-partial-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            browser.settings.downloadFolder = folder.path
            browser.settings.downloadLocation = .folder
            tab = browser.newTab(server.url("/"))
        }

        private func close() {
            server.stop()
            browser.close(tab, remembering: false)
            try? FileManager.default.removeItem(at: folder)
        }

        private var files: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        }

        private func contents(_ name: String) -> Data? { try? Data(contentsOf: folder.appendingPathComponent(name)) }

        private func eventually(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(10)
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        /// Opens the address, once the page before it is there, and gives its download.
        private func download(_ path: String) async throws -> DownloadItem {
            #expect(await eventually { tab.webView?.isLoading == false })
            let count = downloads.items.count
            browser.load(server.url(path), in: tab)
            try #require(await eventually { downloads.items.count > count })
            return downloads.items[0]
        }

        /// The save panel's answer: this name, in the folder.
        private func choosing(_ name: String) {
            browser.settings.downloadLocation = .ask
            downloads.choose = { [folder] _, _, _ in folder.appendingPathComponent(name) }
        }

        @Test func aDownloadCutOffLeavesNoFile() async throws {
            defer { close() }
            for path in ["/cut/installer.dmg", "/empty/notes.zip"] {
                let item = try await download(path)
                #expect(await eventually { item.state == .failed })
                #expect(await eventually { files.isEmpty }, "\(path) left \(files)")
            }
        }

        @Test func aReplacedFileStaysUntilTheNewOneIsComplete() async throws {
            defer { close() }
            let old = Data("the good one".utf8)
            try old.write(to: folder.appendingPathComponent("installer.dmg"))
            choosing("installer.dmg")

            let cut = try await download("/cut/installer.dmg")
            #expect(await eventually { cut.state == .failed })
            #expect(await eventually { files == ["installer.dmg"] }, "\(files)")
            #expect(contents("installer.dmg") == old)

            let slow = try await download("/slow/installer.dmg")
            #expect(await eventually { slow.fraction > 0 })
            #expect(contents("installer.dmg") == old)
            server.mend()
            #expect(await eventually { slow.state == .finished })
            #expect(files == ["installer.dmg"])
            #expect(contents("installer.dmg") == PartialFileServer.whole)
            #expect(slow.filename == "installer.dmg")
            #expect(slow.destination?.lastPathComponent == "installer.dmg")
        }

        /// Keeps Hop's own writes waiting until it's called.
        private func holdWrites() -> () -> Void {
            let held = DispatchSemaphore(value: 0)
            FileWriting.start { held.wait() } then: { _ in }
            return { held.signal() }
        }

        @Test func aLargeFileIsWrittenOffTheMainThread() async throws {
            defer { close() }
            let release = holdWrites()
            downloads.save(Data("[1]".utf8), named: "large.json", from: nil)
            let item = try #require(downloads.items.first)
            #expect(item.state == .running)
            #expect(files.isEmpty)
            release()
            #expect(await eventually { item.state == .finished })
            #expect(contents("large.json") == Data("[1]".utf8))
        }

        @Test func aSaveThatFailsLeavesNoFileAndKeepsTheOneItWouldReplace() async throws {
            defer { close() }
            let old = Data("the good one".utf8)
            try old.write(to: folder.appendingPathComponent("page.json"))
            choosing("page.json")
            // The write stops part-way, as on a disk that fills up.
            var limit = rlimit()
            getrlimit(RLIMIT_FSIZE, &limit)
            let usual = limit
            limit.rlim_cur = 32 << 20
            signal(SIGXFSZ, SIG_IGN)
            setrlimit(RLIMIT_FSIZE, &limit)
            defer {
                var usual = usual
                setrlimit(RLIMIT_FSIZE, &usual)
                signal(SIGXFSZ, SIG_DFL)
            }
            downloads.save(Data(repeating: 1, count: 64 << 20), named: "page.json", from: nil)
            #expect(await eventually { downloads.items.first?.state == .failed })
            #expect(files == ["page.json"])
            #expect(contents("page.json") == old)
        }

        @Test func saveAsWritesOffTheMainThreadInOrder() async throws {
            defer { close() }
            #expect(await eventually { tab.webView?.isLoading == false })
            let webView = try #require(tab.webView)
            let file = folder.appendingPathComponent("large.json")
            let release = holdWrites()
            var saved: [Int] = []
            func save(_ number: Int) -> Task<Void, any Error> {
                let data = Data("[\(number)]".utf8)
                tab.jsonViewer = JSONViewerModel(prepared: JSONViewerModel.prepare(data: data), data: data, fileName: "large.json", sourceURL: nil)
                return Task {
                    try await browser.writePage(of: tab, webView: webView, as: .json, to: file)
                    saved.append(number)
                }
            }
            let first = save(1)
            // The main thread goes on meanwhile.
            for _ in 0..<5 { try await Task.sleep(for: .milliseconds(1)) }
            let second = save(2)
            for _ in 0..<5 { try await Task.sleep(for: .milliseconds(1)) }
            #expect(saved.isEmpty)
            #expect(files.isEmpty)
            release()
            try await first.value
            try await second.value
            // Of two saves to one place, the later stays.
            #expect(contents("large.json") == Data("[2]".utf8))
        }

        @Test func quittingWaitsForAFileBeingWritten() async throws {
            defer { close() }
            let old = Data("the good one".utf8), new = Data("[1]".utf8)
            try old.write(to: folder.appendingPathComponent("page.json"))
            choosing("page.json")
            let release = holdWrites()
            downloads.save(new, named: "page.json", from: nil)
            #expect(await eventually { !downloads.items.isEmpty })
            #expect(contents("page.json") == old)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { release() }
            DownloadManager.finishForQuit()
            // In place too, with nothing left for the main thread to do.
            #expect(files == ["page.json"])
            #expect(contents("page.json") == new)
        }

        @Test func quittingRightAfterCancelLeavesNoFile() async throws {
            defer { close() }
            let item = try await download("/slow/map.pdf")
            #expect(await eventually { item.fraction > 0 && files == ["map.pdf"] })
            downloads.cancel(item)
            #expect(item.isStopping)
            #expect(!item.canRetry)
            DownloadManager.finishForQuit()
            #expect(files.isEmpty)
            #expect(await eventually { !item.isStopping })
        }

        @Test func aFilePutInADownloadsPlaceIsLeftAlone() async throws {
            defer { close() }
            let item = try await download("/slow/map.pdf")
            #expect(await eventually { item.fraction > 0 && files == ["map.pdf"] })
            let mine = Data("mine".utf8)
            try mine.write(to: folder.appendingPathComponent("map.pdf"), options: .atomic)
            downloads.cancel(item)
            #expect(await eventually { !item.isStopping })
            #expect(contents("map.pdf") == mine)
        }

        @Test func aFileChangedSinceYouAgreedToReplaceItStays() async throws {
            defer { close() }
            let file = folder.appendingPathComponent("installer.dmg")
            try Data("the old one".utf8).write(to: file)
            choosing("installer.dmg")
            let item = try await download("/cut/installer.dmg")
            #expect(await eventually { item.state == .failed })
            let newer = Data("a newer one".utf8)
            try newer.write(to: file, options: .atomic)
            server.mend()
            downloads.retry(item)
            #expect(await eventually { item.state == .finished })
            #expect(files == ["installer 2.dmg", "installer.dmg"])
            #expect(contents("installer.dmg") == newer)
            #expect(item.filename == "installer 2.dmg")
        }

        @Test func tryingAgainAsksWhereWhenTheFolderHasGone() async throws {
            defer { close() }
            let gone = folder.appendingPathComponent("Drive", isDirectory: true)
            try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
            choosing("Drive/a.bin")
            let item = try await download("/cut/a.bin")
            #expect(await eventually { item.state == .failed })
            try FileManager.default.removeItem(at: gone)
            server.mend()
            // Canceled there, it stays in the list to try again.
            downloads.choose = { _, _, _ in nil }
            downloads.retry(item)
            #expect(await eventually { item.state == .canceled })
            #expect(downloads.items.map(\.id) == [item.id])
            #expect(files.isEmpty)
            #expect(item.canRetry)
            choosing("here.bin")
            downloads.retry(item)
            #expect(await eventually { item.state == .finished })
            #expect(files == ["here.bin"])
        }

        @Test func aCanceledDownloadStopsAndLeavesNoFile() async throws {
            defer { close() }
            let item = try await download("/slow/map.pdf")
            #expect(await eventually { item.fraction > 0 && files == ["map.pdf"] })
            #expect(item.isArriving)
            downloads.cancel(item)
            #expect(item.state == .canceled)
            #expect(downloads.announced == nil)
            // WebKit's word that it stopped doesn't make it a failure.
            #expect(await eventually { !item.isStopping })
            #expect(files.isEmpty)
            #expect(item.state == .canceled)
            #expect(!downloads.isBusy)
            // Its name comes too late to be given a place.
            #expect(await downloads.destination(for: item, named: "map.pdf", over: nil) == nil)
        }

        @Test func tryingAgainGetsTheWholeFileInTheSamePlace() async throws {
            defer { close() }
            let old = Data("the good one".utf8)
            try old.write(to: folder.appendingPathComponent("installer.dmg"))
            choosing("installer.dmg")
            let item = try await download("/cut/installer.dmg")
            #expect(await eventually { item.state == .failed })
            // Neither its page nor the save panel is needed again. Another
            // page keeps these cookies, which are only in memory in tests.
            downloads.choose = { _, _, _ in Issue.record("asked where to save it again"); return nil }
            let other = browser.newTab(server.url("/"))
            defer { browser.close(other, remembering: false) }
            #expect(await eventually { other.webView?.isLoading == false && other.webView?.url != nil })
            browser.close(tab, remembering: false)
            server.mend()
            #expect(item.canRetry)
            downloads.retry(item)
            #expect(item.state == .running)
            #expect(await eventually { item.state == .finished })
            #expect(downloads.items.count == 1)
            #expect(files == ["installer.dmg"])
            #expect(contents("installer.dmg") == PartialFileServer.whole)
            // Asked for with the page's cookies, as Safari.
            let request = try #require(server.requests.last)
            #expect(request.contains("who=me"))
            #expect(request.contains(SafariVersion.userAgentName))
            #expect(!item.canRetry)
        }

        @Test func aDownloadThatNeverStartedAsksWhereWhenTriedAgain() async throws {
            defer { close() }
            let item = try await download("/slow/a.bin")
            #expect(await eventually { item.fraction > 0 })
            downloads.cancel(item)
            #expect(await eventually { !item.isStopping })
            // As if the site couldn't be reached: no answer, so no place yet.
            item.destination = nil
            choosing("chosen.bin")
            server.mend()
            downloads.retry(item)
            #expect(downloads.items.isEmpty)
            #expect(await eventually { item.state == .finished })
            #expect(downloads.items.map(\.filename) == ["chosen.bin"])
        }

        @Test func onlyWhatTheSameRequestGetsCanBeTriedAgain() throws {
            defer { close() }
            let item = DownloadItem(filename: "a.csv")
            item.dataStore = browser.dataStore(for: browser.currentSpace.profileID)
            item.state = .failed
            #expect(!item.canRetry)
            item.request = URLRequest(url: server.url("/a.csv"))
            #expect(item.canRetry)
            item.request?.httpMethod = "POST"
            #expect(!item.canRetry)
            item.request = URLRequest(url: try #require(URL(string: "blob:https://example.com/1")))
            #expect(!item.canRetry)
        }

        @Test func onlyAFinishedDownloadOpens() async throws {
            defer { close() }
            var opened: [String] = []
            let usual = DownloadManager.openFile
            defer { DownloadManager.openFile = usual }
            DownloadManager.openFile = { opened.append($0.lastPathComponent) }
            let item = try await download("/slow/map.pdf")
            downloads.open(item)
            #expect(opened.isEmpty)
            server.mend()
            #expect(await eventually { item.state == .finished })
            downloads.open(item)
            #expect(opened == ["map.pdf"])
            #expect(downloads.announced == nil)
            // Moved away, with a new download arriving in its place.
            try FileManager.default.removeItem(at: folder.appendingPathComponent("map.pdf"))
            server.mend(false)
            let next = try await download("/slow/map.pdf")
            #expect(await eventually { files == ["map.pdf"] })
            downloads.open(item)
            #expect(opened.count == 1)
            downloads.cancel(next)
            #expect(await eventually { !next.isStopping })
        }

        @Test func quittingAsksOnlyWhileSomethingIsDownloading() async throws {
            defer { close() }
            let quitting = QuitQuestion()
            var asked: [[String]] = []
            var answer = false
            quitting.ask = { asked.append($0); return answer }
            #expect(quitting.applicationShouldTerminate(NSApp) == .terminateNow)
            #expect(asked.isEmpty)

            let item = try await download("/slow/map.pdf")
            #expect(await eventually { item.fraction > 0 && files == ["map.pdf"] })
            #expect(quitting.applicationShouldTerminate(NSApp) == .terminateCancel)
            #expect(asked == [["map.pdf"]])
            #expect(files == ["map.pdf"])
            answer = true
            #expect(quitting.applicationShouldTerminate(NSApp) == .terminateNow)
            DownloadManager.finishForQuit()
            #expect(files.isEmpty)
        }

        @Test func aFileThatGotToTheNameFirstIsLeftAlone() throws {
            defer { close() }
            let file = folder.appendingPathComponent("installer.dmg")
            try Data("another app's".utf8).write(to: file)
            DownloadDelegate.removePart(file, received: 0)
            #expect(files == ["installer.dmg"])
        }

        @Test func tryingAgainSavesNothingButTheFile() async throws {
            defer { close() }
            let item = try await download("/cut/installer.dmg")
            #expect(await eventually { item.state == .failed })
            // An error, a sign-in page, and a site that can't be reached.
            for status in ["404 Not Found", "200 OK", nil] {
                if let status { server.answerWithPage(status) } else { server.stop() }
                downloads.retry(item)
                #expect(item.isArriving)
                #expect(await eventually { item.state == .failed }, "\(status ?? "unreachable")")
                #expect(files.isEmpty)
                #expect(item.canRetry)
            }
        }

        @Test func aSignInPageIsntSavedAsAPageYouDownloaded() async throws {
            defer { close() }
            let table = try await download("/cut/table.xls")
            #expect(await eventually { table.state == .failed })
            let item = try await download("/cut/report.html")
            #expect(await eventually { item.state == .failed })
            server.redirect(to: "/signin")
            downloads.retry(item)
            #expect(await eventually { item.state == .failed })
            #expect(server.requests.last?.contains("GET /signin") == true)
            #expect(files.isEmpty)
            // Nor is another app opened.
            server.redirect(to: "hop-test-no-such-app://open")
            downloads.retry(item)
            #expect(await eventually { item.state == .failed })
            #expect(files.isEmpty)
            // The page itself is, from the same address.
            server.answerWithPage("200 OK")
            downloads.retry(item)
            #expect(await eventually { item.state == .finished })
            #expect(files == ["report.html"])
            // So is one its site says to save, whatever its name.
            server.answerWithPage("200 OK\r\nContent-Disposition: attachment; filename=\"table.xls\"")
            downloads.retry(table)
            #expect(await eventually { table.state == .finished })
            #expect(files == ["report.html", "table.xls"])
        }

        @Test func stoppingBeforeItsBackLeavesAnotherFileOfThatName() async throws {
            defer { close() }
            let item = try await download("/cut/map.pdf")
            #expect(await eventually { item.state == .failed && files.isEmpty })
            // The name went to another download meanwhile.
            let whole = Data("the good one".utf8)
            try whole.write(to: folder.appendingPathComponent("map.pdf"))
            downloads.retry(item)
            downloads.cancel(item)
            #expect(item.state == .canceled)
            #expect(await eventually { !item.isStopping })
            #expect(contents("map.pdf") == whole)
            // Tried again, it goes beside it.
            server.mend()
            downloads.retry(item)
            #expect(await eventually { item.state == .finished })
            #expect(files == ["map 2.pdf", "map.pdf"])
            #expect(contents("map.pdf") == whole)
        }

        @Test func aDownloadOutlivesItsPrivateWindow() async throws {
            defer { close() }
            try Data("the good one".utf8).write(to: folder.appendingPathComponent("installer.dmg"))
            var settings = browser.settings
            settings.downloadLocation = .ask
            for path in ["/cut/late.pdf", "/slow/installer.dmg"] {
                var window: Browser? = Browser.makePrivate(settings: settings)
                weak var manager = window?.downloads
                let name = (path as NSString).lastPathComponent
                manager?.choose = { [folder] _, _, _ in folder.appendingPathComponent(name) }
                window?.newTab(server.url(path))
                #expect(await eventually { manager?.items.first?.isArriving == true && files.count == 2 })
                window?.closeEverything()
                window = nil
                if path.hasPrefix("/slow/") {
                    #expect(DownloadManager.arriving.map(\.filename) == [name])
                    server.mend()
                }
                // Its file is removed, or put in place, and then it's let go of.
                #expect(await eventually { files == ["installer.dmg"] && manager == nil }, "\(files)")
            }
            #expect(contents("installer.dmg") == PartialFileServer.whole)
        }
    }
}

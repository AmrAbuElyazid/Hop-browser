import Darwin
import Foundation
import Testing
import WebKit
@testable import Hop

/// Pure core hygiene tests: Fuzzy scoring, PinnedTree operations, Download filename
/// safety, ExternalLinks scheme guard, HistoryStore key/completion, and Stuck process safety.
@Suite struct CorePureHygieneTests {
    @Test func fuzzyScoringRanksPrefixOverWordBoundaryOverMidWordOverScattered() {
        let prefix = Fuzzy.score("hop", "hop browser")
        let boundary = Fuzzy.score("bro", "hop browser")
        let midWord = Fuzzy.score("row", "hop browser")
        let scattered = Fuzzy.score("hbr", "hop browser")
        let miss = Fuzzy.score("xyz", "hop browser")

        #expect(prefix > boundary)
        #expect(boundary > midWord)
        #expect(midWord >= Fuzzy.substring)
        #expect(midWord > scattered)
        #expect(scattered > 0)
        #expect(miss == 0)
        #expect(Fuzzy.score("", "hop") == 0)
        #expect(Fuzzy.score("longer", "hi") == 0)
        // Canonical composition: NFD "cafe\u{0301}" matches NFC "café".
        #expect(Fuzzy.score("cafe\u{0301}", "CAFÉ") >= Fuzzy.substring)
    }

    @Test func pinnedTreeOperationsClampIndicesAndRespectFolderState() {
        let t1 = UUID(), t2 = UUID(), t3 = UUID(), t4 = UUID()
        let inner = Folder(name: "Inner", isOpen: false, children: [.tab(t3)])
        let outer = Folder(name: "Outer", isOpen: true, children: [.tab(t2), .folder(inner)])
        var tree: [PinnedNode] = [.tab(t1), .folder(outer)]

        #expect(tree.tabIDs == [t1, t2, t3])
        // `inner` is closed, so `t3` is hidden from `visibleTabIDs`.
        #expect(tree.visibleTabIDs == [t1, t2])
        #expect(tree.folders.map(\.depth) == [0, 1])

        let loc = tree.location(of: t3)
        #expect(loc?.parent == inner.id)
        #expect(loc?.index == 0)
        #expect(tree.location(of: UUID()) == nil)

        // Inserting with out-of-bounds indices clamps cleanly and respects `opening: false`.
        let inserted = tree.insert(.tab(t4), parent: inner.id, at: 99, opening: false)
        #expect(inserted)
        #expect(tree.visibleTabIDs == [t1, t2]) // `inner` stayed closed
        let missingParent = tree.insert(.tab(UUID()), parent: UUID(), at: 0)
        #expect(missingParent == false)

        // Opening via `updateFolder` exposes nested children.
        tree.updateFolder(inner.id) { $0.isOpen = true }
        #expect(tree.visibleTabIDs == [t1, t2, t3, t4])

        // `remove(id:)` finds nested tabs; `pruned` drops rejected tabs while keeping folders.
        let removed = tree.remove(id: t3)
        #expect(removed?.id == t3)
        #expect(!tree.contains(id: t3))
        let pruned = tree.pruned { $0 == t1 || $0 == t4 }
        #expect(pruned.tabIDs == [t1, t4])
        #expect(pruned.folders.count == 2)
    }

    @Test func downloadSafeNameAndCollisionNumbering() throws {
        #expect(DownloadDelegate.safeName("../../etc/passwd") == "passwd")
        #expect(DownloadDelegate.safeName("a:b:c.txt") == "a-b-c.txt")
        #expect(DownloadDelegate.safeName("") == "download")
        #expect(DownloadDelegate.safeName(".") == "download")
        #expect(DownloadDelegate.safeName("..") == "download")
        #expect(DownloadDelegate.safeName("   ") == "download")
        // Never a hidden file, whatever comes before, between or after the dots.
        for hidden in [".zshenv", " .zshenv", "\t.zshenv", "\u{A0}.zshenv", "\u{200B}.zshenv", ". .zshenv", " .\u{200B}. .zshenv", "folder/ .zshenv"] {
            #expect(DownloadDelegate.safeName(hidden) == "zshenv", "\(hidden.debugDescription)")
        }
        // Nor behind a character that doesn't show: Foundation drops a leading
        // byte order mark, and HFS+ disks pass over most of these.
        for unseen in ["\u{FEFF}", " \u{FEFF}", "\u{0}", "\u{1}", "\u{7F}", "\u{AD}", "\u{200C}", "\u{200F}", "\u{202E}", "\u{2060}", "\u{206A}"] {
            let name = DownloadDelegate.safeName(unseen + ".zshenv")
            #expect(name == "zshenv", "\(unseen.debugDescription)")
        }
        #expect(DownloadDelegate.safeName(" .\u{301}zshenv") == "\u{301}zshenv")
        #expect(DownloadDelegate.safeName(" . . ") == "download")
        #expect(DownloadDelegate.safeName(" ." + String(repeating: "a", count: 300)) == String(repeating: "a", count: 255))
        // Dots and joiners anywhere else are the name's own.
        #expect(DownloadDelegate.safeName("archive.tar.gz") == "archive.tar.gz")
        #expect(DownloadDelegate.safeName("👨‍👩‍👧‍👦 می‌خواهم.txt") == "👨‍👩‍👧‍👦 می‌خواهم.txt")
        // A slash alone is no name.
        for slashes in ["/", "//", "///"] {
            #expect(DownloadDelegate.safeName(slashes) == "download")
            #expect(PDFPages.fileName(slashes, url: nil) == "download.pdf")
            #expect(JSONViewerModel.fileName(slashes, url: nil) == "download.json")
        }
        #expect(PDFPages.fileName(nil, url: URL(string: "https://example.com/%2F%2F")) == "download.pdf")
        #expect(JSONViewerModel.fileName(nil, url: URL(string: "https://example.com/%252F")) == "download.json")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-dl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let delegate = DownloadDelegate()
        let first = delegate.unused("report.pdf", in: dir)
        #expect(first.lastPathComponent == "report.pdf")
        try Data("1".utf8).write(to: first)

        let second = delegate.unused("report.pdf", in: dir)
        #expect(second.lastPathComponent == "report 2.pdf")
        try Data("2".utf8).write(to: second)

        let third = delegate.unused("report.pdf", in: dir)
        #expect(third.lastPathComponent == "report 3.pdf")

        // Extensionless names append space + number without a stray dot.
        let noExt1 = delegate.unused("README", in: dir)
        try Data("a".utf8).write(to: noExt1)
        #expect(delegate.unused("README", in: dir).lastPathComponent == "README 2")
    }

    @Test func downloadNamesShowTheExtensionTheyHave() {
        // Right-to-left controls turned "fdp.command" around, to read as a PDF.
        for control in ["\u{61C}", "\u{200E}", "\u{200F}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}"] {
            let name = DownloadDelegate.safeName("invoice" + control + "fdp.command")
            #expect(name == "invoicefdp.command", "\(control.debugDescription)")
        }
        // A line break left the extension on a line the card doesn't show.
        for lineBreak in ["\n", "\r", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}", "\t", "\u{0}"] {
            let name = DownloadDelegate.safeName("report.pdf" + lineBreak + ".command")
            #expect(name == "report.pdf .command", "\(lineBreak.debugDescription)")
        }
        // A run of spaces pushed it out of the save panel's field, with or
        // without characters that don't show between them.
        for space in [" ", "\n", "\r\n", "\u{A0}", "\u{2003}", " \u{200B}", " \u{2060}", " \u{200D}", "\u{202E} ",
                      "\u{2003}\u{3099}", " \u{309A}", "\u{2003}\u{FFF9}", " \u{FFFA}", " \u{FFFB}", " \u{FFFC}", " \u{2800}", " \u{F850}", " \u{A48D}"] {
            let name = DownloadDelegate.safeName("report.pdf " + String(repeating: space, count: 40) + ".command")
            #expect(name == "report.pdf .command", "\(space.debugDescription)")
        }
        #expect(DownloadDelegate.safeName("report.pdf" + String(repeating: "\u{2003}", count: 40) + ".command") == "report.pdf\u{2003}.command")
        #expect(DownloadDelegate.safeName("report.pdf" + String(repeating: "\u{2800}", count: 40) + ".command") == "report.pdf\u{2800}.command")
        // Hangul fillers are wide and blank in the fonts that have them, and
        // voicing marks are after Hangul.
        for filler in ["\u{115F}", "\u{1160}", "\u{3164}", "\u{FFA0}", "\u{3099}", "\u{309A}", "\u{F850}", "\u{FFF9}", "\u{FFFC}", "\u{AD}", "\u{200B}", "\u{2060}", "\u{180E}", "\u{34F}"] {
            for (start, kept) in [("report.pdf", "report.pdf"), ("report.pdf\u{3099}", "report.pdf"), ("보고서", "보고서"), ("ⴀ", "ⴀ")] {
                let name = DownloadDelegate.safeName(start + String(repeating: filler, count: 40) + ".command")
                #expect(name == kept + ".command", "\(start.debugDescription) \(filler.debugDescription)")
            }
        }
        // Two letters macOS can't draw become the codes it can (Swift, like
        // APFS, takes them for the same name).
        #expect(Array(DownloadDelegate.safeName("\u{FA2E}\u{FA2F}⇐.pdf").unicodeScalars) == Array("\u{90DE}\u{96B7}⇐.pdf".unicodeScalars))
        // Mongolian's own selectors go with its letters, and its separator with them.
        #expect(DownloadDelegate.safeName("report.pdf" + String(repeating: "\u{180B}\u{180E}", count: 38) + ".command") == "report.pdf.command")
        // Codes with no character yet can be blank, and APFS refuses them.
        #expect(DownloadDelegate.safeName("report.pdf" + String(repeating: "\u{A48D}", count: 40) + ".command") == "report.pdf.command")
        for unseen in ["\u{FEFF}", "\u{FFF9}", "\u{2800}", "\u{2800}\u{FFF9}"] {
            #expect(DownloadDelegate.safeName("report.pdf " + unseen) == "report.pdf", "\(unseen.debugDescription)")
        }
        #expect(DownloadDelegate.safeName("report.pdf\u{2800}") == "report.pdf")
        // Nor is a name all blank.
        for blank in ["\u{2800}", "\u{2800}\u{2800}", ".\u{2800}.", "\u{FFF9}", ".\u{FFF9}.", "\u{F850}", "\u{3099}", "\u{A48D}"] {
            #expect(DownloadDelegate.safeName(blank) == "download", "\(blank.debugDescription)")
        }
        // One space of any kind stays, and so do characters that shape the one before.
        for name in ["議事録\u{3000}4月.pdf", "10\u{A0}km.pdf", "❤️ list ❤️.pdf", "🏴󠁧󠁢󠁥󠁮󠁧󠁿 map 🏴󠁧󠁢󠁥󠁮󠁧󠁿.png", "メモ か\u{3099}き ハ\u{309A}ン.txt", "👩🏽‍💻❤️‍🔥 1️⃣.png", "葛\u{E0100}飾区.txt",
                     // Ainu's small kana, Mongolian's vowel separator (after a letter or
                     // its variant), and the joiner that orders Hebrew points.
                     "\u{31F7}\u{309A}.txt", "ᠬᠠᠨ\u{180E}ᠠ.txt", "ᠨ\u{180B}\u{180E}ᠠ.txt", "\u{5DC}\u{5B4}\u{34F}\u{5BD}.pdf", "⠓⠕⠏\u{2800}⠓⠕⠏.txt"] {
            #expect(DownloadDelegate.safeName(name) == name)
        }
        // Nothing is left hanging at either end once they're gone.
        #expect(DownloadDelegate.safeName("report.pdf \u{202C}\n") == "report.pdf")
        #expect(DownloadDelegate.safeName("\u{202E}\n.\u{202E}zshenv") == "zshenv")
        #expect(DownloadDelegate.safeName("\u{202E}") == "download")
        // Arabic and Hebrew names read right to left without them.
        #expect(DownloadDelegate.safeName("تقرير 2026.pdf") == "تقرير 2026.pdf")
        #expect(DownloadDelegate.safeName("דוח\u{200F} 2026.pdf") == "דוח 2026.pdf")
    }

    @Test func aNameGivenItsExtensionStillFits() {
        func a(_ count: Int) -> String { String(repeating: "a", count: count) }
        #expect(PDFPages.fileName(a(300), url: nil) == a(251) + ".pdf")
        #expect(PDFPages.fileName(a(251), url: nil) == a(251) + ".pdf")
        #expect(PDFPages.fileName(a(300) + ".pdf", url: nil) == a(251) + ".pdf")
        #expect(PDFPages.fileName(String(repeating: "ع", count: 200), url: nil) == String(repeating: "ع", count: 125) + ".pdf")
        #expect(PDFPages.fileName(nil, url: URL(string: "https://example.com/" + a(300))) == a(251) + ".pdf")
        #expect(JSONViewerModel.fileName(a(300), url: nil) == a(250) + ".json")
        #expect(JSONViewerModel.fileName(nil, url: URL(string: "https://example.com/" + a(300))) == a(250) + ".json")
        // The extension it came with isn't the file's, so it can be cut.
        #expect(JSONViewerModel.fileName(a(251) + ".php", url: nil) == a(250) + ".json")
        // Nor is its dot left behind.
        #expect(PDFPages.fileName(a(250) + ".html", url: nil) == a(250) + ".pdf")
    }

    @Test func downloadNamesTooLongToSaveAreShortened() throws {
        func a(_ count: Int) -> String { String(repeating: "a", count: count) }
        // A name that fits is left as it is.
        #expect(DownloadDelegate.safeName(a(251) + ".csv") == a(251) + ".csv")
        // One that doesn't loses the end of its name and keeps its extension.
        #expect(DownloadDelegate.safeName(a(300) + ".csv") == a(251) + ".csv")
        // Counted in UTF-8 bytes and cut between characters: Arabic letters
        // take two, and a family emoji is one character of 25.
        #expect(DownloadDelegate.safeName(String(repeating: "ع", count: 300) + ".csv") == String(repeating: "ع", count: 125) + ".csv")
        #expect(DownloadDelegate.safeName(String(repeating: "👨‍👩‍👧‍👦", count: 20) + ".png") == String(repeating: "👨‍👩‍👧‍👦", count: 10) + ".png")
        // No space is left hanging before the extension.
        #expect(DownloadDelegate.safeName(a(250) + " " + a(20) + ".pdf") == a(250) + ".pdf")
        // A single character too long to keep any of.
        #expect(DownloadDelegate.safeName("a" + String(repeating: "\u{301}", count: 150) + ".zshenv") == "download.zshenv")
        // Nor a blank Braille cell, which looks like one.
        #expect(DownloadDelegate.safeName(a(244) + "\u{2800}bbb.command") == a(244) + ".command")
        // Too long to be an extension, so it's cut like the rest.
        #expect(DownloadDelegate.safeName("x." + a(300)) == "x." + a(253))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-dl-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // A taken name that only just fits makes room for its number.
        let delegate = DownloadDelegate()
        let longest = a(251) + ".csv"
        try Data("1".utf8).write(to: delegate.unused(longest, in: dir))
        let second = delegate.unused(longest, in: dir)
        #expect(second.lastPathComponent == a(249) + " 2.csv")
        try Data("2".utf8).write(to: second)
        for n in 3...10 { try Data("\(n)".utf8).write(to: dir.appendingPathComponent(a(n < 10 ? 249 : 248) + " \(n).csv")) }
        #expect(delegate.unused(longest, in: dir).lastPathComponent == a(248) + " 11.csv")
        let extensionless = a(255)
        try Data("1".utf8).write(to: delegate.unused(extensionless, in: dir))
        #expect(delegate.unused(extensionless, in: dir).lastPathComponent == a(253) + " 2")
    }

    @Test func historyKeyStripsCredentialsAndFragmentAndRejectsNonWebSchemes() throws {
        let dirty = try #require(URL(string: "https://user:secret@example.com/a/b?x=1#section"))
        #expect(HistoryStore.key(dirty)?.absoluteString == "https://example.com/a/b?x=1")

        #expect(HistoryStore.key(URL(string: "file:///etc/hosts")!) == nil)
        #expect(HistoryStore.key(URL(string: "javascript:alert(1)")!) == nil)
        #expect(HistoryStore.key(URL(string: "about:blank")!) == nil)
        #expect(HistoryStore.key(URL(string: "mailto:a@b.com")!) == nil)
    }

    @Test func externalLinksRefusesDangerousAndWebSchemes() {
        for blocked in ["", "file", "javascript", "data", "blob", "about", "http", "https"] {
            #expect(ExternalLinks.refused.contains(blocked))
        }
        #expect(!ExternalLinks.refused.contains("mailto"))
        #expect(!ExternalLinks.refused.contains("zoommtg"))
    }

    @Test func stuckProcessHelpersInspectCurrentProcessSafely() {
        let me = getpid()
        #expect(Stuck.cpuNanoseconds(me) != nil)
        #expect(Stuck.started(me) != nil)
        // The test runner is NEVER a WebKit WebContent process — critical safety check before SIGKILL.
        #expect(!Stuck.isWebContentProcess(me))
        #expect(Stuck.started(-1) == nil)
        #expect(!Stuck.isWebContentProcess(-1))
    }
}

extension AllTests {
    /// Stateful hygiene checks for Store setAside/kept protection, HistoryStore/BrowserTab
    /// helpers that touch Scratch/Store, and TabController HTTP auth guards.
    @MainActor @Suite(.serialized) struct CoreStatefulHygieneTests {
        init() { _ = Scratch.folder }

        @Test func historyCompletionHandlesWwwPortsPathsAndPrefersHTTPS() throws {
            let store = HistoryStore(profileID: UUID(), persistent: false, asyncLoad: false)
            store.record(URL(string: "http://example.com/old")!, title: "HTTP")
            store.record(URL(string: "https://example.com/docs/guide")!, title: "HTTPS")
            store.record(URL(string: "http://localhost:8080/dashboard")!, title: "Local")

            // Site completion prefers HTTPS over HTTP for the same host.
            let site = try #require(store.completion(for: "exa"))
            #expect(site.text == "example.com")
            #expect(site.url.scheme == "https")

            // Typing `www.` preserves the `www.` prefix in the completion text.
            let www = try #require(store.completion(for: "www.exa"))
            #expect(www.text == "www.example.com")
            #expect(www.url.scheme == "https")

            // Typing a slash switches to full path completion.
            let path = try #require(store.completion(for: "example.com/doc"))
            #expect(path.text == "example.com/docs/guide")
            #expect(path.url.absoluteString == "https://example.com/docs/guide")

            // Non-standard ports are preserved.
            let local = try #require(store.completion(for: "loc"))
            #expect(local.text == "localhost:8080")
            #expect(local.url.port == 8080)

            // Spaces, schemes, empty, and bare `www.` never autocomplete.
            #expect(store.completion(for: "") == nil)
            #expect(store.completion(for: "www.") == nil)
            #expect(store.completion(for: "https://exa") == nil)
            #expect(store.completion(for: "exa mple") == nil)
        }

        @Test func browserFileNameSanitizesSlashesColonsDotsAndEmpty() {
            let spaceID = UUID()
            let tab = BrowserTab(spaceID: spaceID, url: URL(string: "https://example.com")!, title: "  ..A/B:C..  ")
            #expect(Browser.fileName(for: tab) == "A-B-C")

            let slashed = BrowserTab(spaceID: spaceID, url: URL(string: "https://example.com")!, title: "  ../A/B:C..  ")
            #expect(Browser.fileName(for: slashed) == "-A-B-C")

            let blank = BrowserTab(spaceID: spaceID, url: URL(string: "https://example.com")!, title: " ... ")
            #expect(Browser.fileName(for: blank) == "Page")

            let longTitle = BrowserTab(spaceID: spaceID, url: URL(string: "https://example.com")!, title: String(repeating: "x", count: 200))
            #expect(Browser.fileName(for: longTitle).count == 120)

            let pdf = BrowserTab(spaceID: spaceID, url: URL(string: "https://example.com/doc.pdf")!, title: "Ignored")
            pdf.pdfName = "Annual:Report/2026.pdf"
            #expect(Browser.fileName(for: pdf) == "Annual-Report-2026")
        }

        @Test func aLongTitleMakesANameThatSaves() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-title-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            func name(_ title: String) -> String {
                Browser.fileName(for: BrowserTab(spaceID: UUID(), url: URL(string: "https://example.com")!, title: title))
            }
            // Fewer than 120 characters, or no more, can still be too many bytes.
            for title in ["👨‍👩‍👧‍👦", "ع", "語", "🏴󠁧󠁢󠁥󠁮󠁧󠁿 "].map({ String(repeating: $0, count: 200) }) {
                let file = dir.appendingPathComponent(name(title) + ".webarchive")
                #expect(file.lastPathComponent.utf8.count <= 255)
                #expect(file.lastPathComponent.hasPrefix(String(title.prefix(9))))
                // As Save As writes it.
                #expect(throws: Never.self) { try Data("1".utf8).write(to: file, options: .atomic) }
            }
            #expect(name(String(repeating: "語", count: 200)) == String(repeating: "語", count: 81))
            // One character too long to keep any of.
            #expect(name("a" + String(repeating: "\u{301}", count: 200)) == "Page")
            // Cleaned as a download's name is.
            #expect(name("Invoice\n\u{202E}fdp") == "Invoice fdp")
            #expect(name("\u{FEFF}.zshenv") == "zshenv")
            // Nothing is left hanging where it's cut.
            #expect(name(String(repeating: "x", count: 118) + ". more") == String(repeating: "x", count: 118))
            #expect(name(String(repeating: "x", count: 119) + "\u{2800}more") == String(repeating: "x", count: 119))
            #expect(name(String(repeating: "語", count: 80) + "\u{2800}.語") == String(repeating: "語", count: 80))
            #expect(name("Report\u{2800}.") == "Report")
        }

        @Test func storeSetAsideMovesCorruptFileAndBlocksOverwriteWhenUnmovable() throws {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hop-store-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            // Movable file is renamed to `*.unreadable-*.json` and not added to `kept`.
            let corrupt = dir.appendingPathComponent("state.json")
            try Data("bad".utf8).write(to: corrupt)
            Store.setAside(corrupt)
            #expect(!FileManager.default.fileExists(atPath: corrupt.path))
            let items = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(items.contains { $0.hasPrefix("state.unreadable-") && $0.hasSuffix(".json") })
            #expect(!Store.isKeptForTests(corrupt))

            // Unmovable missing target falls back to `kept`, blocking subsequent `Store.write`.
            let missing = dir.appendingPathComponent("locked.json")
            defer { Store.clearKeptForTests(missing) }
            Store.setAside(missing)
            #expect(Store.isKeptForTests(missing))
            Store.write(Data("overwrite".utf8), to: missing)
            #expect(!FileManager.default.fileExists(atPath: missing.path))
        }

        @Test func processFoldersOfGoneProcessesAreRemovedAtLaunch() throws {
            let gone = Process()
            gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try gone.run()
            gone.waitUntilExit()

            let fm = FileManager.default
            let folder = ProcessFolder(prefix: "Hop-Test-\(UUID().uuidString)-")
            let others = ["\(gone.processIdentifier)", "\(getppid())", "notes"]
                .map { fm.temporaryDirectory.appendingPathComponent(folder.prefix + $0, isDirectory: true) }
            defer { (others + [folder.url]).forEach { try? fm.removeItem(at: $0) } }
            for url in others + [folder.url] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }

            // Only the one whose process has gone: not a running one's, nor its own.
            folder.cleanUpStale()
            #expect(others.map { fm.fileExists(atPath: $0.path) } == [false, true, true])
            #expect(fm.fileExists(atPath: folder.url.path))
            folder.cleanUp()
            #expect(!fm.fileExists(atPath: folder.url.path))
        }

        @Test func httpAuthRejectsHostSpoofingProxiesAndTooManyFailures() async {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "https://bank.example/login")!)
            let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            defer { webView.closePage() }
            let controller = TabController(tab: tab, browser: browser, webView: webView)

            // Non-HTTP-auth challenge (e.g. server trust) defers to WebKit default handling.
            let tlsSpace = URLProtectionSpace(
                host: "bank.example", port: 443, protocol: "https",
                realm: nil, authenticationMethod: NSURLAuthenticationMethodServerTrust
            )
            let tlsChallenge = URLAuthenticationChallenge(
                protectionSpace: tlsSpace, proposedCredential: nil, previousFailureCount: 0,
                failureResponse: nil, error: nil, sender: DummyChallengeSender()
            )
            let (tlsDisp, _) = await controller.webView(webView, respondTo: tlsChallenge)
            #expect(tlsDisp == .performDefaultHandling)

            // Cross-origin Basic auth (host mismatch against tab host) must cancel immediately.
            let evilSpace = URLProtectionSpace(
                host: "attacker.example", port: 443, protocol: "https",
                realm: "Fake", authenticationMethod: NSURLAuthenticationMethodHTTPBasic
            )
            let spoof = URLAuthenticationChallenge(
                protectionSpace: evilSpace, proposedCredential: nil, previousFailureCount: 0,
                failureResponse: nil, error: nil, sender: DummyChallengeSender()
            )
            let (spoofDisp, _) = await controller.webView(webView, respondTo: spoof)
            #expect(spoofDisp == .cancelAuthenticationChallenge)

            // Proxy auth must cancel.
            let proxySpace = URLProtectionSpace(
                proxyHost: "bank.example", port: 8080, type: NSURLProtectionSpaceHTTPSProxy,
                realm: "Proxy", authenticationMethod: NSURLAuthenticationMethodHTTPBasic
            )
            let proxyChallenge = URLAuthenticationChallenge(
                protectionSpace: proxySpace, proposedCredential: nil, previousFailureCount: 0,
                failureResponse: nil, error: nil, sender: DummyChallengeSender()
            )
            let (proxyDisp, _) = await controller.webView(webView, respondTo: proxyChallenge)
            #expect(proxyDisp == .cancelAuthenticationChallenge)

            // After 3 failures, cancel without prompting.
            let sameHost = URLProtectionSpace(
                host: "bank.example", port: 443, protocol: "https",
                realm: "Site", authenticationMethod: NSURLAuthenticationMethodHTTPBasic
            )
            let exhausted = URLAuthenticationChallenge(
                protectionSpace: sameHost, proposedCredential: nil, previousFailureCount: 3,
                failureResponse: nil, error: nil, sender: DummyChallengeSender()
            )
            let (exhaustedDisp, _) = await controller.webView(webView, respondTo: exhausted)
            #expect(exhaustedDisp == .cancelAuthenticationChallenge)
        }
    }

    private final class DummyChallengeSender: NSObject, URLAuthenticationChallengeSender {
        func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
        func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
        func cancel(_ challenge: URLAuthenticationChallenge) {}
    }
}

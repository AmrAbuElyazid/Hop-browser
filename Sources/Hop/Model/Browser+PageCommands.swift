import AppKit
import PDFKit
import SwiftUI
import Translation
import UniformTypeIdentifiers
import WebKit

/// Commands on the page itself, from the menu bar, the command bar and the
/// page's right-click menu: Print, View Page Source, Save As and Translate.
extension Browser {
    /// ⌘P: prints what's showing (the article while Reader is up, or Hop's
    /// PDF viewer) through macOS's print sheet. A page's own Print button comes
    /// here too, for the frame that asked; `done` is called once printing is over.
    func printPage(_ webView: WKWebView? = nil, title: String? = nil, frame: AnyObject? = nil, done: @escaping () -> Void = {}) {
        // One sheet at a time: a page calling print() again waits its turn.
        guard let webView = webView ?? frontWebView, let window = webView.window, !(window is FloatPanel),
              window.attachedSheet == nil else { return done() }
        // The tab whose page it is: a split's other pane prints its own PDF.
        let owner = webView === pageTab?.webView ? pageTab : allPages.first { $0.webView === webView }
        // Reader's article and the page's source are named for their tab.
        let title = title ?? owner?.displayTitle ?? pageTab?.displayTitle
        if frame == nil, let tab = owner, let pdf = tab.pdfViewer,
           reader?.tabID != tab.id, source?.tabID != tab.id {
            guard pdf.canPrint else { return done() }
            #if DEBUG
            if let file = DebugDriver.nextPrintFile() {
                let info = NSPrintInfo.shared.copy() as! NSPrintInfo
                info.jobDisposition = .save
                info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
                if let op = pdf.printOperation(title: title ?? pdf.fileName, info: info) {
                    op.showsPrintPanel = false
                    op.showsProgressPanel = false
                    PagePrinter.run(op, over: window, then: { _ in done() })
                    return
                }
                return done()
            }
            #endif
            guard let op = pdf.printOperation(title: title ?? pdf.fileName) else { return done() }
            PagePrinter.run(op, over: window, then: { _ in done() })
            return
        }
        #if DEBUG
        // UI scripts print to a file: the print sheet looks for printers,
        // which macOS asks you about first.
        if let file = DebugDriver.nextPrintFile() {
            Task {
                await PagePrinter.savePDF(of: webView, title: title, frame: frame, to: file)
                done()
            }
            return
        }
        #endif
        let operation = PagePrinter.operation(for: webView, title: title, frame: frame)
        PagePrinter.run(operation, over: window, then: { _ in done() })
    }

    // MARK: - Native PDFKit viewer

    /// Attaches Hop's PDFKit viewer once WebKit has finished receiving a PDF's
    /// bytes, keeping cookies, auth, POST responses and back/forward history
    /// intact. Falls back silently to WebKit's viewer for locked, unreadable,
    /// oversized or opted-out PDFs.
    func attachPDFViewerIfNeeded(to tab: BrowserTab, in webView: WKWebView) {
        guard settings.pdfViewer, let pageView = webView as? PageView, let name = tab.pdfName else { return }
        let generation = tab.pdfLoadGeneration
        let fullURL = webView.url ?? tab.url
        let baseURL = fullURL.map(PDFViewerModel.urlWithoutFragment)
        let fragmentPage = PDFViewerModel.fragmentPage(in: fullURL)
        Task { [weak self, weak tab, weak pageView] in
            guard let data = await PDFPages.originalData(of: webView),
                  data.count <= PDFViewerModel.maxFileBytes else { return }
            let prepared = await Task.detached(priority: .userInitiated) {
                PDFViewerModel.prepare(data: data)
            }.value
            guard let self, let tab, let pageView, let prepared,
                  self.settings.pdfViewer,
                  tab.webView === pageView,
                  tab.pdfLoadGeneration == generation,
                  tab.pdfName != nil else { return }

            let model = PDFViewerModel(prepared: prepared, originalData: data, fileName: name, sourceURL: fullURL)
            model.onPositionChanged = { [weak tab] pos in
                if let baseURL { tab?.pdfPositions[baseURL] = pos }
            }
            // To whichever window the page is in now (a tab can be dragged to another).
            model.onOpenLink = { [weak self, weak tab, weak pageView] url, event in
                guard let tab, let pageView, let browser = Browser.owning(pageView) ?? self else { return }
                browser.openPDFLink(url, from: tab, in: pageView, event: event)
            }
            model.onFindRequested = { [weak self, weak pageView] in (pageView.flatMap(Browser.owning) ?? self)?.showFind() }
            model.onPrintRequested = { [weak self, weak pageView] in (pageView.flatMap(Browser.owning) ?? self)?.printPage(pageView) }

            // Defer initial position / #page=N until PDFViewerContainer finishes its first laid-out pass.
            if let saved = baseURL.flatMap({ tab.pdfPositions[$0] }) {
                model.deferInitialPosition(saved)
            } else if let fragmentPage {
                model.deferInitialPage(fragmentPage)
            }

            let container = PDFViewerContainer(model: model, host: pageView)
            pageView.pdfViewer = container
            tab.pdfViewer = model

            if tab === self.pageTab, let window = pageView.window,
               !(window.firstResponder is NSTextView) {
                window.makeFirstResponder(pageView.keyTarget)
            }
        }
    }

    /// Routes an external link clicked inside Hop's PDF or JSON viewer through
    /// the same modifier/button policy as links on web pages.
    func openPDFLink(_ rawURL: URL, from tab: BrowserTab, in webView: WKWebView, event: NSEvent? = nil) {
        let url: URL
        if rawURL.scheme == nil, let base = tab.pdfViewer?.sourceURL ?? webView.url,
           let resolved = URL(string: rawURL.relativeString, relativeTo: base)?.absoluteURL {
            url = resolved
        } else {
            url = rawURL
        }
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            ExternalLinks.offer(url, from: webView, clicked: true)
            return
        }
        let flags = event?.modifierFlags ?? NSEvent.modifierFlags
        let buttons = event?.type == .otherMouseDown || event?.type == .otherMouseUp ? 4 : 1
        let click = LinkClick(buttons: buttons, flags: flags)
        switch click {
        case .backgroundTab, .foregroundTab:
            openInNewTab(url, from: tab, background: click == .backgroundTab, picked: true)
        case .split:
            if littleTabs[tab.id] != nil {
                openInNewTab(url, from: tab, background: false, picked: true)
            } else if peek === tab {
                closePeek()
                openNewTabInSplit(url).follow(from: tab, picked: true)
            } else {
                openNewTabInSplit(url, beside: tab).follow(from: tab, picked: true)
            }
        case .peek:
            if peek !== tab, littleTabs[tab.id] == nil {
                peek(url, from: tab, picked: true)
            } else {
                load(url, in: tab)
            }
        case .plain:
            if peek !== tab, littleTabs[tab.id] == nil, peeksFromPin(url, in: tab, on: webView.url) {
                peek(url, from: tab, picked: true)
            } else {
                load(url, in: tab)
            }
        }
    }

    func downloadPDF(_ tab: BrowserTab) {
        guard let pdf = tab.pdfViewer else { return }
        downloads.save(pdf.currentData(), named: pdf.fileName, from: isPrivate ? nil : tab.url, over: tab.webView?.window)
    }

    func openPDFInPreview(_ tab: BrowserTab) {
        guard let pdf = tab.pdfViewer else { return }
        PDFPreviewFiles.open(pdf.currentData(), named: pdf.fileName)
    }

    func retunePDFViewers() {
        for tab in allPages where tab.pdfName != nil && tab.pdfLoaded {
            guard let webView = tab.webView else { continue }
            if settings.pdfViewer {
                if tab.pdfViewer == nil { attachPDFViewerIfNeeded(to: tab, in: webView) }
            } else {
                tab.pdfLoadGeneration += 1
                (webView as? PageView)?.pdfViewer = nil
                tab.pdfViewer = nil
            }
        }
    }
}

enum PagePrinter {
    /// A print operation for a page, laid out for the paper the print info
    /// names: the frame given (a page printing a frame of its own, as
    /// document editors do), else the whole page.
    static func operation(for webView: WKWebView, title: String?, info: NSPrintInfo = .shared, frame: AnyObject? = nil) -> NSPrintOperation {
        let info = info.copy() as! NSPrintInfo
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        // WebKit prints one frame through a method that isn't public on the Mac.
        let forFrame = NSSelectorFromString("_printOperationWithPrintInfo:forFrame:")
        let operation = frame.flatMap { frame in
            webView.responds(to: forFrame) ? webView.perform(forFrame, with: info, with: frame)?.takeUnretainedValue() as? NSPrintOperation : nil
        } ?? webView.printOperation(with: info)
        // WebKit lays the page out for paper only once the view it prints
        // has a size; without one the pages come out blank.
        operation.view?.frame = webView.bounds
        operation.jobTitle = title ?? webView.title ?? "Page"
        return operation
    }

    /// The page as a PDF in pages, as printing it would make them.
    @discardableResult
    static func savePDF(of webView: WKWebView, title: String?, frame: AnyObject? = nil, to url: URL) async -> Bool {
        guard let window = webView.window else { return false }
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        let operation = operation(for: webView, title: title, info: info, frame: frame)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        return await withCheckedContinuation { continuation in
            run(operation, over: window) { continuation.resume(returning: $0) }
        }
    }

    /// Runs an operation as a sheet over the window, and says when it's over.
    static func run(_ operation: NSPrintOperation, over window: NSWindow, then done: @escaping (Bool) -> Void) {
        operation.runModal(for: window, delegate: Finished(done),
                           didRun: #selector(Finished.printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
    }

    /// Hears when an operation has run. AppKit doesn't keep it, so it keeps
    /// itself until then.
    private final class Finished: NSObject {
        private static var running: Set<Finished> = []
        private let done: (Bool) -> Void

        init(_ done: @escaping (Bool) -> Void) {
            self.done = done
            super.init()
            Self.running.insert(self)
        }

        @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
            Self.running.remove(self)
            done(success)
        }
    }
}

extension Browser {
    /// ⌥⌘U: the page's HTML as it arrived, over the page; again to close it.
    func toggleSource(for tab: BrowserTab? = nil) {
        if let shown = source, tab == nil || shown.tabID == tab?.id {
            withAnimation(.snappy(duration: 0.2)) { source = nil }
            return
        }
        guard let tab = tab ?? pageTab, let webView = tab.webView, tab.pdfName == nil else { return }
        let address = tab.url
        pageViewRequest += 1
        let request = pageViewRequest
        Task {
            guard let page = await PageSource.page(for: tab, in: webView),
                  tab.webView === webView, tab.url == address, isShowing(tab), pageViewRequest == request else { return }
            withAnimation(.snappy(duration: 0.2)) {
                reader = nil
                source = page
            }
        }
    }

    /// Reader, Source, CommandBar, FindBar, Peek, Switcher or rename closed:
    /// the keys go back to the page, or to Reader or Source over it, unless
    /// another text field or sheet has taken them.
    func focusPage() {
        func attempt(in browser: Browser) {
            guard browser.commandBar == nil, browser.renamingFolderID == nil,
                  let tab = browser.pageTab, !browser.showsFind(over: tab),
                  let page = browser.frontWebView, page.fullscreenState == .notInFullscreen,
                  !FloatWindow.shared.holds(page), let window = page.window,
                  window.attachedSheet == nil else { return }
            if let responder = window.firstResponder as? NSView,
               responder === page || responder.isDescendant(of: page) { return }
            if let editor = window.firstResponder as? NSTextView, editor.window != nil { return }
            window.makeFirstResponder(page.keyTarget)
        }
        // Once the overlay's view has left the window (with one retry after SwiftUI settles).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            attempt(in: self)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self else { return }
                attempt(in: self)
            }
        }
    }

    /// Whether something covers the page in its own window: Reader or
    /// Source over this tab's pane, or a peek over a main window's page.
    func isCovered(_ tab: BrowserTab) -> Bool {
        if littleTabs[tab.id] != nil { return reader?.tabID == tab.id || source?.tabID == tab.id }
        if reader?.tabID == tab.id || source?.tabID == tab.id { return true }
        return peek != nil && peek !== tab
    }

    /// The page in front, or any pane of the split currently on screen.
    func isShowing(_ tab: BrowserTab) -> Bool {
        pageTab === tab || visibleSplit?.tabs.contains(where: { $0 === tab }) == true
    }
}

/// Save As's formats: Safari's two, and a PDF.
enum SaveFormat: String, CaseIterable {
    case webArchive, pageSource, pdf
    /// The JSON file that arrived, for a page in Hop's JSON viewer.
    case json

    /// What a web page can be saved as.
    static let pageFormats: [SaveFormat] = [.webArchive, .pageSource, .pdf]

    var title: String {
        switch self {
        case .webArchive: "Web Archive"
        case .pageSource: "Page Source"
        case .pdf: "PDF"
        case .json: "JSON"
        }
    }

    var type: UTType {
        switch self {
        case .webArchive: .webArchive
        case .pageSource: .html
        case .pdf: .pdf
        case .json: .json
        }
    }
}

extension Browser {
    /// The format Save As offers first: the one last used.
    nonisolated(unsafe) static var lastSaveFormat = SaveFormat.webArchive

    /// ⇧⌘S: the page as a web archive (with its pictures, as Safari saves
    /// it), its source as it arrived, or a PDF in pages. A file the browser
    /// shows (a CSV, text, an image) is saved as itself.
    func savePage(_ tab: BrowserTab? = nil) {
        guard let tab = tab ?? pageTab, let webView = tab.webView, let window = webView.window,
              !(window is FloatPanel), window.attachedSheet == nil else { return }
        if tab.jsonViewer == nil, tab.pdfName == nil, let name = tab.fileName {
            saveFile(name, of: tab, webView: webView, over: window)
            return
        }
        // A PDF is saved as itself, the file that arrived; JSON in Hop's viewer too.
        let chooser = tab.jsonViewer != nil ? SaveChooser(name: Self.fileName(for: tab), format: .json, formats: [.json])
            : tab.pdfName == nil ? SaveChooser(name: Self.fileName(for: tab), format: Self.lastSaveFormat)
            : SaveChooser(name: Self.fileName(for: tab), format: .pdf, formats: [.pdf])
        Task {
            guard let (url, format) = await chooser.run(over: window) else { return }
            if tab.pdfName == nil, format != .json { Self.lastSaveFormat = format }
            do {
                try await writePage(of: tab, webView: webView, as: format, to: url)
            } catch {
                await Self.showSaveFailure(error, name: url.lastPathComponent, over: window)
            }
        }
    }

    private func saveFile(_ name: String, of tab: BrowserTab, webView: WKWebView, over window: NSWindow) {
        let address = tab.url
        Task {
            do {
                // Until it's all here, or if it was stopped, WebKit has only part of it.
                guard tab.fileLoaded else { throw SaveFailure.stillLoading }
                let data = await webView.mainResourceData()
                guard tab.webView === webView, tab.url == address, tab.fileName == name else { throw SaveFailure.movedOn }
                guard let data else { throw SaveFailure.noFile }
                downloads.save(data, named: name, from: isPrivate ? nil : address, over: window, asking: true)
            } catch {
                await Self.showSaveFailure(error, name: name, over: window)
            }
        }
    }

    private static func showSaveFailure(_ error: Error, name: String, over window: NSWindow) async {
        let alert = NSAlert()
        alert.messageText = "Couldn’t save “\(name)”."
        alert.informativeText = error.localizedDescription
        _ = await alert.beginSheetModal(for: window)
    }

    func writePage(of tab: BrowserTab, webView: WKWebView, as format: SaveFormat, to url: URL) async throws {
        switch format {
        case .json:
            guard let json = tab.jsonViewer else { throw SaveFailure.noSource }
            try await Self.write(json.originalData, to: url)
        case .webArchive:
            let data = try await withCheckedThrowingContinuation { continuation in
                webView.createWebArchiveData { continuation.resume(with: $0) }
            }
            try await Self.write(data, to: url)
        case .pageSource:
            // A larger cap than the view's: a saved page shouldn't be cut.
            guard let fetched = await PageSource.fetch(webView, limit: 256 << 20) else { throw SaveFailure.noSource }
            guard !fetched.truncated else { throw SaveFailure.tooLarge }
            // The live page isn't the source as it arrived.
            guard !fetched.live else { throw SaveFailure.notRefetched }
            try await Self.write(fetched.data, to: url)
        case .pdf:
            if let pdf = tab.pdfViewer {
                try await Self.write(pdf.currentData(), to: url)
                return
            }
            if tab.pdfName != nil {
                // Until it's all here, WebKit has only part of it.
                let address = tab.url
                for _ in 0..<150 where webView.isLoading { try? await Task.sleep(for: .milliseconds(200)) }
                guard tab.webView === webView, tab.url == address, tab.pdfName != nil else { throw SaveFailure.movedOn }
                guard tab.pdfLoaded else { throw SaveFailure.stillLoading }
                if let original = await PDFPages.originalData(of: webView) {
                    try await Self.write(original, to: url)
                    return
                }
            }
            guard await PagePrinter.savePDF(of: webView, title: tab.displayTitle, to: url) else { throw SaveFailure.noPDF }
        }
    }

    private static func write(_ data: Data, to url: URL) async throws {
        try await withCheckedThrowingContinuation { done in
            FileWriting.start { try data.write(to: url, options: .atomic) } then: { done.resume(with: $0) }
        }
    }

    enum SaveFailure: LocalizedError {
        case noSource, tooLarge, notRefetched, noPDF, noFile, stillLoading, movedOn

        var errorDescription: String? {
            switch self {
            case .noSource: "The page’s source couldn’t be read."
            case .tooLarge: "The page’s source is larger than 256 MB."
            case .notRefetched: "The page couldn’t be fetched again for its source as it arrived. Save it as a Web Archive instead."
            case .noPDF: "The page couldn’t be made into a PDF."
            case .noFile: "The file couldn’t be read."
            case .stillLoading: "Not all of the file has arrived. Save it once it has."
            case .movedOn: "The tab went on to another page before the file had arrived."
            }
        }
    }

    /// The tab's title as a file name, without what file names can't hold,
    /// and short enough to save in any format. A PDF keeps its own name, and
    /// so does JSON.
    static func fileName(for tab: BrowserTab) -> String {
        let name = (tab.pdfName ?? tab.jsonViewer?.fileName).map { ($0 as NSString).deletingPathExtension } ?? tab.displayTitle
        let title = DownloadDelegate.tidied(name.replacingOccurrences(of: "/", with: "-"))
        let room = DownloadDelegate.longestName - ".webarchive".utf8.count
        let short = DownloadDelegate.shortened(String(title.prefix(120)), to: room)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".\u{2800}")))
        return short.isEmpty ? "Page" : short
    }
}

/// The save panel, with a choice of format under it that keeps the name's
/// extension in step.
final class SaveChooser: NSObject {
    private let panel = NSSavePanel()
    private let popup = NSPopUpButton()
    private var format: SaveFormat
    private let formats: [SaveFormat]

    /// With one format there's nothing to choose.
    init(name: String, format: SaveFormat, formats: [SaveFormat] = SaveFormat.pageFormats) {
        self.format = format
        self.formats = formats
        super.init()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        if formats.count > 1 {
            popup.addItems(withTitles: formats.map(\.title))
            popup.selectItem(at: formats.firstIndex(of: format) ?? 0)
            popup.target = self
            popup.action = #selector(formatChanged)
            let label = NSTextField(labelWithString: "Format:")
            let row = NSStackView(views: [label, popup])
            row.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
            panel.accessoryView = row
        }
        panel.allowedContentTypes = [format.type]
        panel.nameFieldStringValue = name + "." + (format.type.preferredFilenameExtension ?? "")
    }

    @objc private func formatChanged() {
        let old = format
        format = formats[popup.indexOfSelectedItem]
        // The name you typed stays; only its extension follows the format.
        var name = panel.nameFieldStringValue
        if let ext = old.type.preferredFilenameExtension, name.lowercased().hasSuffix("." + ext) {
            name.removeLast(ext.count + 1)
        }
        panel.allowedContentTypes = [format.type]
        panel.nameFieldStringValue = name + "." + (format.type.preferredFilenameExtension ?? "")
    }

    func run(over window: NSWindow) async -> (URL, SaveFormat)? {
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return nil }
        return (url, format)
    }
}

/// A page waiting for macOS to say its languages may be downloaded.
struct TranslationConsent: Equatable {
    let tabID: UUID
    /// The translation it's for (`PageTranslation.State.id`).
    let run: UUID
    var request: TranslationSession.Configuration
}

extension Browser {
    /// Translate Page, or Show Original on a page that's translated.
    func toggleTranslation(for tab: BrowserTab? = nil) {
        guard let tab = tab ?? pageTab, let webView = tab.webView, tab.pdfName == nil || tab.translation != nil else { return }
        if tab.translation != nil {
            endTranslation(of: tab)
            Task { await PageTranslation.restore(webView) }
            return
        }
        Task {
            let to = await PageTranslation.translatableTarget()
            guard let from = await PageTranslation.language(of: webView) else {
                return await tell("Hop can’t tell what language this page is in.", over: webView)
            }
            if PageTranslation.sameLanguage(from, to) {
                return await tell("This page is already in \(PageTranslation.name(of: to)).", over: webView)
            }
            guard tab.webView === webView, tab.translation == nil else { return }
            let state = PageTranslation.State(from: from, to: to)
            tab.translation = state
            #if DEBUG
            if DebugDriver.fakeTranslation {
                startLiveTranslation(for: tab, in: webView, run: state.id,
                                     translator: PageTranslation.FakeTranslator(target: to), session: nil)
                return
            }
            #endif
            if await LanguageAvailability().status(from: from, to: to) == .installed {
                guard tab.webView === webView, tab.translation?.id == state.id else { return }
                let owned = TranslationSession(installedSource: from, target: to)
                startLiveTranslation(for: tab, in: webView, run: state.id,
                                     translator: PageTranslation.SystemTranslator(session: owned), session: owned)
                return
            }
            guard tab.webView === webView, tab.translation?.id == state.id else { return }
            askForLanguages(of: tab, run: state.id, from: from, to: to)
        }
    }

    /// A page's languages aren't on this Mac: macOS asks whether to download
    /// them, for one page at a time.
    func askForLanguages(of tab: BrowserTab, run: UUID, from: Locale.Language, to: Locale.Language) {
        consentsWaiting.append(TranslationConsent(tabID: tab.id, run: run,
                                                  request: TranslationSession.Configuration(source: from, target: to)))
        // One whose page has since moved on doesn't hold up the rest.
        if translationConsent.map({ !isWanted($0) }) ?? true { askForNextLanguages() }
    }

    /// Asks for the next page still waiting to be translated, if any.
    func askForNextLanguages() {
        var next: TranslationConsent?
        while next == nil, !consentsWaiting.isEmpty {
            next = consentsWaiting.removeFirst()
            if let waiting = next, !isWanted(waiting) { next = nil }
        }
        // A request like the last one runs again only once invalidated.
        if var again = translationConsent?.request, again.source == next?.request.source, again.target == next?.request.target {
            again.invalidate()
            next?.request = again
        }
        translationConsent = next
    }

    private func isWanted(_ consent: TranslationConsent) -> Bool {
        readerTab(consent.tabID)?.translation?.id == consent.run
    }

    /// What a window has to ask macOS: a Little Hop window for its own page,
    /// the main one for the rest. A page kept from Little Hop takes its
    /// question along.
    func translationRequest(in littleID: UUID?) -> TranslationSession.Configuration? {
        guard let consent = translationConsent else { return nil }
        return littleID == (littleTabs[consent.tabID] == nil ? nil : consent.tabID) ? consent.request : nil
    }

    /// `tab`'s page is no longer one to translate: if macOS was being asked
    /// about it, the next page's turn comes.
    func endTranslation(of tab: BrowserTab) {
        tab.translation = nil
        consentsWaiting.removeAll { $0.tabID == tab.id }
        if translationConsent?.tabID == tab.id { askForNextLanguages() }
    }

    /// SwiftUI's `.translationTask` session is used only for download consent
    /// (`prepareTranslation`); once the pair is installed, Hop owns an independent
    /// `TranslationSession(installedSource:target:)` so dynamic updates outlive the view task.
    /// `littleID`: the window asking, whose question may have gone to another.
    func runTranslation(_ session: TranslationSession, in littleID: UUID?) async {
        guard let consent = translationConsent, translationRequest(in: littleID) != nil else { return }
        let run = consent.run
        // Then the next page's, unless another took this one's place
        // meanwhile, or this window went and another asks.
        defer { if translationConsent?.run == run, !Task.isCancelled { askForNextLanguages() } }
        guard let tab = readerTab(consent.tabID), let webView = tab.webView,
              let state = tab.translation, state.id == run else { return }
        do {
            try await session.prepareTranslation()
        } catch {
            guard !Task.isCancelled, tab.translation?.id == run else { return }
            tab.translation = nil
            // You said no to the download.
            if error is CancellationError { return }
            if case TranslationError.alreadyCancelled = error { return }
            if (error as? CocoaError)?.code == .userCancelled { return }
            return await tell("Hop couldn’t translate this page.", detail: error.localizedDescription, over: webView)
        }
        guard tab.webView === webView, tab.translation?.id == run else { return }
        let source = session.sourceLanguage ?? state.from
        let target = session.targetLanguage ?? state.to
        let owned = TranslationSession(installedSource: source, target: target)
        startLiveTranslation(for: tab, in: webView, run: run,
                             translator: PageTranslation.SystemTranslator(session: owned), session: owned)
    }

    /// Starts the initial page pass and keeps `live` attached to `tab` so the
    /// client-world `MutationObserver` can translate dynamically inserted text.
    func startLiveTranslation(for tab: BrowserTab, in webView: WKWebView, run: UUID,
                              translator: any PageTranslator, session: TranslationSession?) {
        guard tab.translation?.id == run, tab.webView === webView else {
            session?.cancel()
            return
        }
        let live = LiveTranslation(run: run, translator: translator, session: session)
        tab.liveTranslation = live
        live.initialTask = Task { [weak self, weak tab, weak webView, weak live] in
            guard let self, let tab, let webView, let live else { return }
            do {
                try await PageTranslation.run(in: webView, run: run, stillWanted: { [weak tab, weak webView] in
                    !Task.isCancelled && tab?.webView === webView && tab?.translation?.id == run
                }, translator: translator)
                guard !live.isStopped, tab.webView === webView, tab.translation?.id == run else { return }
                tab.translation?.finished = true
                live.initialDone = true
                live.initialTask = nil
                if live.hasPendingChanges, self.isTranslationVisible(tab) {
                    self.drainPendingTranslations(for: tab, in: webView, live: live)
                }
            } catch {
                guard !live.isStopped, tab.translation?.id == run else { return }
                if error is CancellationError { return }
                if case TranslationError.alreadyCancelled = error { return }
                tab.translation = nil
                await PageTranslation.restore(webView)
                await self.tell("Hop couldn’t translate this page.", detail: error.localizedDescription, over: webView)
            }
        }
    }

    /// Called by `TranslationHandler` when a page's client-world `MutationObserver`
    /// has debounced DOM changes. A stale run (e.g. a translated page returning from
    /// WebKit's back/forward cache) self-heals by restoring the page.
    func translationObservedChanges(run: String, in webView: WKWebView) {
        guard let tab = allPages.first(where: { $0.webView === webView }),
              let live = tab.liveTranslation,
              tab.translation?.id == live.run,
              live.run.uuidString == run else {
            // Only restore if the page's active run matches this stale message so a
            // newly started translation run is never clobbered.
            Task { await PageTranslation.restore(webView, onlyRun: run) }
            return
        }
        guard isTranslationVisible(tab) else {
            live.hasPendingChanges = true
            return
        }
        guard live.initialDone, live.drainTask == nil else {
            live.hasPendingChanges = true
            return
        }
        drainPendingTranslations(for: tab, in: webView, live: live)
    }

    /// Flushes any dynamic-DOM translations that arrived while these tabs were off-screen.
    func flushPendingTranslations(for tabIDs: Set<UUID>) {
        for id in tabIDs {
            guard let tab = readerTab(id),
                  let webView = tab.webView,
                  let live = tab.liveTranslation,
                  (live.hasPendingChanges || !live.overflowBlocks.isEmpty),
                  live.initialDone,
                  live.drainTask == nil,
                  tab.translation?.id == live.run,
                  isTranslationVisible(tab) else { continue }
            drainPendingTranslations(for: tab, in: webView, live: live)
        }
    }

    private func isTranslationVisible(_ tab: BrowserTab) -> Bool {
        if isShowing(tab) || peek === tab { return true }
        return littleTabs.values.contains(where: { $0 === tab && ($0.webView?.window?.isVisible ?? true) })
    }

    private func drainPendingTranslations(for tab: BrowserTab, in webView: WKWebView, live: LiveTranslation) {
        let run = live.run
        live.retryTask?.cancel()
        live.retryTask = nil
        live.drainTask = Task { [weak self, weak tab, weak webView, weak live] in
            defer { live?.drainTask = nil }
            while let self, let tab, let webView, let live,
                  !Task.isCancelled, !live.isStopped,
                  tab.webView === webView, tab.translation?.id == run {
                live.hasPendingChanges = false
                guard self.isTranslationVisible(tab) else {
                    live.hasPendingChanges = true
                    return
                }
                let budget = live.availableBudget()
                guard budget > 0 else {
                    live.hasPendingChanges = true
                    self.scheduleBudgetRetry(for: tab, in: webView, live: live)
                    return
                }
                do {
                    var blocks: [PageTranslation.Block]
                    if !live.overflowBlocks.isEmpty {
                        blocks = live.overflowBlocks
                        live.overflowBlocks = []
                    } else {
                        blocks = try await PageTranslation.pendingBlocks(in: webView, run: run)
                    }
                    guard !blocks.isEmpty else {
                        if live.hasPendingChanges { continue }
                        return
                    }
                    let capped = Array(blocks.prefix(budget))
                    if blocks.count > budget {
                        live.overflowBlocks = Array(blocks.dropFirst(budget))
                        live.hasPendingChanges = true
                    }
                    live.consumeBudget(capped.count)
                    try await PageTranslation.translateAndApply(capped, in: webView, run: run, stillWanted: { [weak tab, weak webView] in
                        !Task.isCancelled && tab?.webView === webView && tab?.translation?.id == run
                    }, translator: live.translator)
                } catch {
                    return
                }
                if !live.overflowBlocks.isEmpty, live.availableBudget() == 0 {
                    self.scheduleBudgetRetry(for: tab, in: webView, live: live)
                    return
                }
                if !live.hasPendingChanges && live.overflowBlocks.isEmpty { return }
            }
        }
    }

    private func scheduleBudgetRetry(for tab: BrowserTab, in webView: WKWebView, live: LiveTranslation) {
        guard live.retryTask == nil, !live.isStopped else { return }
        let delay = live.nextBudgetDelay()
        live.retryTask = Task { [weak self, weak tab, weak webView, weak live] in
            defer { live?.retryTask = nil }
            try? await Task.sleep(for: .seconds(delay))
            guard let self, let tab, let webView, let live,
                  !Task.isCancelled, !live.isStopped,
                  tab.webView === webView, tab.translation?.id == live.run,
                  live.drainTask == nil else { return }
            if self.isTranslationVisible(tab) {
                self.drainPendingTranslations(for: tab, in: webView, live: live)
            } else {
                live.hasPendingChanges = true
            }
        }
    }

    /// The window a note about a page goes over: its own, or the one its
    /// video floated from, not the small panel it's in now. None while
    /// something else is up there.
    static func windowForNotes(about webView: WKWebView) -> NSWindow? {
        guard let window = webView.window is FloatPanel ? FloatWindow.shared.origin : webView.window,
              window.attachedSheet == nil else { return nil }
        return window
    }

    /// A short note on a sheet over the page's window.
    private func tell(_ message: String, detail: String = "", over webView: WKWebView) async {
        guard let window = Self.windowForNotes(about: webView) else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        _ = await alert.beginSheetModal(for: window)
    }

    /// The menus' name for it, for the page in front.
    var translationTitle: String {
        pageTab?.translation != nil ? "Show Original" : "Translate to \(PageTranslation.name(of: PageTranslation.target))"
    }

    // MARK: - Cast / AirPlay

    /// Opens WebKit's native AirPlay picker for a castable `<video>` on the page,
    /// or explains Screen Mirroring in Control Center with a button to open Displays Settings.
    func cast(_ tab: BrowserTab? = nil) {
        guard let tab = tab ?? pageTab, let webView = tab.webView else { return }
        #if DEBUG
        DebugDriver.lastCast = "pending"
        #endif
        Task {
            let outcome = tab.pdfName != nil ? "none" : await PageCast.run(in: webView)
            #if DEBUG
            DebugDriver.lastCast = outcome
            #endif
            if outcome == "picker" || outcome.hasPrefix("would-pick:") { return }
            await showCastSheet(blocked: outcome == "blocked", over: webView)
        }
    }

    private func showCastSheet(blocked: Bool, over webView: WKWebView) async {
        guard let window = Self.windowForNotes(about: webView) else { return }
        let alert = NSAlert()
        alert.messageText = "Cast this tab"
        let prefix = blocked ? "This page doesn’t allow AirPlay for its video.\n\n" : ""
        alert.informativeText = prefix
            + "To cast this tab, open Control Center in the menu bar, choose Screen Mirroring, and pick your Apple TV or AirPlay display.\n\n"
            + "Tip: choose Use as Separate Display and move this window there."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Open Displays Settings")
        if await alert.beginSheetModal(for: window) == .alertSecondButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

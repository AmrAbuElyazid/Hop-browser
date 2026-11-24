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
        guard let webView = webView ?? frontWebView, let window = webView.window, window.attachedSheet == nil else { return done() }
        let title = title ?? pageTab?.displayTitle
        if frame == nil, let tab = pageTab, let pdf = tab.pdfViewer, webView === tab.webView,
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
            guard let self, let tab, let pageView,
                  self.settings.pdfViewer,
                  tab.webView === pageView,
                  tab.pdfLoadGeneration == generation,
                  tab.pdfName != nil,
                  let document = PDFDocument(data: data),
                  !document.isLocked,
                  document.pageCount > 0 else { return }

            let model = PDFViewerModel(document: document, originalData: data, fileName: name, sourceURL: fullURL)
            model.onPositionChanged = { [weak tab] pos in
                if let baseURL { tab?.pdfPositions[baseURL] = pos }
            }
            model.onOpenLink = { [weak self, weak tab, weak pageView] url, event in
                guard let self, let tab, let pageView else { return }
                self.openPDFLink(url, from: tab, in: pageView, event: event)
            }
            model.onFindRequested = { [weak self] in self?.showFind() }
            model.onPrintRequested = { [weak self] in self?.printPage() }

            let container = PDFViewerContainer(model: model, host: pageView)
            pageView.pdfViewer = container
            tab.pdfViewer = model

            // Apply remembered position or #page=N fragment once laid out.
            if let saved = baseURL.flatMap({ tab.pdfPositions[$0] }) {
                model.applyPosition(saved)
            } else if let fragmentPage {
                model.go(toPage: fragmentPage)
            }
            if tab === self.pageTab, let window = pageView.window,
               !(window.firstResponder is NSTextView) {
                window.makeFirstResponder(pageView.keyTarget)
            }
        }
    }

    /// Routes an external link clicked inside Hop's PDF viewer through the same
    /// modifier/button policy as links on web pages.
    func openPDFLink(_ url: URL, from tab: BrowserTab, in webView: WKWebView, event: NSEvent? = nil) {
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
            openInNewTab(url, from: tab, background: click == .backgroundTab)
        case .split:
            if littleTabs[tab.id] != nil {
                openInNewTab(url, from: tab, background: false)
            } else if peek === tab {
                closePeek()
                openNewTabInSplit(url)
            } else {
                openNewTabInSplit(url, beside: tab)
            }
        case .peek:
            if peek !== tab, littleTabs[tab.id] == nil {
                peek(url, from: tab)
            } else {
                load(url, in: tab)
            }
        case .plain:
            if peek !== tab, littleTabs[tab.id] == nil, peeksFromPin(url, in: tab, on: webView.url) {
                peek(url, from: tab)
            } else {
                load(url, in: tab)
            }
        }
    }

    func downloadPDF(_ tab: BrowserTab) {
        guard let pdf = tab.pdfViewer else { return }
        downloads.save(pdf.currentData(), named: pdf.fileName, from: isPrivate ? nil : tab.url)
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

    /// Reader or Source closed: the keys go back to the page, unless
    /// something else (the command bar, the find bar) has taken them.
    func focusPage() {
        // Once the card's view has left the window.
        DispatchQueue.main.async { [weak self] in
            guard let page = self?.pageTab?.webView, let window = page.window,
                  window.firstResponder === window || (window.firstResponder as? NSView)?.window == nil else { return }
            window.makeFirstResponder(page.keyTarget)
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

    var title: String {
        switch self {
        case .webArchive: "Web Archive"
        case .pageSource: "Page Source"
        case .pdf: "PDF"
        }
    }

    var type: UTType {
        switch self {
        case .webArchive: .webArchive
        case .pageSource: .html
        case .pdf: .pdf
        }
    }
}

extension Browser {
    /// The format Save As offers first: the one last used.
    nonisolated(unsafe) static var lastSaveFormat = SaveFormat.webArchive

    /// ⇧⌘S: the page as a web archive (with its pictures, as Safari saves
    /// it), its source as it arrived, or a PDF in pages.
    func savePage(_ tab: BrowserTab? = nil) {
        guard let tab = tab ?? pageTab, let webView = tab.webView, let window = webView.window,
              window.attachedSheet == nil else { return }
        // A PDF is saved as itself, the file that arrived.
        let chooser = tab.pdfName == nil ? SaveChooser(name: Self.fileName(for: tab), format: Self.lastSaveFormat)
            : SaveChooser(name: Self.fileName(for: tab), format: .pdf, formats: [.pdf])
        Task {
            guard let (url, format) = await chooser.run(over: window) else { return }
            if tab.pdfName == nil { Self.lastSaveFormat = format }
            do {
                try await writePage(of: tab, webView: webView, as: format, to: url)
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn’t save “\(url.lastPathComponent)”."
                alert.informativeText = error.localizedDescription
                _ = await alert.beginSheetModal(for: window)
            }
        }
    }

    func writePage(of tab: BrowserTab, webView: WKWebView, as format: SaveFormat, to url: URL) async throws {
        switch format {
        case .webArchive:
            let data = try await withCheckedThrowingContinuation { continuation in
                webView.createWebArchiveData { continuation.resume(with: $0) }
            }
            try data.write(to: url, options: .atomic)
        case .pageSource:
            // A larger cap than the view's: a saved page shouldn't be cut.
            guard let fetched = await PageSource.fetch(webView, limit: 256 << 20) else { throw SaveFailure.noSource }
            guard !fetched.truncated else { throw SaveFailure.tooLarge }
            // The live page isn't the source as it arrived.
            guard !fetched.live else { throw SaveFailure.notRefetched }
            try fetched.data.write(to: url, options: .atomic)
        case .pdf:
            if let pdf = tab.pdfViewer {
                try pdf.currentData().write(to: url, options: .atomic)
                return
            }
            if tab.pdfName != nil {
                // Until it's all here, WebKit has only part of it.
                let address = tab.url
                for _ in 0..<150 where webView.isLoading { try? await Task.sleep(for: .milliseconds(200)) }
                guard tab.webView === webView, tab.url == address, tab.pdfName != nil else { throw SaveFailure.movedOn }
                guard tab.pdfLoaded else { throw SaveFailure.stillLoading }
                if let original = await PDFPages.originalData(of: webView) {
                    try original.write(to: url, options: .atomic)
                    return
                }
            }
            guard await PagePrinter.savePDF(of: webView, title: tab.displayTitle, to: url) else { throw SaveFailure.noPDF }
        }
    }

    enum SaveFailure: LocalizedError {
        case noSource, tooLarge, notRefetched, noPDF, stillLoading, movedOn

        var errorDescription: String? {
            switch self {
            case .noSource: "The page’s source couldn’t be read."
            case .tooLarge: "The page’s source is larger than 256 MB."
            case .notRefetched: "The page couldn’t be fetched again for its source as it arrived. Save it as a Web Archive instead."
            case .noPDF: "The page couldn’t be made into a PDF."
            case .stillLoading: "Not all of the PDF has arrived. Save it once it has."
            case .movedOn: "The tab went on to another page before the PDF had arrived."
            }
        }
    }

    /// The tab's title as a file name, without what file names can't hold.
    /// A PDF keeps its own name.
    static func fileName(for tab: BrowserTab) -> String {
        let name = tab.pdfName.map { ($0 as NSString).deletingPathExtension } ?? tab.displayTitle
        let title = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return title.isEmpty ? "Page" : String(title.prefix(120))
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
    init(name: String, format: SaveFormat, formats: [SaveFormat] = SaveFormat.allCases) {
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

extension Browser {
    /// Translate Page, or Show Original on a page that's translated.
    func toggleTranslation(for tab: BrowserTab? = nil) {
        guard let tab = tab ?? pageTab, let webView = tab.webView, tab.pdfName == nil || tab.translation != nil else { return }
        if tab.translation != nil {
            tab.translation = nil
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
                return await translate(tab, in: webView, run: state.id, with: PageTranslation.FakeTranslator(target: to))
            }
            #endif
            translatingTabID = tab.id
            // A request like the last one runs again only once invalidated.
            if translationRequest?.source == from, translationRequest?.target == to {
                translationRequest?.invalidate()
            } else {
                translationRequest = TranslationSession.Configuration(source: from, target: to)
            }
        }
    }

    /// The session macOS hands over for the last request: it asks to
    /// download the languages first if they aren't on this Mac yet.
    func runTranslation(_ session: TranslationSession) async {
        guard let id = translatingTabID, let tab = readerTab(id), let webView = tab.webView, let run = tab.translation?.id else { return }
        translatingTabID = nil
        do {
            try await session.prepareTranslation()
        } catch {
            guard tab.translation?.id == run else { return }
            tab.translation = nil
            return await tell("Hop couldn’t translate this page.", detail: error.localizedDescription, over: webView)
        }
        await translate(tab, in: webView, run: run, with: PageTranslation.SystemTranslator(session: session))
    }

    /// Translates the page for one run: not one started since, after Show
    /// Original and Translate again, with another session.
    private func translate(_ tab: BrowserTab, in webView: WKWebView, run: UUID,
                           with translator: any PageTranslator) async {
        let address = tab.url
        guard tab.translation?.id == run, tab.webView === webView else { return }
        do {
            try await PageTranslation.run(in: webView, run: run, stillWanted: { [weak tab] in
                tab?.webView === webView && tab?.url == address && tab?.translation?.id == run
            }, translator: translator)
            if tab.webView === webView, tab.translation?.id == run { tab.translation?.finished = true }
        } catch {
            guard tab.translation?.id == run else { return }
            tab.translation = nil
            await PageTranslation.restore(webView)
            await tell("Hop couldn’t translate this page.", detail: error.localizedDescription, over: webView)
        }
    }

    /// A short note on a sheet over the page's window.
    private func tell(_ message: String, detail: String = "", over webView: WKWebView) async {
        guard let window = webView.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        _ = await alert.beginSheetModal(for: window)
    }

    /// The menus' name for it, for the page in front.
    var translationTitle: String {
        pageTab?.translation != nil ? "Show Original" : "Translate to \(PageTranslation.name(of: PageTranslation.target))"
    }
}

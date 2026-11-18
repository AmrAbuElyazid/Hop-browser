import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

/// Commands on the page itself, from the menu bar, the command bar and the
/// page's right-click menu: Print, View Page Source and Save As.
extension Browser {
    /// ⌘P: prints what's showing (the article while Reader is up) through
    /// macOS's print sheet. A page's own Print button comes here too.
    func printPage(_ webView: WKWebView? = nil, title: String? = nil) {
        // One sheet at a time: a page calling print() again waits its turn.
        guard let webView = webView ?? frontWebView, let window = webView.window, window.attachedSheet == nil else { return }
        let title = title ?? pageTab?.displayTitle
        #if DEBUG
        // UI scripts print to a file: the print sheet looks for printers,
        // which macOS asks you about first.
        if let file = DebugDriver.nextPrintFile() {
            Task { await PagePrinter.savePDF(of: webView, title: title, to: file) }
            return
        }
        #endif
        let operation = PagePrinter.operation(for: webView, title: title)
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }
}

enum PagePrinter {
    /// A print operation for a page, laid out for the paper the print info
    /// names.
    static func operation(for webView: WKWebView, title: String?, info: NSPrintInfo = .shared) -> NSPrintOperation {
        let info = info.copy() as! NSPrintInfo
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        let operation = webView.printOperation(with: info)
        // WebKit lays the page out for paper only once the view it prints
        // has a size; without one the pages come out blank.
        operation.view?.frame = webView.bounds
        operation.jobTitle = title ?? webView.title ?? "Page"
        return operation
    }

    /// The page as a PDF in pages, as printing it would make them.
    @discardableResult
    static func savePDF(of webView: WKWebView, title: String?, to url: URL) async -> Bool {
        guard let window = webView.window else { return false }
        let info = NSPrintInfo.shared.copy() as! NSPrintInfo
        info.jobDisposition = .save
        info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
        let operation = operation(for: webView, title: title, info: info)
        operation.showsPrintPanel = false
        operation.showsProgressPanel = false
        return await withCheckedContinuation { continuation in
            let done = Finished { continuation.resume(returning: $0) }
            operation.runModal(for: window, delegate: done,
                               didRun: #selector(Finished.printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
        }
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
        guard let tab = tab ?? pageTab, let webView = tab.webView else { return }
        let address = tab.url
        Task {
            guard let page = await PageSource.page(for: tab, in: webView),
                  tab.webView === webView, tab.url == address, isShowing(tab) else { return }
            withAnimation(.snappy(duration: 0.2)) {
                reader = nil
                source = page
            }
        }
    }

    /// The page in front, or either side of the split on screen.
    func isShowing(_ tab: BrowserTab) -> Bool {
        pageTab === tab || visibleSplit.map { $0.first === tab || $0.second === tab } == true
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
        let chooser = SaveChooser(name: Self.fileName(for: tab), format: Self.lastSaveFormat)
        Task {
            guard let (url, format) = await chooser.run(over: window) else { return }
            Self.lastSaveFormat = format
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
            try fetched.data.write(to: url, options: .atomic)
        case .pdf:
            guard await PagePrinter.savePDF(of: webView, title: tab.displayTitle, to: url) else { throw SaveFailure.noPDF }
        }
    }

    enum SaveFailure: LocalizedError {
        case noSource, noPDF

        var errorDescription: String? {
            switch self {
            case .noSource: "The page’s source couldn’t be read."
            case .noPDF: "The page couldn’t be made into a PDF."
            }
        }
    }

    /// The tab's title as a file name, without what file names can't hold.
    static func fileName(for tab: BrowserTab) -> String {
        let title = tab.displayTitle.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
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

    init(name: String, format: SaveFormat) {
        self.format = format
        super.init()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        popup.addItems(withTitles: SaveFormat.allCases.map(\.title))
        popup.selectItem(at: SaveFormat.allCases.firstIndex(of: format) ?? 0)
        popup.target = self
        popup.action = #selector(formatChanged)
        let label = NSTextField(labelWithString: "Format:")
        let row = NSStackView(views: [label, popup])
        row.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        panel.accessoryView = row
        panel.allowedContentTypes = [format.type]
        panel.nameFieldStringValue = name + "." + (format.type.preferredFilenameExtension ?? "")
    }

    @objc private func formatChanged() {
        let old = format
        format = SaveFormat.allCases[popup.indexOfSelectedItem]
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

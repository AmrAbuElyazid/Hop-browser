import AppKit
import SwiftUI
import WebKit

/// Commands on the page itself, from the menu bar, the command bar and the
/// page's right-click menu: Print and View Page Source.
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

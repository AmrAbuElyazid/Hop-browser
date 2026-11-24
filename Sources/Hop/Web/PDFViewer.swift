import AppKit
import Darwin
import Observation
import PDFKit
import WebKit

/// Which panel shows in Hop's PDF sidebar.
enum PDFSidebarMode: String, Equatable, CaseIterable {
    case hidden, pages, contents
}

/// Remembers where you were in a PDF while the tab stays open.
struct PDFViewerPosition: Equatable {
    var pageIndex: Int
    var scale: CGFloat
    var autoScales: Bool
    var sidebar: PDFSidebarMode
}

/// One node in a PDF's table of contents, adapted for SwiftUI OutlineGroup.
struct PDFOutlineItem: Identifiable, @unchecked Sendable {
    let id: ObjectIdentifier
    let outline: PDFOutline
    let title: String
    let pageLabel: String?
    let pageIndex: Int?
    let children: [PDFOutlineItem]?

    nonisolated static func build(from root: PDFOutline?, in document: PDFDocument, depth: Int = 0) -> [PDFOutlineItem] {
        guard let root, depth < 12 else { return [] }
        var items: [PDFOutlineItem] = []
        for i in 0..<root.numberOfChildren {
            guard let child = root.child(at: i) else { continue }
            let rawTitle = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? "Untitled" : rawTitle
            let destinationPage: PDFPage? = child.destination?.page ?? (child.action as? PDFActionGoTo)?.destination.page
            let pageIndex = destinationPage.map { document.index(for: $0) }.flatMap { $0 == NSNotFound ? nil : $0 }
            let pageLabel = destinationPage?.label ?? pageIndex.map { "\($0 + 1)" }
            let sub = build(from: child, in: document, depth: depth + 1)
            items.append(PDFOutlineItem(id: ObjectIdentifier(child), outline: child, title: title,
                                        pageLabel: pageLabel, pageIndex: pageIndex,
                                        children: sub.isEmpty ? nil : sub))
        }
        return items
    }
}

/// Result of parsing a PDF and scanning its outline/widgets off the main thread.
struct PreparedPDF: @unchecked Sendable {
    let document: PDFDocument
    let outline: [PDFOutlineItem]
    let widgetPages: [Int]
    let initialWidgetValues: [String: String]
}

/// State and commands for Hop's native PDFKit viewer on one tab.
@Observable
final class PDFViewerModel {
    static let barHeight: CGFloat = 38
    static let sidebarWidth: CGFloat = 176
    static let maxFileBytes = 150 << 20

    let document: PDFDocument
    @ObservationIgnored let originalData: Data
    @ObservationIgnored let fileName: String
    @ObservationIgnored let sourceURL: URL?

    var pageIndex: Int = 0
    var pageCount: Int
    var scale: CGFloat = 1
    var autoScales: Bool = true
    var rotationDelta: Int = 0
    var sidebar: PDFSidebarMode = .hidden
    let outline: [PDFOutlineItem]

    @ObservationIgnored weak var pdfView: HopPDFView?
    @ObservationIgnored weak var container: PDFViewerContainer?
    @ObservationIgnored var onPositionChanged: ((PDFViewerPosition) -> Void)?
    @ObservationIgnored var onOpenLink: ((URL, NSEvent?) -> Void)?
    @ObservationIgnored var onFindRequested: (() -> Void)?
    @ObservationIgnored var onPrintRequested: (() -> Void)?

    @ObservationIgnored private let initialPageCount: Int
    @ObservationIgnored private let widgetPages: [Int]
    @ObservationIgnored private let initialWidgetValues: [String: String]
    @ObservationIgnored private var lastFindQuery = ""
    @ObservationIgnored private var currentFindSelection: PDFSelection?
    @ObservationIgnored private var pendingInitialPosition: PDFViewerPosition?
    @ObservationIgnored private var pendingInitialPage: Int?
    @ObservationIgnored private var suppressPositionSave = false

    /// Parses a PDF and builds its outline + form-widget snapshot off the main thread.
    nonisolated static func prepare(data: Data) -> PreparedPDF? {
        guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else { return nil }
        let outline = PDFOutlineItem.build(from: document.outlineRoot, in: document)
        let (pages, values) = scanWidgets(of: document)
        return PreparedPDF(document: document, outline: outline, widgetPages: pages, initialWidgetValues: values)
    }

    init(prepared: PreparedPDF, originalData: Data, fileName: String, sourceURL: URL?) {
        self.document = prepared.document
        self.originalData = originalData
        self.fileName = fileName
        self.sourceURL = sourceURL
        self.pageCount = prepared.document.pageCount
        self.outline = prepared.outline
        self.initialPageCount = prepared.document.pageCount
        self.widgetPages = prepared.widgetPages
        self.initialWidgetValues = prepared.initialWidgetValues
    }

    convenience init(document: PDFDocument, originalData: Data, fileName: String, sourceURL: URL?) {
        let outline = PDFOutlineItem.build(from: document.outlineRoot, in: document)
        let (pages, values) = Self.scanWidgets(of: document)
        self.init(prepared: PreparedPDF(document: document, outline: outline, widgetPages: pages, initialWidgetValues: values),
                  originalData: originalData, fileName: fileName, sourceURL: sourceURL)
    }

    var canPrint: Bool { document.allowsPrinting }
    var hasOutline: Bool { !outline.isEmpty }
    var hasPendingInitialNavigation: Bool { pendingInitialPosition != nil || pendingInitialPage != nil }

    var currentPosition: PDFViewerPosition {
        PDFViewerPosition(pageIndex: pageIndex, scale: scale, autoScales: autoScales, sidebar: sidebar)
    }

    /// True if rotation, page count, or any form widget changed since load.
    /// O(1) for PDFs with no form widgets.
    var isEdited: Bool {
        if rotationDelta % 360 != 0 { return true }
        if document.pageCount != initialPageCount { return true }
        guard !widgetPages.isEmpty else { return false }
        return Self.widgetSnapshot(of: document, pages: widgetPages) != initialWidgetValues
    }

    /// The exact original bytes if untouched, else PDFKit's serialized document
    /// (preserving form entries and rotation).
    func currentData() -> Data {
        guard isEdited else { return originalData }
        return document.dataRepresentation() ?? originalData
    }

    /// Defers restoring a remembered position until `PDFViewerContainer` has been
    /// laid out in a window so PDFKit actually scrolls to the target page.
    func deferInitialPosition(_ position: PDFViewerPosition) {
        let clampedPage = pageCount > 0 ? min(max(position.pageIndex, 0), pageCount - 1) : 0
        var resolved = position
        resolved.pageIndex = clampedPage
        if resolved.sidebar == .contents, !hasOutline { resolved.sidebar = .pages }
        suppressPositionSave = true
        pendingInitialPosition = resolved
        pendingInitialPage = nil
        sidebar = resolved.sidebar
        autoScales = resolved.autoScales
        scale = resolved.scale
        pageIndex = clampedPage
    }

    /// Defers jumping to a `#page=N` fragment until after first layout.
    func deferInitialPage(_ index: Int) {
        guard pageCount > 0 else { return }
        let clamped = min(max(index, 0), pageCount - 1)
        suppressPositionSave = true
        pendingInitialPage = clamped
        pendingInitialPosition = nil
        pageIndex = clamped
    }

    /// Applies the deferred initial position or fragment page once `PDFView` has a
    /// real laid-out frame in a window, then re-enables position saving.
    func applyPendingInitialNavigationIfReady() {
        let pos = pendingInitialPosition
        let page = pendingInitialPage
        pendingInitialPosition = nil
        pendingInitialPage = nil
        if let pos {
            setSidebar(pos.sidebar)
            if pos.autoScales {
                pdfView?.autoScales = true
                autoScales = true
                if let actual = pdfView?.scaleFactor, actual > 0 { scale = actual }
            } else {
                pdfView?.autoScales = false
                pdfView?.scaleFactor = min(6.0, max(0.25, pos.scale))
                autoScales = false
                scale = min(6.0, max(0.25, pos.scale))
            }
            if let targetPage = document.page(at: pos.pageIndex) {
                pageIndex = pos.pageIndex
                pdfView?.go(to: targetPage)
            }
        } else if let page, let targetPage = document.page(at: page) {
            pageIndex = page
            pdfView?.go(to: targetPage)
        }
        suppressPositionSave = false
    }

    func applyPosition(_ position: PDFViewerPosition) {
        pendingInitialPosition = nil
        pendingInitialPage = nil
        suppressPositionSave = false
        setSidebar(position.sidebar)
        if position.autoScales {
            fitWidth()
        } else {
            zoom(to: position.scale)
        }
        go(toPage: position.pageIndex)
    }

    func go(toPage index: Int) {
        guard pageCount > 0 else { return }
        pendingInitialPosition = nil
        pendingInitialPage = nil
        suppressPositionSave = false
        let clamped = min(max(index, 0), pageCount - 1)
        pageIndex = clamped
        if let page = document.page(at: clamped) {
            pdfView?.go(to: page)
        }
        notifyPosition()
    }

    func nextPage() { go(toPage: pageIndex + 1) }
    func previousPage() { go(toPage: pageIndex - 1) }

    func go(to item: PDFOutlineItem) {
        pendingInitialPosition = nil
        pendingInitialPage = nil
        suppressPositionSave = false
        if let destination = item.outline.destination {
            pdfView?.go(to: destination)
            if let page = destination.page {
                let idx = document.index(for: page)
                if idx != NSNotFound { pageIndex = idx }
            }
            notifyPosition()
        } else if let action = item.outline.action as? PDFActionGoTo {
            pdfView?.go(to: action.destination)
            if let page = action.destination.page {
                let idx = document.index(for: page)
                if idx != NSNotFound { pageIndex = idx }
            }
            notifyPosition()
        } else if let idx = item.pageIndex {
            go(toPage: idx)
        }
    }

    func zoom(to target: CGFloat) {
        pendingInitialPosition = nil
        suppressPositionSave = false
        let clamped = min(6.0, max(0.25, target))
        autoScales = false
        scale = clamped
        pdfView?.autoScales = false
        pdfView?.scaleFactor = clamped
        notifyPosition()
    }

    func zoom(byFactor factor: CGFloat) {
        let base = pdfView?.scaleFactor ?? scale
        zoom(to: base * factor)
    }

    func fitWidth() {
        pendingInitialPosition = nil
        suppressPositionSave = false
        autoScales = true
        pdfView?.autoScales = true
        if let actual = pdfView?.scaleFactor, actual > 0 { scale = actual }
        notifyPosition()
    }

    func rotateAll() {
        for i in 0..<document.pageCount {
            guard let page = document.page(at: i) else { continue }
            page.rotation = (page.rotation + 90) % 360
        }
        rotationDelta = (rotationDelta + 90) % 360
        pdfView?.layoutDocumentView()
    }

    func setSidebar(_ mode: PDFSidebarMode) {
        let resolved: PDFSidebarMode = (mode == .contents && !hasOutline) ? .pages : mode
        guard sidebar != resolved else { return }
        sidebar = resolved
        container?.needsLayout = true
        container?.layoutSubtreeIfNeeded()
        if autoScales, let actual = pdfView?.scaleFactor, actual > 0 { scale = actual }
        notifyPosition()
    }

    func toggleSidebar() {
        setSidebar(sidebar == .hidden ? .pages : .hidden)
    }

    @discardableResult
    func find(_ query: String, backwards: Bool) -> Bool {
        guard !query.isEmpty else {
            clearFind()
            return false
        }
        if query != lastFindQuery {
            currentFindSelection = nil
            lastFindQuery = query
        }
        let options: NSString.CompareOptions = backwards ? [.caseInsensitive, .backwards] : [.caseInsensitive]
        let found = document.findString(query, fromSelection: currentFindSelection, withOptions: options)
            ?? document.findString(query, fromSelection: nil, withOptions: options)
        guard let found else {
            currentFindSelection = nil
            pdfView?.clearSelection()
            pdfView?.highlightedSelections = nil
            return false
        }
        currentFindSelection = found
        pdfView?.setCurrentSelection(found, animate: true)
        pdfView?.highlightedSelections = [found]
        pdfView?.go(to: found)
        if let page = found.pages.first {
            let idx = document.index(for: page)
            if idx != NSNotFound { pageIndex = idx }
        }
        return true
    }

    func clearFind() {
        lastFindQuery = ""
        currentFindSelection = nil
        pdfView?.highlightedSelections = nil
    }

    func printOperation(title: String, info: NSPrintInfo = .shared) -> NSPrintOperation? {
        guard canPrint else { return nil }
        let copy = info.copy() as! NSPrintInfo
        guard let operation = document.printOperation(for: copy, scalingMode: .pageScaleToFit, autoRotate: true) else {
            return nil
        }
        operation.jobTitle = title
        return operation
    }

    func syncFromView() {
        guard !suppressPositionSave, let pdfView else { return }
        if let page = pdfView.currentPage {
            let idx = document.index(for: page)
            if idx != NSNotFound, idx != pageIndex { pageIndex = idx }
        }
        if pdfView.scaleFactor > 0, abs(pdfView.scaleFactor - scale) > 0.001 {
            scale = pdfView.scaleFactor
        }
        if pdfView.autoScales != autoScales {
            autoScales = pdfView.autoScales
        }
        notifyPosition()
    }

    private func notifyPosition() {
        guard !suppressPositionSave else { return }
        onPositionChanged?(currentPosition)
    }

    /// Parses a `#page=N` fragment (1-based) into a 0-based page index.
    nonisolated static func fragmentPage(in url: URL?) -> Int? {
        guard let fragment = url?.fragment, !fragment.isEmpty else { return nil }
        for part in fragment.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0].lowercased() == "page", let n = Int(kv[1]), n >= 1 {
                return n - 1
            }
        }
        return nil
    }

    nonisolated static func urlWithoutFragment(_ url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.url ?? url
    }

    private nonisolated static func scanWidgets(of document: PDFDocument) -> ([Int], [String: String]) {
        var pages: [Int] = []
        var snapshot: [String: String] = [:]
        for p in 0..<document.pageCount {
            guard let page = document.page(at: p) else { continue }
            var found = false
            for (a, annotation) in page.annotations.enumerated() where annotation.type == "Widget" {
                found = true
                let text = annotation.widgetStringValue ?? ""
                let state = annotation.buttonWidgetState.rawValue
                snapshot["\(p):\(a)"] = "\(text)\u{0}\(state)"
            }
            if found { pages.append(p) }
        }
        return (pages, snapshot)
    }

    private nonisolated static func widgetSnapshot(of document: PDFDocument, pages: [Int]) -> [String: String] {
        var snapshot: [String: String] = [:]
        for p in pages {
            guard let page = document.page(at: p) else { continue }
            for (a, annotation) in page.annotations.enumerated() where annotation.type == "Widget" {
                let text = annotation.widgetStringValue ?? ""
                let state = annotation.buttonWidgetState.rawValue
                snapshot["\(p):\(a)"] = "\(text)\u{0}\(state)"
            }
        }
        return snapshot
    }

    #if DEBUG
    @discardableResult
    func fillField(_ name: String, value: String) -> Bool {
        for p in widgetPages {
            guard let page = document.page(at: p) else { continue }
            for annotation in page.annotations where annotation.type == "Widget" && annotation.fieldName == name {
                annotation.widgetStringValue = value
                return true
            }
        }
        return false
    }
    #endif
}

/// PDFView subclass that passes horizontal back/forward swipes through to its
/// host PageView when the document can't scroll sideways.
final class HopPDFView: PDFView {
    weak var parentPageView: PageView?

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) * 1.5,
           let scrollView = subviews.compactMap({ $0 as? NSScrollView }).first,
           let docView = scrollView.documentView {
            let visible = scrollView.contentView.bounds
            let docWidth = docView.bounds.width
            let atLeading = visible.minX <= 1
            let atTrailing = visible.maxX >= docWidth - 1
            if docWidth <= visible.width + 1
                || (event.scrollingDeltaX > 0 && atLeading)
                || (event.scrollingDeltaX < 0 && atTrailing) {
                parentPageView?.scrollWheel(with: event)
                return
            }
        }
        super.scrollWheel(with: event)
    }
}

/// Lives as the top subview of PageView when Hop's PDFKit viewer is active.
/// Moves automatically with the page across splits, peeks and Little Hop while
/// leaving the top bar and optional sidebar insets open for SwiftUI chrome.
final class PDFViewerContainer: NSView, PDFViewDelegate {
    let model: PDFViewerModel
    let pdfView: HopPDFView
    private var observers: [NSObjectProtocol] = []
    private var pendingApplyScheduled = false

    init(model: PDFViewerModel, host: PageView) {
        self.model = model
        self.pdfView = HopPDFView(frame: .zero)
        super.init(frame: host.bounds)
        autoresizingMask = [.width, .height]
        wantsLayer = true

        pdfView.parentPageView = host
        pdfView.document = model.document
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        pdfView.backgroundColor = .underPageBackgroundColor
        pdfView.minScaleFactor = 0.25
        pdfView.maxScaleFactor = 6.0
        pdfView.autoScales = model.autoScales
        pdfView.delegate = self
        addSubview(pdfView)

        model.pdfView = pdfView
        model.container = self

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: .PDFViewPageChanged, object: pdfView, queue: .main) { [weak model] _ in
                MainActor.assumeIsolated { model?.syncFromView() }
            },
            center.addObserver(forName: .PDFViewScaleChanged, object: pdfView, queue: .main) { [weak model] _ in
                MainActor.assumeIsolated { model?.syncFromView() }
            },
        ]
        needsLayout = true
    }

    required init?(coder: NSCoder) { fatalError("PDFViewerContainer is made in code") }

    func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        pdfView.delegate = nil
        model.pdfView = nil
        model.container = nil
        removeFromSuperview()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        schedulePendingInitialNavigationIfNeeded()
    }

    override func layout() {
        super.layout()
        let top = PDFViewerModel.barHeight
        let leading: CGFloat = model.sidebar == .hidden ? 0 : PDFViewerModel.sidebarWidth
        pdfView.frame = CGRect(x: leading, y: 0, width: max(0, bounds.width - leading), height: max(0, bounds.height - top))
        schedulePendingInitialNavigationIfNeeded()
    }

    private func schedulePendingInitialNavigationIfNeeded() {
        guard model.hasPendingInitialNavigation, !pendingApplyScheduled,
              window != nil, pdfView.bounds.width > 1, pdfView.bounds.height > 1 else { return }
        pendingApplyScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingApplyScheduled = false
            guard self.window != nil, self.pdfView.bounds.width > 1, self.pdfView.bounds.height > 1 else { return }
            self.model.applyPendingInitialNavigationIfReady()
        }
    }

    // MARK: - PDFViewDelegate

    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        model.onOpenLink?(url, NSApp.currentEvent)
    }

    func pdfViewPerformFind(_ sender: PDFView) {
        model.onFindRequested?()
    }

    func pdfViewPerformPrint(_ sender: PDFView) {
        model.onPrintRequested?()
    }
}

/// Manages temporary PDF files handed off to Apple's Preview app and cleans
/// them up on quit (plus stale folders from earlier crashed processes at launch).
enum PDFPreviewFiles {
    #if DEBUG
    /// Set by UI tests to record the written file without launching Preview.
    nonisolated(unsafe) static var debugOpenHook: ((URL) -> Void)?
    #endif

    private static let prefix = "Hop-PDF-"

    static let folder: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent(prefix + "\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

    @discardableResult
    static func open(_ data: Data, named fileName: String) -> URL? {
        let dir = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let safe = DownloadDelegate.safeName(fileName)
            let name = safe.lowercased().hasSuffix(".pdf") ? safe : safe + ".pdf"
            let url = dir.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            #if DEBUG
            if let hook = debugOpenHook {
                hook(url)
                return url
            }
            #endif
            if let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") {
                NSWorkspace.shared.open([url], withApplicationAt: preview, configuration: NSWorkspace.OpenConfiguration())
            } else {
                NSWorkspace.shared.open(url)
            }
            return url
        } catch {
            return nil
        }
    }

    static func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Removes `Hop-PDF-<pid>` folders left behind by earlier crashed Hop processes.
    static func cleanUpStale() {
        let tmp = FileManager.default.temporaryDirectory
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let entries = try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(prefix), let pid = pid_t(name.dropFirst(prefix.count)), pid != ownPID else { continue }
            if kill(pid, 0) != 0 && errno == ESRCH {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }
}

extension WKWebView {
    /// The responder that should receive keys for this page: Hop's PDFView when
    /// showing a PDF in our viewer, otherwise the web view itself.
    var keyTarget: NSView { (self as? PageView)?.pdfViewer?.pdfView ?? self }
}

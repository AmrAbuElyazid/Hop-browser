import AppKit
import Observation
import WebKit
import HopJSON

/// Why a JSON file couldn't be shown as a tree, and the stretch of text
/// around where it went wrong.
struct JSONErrorInfo: Equatable, Sendable {
    var message: String
    var line: Int
    var column: Int
    /// The text around the mistake, on one line, and where in it the
    /// mistake is (in characters).
    var excerpt: String
    var caret: Int

    nonisolated init(_ error: JSONSyntaxError, in data: Data) {
        message = error.message
        (line, column) = JSONDocument.lineAndColumn(in: data, of: error.offset)
        // Up to 40 characters either side, within its line.
        let (text, caret) = data.withUnsafeBytes { raw -> (String, Int) in
            let p = raw.bindMemory(to: UInt8.self)
            let at = min(error.offset, p.count)
            var from = at, to = at
            var before = 0, after = 0
            while from > 0, before < 40, p[from - 1] != 0x0A {
                from -= 1
                if p[from] & 0xC0 != 0x80 { before += 1 }
            }
            while to < p.count, after < 40, p[to] != 0x0A {
                to += 1
                while to < p.count, p[to] & 0xC0 == 0x80 { to += 1 }
                after += 1
            }
            let text = String(decoding: UnsafeBufferPointer(rebasing: p[from..<to]), as: UTF8.self)
            return (text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\r", with: " "), before)
        }
        excerpt = text
        self.caret = caret
    }
}

/// What a page's type says about it being JSON.
enum JSONCandidate {
    /// JSON by its type: shown in the viewer, or what's wrong with it.
    case json(fileName: String)
    /// Plain text: shown in the viewer only if it's JSON.
    case maybe(fileName: String)

    var fileName: String {
        switch self {
        case .json(let name), .maybe(let name): name
        }
    }
}

extension BrowserTab {
    /// A JSON page's title, when it has none of its own: its file name. A
    /// large file's, from its load, while it arrives.
    var jsonTitle: String? {
        if let load = jsonLoad { return load.fileName }
        if case .json(let name) = jsonCandidate { return name }
        return nil
    }
}

/// One step of the path from the root to a value, for the bar.
struct JSONCrumb: Identifiable, Equatable {
    var id: Int
    var title: String
}

/// Made off the main thread: the file indexed and opened as far as reads at
/// a glance, or why it isn't JSON.
struct PreparedJSON: Sendable {
    var folding: JSONFolding?
    var error: JSONErrorInfo?
}

/// State and commands for Hop's JSON viewer on one tab.
@Observable
final class JSONViewerModel {
    enum Mode: String { case tree, raw }

    static let barHeight = PDFViewerModel.barHeight
    static let errorHeight: CGFloat = 52
    /// Larger files stay as WebKit shows them, as text (when their size
    /// wasn't known up front: else they're large, and never reach WebKit).
    static let maxFileBytes = 256 << 20
    /// From this size, JSON goes to the viewer without WebKit showing it as
    /// text first: WebKit would hold it all, and lay it all out.
    nonisolated static let largeBytes: Int64 = 32 << 20
    /// The largest file the viewer takes on: half the Mac's memory, as its
    /// index comes to nearly the file's size. A larger one from a server is
    /// a download like any other; one on disk stays there, and the page says so.
    static var maxLargeBytes = Int64(ProcessInfo.processInfo.physicalMemory / 2)

    static var tooLargeMessage: String {
        let limit = ByteCountFormatter.string(fromByteCount: maxLargeBytes, countStyle: .memory)
        return "Too large to view here. On this Mac, Hop views JSON files up to \(limit)."
    }
    static let fontSizes: [CGFloat] = [9, 10, 11, 12, 13, 14, 16, 18, 20, 24, 28]
    static let defaultFontSize: CGFloat = 12
    /// The text size last chosen, for every JSON file after it.
    static var preferredFontSize = defaultFontSize

    @ObservationIgnored let originalData: Data
    /// WebKit has the text to show in Raw (it doesn't, for a large file).
    let canShowRaw: Bool
    let fileName: String
    @ObservationIgnored let sourceURL: URL?
    let error: JSONErrorInfo?
    @ObservationIgnored private(set) var folding: JSONFolding?

    var mode: Mode {
        didSet { if mode != oldValue { container?.applyMode(focus: true) } }
    }
    /// The value picked, by node number; its path shows in the bar.
    private(set) var selected: Int?
    /// From the root to the value picked, or else to the first row in view.
    private(set) var crumbs: [JSONCrumb] = []
    private(set) var rowCount = 0
    private(set) var fontSize: CGFloat
    @ObservationIgnored private(set) var findMatch: JSONDocument.Match?
    /// Text picked out with the pointer, from where it started to where it
    /// is now. Gone when a value is picked, or rows open or close.
    @ObservationIgnored var textSelection: (anchor: JSONTextPosition, focus: JSONTextPosition)? {
        didSet { tree?.needsDisplay = true }
    }
    var hasTextSelection: Bool { textSelection.map { $0.anchor != $0.focus } ?? false }
    /// A copy being made off the main thread.
    private(set) var isCopying = false
    /// A word about something that didn't happen, over the tree for a moment.
    private(set) var notice: String?

    @ObservationIgnored weak var tree: JSONTreeView?
    @ObservationIgnored weak var container: JSONViewerContainer?
    @ObservationIgnored var onOpenLink: ((URL, NSEvent?) -> Void)?
    @ObservationIgnored var onOpenLinkInNewTab: ((URL) -> Void)?
    @ObservationIgnored var onZoom: ((CGFloat) -> Void)?

    @ObservationIgnored private var crumbNode: Int?
    @ObservationIgnored private var topNode = 0
    @ObservationIgnored private var findGeneration = 0
    @ObservationIgnored private var findTask: Task<Void, Never>?
    /// Stops the search running on another thread (a detached task doesn't
    /// hear its starter being cancelled).
    @ObservationIgnored private var findStop = StopFlag()
    @ObservationIgnored private var lastFindQuery = ""
    /// Where each match for it starts in the file, once they're counted.
    @ObservationIgnored private var findStarts: [Int]?
    @ObservationIgnored private var copyTask: Task<Void, Never>?
    @ObservationIgnored private var copyStop = StopFlag()
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    // MARK: Making

    /// Whether a response's type says it's JSON.
    nonisolated static func isJSON(mimeType: String?) -> Bool {
        guard let type = mimeType?.lowercased() else { return false }
        return type == "application/json" || type == "text/json" || type == "application/x-json" || type.hasSuffix("+json")
    }

    /// Marks the response of a large file's stand-in page, so it's never
    /// taken for the address answering with JSON WebKit can show.
    static let standInHeader = "X-Hop-Stand-In"

    static func isStandIn(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse)?.value(forHTTPHeaderField: standInHeader) != nil
    }

    /// A JSON response too large for WebKit to show as text first.
    nonisolated static func isLarge(_ response: URLResponse) -> Bool {
        guard response.expectedContentLength > largeBytes else { return false }
        return isJSON(mimeType: response.mimeType)
            || (mightBeJSON(mimeType: response.mimeType) && response.url?.pathExtension.lowercased() == "json")
    }

    /// Plain text that might be JSON (GitHub's raw files, say): worth a look
    /// once it has arrived.
    nonisolated static func mightBeJSON(mimeType: String?) -> Bool {
        mimeType?.lowercased() == "text/plain"
    }

    /// Its first character opens an object or an array.
    nonisolated static func looksLikeJSON(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            var i = p.count >= 3 && p[0] == 0xEF && p[1] == 0xBB && p[2] == 0xBF ? 3 : 0
            while i < p.count, p[i] == 0x20 || p[i] == 0x0A || p[i] == 0x0D || p[i] == 0x09 { i += 1 }
            return i < p.count && (p[i] == 0x7B || p[i] == 0x5B)
        }
    }

    nonisolated static func prepare(data: Data, progress: ((Double) -> Bool)? = nil) -> PreparedJSON {
        switch JSONDocument.parse(data, progress: progress) {
        case .success(let document):
            var folding = JSONFolding(document: document)
            folding.expandToFit()
            return PreparedJSON(folding: folding)
        case .failure(let error):
            return PreparedJSON(error: JSONErrorInfo(error, in: data))
        }
    }

    init(prepared: PreparedJSON, data: Data, fileName: String, sourceURL: URL?, canShowRaw: Bool = true) {
        originalData = data
        self.canShowRaw = canShowRaw
        self.fileName = fileName
        self.sourceURL = sourceURL
        folding = prepared.folding
        error = prepared.folding == nil ? prepared.error : nil
        mode = prepared.folding == nil ? .raw : .tree
        fontSize = Self.preferredFontSize
        rowCount = folding?.rowCount ?? 0
        updateCrumbs()
    }

    var document: JSONDocument? { folding?.document }
    /// How much of the top of the page Hop's bar (and a mistake's strip) covers.
    var chromeHeight: CGFloat { Self.barHeight + (error != nil ? Self.errorHeight : 0) }

    /// A file name for the JSON, as the response named it, ending in .json.
    static func fileName(_ suggested: String?, url: URL?) -> String {
        var name = suggested ?? ""
        if DownloadDelegate.safeName(name) == "download" {
            name = url.map { $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent } ?? ""
        }
        return DownloadDelegate.safeName(name, endingIn: "json")
    }

    // MARK: Opening and closing

    /// `anchor` stays where it was on screen, at `offset` below the top
    /// (taken before the rows changed).
    private func rowsChanged(keeping anchor: Int? = nil, at offset: CGFloat? = nil) {
        textSelection = nil
        rowCount = folding?.rowCount ?? 0
        tree?.rowsChanged(keeping: anchor, at: offset)
        updateCrumbs()
    }

    func toggle(_ node: Int, inside: Bool = false) {
        guard folding?.canOpen(node) == true else { return }
        folding?.toggle(node, inside: inside)
        // Whatever was picked inside a value that closed, the value is picked now.
        if let selected, folding?.row(of: selected) == nil { select(node, scroll: false) }
        rowsChanged()
    }

    func expand(_ node: Int, inside: Bool = false) {
        guard let folding, folding.canOpen(node), !folding.isOpen(node) || inside else { return }
        self.folding?.expand(node, inside: inside)
        rowsChanged()
    }

    func collapse(_ node: Int, inside: Bool = false) {
        guard let folding, folding.canOpen(node), folding.isOpen(node) || inside else { return }
        self.folding?.collapse(node, inside: inside)
        if let selected, self.folding?.row(of: selected) == nil { select(node, scroll: false) }
        rowsChanged()
    }

    func expandAll() {
        let anchor = selected ?? topNode
        let offset = tree?.anchorOffset(anchor)
        folding?.expandAll()
        rowsChanged(keeping: anchor, at: offset)
    }

    func collapseAll() {
        let before = selected ?? topNode
        let offset = tree?.anchorOffset(before)
        // To whichever of its parents still shows.
        var anchor = before
        if let document {
            while let parent = document.parent(anchor), document.parent(parent) != nil { anchor = parent }
        }
        folding?.collapseAll()
        if let selected, folding?.row(of: selected) == nil { select(anchor, scroll: false) }
        rowsChanged(keeping: anchor, at: offset)
    }

    // MARK: Picking

    /// Picks a value. `scroll` brings it into view: just, for a step with
    /// the keys; in the middle with `center`, for a jump (a crumb, a path).
    func select(_ node: Int?, scroll: Bool = true, center: Bool = false) {
        textSelection = nil
        if let node, folding?.row(of: node) == nil { folding?.reveal(node); rowsChanged() }
        selected = node
        if scroll, let node, let row = folding?.row(of: node) { tree?.scrollRowToVisible(row, centered: center) }
        tree?.needsDisplay = true
        updateCrumbs()
        if let tree { NSAccessibility.post(element: tree, notification: .valueChanged) }
    }

    /// The picked value as VoiceOver reads it: "owner, object, 3 keys,
    /// closed", or "first name: Ada".
    func spokenDescription(of node: Int) -> String {
        guard let document, let folding else { return "" }
        let name = document.key(node) ?? document.index(node).map { "item \($0)" } ?? "root"
        switch document.kind(node) {
        case .array where document.isPacked(node):
            return "\(name): \(document.text(of: node, indent: nil))"
        case .object, .array:
            let count = document.count(node)
            let isObject = document.kind(node) == .object
            let what = isObject ? (count == 1 ? "1 key" : "\(count) keys") : (count == 1 ? "1 item" : "\(count) items")
            let state = count == 0 ? "" : folding.isOpen(node) ? ", open" : ", closed"
            return "\(name), \(isObject ? "object" : "array"), \(what)\(state)"
        case .string:
            return "\(name): \(String(document.string(node).prefix(500)))"
        default:
            return "\(name): \(document.raw(node))"
        }
    }

    /// The first row in view moved: the bar follows it while nothing's picked.
    func topRowChanged(_ row: Int) {
        guard let folding, row >= 0, row < folding.rowCount else { return }
        topNode = folding.value(atRow: row)
        if selected == nil { updateCrumbs() }
    }

    private func updateCrumbs() {
        guard let document else {
            if !crumbs.isEmpty { crumbs = [] }
            return
        }
        let node = selected ?? topNode
        guard node != crumbNode else { return }
        crumbNode = node
        var chain: [Int] = []
        var n = node
        while true {
            chain.append(n)
            guard let parent = document.parent(n) else { break }
            n = parent
        }
        crumbs = chain.reversed().map { JSONCrumb(id: $0, title: title(of: $0)) }
    }

    /// A value as the bar names it: its key, or its index in brackets.
    func title(of node: Int) -> String {
        guard let document else { return "" }
        if let key = document.key(node) { return key.isEmpty ? "\"\"" : key }
        if let index = document.index(node) { return "[\(index)]" }
        return document.kind(node) == .array ? "[ ]" : document.kind(node) == .object ? "{ }" : "$"
    }

    // MARK: Copying

    /// A string's text, a number or literal as sent, an object or array as
    /// formatted JSON.
    nonisolated static func value(of node: Int, in document: JSONDocument) -> String {
        switch document.kind(node) {
        case .string: document.string(node)
        case .object, .array: document.text(of: node)
        default: document.raw(node)
        }
    }

    func value(of node: Int) -> String {
        document.map { Self.value(of: node, in: $0) } ?? ""
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #if DEBUG
        Self.lastCopied = text
        #endif
    }

    #if DEBUG
    /// What was copied last, for UI scripts.
    static var lastCopied: String?
    #endif

    /// The most one copy takes: past it, saving the file keeps all of it.
    static var copyLimit = 100 << 20
    /// Up to this much of the file is copied at once; more, off the main thread.
    static var copyNowBytes = 1 << 20

    /// Copies what `make` writes from `span` bytes of the file: at once when
    /// that's small, else off the main thread, so the window never stops;
    /// past the limit, not at all, and says so.
    private func copy(span: Int, _ make: @escaping @Sendable (_ limit: Int, _ stop: StopFlag) -> String?) {
        copyTask?.cancel()
        copyStop.set()
        isCopying = false
        let limit = Self.copyLimit
        // Formatted, a file comes to about its size again, give or take its spacing.
        guard span / 2 <= limit else { return refuseCopy() }
        if span <= Self.copyNowBytes {
            if let text = make(limit, StopFlag()) { copy(text) } else { refuseCopy() }
            return
        }
        let stop = StopFlag()
        copyStop = stop
        isCopying = true
        copyTask = Task { [weak self] in
            let text = await Task.detached(priority: .userInitiated) { make(limit, stop) }.value
            guard let self, !stop.isSet else { return }
            self.isCopying = false
            if let text { self.copy(text) } else { self.refuseCopy() }
        }
    }

    private func refuseCopy() {
        let limit = ByteCountFormatter.string(fromByteCount: Int64(Self.copyLimit), countStyle: .memory)
        show(notice: "Too large to copy. Hop copies up to \(limit) at a time; save the file to keep all of it.")
    }

    func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    func copyValue(_ node: Int) {
        guard let document else { return }
        copy(span: document.rawLength(node)) { limit, stop in
            if document.isContainer(node) { return document.text(of: node, limit: limit, cancelled: { stop.isSet }) }
            let text = Self.value(of: node, in: document)
            return text.utf8.count <= limit ? text : nil
        }
    }

    func copyJSON(_ node: Int, minified: Bool) {
        guard let document else { return }
        copy(span: document.rawLength(node)) { limit, stop in
            document.text(of: node, indent: minified ? nil : 2, limit: limit, cancelled: { stop.isSet })
        }
    }

    /// The selected text, as JSON (see JSONFolding.text(from:to:)).
    func copySelection() {
        guard let folding, let selection = textSelection, selection.anchor != selection.focus else { return }
        copy(span: folding.span(from: selection.anchor, to: selection.focus)) { limit, stop in
            folding.text(from: selection.anchor, to: selection.focus, limit: limit, cancelled: { stop.isSet })
        }
    }

    #if DEBUG
    /// The selected text, for UI scripts.
    var selectedText: String? {
        guard let folding, let selection = textSelection, selection.anchor != selection.focus else { return nil }
        return folding.text(from: selection.anchor, to: selection.focus, limit: 1 << 20)
    }
    #endif

    func copyKey(_ node: Int) { if let key = document?.key(node) { copy(key) } }
    func copyPath(_ node: Int, jq: Bool) {
        guard let document else { return }
        let parts = document.path(to: node)
        copy(jq ? JSONDocument.jqPath(parts) : JSONDocument.javaScriptPath(parts))
    }

    /// The URL a string holds, when it's nothing but an http(s) address.
    func link(in node: Int) -> URL? {
        guard let document, document.kind(node) == .string, document.rawPrefix(node, limit: 4096).cut == false,
              !document.isEscaped(node) else { return nil }
        let text = document.string(node)
        guard text.hasPrefix("https://") || text.hasPrefix("http://"),
              !text.contains(where: { $0.isWhitespace }) else { return nil }
        return URL(string: text)
    }

    // MARK: Find

    /// Finds the next match after the last one (or from the first row in
    /// view, for a new search), off the main thread; `done` says whether
    /// there was one, and then `counted` which one it is and of how many.
    func find(_ query: String, backwards: Bool, counted: @escaping (FindCount) -> Void = { _ in }, done: @escaping (Bool) -> Void) {
        guard let document, mode == .tree else { return done(false) }
        findTask?.cancel()
        findStop.set()
        let stop = StopFlag()
        findStop = stop
        findGeneration += 1
        let generation = findGeneration
        let from: Int
        if query == lastFindQuery, let match = findMatch {
            from = backwards ? match.range.lowerBound : match.range.lowerBound + 1
        } else {
            // From the start of the picked row, or the first in view: its key, if it has one.
            let start = selected ?? topNode
            let inObject = document.parent(start).map { document.kind($0) == .object } ?? false
            from = inObject ? document.keyOffset(start) ?? document.offset(of: start) : document.offset(of: start)
        }
        if query != lastFindQuery { findStarts = nil }
        lastFindQuery = query
        findTask = Task { [weak self] in
            let match = await Task.detached(priority: .userInitiated) {
                document.find(query, from: from, backwards: backwards, cancelled: { stop.isSet })
            }.value
            guard let self, !Task.isCancelled, generation == self.findGeneration else { return }
            self.findMatch = match
            if let match {
                self.select(match.node, scroll: false)
                if let row = self.folding?.row(of: match.node) { self.tree?.scrollRowToVisible(row, centered: true) }
            }
            self.tree?.needsDisplay = true
            done(match != nil)
            guard let match else { return }
            if self.findStarts == nil {
                let starts = await Task.detached(priority: .userInitiated) {
                    document.matchStarts(query, limit: FindCount.limit + 1, cancelled: { stop.isSet })
                }.value
                guard !Task.isCancelled, generation == self.findGeneration else { return }
                self.findStarts = starts
            }
            guard let starts = self.findStarts, !starts.isEmpty else { return }
            counted(FindCount(total: starts.count, index: starts.firstIndex(of: match.range.lowerBound) ?? 0))
        }
    }

    func clearFind() {
        findTask?.cancel()
        findStop.set()
        findGeneration += 1
        lastFindQuery = ""
        findStarts = nil
        guard findMatch != nil else { return }
        findMatch = nil
        tree?.needsDisplay = true
    }

    // MARK: Text size

    func zoom(to scale: CGFloat) {
        setFontSize(Self.defaultFontSize * scale)
    }

    func zoom(byStep up: Bool) {
        let sizes = Self.fontSizes
        let next = up ? sizes.first { $0 > fontSize + 0.1 } : sizes.last { $0 < fontSize - 0.1 }
        setFontSize(next ?? fontSize)
    }

    private func setFontSize(_ size: CGFloat) {
        let size = min(Self.fontSizes.last!, max(Self.fontSizes.first!, size.rounded()))
        onZoom?(size / Self.defaultFontSize)
        guard size != fontSize else { return }
        fontSize = size
        Self.preferredFontSize = size
        tree?.fontChanged(keeping: selected ?? topNode)
    }

    #if DEBUG
    /// For UI scripts: the value at a path of keys and indexes split by
    /// "/" ("owner/repos/1"; "" for the root).
    func node(atPath path: String) -> Int? {
        guard let document else { return nil }
        var node = 0
        for part in path.split(separator: "/", omittingEmptySubsequences: true).map(String.init) {
            let children = document.children(of: node)
            if document.kind(node) == .array, let index = Int(part), children.indices.contains(index) {
                node = children[index]
            } else if let child = children.first(where: { document.key($0) == part }) {
                node = child
            } else {
                return nil
            }
        }
        return node
    }
    #endif
}

// MARK: - Colours and sizes

/// Xcode's colours for code, which a developer's eye already knows.
enum JSONStyle {
    private static func color(light: UInt32, dark: UInt32) -> NSColor {
        func make(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? make(dark) : make(light)
        }
    }

    static let key = color(light: 0x0F68A0, dark: 0x41A1C0)
    static let string = color(light: 0xC41A16, dark: 0xFC6A5D)
    static let number = color(light: 0x1C00CF, dark: 0xD0BF69)
    static let keyword = color(light: 0x9B2393, dark: 0xFC5FA3)
    static let punctuation = NSColor.secondaryLabelColor
    static let meta = NSColor.tertiaryLabelColor
    static let guide = NSColor.separatorColor.withAlphaComponent(0.45)
    static let activeGuide = NSColor.secondaryLabelColor.withAlphaComponent(0.5)
}

/// Sizes for one text size.
struct JSONMetrics {
    let font: NSFont
    let keywordFont: NSFont
    let metaFont: NSFont
    let rowHeight: CGFloat
    let lineHeight: CGFloat
    let indent: CGFloat
    let gutter: CGFloat
    static let topPadding: CGFloat = 6

    init(size: CGFloat) {
        font = .monospacedSystemFont(ofSize: size, weight: .regular)
        keywordFont = .monospacedSystemFont(ofSize: size, weight: .medium)
        metaFont = .systemFont(ofSize: max(9, size - 1.5))
        lineHeight = ceil(font.ascender - font.descender + font.leading)
        rowHeight = ceil(size * 1.6)
        let digit = ("0" as NSString).size(withAttributes: [.font: font]).width
        indent = (digit * 2).rounded()
        gutter = max(22, (size * 1.9).rounded())
    }
}

// MARK: - The view

/// Lives as the top subview of PageView while Hop's JSON viewer shows,
/// leaving the top bar to SwiftUI, like the PDF viewer. In Raw it hides, and
/// WebKit's own text shows, starting below the bar.
final class JSONViewerContainer: NSView {
    let model: JSONViewerModel
    let scrollView: JSONScrollView
    let tree: JSONTreeView
    private weak var host: PageView?

    init(model: JSONViewerModel, host: PageView) {
        self.model = model
        self.host = host
        scrollView = JSONScrollView(frame: .zero)
        tree = JSONTreeView(model: model)
        super.init(frame: host.bounds)
        autoresizingMask = [.width, .height]
        scrollView.parentPageView = host
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.documentView = tree
        scrollView.contentView.postsBoundsChangedNotifications = true
        addSubview(scrollView)
        model.tree = tree
        model.container = self
        applyMode()
    }

    required init?(coder: NSCoder) { fatalError("JSONViewerContainer is made in code") }

    /// The view that takes the keys: the tree, unless WebKit's text shows.
    var keyView: NSView? { model.mode == .tree && model.document != nil ? tree : nil }

    /// Shows the tree or WebKit's text; with `focus`, the one showing takes the keys.
    func applyMode(focus: Bool = false) {
        let raw = model.mode == .raw || model.document == nil
        scrollView.isHidden = raw
        // A large file's page has nothing in it: the error strip shows over a blank page.
        guard model.canShowRaw else {
            host?.obscuredContentInsets = NSEdgeInsetsZero
            return
        }
        // WebKit's text starts below the bar rather than under it.
        host?.obscuredContentInsets = raw ? NSEdgeInsets(top: model.chromeHeight, left: 0, bottom: 0, right: 0) : NSEdgeInsetsZero
        guard let window, let host else { return }
        let first = window.firstResponder
        // Keys follow what shows: when asked, or when they were with what's hidden now.
        if raw, focus || (first as? NSView)?.isDescendant(of: self) == true {
            window.makeFirstResponder(host)
        } else if !raw, focus || first === host {
            window.makeFirstResponder(tree)
        }
    }

    func detach() {
        host?.obscuredContentInsets = NSEdgeInsetsZero
        tree.stopObserving()
        model.tree = nil
        model.container = nil
        removeFromSuperview()
    }

    override func layout() {
        super.layout()
        scrollView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - model.chromeHeight))
        tree.fitToWidth()
    }

    // Raw shows WebKit's text through the space the scroll view leaves.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let view = super.hitTest(point)
        return view === self ? nil : view
    }
}

/// Passes sideways swipes on to the page, for back and forward: the tree
/// never scrolls sideways.
final class JSONScrollView: NSScrollView {
    weak var parentPageView: PageView?

    override func scrollWheel(with event: NSEvent) {
        if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) * 1.5, let page = parentPageView {
            page.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}

/// The rows of a JSON file, drawn as formatted JSON: only the rows in view
/// are ever laid out, so a file's size doesn't change how fast it scrolls.
final class JSONTreeView: NSView, NSMenuItemValidation {
    private let model: JSONViewerModel
    private var metrics: JSONMetrics
    private var hoverRow: Int?
    private var hoverLink = false
    private var magnification: CGFloat = 0
    private var boundsObserver: NSObjectProtocol?
    /// The button held down in the rows: where, the place in the text it
    /// started from, and whether it has moved enough to be selecting.
    private struct Press {
        var start: NSPoint
        var anchor: JSONTextPosition
        var dragging = false
    }
    private var press: Press?
    /// Scrolls while a selection is dragged past the top or bottom.
    private var autoscrollTimer: Timer?
    private var dragLocation: NSPoint?

    init(model: JSONViewerModel) {
        self.model = model
        metrics = JSONMetrics(size: model.fontSize)
        super.init(frame: .zero)
        updateTrackingAreas()
    }

    required init?(coder: NSCoder) { fatalError("JSONTreeView is made in code") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    private var folding: JSONFolding? { model.folding }
    private var document: JSONDocument? { model.document }

    // MARK: Size and scrolling

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = nil
        guard let clip = superview as? NSClipView else { return }
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.visibleRowsMoved() }
        }
    }

    func stopObserving() {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = nil
        endPress()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { endPress() }
    }

    /// Lets go of a drag, and stops it scrolling.
    private func endPress() {
        press = nil
        dragLocation = nil
        stopAutoscroll()
    }

    func fitToWidth() {
        guard let clip = enclosingScrollView?.contentView else { return }
        let height = JSONMetrics.topPadding * 2 + CGFloat(model.rowCount) * metrics.rowHeight
        let size = NSSize(width: clip.bounds.width, height: max(height, clip.bounds.height))
        if frame.size != size { setFrameSize(size) }
    }

    private func y(ofRow row: Int) -> CGFloat { JSONMetrics.topPadding + CGFloat(row) * metrics.rowHeight }

    private func row(at point: NSPoint) -> Int? {
        let row = Int(floor((point.y - JSONMetrics.topPadding) / metrics.rowHeight))
        return row >= 0 && row < model.rowCount ? row : nil
    }

    private var firstVisibleRow: Int {
        max(0, Int(floor((visibleRect.minY - JSONMetrics.topPadding) / metrics.rowHeight)))
    }

    private func visibleRowsMoved() {
        model.topRowChanged(min(firstVisibleRow, max(0, model.rowCount - 1)))
        #if DEBUG
        publishRowLabels()
        #endif
    }

    func scrollRowToVisible(_ row: Int, centered: Bool = false) {
        let rect = NSRect(x: 0, y: y(ofRow: row), width: 1, height: metrics.rowHeight)
        let visible = visibleRect
        if centered, !visible.insetBy(dx: 0, dy: metrics.rowHeight * 2).contains(rect) {
            let target = max(0, min(rect.midY - visible.height / 2, bounds.height - visible.height))
            scroll(NSPoint(x: 0, y: target))
        } else {
            scrollToVisible(rect.insetBy(dx: 0, dy: -metrics.rowHeight))
        }
    }

    /// Rows were added or taken away; `anchor` is a value to keep where it
    /// was on screen, when the rows above it changed too.
    func rowsChanged(keeping anchor: Int? = nil, at offset: CGFloat? = nil) {
        fitToWidth()
        restore(anchor, offset: offset)
        needsDisplay = true
        visibleRowsMoved()
    }

    func fontChanged(keeping anchor: Int) {
        let offset = anchorOffset(anchor).map { $0 / metrics.rowHeight }
        metrics = JSONMetrics(size: model.fontSize)
        attributeCache = [:]
        fitToWidth()
        restore(anchor, offset: offset.map { $0 * metrics.rowHeight })
        needsDisplay = true
        visibleRowsMoved()
    }

    /// How far below the top of the view a value's row is, if it shows.
    func anchorOffset(_ anchor: Int?) -> CGFloat? {
        guard let anchor, let row = folding?.row(of: anchor) else { return nil }
        return y(ofRow: row) - visibleRect.minY
    }

    private func restore(_ anchor: Int?, offset: CGFloat?) {
        guard let anchor, let folding, let document else { return }
        // It, or whichever of its parents shows.
        var node = anchor
        while folding.row(of: node) == nil, let parent = document.parent(node) { node = parent }
        guard let row = folding.row(of: node) else { return }
        let target = y(ofRow: row) - (offset ?? 0)
        let maxY = max(0, bounds.height - visibleRect.height)
        scroll(NSPoint(x: 0, y: min(max(0, target), maxY)))
    }

    // MARK: Laying out a row

    private struct RowText {
        /// Its pieces, as HopJSON reads the row (and copies from it).
        var row: JSONRowText
        var text: NSAttributedString
        var x: CGFloat
        /// The characters that are a link, and the glance of a closed value.
        var link: NSRange?
        var fold: NSRange?

        /// Where a character boundary is, from the row's left edge.
        func offset(of index: Int, in line: CTLine) -> CGFloat {
            CTLineGetOffsetForStringIndex(line, min(max(0, index), text.length), nil)
        }
    }

    /// The row as it reads, in its colours, with the find match marked.
    private func layout(row: Int) -> RowText? {
        guard let folding else { return nil }
        let rowText = folding.rowText(atRow: row)
        let out = NSMutableAttributedString()
        for piece in rowText.pieces {
            out.append(NSAttributedString(string: piece.text, attributes: attributes(for: piece.role)))
        }
        highlightMatch(in: out, row: rowText)
        var link: NSRange?
        if let value = rowText.pieces.first(where: { $0.role == .string }), value.length >= 2, model.link(in: rowText.node) != nil {
            let range = NSRange(location: value.location + 1, length: value.length - 2)
            link = range
            if hoverLink, hoverRow == row {
                out.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
        }
        let fold = rowText.glance.map { NSRange(location: $0.lowerBound, length: $0.count) }
        let x = metrics.gutter + CGFloat(min(rowText.depth, 40)) * metrics.indent
        return RowText(row: rowText, text: out, x: x, link: link, fold: fold)
    }

    private var attributeCache: [JSONRowText.Role: [NSAttributedString.Key: Any]] = [:]

    private func attributes(for role: JSONRowText.Role) -> [NSAttributedString.Key: Any] {
        if let cached = attributeCache[role] { return cached }
        let m = metrics
        let (color, font): (NSColor, NSFont) = switch role {
        case .key: (JSONStyle.key, m.font)
        case .colon, .punctuation: (JSONStyle.punctuation, m.font)
        case .index, .glance: (JSONStyle.meta, m.font)
        case .summary: (JSONStyle.meta, m.metaFont)
        case .string: (JSONStyle.string, m.font)
        case .number: (JSONStyle.number, m.font)
        case .literal: (JSONStyle.keyword, m.keywordFont)
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        attributeCache[role] = attributes
        return attributes
    }

    /// Marks the find match, when it's in a key or value on the row (one
    /// item of a few numbers, for those).
    private func highlightMatch(in out: NSMutableAttributedString, row: JSONRowText) {
        guard let match = model.findMatch, match.node == row.node, let document else { return }
        for piece in row.pieces {
            guard let source = piece.source, (piece.role == .key) == match.inKey, source.overlaps(match.range) else { continue }
            let range = match.range.clamped(to: source)
            document.withBytes { p, _ in
                func units(_ from: Int, _ to: Int) -> Int {
                    String(decoding: UnsafeBufferPointer(start: p + from, count: to - from), as: UTF8.self).utf16.count
                }
                let location = piece.location + units(source.lowerBound, range.lowerBound)
                let length = units(range.lowerBound, range.upperBound)
                guard location + length <= out.length else { return }
                out.addAttributes([.backgroundColor: NSColor.findHighlightColor, .foregroundColor: NSColor.black],
                                  range: NSRange(location: location, length: length))
            }
        }
    }

    // MARK: Text under the pointer

    /// The character boundary nearest a point: on its row; above the rows,
    /// the start of the first; below them, the end of the last.
    private func position(at point: NSPoint) -> JSONTextPosition? {
        guard let folding, model.rowCount > 0 else { return nil }
        let row = Int(floor((point.y - JSONMetrics.topPadding) / metrics.rowHeight))
        if row < 0 { return JSONTextPosition(entry: folding.node(atRow: 0), offset: 0) }
        let last = model.rowCount - 1
        guard row <= last, let line = layout(row: row) else {
            return JSONTextPosition(entry: folding.node(atRow: last), offset: folding.rowText(atRow: last).content.upperBound)
        }
        return JSONTextPosition(entry: line.row.entry, offset: caret(in: line, at: point.x))
    }

    /// Within the row's JSON: an item's index and "3 keys" can't be selected.
    private func caret(in line: RowText, at x: CGFloat) -> Int {
        let index = CTLineGetStringIndexForPosition(CTLineCreateWithAttributedString(line.text), CGPoint(x: x - line.x, y: 0))
        let content = line.row.content
        return index == kCFNotFound ? content.lowerBound : min(max(content.lowerBound, index), content.upperBound)
    }

    /// The character a point is over (not the boundary nearest it).
    private func character(in line: RowText, at x: CGFloat) -> Int? {
        let ctLine = CTLineCreateWithAttributedString(line.text)
        let local = x - line.x
        guard local >= 0 else { return nil }
        var index = CTLineGetStringIndexForPosition(ctLine, CGPoint(x: local, y: 0))
        guard index != kCFNotFound else { return nil }
        if index > 0, local < line.offset(of: index, in: ctLine) { index -= 1 }
        return index < line.text.length ? index : nil
    }

    /// What a double-click picks out: a key or string inside its quotes
    /// (all of a string too long to show whole), a number, a literal.
    private func word(in line: RowText, at character: Int) -> Range<Int>? {
        guard let piece = line.row.pieces.first(where: { $0.range.contains(character) }) else { return nil }
        switch piece.role {
        case .string where line.row.abbreviation == piece.range:
            return piece.range
        case .key, .string:
            return piece.length >= 2 ? piece.location + 1..<piece.range.upperBound - 1 : piece.range
        case .number, .literal, .punctuation, .colon:
            return piece.range
        case .index, .glance, .summary:
            return nil
        }
    }

    /// The text selection in order, and the rows it starts and ends on.
    private var selectionRows: (start: JSONTextPosition, end: JSONTextPosition, first: Int, last: Int)? {
        guard let folding, let selection = model.textSelection, selection.anchor != selection.focus else { return nil }
        let (start, end) = selection.anchor < selection.focus ? (selection.anchor, selection.focus) : (selection.focus, selection.anchor)
        guard let first = folding.row(of: start.entry), let last = folding.row(of: end.entry) else { return nil }
        return (start, end, first, last)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        guard let folding, model.rowCount > 0 else { return }
        let m = metrics
        let first = max(0, Int(floor((dirtyRect.minY - JSONMetrics.topPadding) / m.rowHeight)))
        let last = min(model.rowCount - 1, Int(floor((dirtyRect.maxY - JSONMetrics.topPadding) / m.rowHeight)))
        guard first <= last else { return }
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        let selection = selectionRows
        // Text picked out shows instead of the picked row.
        let selectedRow = selection == nil ? model.selected.flatMap { folding.row(of: $0) } : nil
        // The guide of what holds the picked value stands out.
        let activeScope: (depth: Int, rows: ClosedRange<Int>)? = selectedRow.flatMap { row in
            guard let parent = document?.parent(folding.node(atRow: row)), let open = folding.row(of: parent),
                  let close = folding.closingRow(of: parent) else { return nil }
            return (folding.depth(of: parent), open...close)
        }

        for row in first...last {
            let y = y(ofRow: row)
            let rect = NSRect(x: 0, y: y, width: bounds.width, height: m.rowHeight)
            if row == selectedRow {
                let fill = focused ? NSColor.controlAccentColor.withAlphaComponent(0.2) : NSColor.labelColor.withAlphaComponent(0.12)
                fill.setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: 6, dy: 0), xRadius: 5, yRadius: 5).fill()
            } else if row == hoverRow {
                NSColor.labelColor.withAlphaComponent(0.035).setFill()
                NSBezierPath(roundedRect: rect.insetBy(dx: 6, dy: 0), xRadius: 5, yRadius: 5).fill()
            }
            let depth = min(folding.depth(atRow: row), 40)
            // Indent guides: one for each level this row is inside.
            if depth > 0 {
                for level in 0..<depth {
                    let active = activeScope.map { $0.depth == level && row > $0.rows.lowerBound && row < $0.rows.upperBound } ?? false
                    (active ? JSONStyle.activeGuide : JSONStyle.guide).setFill()
                    let x = (m.gutter + CGFloat(level) * m.indent + m.indent * 0.25).rounded() + 0.5
                    NSRect(x: x - 0.5, y: y, width: 1, height: m.rowHeight).fill()
                }
            }
            guard let line = layout(row: row) else { continue }
            if let selection, row >= selection.first, row <= selection.last {
                drawSelection(on: line, y: y, from: row == selection.first ? selection.start.offset : 0,
                              to: row == selection.last ? selection.end.offset : line.text.length,
                              continues: row < selection.last, focused: focused)
            }
            let node = folding.node(atRow: row)
            if !folding.isClosingRow(row), folding.canOpen(node) {
                drawChevron(open: folding.isOpen(node), x: line.x, midY: y + m.rowHeight / 2)
            }
            if let fold = line.fold {
                let before = line.text.attributedSubstring(from: NSRange(location: 0, length: fold.location)).size().width
                let width = line.text.attributedSubstring(from: fold).size().width
                let right = bounds.width - 12
                let pill = NSRect(x: line.x + before + 2, y: y + (m.rowHeight - m.lineHeight) / 2 + 1,
                                  width: max(0, min(width - 4, right - line.x - before - 2)), height: m.lineHeight - 2)
                NSColor.labelColor.withAlphaComponent(0.07).setFill()
                NSBezierPath(roundedRect: pill, xRadius: 4, yRadius: 4).fill()
            }
            let textRect = NSRect(x: line.x, y: y + (m.rowHeight - m.lineHeight) / 2,
                                  width: max(0, bounds.width - line.x - 12), height: m.lineHeight)
            line.text.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    /// The selection's part of a row: its JSON from `from` to `to` (not an
    /// item's index or "3 keys", which aren't copied), and a space's width
    /// after it when the selection goes on to the next row.
    private func drawSelection(on line: RowText, y: CGFloat, from: Int, to: Int, continues: Bool, focused: Bool) {
        let ctLine = CTLineCreateWithAttributedString(line.text)
        let right = bounds.width - 12
        func fill(_ lo: CGFloat, _ hi: CGFloat) {
            let rect = NSRect(x: line.x + lo, y: y, width: min(line.x + hi, right) - (line.x + lo), height: metrics.rowHeight)
            if rect.width > 0 { rect.fill() }
        }
        (focused ? NSColor.selectedTextBackgroundColor : NSColor.unemphasizedSelectedTextBackgroundColor).setFill()
        var span: Range<Int>?
        for piece in line.row.pieces where !piece.role.isDecoration {
            let lo = max(from, piece.location), hi = min(to, piece.range.upperBound)
            guard lo < hi else { continue }
            if let open = span, open.upperBound == lo {
                span = open.lowerBound..<hi
            } else {
                if let open = span { fill(line.offset(of: open.lowerBound, in: ctLine), line.offset(of: open.upperBound, in: ctLine)) }
                span = lo..<hi
            }
        }
        if let open = span { fill(line.offset(of: open.lowerBound, in: ctLine), line.offset(of: open.upperBound, in: ctLine)) }
        let end = line.row.content.upperBound
        if continues, from <= end {
            let x = line.offset(of: end, in: ctLine)
            fill(x, x + metrics.indent / 2)
        }
    }

    private func drawChevron(open: Bool, x: CGFloat, midY: CGFloat) {
        let size = max(7, metrics.font.pointSize * 0.55)
        let cx = x - metrics.indent * 0.55 - 1
        let path = NSBezierPath()
        if open {
            path.move(to: NSPoint(x: cx - size / 2, y: midY - size / 4))
            path.line(to: NSPoint(x: cx, y: midY + size / 4))
            path.line(to: NSPoint(x: cx + size / 2, y: midY - size / 4))
        } else {
            path.move(to: NSPoint(x: cx - size / 4, y: midY - size / 2))
            path.line(to: NSPoint(x: cx + size / 4, y: midY))
            path.line(to: NSPoint(x: cx - size / 4, y: midY + size / 2))
        }
        path.lineWidth = 1.4
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.secondaryLabelColor.setStroke()
        path.stroke()
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        let link = row.map { isOverLink(point, row: $0) } ?? false
        if row != hoverRow || link != hoverLink {
            let old = hoverRow
            hoverRow = row
            hoverLink = link
            for r in [old, row].compactMap({ $0 }) { setNeedsDisplay(NSRect(x: 0, y: y(ofRow: r), width: bounds.width, height: metrics.rowHeight)) }
        }
        (link ? NSCursor.pointingHand : row.map { isOverText(point, row: $0) } == true ? NSCursor.iBeam : NSCursor.arrow).set()
    }

    /// Over a row's text, where a drag selects (not its link, or the glance that opens it).
    private func isOverText(_ point: NSPoint, row: Int) -> Bool {
        guard let line = layout(row: row), point.x >= line.x, point.x <= min(line.x + line.text.size().width, bounds.width - 12) else { return false }
        return !isOverFold(point, row: row)
    }

    override func mouseExited(with event: NSEvent) {
        guard let old = hoverRow else { return }
        hoverRow = nil
        hoverLink = false
        NSCursor.arrow.set()
        setNeedsDisplay(NSRect(x: 0, y: y(ofRow: old), width: bounds.width, height: metrics.rowHeight))
    }

    private func isOverLink(_ point: NSPoint, row: Int) -> Bool {
        guard let line = layout(row: row), let link = line.link else { return false }
        let before = line.text.attributedSubstring(from: NSRange(location: 0, length: link.location)).size().width
        let width = line.text.attributedSubstring(from: link).size().width
        let start = line.x + before
        return point.x >= start && point.x <= min(start + width, bounds.width - 12)
    }

    private func isOverChevron(_ point: NSPoint, row: Int) -> Bool {
        guard let line = layout(row: row) else { return false }
        return point.x >= line.x - metrics.indent - 6 && point.x < line.x
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        press = nil
        // Shift-click takes the selection (or one from the start of the picked row) to here.
        if event.modifierFlags.contains(.shift), let folding, let to = position(at: point) {
            let anchor = model.textSelection?.anchor
                ?? model.selected.flatMap { node in
                    folding.row(of: node).map { JSONTextPosition(entry: node, offset: folding.rowText(atRow: $0).content.lowerBound) }
                }
            if let anchor {
                model.textSelection = (anchor, to)
                press = Press(start: point, anchor: anchor, dragging: true)
                return
            }
        }
        guard let folding, let row = row(at: point) else {
            model.select(nil)
            press = position(at: point).map { Press(start: point, anchor: $0) }
            return
        }
        let node = folding.value(atRow: row)
        let inside = event.modifierFlags.contains(.option)
        if !folding.isClosingRow(row), folding.canOpen(node),
           isOverChevron(point, row: row) || event.clickCount == 2 || (event.clickCount == 1 && isOverFold(point, row: row)) {
            model.select(node, scroll: false)
            model.toggle(node, inside: inside)
            return
        }
        if event.clickCount == 1, !folding.isClosingRow(row), isOverLink(point, row: row), let url = model.link(in: node) {
            model.select(node, scroll: false)
            model.onOpenLink?(url, event)
            return
        }
        guard let line = layout(row: row) else { return }
        let entry = line.row.entry
        switch event.clickCount {
        case 1:
            // Picks the value; dragging from here selects text.
            model.select(node, scroll: false)
            press = Press(start: point, anchor: JSONTextPosition(entry: entry, offset: caret(in: line, at: point.x)))
        case 2:
            // All of a key or value.
            guard let character = character(in: line, at: point.x), let word = word(in: line, at: character) else { return }
            let anchor = JSONTextPosition(entry: entry, offset: word.lowerBound)
            model.textSelection = (anchor, JSONTextPosition(entry: entry, offset: word.upperBound))
            press = Press(start: point, anchor: anchor)
        case 3:
            // The whole row.
            let anchor = JSONTextPosition(entry: entry, offset: line.row.content.lowerBound)
            model.textSelection = (anchor, JSONTextPosition(entry: entry, offset: line.row.content.upperBound))
            press = Press(start: point, anchor: anchor)
        default:
            break
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard var press else { return super.mouseDragged(with: event) }
        let point = convert(event.locationInWindow, from: nil)
        if !press.dragging {
            guard hypot(point.x - press.start.x, point.y - press.start.y) >= 3 else { return }
            press.dragging = true
            self.press = press
        }
        dragLocation = event.locationInWindow
        extendSelection(to: point)
        let visible = visibleRect
        if point.y < visible.minY || point.y > visible.maxY { startAutoscroll() } else { stopAutoscroll() }
    }

    override func mouseUp(with event: NSEvent) {
        endPress()
    }

    private func extendSelection(to point: NSPoint) {
        guard let press, press.dragging, let focus = position(at: point) else { return }
        model.textSelection = (press.anchor, focus)
    }

    private func startAutoscroll() {
        guard autoscrollTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            MainActor.assumeIsolated { self.autoscrollStep() }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoscrollTimer = timer
    }

    private func stopAutoscroll() {
        autoscrollTimer?.invalidate()
        autoscrollTimer = nil
    }

    /// Faster the further past the edge the pointer is.
    private func autoscrollStep() {
        guard press?.dragging == true, let dragLocation else { return stopAutoscroll() }
        let visible = visibleRect
        let point = convert(dragLocation, from: nil)
        let past = point.y < visible.minY ? point.y - visible.minY : point.y > visible.maxY ? point.y - visible.maxY : 0
        guard past != 0 else { return stopAutoscroll() }
        let step = max(-metrics.rowHeight * 10, min(metrics.rowHeight * 10, past))
        scroll(NSPoint(x: 0, y: min(max(0, visible.minY + step), max(0, bounds.height - visible.height))))
        extendSelection(to: convert(dragLocation, from: nil))
    }

    private func isOverFold(_ point: NSPoint, row: Int) -> Bool {
        guard let line = layout(row: row), let fold = line.fold else { return false }
        let before = line.text.attributedSubstring(from: NSRange(location: 0, length: fold.location)).size().width
        let width = line.text.attributedSubstring(from: fold).size().width
        return point.x >= line.x + before && point.x <= line.x + before + width
    }

    override func otherMouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let folding, let row = row(at: point), !folding.isClosingRow(row), isOverLink(point, row: row),
              let url = model.link(in: folding.node(atRow: row)) else { return super.otherMouseDown(with: event) }
        model.onOpenLink?(url, event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let folding, let document, let row = row(at: point) else { return nil }
        let node = folding.value(atRow: row)
        window?.makeFirstResponder(self)
        // Inside the selected text, the menu is for it (and the value it's on).
        let inSelection = selectionRows.map { row >= $0.first && row <= $0.last } ?? false
        if !inSelection { model.select(node, scroll: false) }
        let menu = NSMenu()
        func item(_ title: String, _ action: @escaping () -> Void) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(MenuAction.run), keyEquivalent: "")
            let target = MenuAction(action)
            item.target = target
            item.representedObject = target
            return item
        }
        if inSelection {
            menu.addItem(item("Copy") { [weak model] in model?.copySelection() })
            menu.addItem(.separator())
        }
        if let url = model.link(in: node) {
            menu.addItem(item("Open Link in New Tab") { [weak model] in model?.onOpenLinkInNewTab?(url) })
            menu.addItem(.separator())
        }
        let container = document.isContainer(node)
        if document.kind(node) == .string, document.rawPrefix(node, limit: 120).cut || document.isEscaped(node) {
            menu.addItem(item("Show Full Value") { [weak self] in self?.showFullValue(of: node) })
        }
        menu.addItem(item(container && !inSelection ? "Copy" : "Copy Value") { [weak model] in model?.copyValue(node) })
        if container {
            menu.addItem(item("Copy Minified") { [weak model] in model?.copyJSON(node, minified: true) })
        }
        if document.key(node) != nil {
            menu.addItem(item("Copy Key") { [weak model] in model?.copyKey(node) })
        }
        let paths = NSMenuItem(title: "Copy Path", action: nil, keyEquivalent: "")
        let pathMenu = NSMenu()
        let parts = document.path(to: node)
        pathMenu.addItem(item(JSONDocument.javaScriptPath(parts).isEmpty ? "JavaScript" : "JavaScript   " + truncated(JSONDocument.javaScriptPath(parts))) { [weak model] in model?.copyPath(node, jq: false) })
        pathMenu.addItem(item("jq   " + truncated(JSONDocument.jqPath(parts))) { [weak model] in model?.copyPath(node, jq: true) })
        paths.submenu = pathMenu
        menu.addItem(paths)
        if folding.canOpen(node) {
            menu.addItem(.separator())
            if folding.isOpen(node) {
                menu.addItem(item("Collapse") { [weak model] in model?.collapse(node) })
            } else {
                menu.addItem(item("Expand") { [weak model] in model?.expand(node) })
            }
            if !folding.allOpen(inside: node) {
                menu.addItem(item("Expand All Inside") { [weak model] in model?.expand(node, inside: true) })
            }
            menu.addItem(item("Collapse All Inside") { [weak model] in model?.collapse(node, inside: true) })
        }
        return menu
    }

    /// A string too long (or too escaped) for its row, decoded, in a
    /// popover you can scroll and select in.
    func showFullValue(of node: Int) {
        guard let folding, let document, let row = folding.row(of: node) else { return }
        // Enough to read; Copy Value has all of it.
        let text = String(document.string(node).prefix(1 << 20))
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 520, height: 320)
        if let textView = scroll.documentView as? NSTextView {
            textView.string = text
            textView.isEditable = false
            textView.font = .monospacedSystemFont(ofSize: max(11, model.fontSize), weight: .regular)
            textView.textContainerInset = NSSize(width: 8, height: 8)
        }
        let controller = NSViewController()
        controller.view = scroll
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.contentSize = scroll.frame.size
        let rect = NSRect(x: layout(row: row)?.x ?? 0, y: y(ofRow: row), width: 40, height: metrics.rowHeight)
        popover.show(relativeTo: rect, of: self, preferredEdge: .maxY)
    }

    private func truncated(_ path: String) -> String {
        path.count > 48 ? "…" + path.suffix(47) : path
    }

    /// A closure as a menu item's target.
    private final class MenuAction: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func run() { action() }
    }

    override func magnify(with event: NSEvent) {
        magnification += event.magnification
        if abs(magnification) >= 0.15 {
            model.zoom(byStep: magnification > 0)
            magnification = 0
        }
        if event.phase.contains(.ended) || event.phase.contains(.cancelled) { magnification = 0 }
    }

    override func smartMagnify(with event: NSEvent) {}

    // MARK: Keys

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { model.fileName }
    override func accessibilityValue() -> Any? {
        model.selected.map(model.spokenDescription(of:)) ?? "Nothing picked. Use the arrow keys to move through the file."
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard let folding, model.rowCount > 0 else { return super.keyDown(with: event) }
        let option = event.modifierFlags.contains(.option)
        let selectedRow = model.selected.flatMap { folding.row(of: $0) }
        let current = model.selected
        /// Picks the value on a row; from a closing bracket's row, the
        /// nearest value's row that way (`by`), else the other way.
        func pick(row: Int, by: Int = 1) {
            let target = min(max(0, row), model.rowCount - 1)
            for direction in [by, -by] {
                var row = target
                while row >= 0, row < model.rowCount, folding.isClosingRow(row) { row += direction }
                if row >= 0, row < model.rowCount { return model.select(folding.node(atRow: row)) }
            }
        }
        /// The next row down that isn't a closing one, or up.
        func step(_ by: Int) {
            guard let from = selectedRow else { return pick(row: firstVisibleRow) }
            var row = from + by
            while row >= 0, row < model.rowCount, folding.isClosingRow(row) { row += by }
            if row >= 0, row < model.rowCount { pick(row: row) }
        }
        switch event.specialKey {
        case .downArrow: step(1)
        case .upArrow: step(-1)
        case .rightArrow:
            guard let node = current else { return step(1) }
            if folding.canOpen(node), !folding.isOpen(node) || option, !(option && folding.allOpen(inside: node)) {
                model.expand(node, inside: option)
            } else if folding.canOpen(node) {
                model.select(node + 1)
            }
        case .leftArrow:
            guard let node = current else { return step(1) }
            if folding.canOpen(node), folding.isOpen(node) {
                model.collapse(node, inside: option)
            } else if let parent = document?.parent(node) {
                model.select(parent)
            }
        case .home: pick(row: 0)
        case .end: pick(row: model.rowCount - 1, by: -1)
        case .pageDown, .pageUp:
            let rows = max(1, Int(visibleRect.height / metrics.rowHeight) - 1)
            let down = event.specialKey == .pageDown
            let target = NSPoint(x: 0, y: min(max(0, visibleRect.minY + (down ? 1 : -1) * CGFloat(rows) * metrics.rowHeight),
                                              max(0, bounds.height - visibleRect.height)))
            scroll(target)
            if let selectedRow { pick(row: selectedRow + (down ? rows : -rows), by: down ? 1 : -1) }
        case .carriageReturn, .enter:
            if let node = current { model.toggle(node, inside: option) }
        default:
            if event.charactersIgnoringModifiers == " ", let node = current {
                model.toggle(node, inside: option)
            } else if event.keyCode == 53, model.hasTextSelection {
                model.textSelection = nil
            } else if event.keyCode == 53, model.selected != nil {
                model.select(nil)
            } else {
                super.keyDown(with: event)
            }
        }
    }

    /// The selected text, or else the picked value.
    @objc func copy(_ sender: Any?) {
        if model.hasTextSelection {
            model.copySelection()
        } else if let node = model.selected {
            model.copyValue(node)
        }
    }

    override func selectAll(_ sender: Any?) {
        guard let folding, model.rowCount > 0 else { return }
        let last = model.rowCount - 1
        model.textSelection = (JSONTextPosition(entry: folding.node(atRow: 0), offset: folding.rowText(atRow: 0).content.lowerBound),
                               JSONTextPosition(entry: folding.node(atRow: last), offset: folding.rowText(atRow: last).content.upperBound))
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) { return model.hasTextSelection || model.selected != nil }
        if menuItem.action == #selector(selectAll(_:)) { return model.rowCount > 0 }
        return true
    }

    // MARK: Driving

    #if DEBUG
    private var publishedLabels: Set<String> = []
    private let labelOwner = UUID()

    /// Each row in view, for UI scripts: "json:" and its JavaScript path
    /// ("json:" alone for the root), from its disclosure arrow to the right edge.
    private func publishRowLabels() {
        guard ProcessInfo.processInfo.environment["HOP_SCRIPT"] != nil, let folding, let document, let window,
              let content = window.contentView else { return }
        var labels: Set<String> = []
        let visible = visibleRect
        let first = firstVisibleRow
        let last = min(model.rowCount - 1, Int(floor((visible.maxY - JSONMetrics.topPadding) / metrics.rowHeight)))
        if first <= last {
            for row in first...last where !folding.isClosingRow(row) {
                let node = folding.node(atRow: row)
                guard let line = layout(row: row) else { continue }
                let rect = NSRect(x: line.x - metrics.indent - 2, y: y(ofRow: row), width: bounds.width - line.x + metrics.indent, height: metrics.rowHeight)
                    .intersection(visible)
                guard !rect.isEmpty else { continue }
                let inWindow = convert(rect, to: nil)
                let topLeft = CGRect(x: inWindow.minX, y: content.bounds.height - inWindow.maxY, width: inWindow.width, height: inWindow.height)
                let label = "json:" + JSONDocument.javaScriptPath(document.path(to: node))
                DebugLabels.set(label, frame: topLeft, owner: labelOwner)
                labels.insert(label)
            }
        }
        for gone in publishedLabels.subtracting(labels) { DebugLabels.clear(gone, owner: labelOwner) }
        publishedLabels = labels
    }

    /// For UI scripts: "json-mark:NAME", two points wide at a character
    /// boundary on a value's row (its closing bracket's, with `closing`).
    func mark(_ name: String, node: Int, closing: Bool, offset: Int) -> Bool {
        guard let folding, let document, let window, let content = window.contentView else { return false }
        let entry = closing && document.hasChildren(node) ? Int(document.nodes[node].next) - 1 : node
        guard let row = folding.row(of: entry), let line = layout(row: row) else { return false }
        let x = line.x + line.offset(of: offset, in: CTLineCreateWithAttributedString(line.text))
        let inWindow = convert(NSRect(x: x - 1, y: y(ofRow: row), width: 2, height: metrics.rowHeight), to: nil)
        let topLeft = CGRect(x: inWindow.minX, y: content.bounds.height - inWindow.maxY, width: inWindow.width, height: inWindow.height)
        DebugLabels.set("json-mark:" + name, frame: topLeft, owner: labelOwner)
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            for gone in publishedLabels { DebugLabels.clear(gone, owner: labelOwner) }
            publishedLabels = []
        } else {
            DispatchQueue.main.async { [weak self] in self?.publishRowLabels() }
        }
    }

    override func layout() {
        super.layout()
        publishRowLabels()
    }
    #endif
}

extension WKWebView {
    /// The page's main resource as it arrived: for a PDF, with whatever's
    /// been typed into its form. Whole only once it has finished loading.
    /// Outside WebKit's public interface, so asked for before use.
    func mainResourceData() async -> Data? {
        let selector = NSSelectorFromString("_getMainResourceDataWithCompletionHandler:")
        guard responds(to: selector) else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector, @escaping @convention(block) (NSData?, NSError?) -> Void) -> Void
        let get = unsafeBitCast(method(for: selector), to: Getter.self)
        return await withCheckedContinuation { continuation in
            get(self, selector) { data, _ in continuation.resume(returning: data as Data?) }
        }
    }
}

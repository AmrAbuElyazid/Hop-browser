import AppKit
import HopAgent
import WebKit

@Observable
final class DownloadItem: Identifiable {
    enum State { case running, finished, failed, canceled }

    let id = UUID()
    var filename: String
    var destination: URL?
    var fraction = 0.0
    var state = State.running

    @ObservationIgnored var download: WKDownload?
    @ObservationIgnored var watch: NSKeyValueObservation?
    /// Asks whether a page may save this, one it started by itself. Nil for
    /// a download of yours.
    @ObservationIgnored var permission: (@MainActor (_ name: String) async -> Bool)?
    /// The file you chose to replace, which stays until this one is complete.
    @ObservationIgnored var replaced: KnownFile?
    /// The file it's arriving in, once there is one.
    @ObservationIgnored fileprivate var part: KnownFile?
    /// Canceled, but WebKit may still be writing its file.
    fileprivate(set) var isStopping = false
    /// What was asked for and the cookies it was asked with, to try again.
    /// A private window's go with it.
    @ObservationIgnored var request: URLRequest?
    @ObservationIgnored weak var dataStore: WKWebsiteDataStore?
    /// Tried again: what asks for it, until it ends, and where it was going.
    @ObservationIgnored fileprivate var retryPage: RetryPage?
    @ObservationIgnored fileprivate var goal: URL?

    init(filename: String) { self.filename = filename }

    /// Arriving from a site, so it can be stopped; not a file Hop writes itself.
    var isArriving: Bool { state == .running && (download != nil || retryPage != nil) }

    /// Whether the same request gets it again: not what a form sent, nor a
    /// file its page made.
    var canRetry: Bool {
        guard state == .failed || state == .canceled, !isStopping, dataStore != nil, let request else { return false }
        return request.httpMethod == "GET" && ["http", "https"].contains(request.url?.scheme?.lowercased())
    }
}

/// A file as it was, to tell it from another that has taken its name.
nonisolated struct KnownFile: Sendable {
    let url: URL
    private let number: Int?
    private let modified: Date?

    init?(_ url: URL) {
        guard let now = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        self.url = url
        number = now[.systemFileNumber] as? Int
        modified = now[.modificationDate] as? Date
    }

    /// Whether it's still that file there, whatever was written to it since.
    var isThere: Bool { KnownFile(url)?.number == number }
    /// Whether it's there and nothing was written to it since.
    var isUnchanged: Bool { isThere && KnownFile(url)?.modified == modified }
}

/// Files go to ~/Downloads, the folder picked in Settings, or where the save
/// panel says for each. WebKit marks each one as downloaded from the web, so
/// Gatekeeper still checks an app before it first opens.
@Observable
final class DownloadManager {
    var items: [DownloadItem] = []
    /// Settings › General › File download location, as the library has it.
    @ObservationIgnored private(set) var location = DownloadLocation.downloads
    @ObservationIgnored private(set) var chosenFolder: URL?
    /// Asks where to save a file: the save panel, over the window when there
    /// is one, starting in the folder given. Nil when it's cancelled.
    @ObservationIgnored var choose: @MainActor (_ name: String, _ folder: URL, _ window: NSWindow?) async -> URL? = DownloadManager.savePanel
    /// Where the save panel opens next: where it last saved.
    @ObservationIgnored private var askedFolder: URL?
    /// Downloads waiting on an answer: whether the page may save them, or
    /// where, from the save panel. Listed once they have it.
    @ObservationIgnored private var asking: [DownloadItem] = []
    /// The download the window shows a card for (DownloadAnnouncement): the
    /// latest, while it runs and for a few seconds after it ends.
    private(set) var announced: DownloadItem?
    /// The download that ended last, which may be an old one tried again.
    @ObservationIgnored private(set) var lastEnded: DownloadItem?
    private let delegate = DownloadDelegate()
    @ObservationIgnored private var hiding: Task<Void, Never>?
    /// The pointer is on the card, which stays until it leaves.
    @ObservationIgnored private var held = false
    /// How long a finished download's card stays.
    @ObservationIgnored var lingering: Duration = .seconds(6)
    /// Opens a finished file in its app.
    static var openFile: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Every window's downloads, private ones included, for when Hop quits.
    nonisolated(unsafe) private static let all = NSHashTable<DownloadManager>.weakObjects()

    init() {
        delegate.manager = self
        Self.all.add(self)
    }

    /// The downloads that quitting would stop.
    static var arriving: [DownloadItem] { all.allObjects.flatMap(\.items).filter(\.isArriving) }

    /// Hop is quitting: what's being written is finished first, and what
    /// has arrived of a download goes.
    static func finishForQuit() {
        FileWriting.waitUntilDone()
        for item in all.allObjects.flatMap(\.items) where item.isArriving || item.isStopping { DownloadDelegate.removePart(of: item) }
    }

    var isBusy: Bool { items.contains { $0.state == .running } }

    /// A tab downloading, or asking where to, keeps its page.
    func isDownloading(in webView: WKWebView) -> Bool {
        (items + asking).contains { $0.state == .running && $0.download?.webView === webView }
    }

    func follow(_ settings: AppSettings) {
        location = settings.downloadLocation
        chosenFolder = settings.downloadFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Where downloads go without asking: the folder picked in Settings while
    /// it's there to write into (a drive can be unplugged), or Downloads.
    var folder: URL {
        if location == .folder, let chosenFolder, Self.canSave(in: chosenFolder) { return chosenFolder }
        return Store.downloads
    }

    static func canSave(in folder: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue
            && FileManager.default.isWritableFile(atPath: folder.path)
    }

    /// `permission` asks about one the page started by itself, once its name
    /// is known; without a yes it stops there, and is never listed.
    func track(_ download: WKDownload, permission: (@MainActor (_ name: String) async -> Bool)? = nil) {
        // Its address names it until the server does.
        let item = DownloadItem(filename: DownloadDelegate.safeName(download.originalRequest?.url?.lastPathComponent ?? "Download"))
        item.request = download.originalRequest
        item.dataStore = download.webView?.configuration.websiteDataStore
        follow(download, for: item)
        item.permission = permission
        if location == .ask || permission != nil {
            asking.append(item)
        } else {
            items.insert(item, at: 0)
            announce(item)
        }
    }

    private func follow(_ download: WKDownload, for item: DownloadItem) {
        item.download = download
        item.watch = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak item, weak download] progress, _ in
            let fraction = progress.fractionCompleted
            // Not the last of a download it has since tried again.
            Task { @MainActor in
                guard let item, item.download === download else { return }
                item.fraction = fraction
                if item.part == nil { item.part = item.destination.flatMap(KnownFile.init) }
            }
        }
        download.delegate = delegate
    }

    /// Stops a download, from the list. What has arrived of it goes.
    func cancel(_ item: DownloadItem) {
        guard item.isArriving else { return }
        item.state = .canceled
        lastEnded = item
        if let download = item.download {
            // Its file goes, and its name is free, once WebKit has stopped writing.
            item.isStopping = true
            download.cancel { [delegate] _ in
                DownloadDelegate.removePart(of: item)
                item.watch = nil
                item.isStopping = false
                delegate.release(item)
            }
        } else {
            delegate.release(item)
        }
        if announced === item { dismissAnnouncement() }
    }

    /// Asks for a download again, from the start, to go where it was going.
    /// The page it was on may be gone, so the request is made without one,
    /// with the same cookies.
    func retry(_ item: DownloadItem) {
        guard item.canRetry, let request = item.request, let dataStore = item.dataStore else { return }
        item.goal = item.replaced?.url ?? item.destination ?? item.goal
        // Its folder has gone, so the save panel asks again.
        if location == .ask, let goal = item.goal, !Self.canSave(in: goal.deletingLastPathComponent()) { item.goal = nil }
        // Whatever has that name by now isn't this download's.
        item.destination = nil
        item.part = nil
        item.download = nil
        item.state = .running
        item.fraction = 0
        if item.goal == nil, location == .ask {
            items.removeAll { $0 === item }
            asking.append(item)
        } else {
            announce(item)
        }
        let expectsPage = ["html", "htm"].contains((item.filename as NSString).pathExtension.lowercased())
        item.retryPage = RetryPage(request, expectsPage: expectsPage, dataStore: dataStore) { [weak self, weak item] download in
            guard let self, let item, item.state == .running else { return }
            if let download { follow(download, for: item) } else { delegate.fail(item) }
        }
    }

    /// Opens a finished download, from the list or its card.
    func open(_ item: DownloadItem) {
        // A new download can be arriving where this file was.
        guard item.state == .finished, let destination = item.destination, !delegate.isReserved(destination) else { return }
        Self.openFile(destination)
        if announced === item { dismissAnnouncement() }
    }

    /// Where a download goes: the folder, under a name not taken, or where
    /// the save panel says. Nil stops it: the page may not save it, or the
    /// panel is cancelled.
    func destination(for item: DownloadItem, named name: String, over window: NSWindow?) async -> URL? {
        if let permission = item.permission {
            let allowed = await permission(name)
            // It may have failed while the question was up.
            guard allowed, item.state == .running else {
                asking.removeAll { $0 === item }
                return nil
            }
            item.permission = nil
            if location != .ask {
                asking.removeAll { $0 === item }
                items.insert(item, at: 0)
                announce(item)
            }
        }
        // Stopped before it said its name.
        guard item.state == .running else { return nil }
        // Tried again: where it was going, if that folder is still there.
        if let goal = item.goal, Self.canSave(in: goal.deletingLastPathComponent()) {
            return delegate.unused(goal.lastPathComponent, in: goal.deletingLastPathComponent())
        }
        item.replaced = nil
        guard asking.contains(where: { $0 === item }) else { return delegate.unused(name, in: folder) }
        let chosen = await ask(name, over: window)
        asking.removeAll { $0 === item }
        // It may have failed while the panel was open.
        guard item.state == .running else { return nil }
        guard let chosen else {
            // Tried again from the list, so it stays there.
            if item.retryPage != nil {
                item.state = .canceled
                delegate.release(item)
                items.insert(item, at: 0)
            }
            return nil
        }
        items.insert(item, at: 0)
        announce(item)
        return delegate.place(item, at: chosen)
    }

    private func ask(_ name: String, over window: NSWindow?) async -> URL? {
        let chosen = await choose(name, askedFolder ?? folder, Self.host(for: window))
        if let chosen { askedFolder = chosen.deletingLastPathComponent() }
        return chosen
    }

    /// The window a save panel goes on: the page's, or the one in front for a
    /// tab out of sight. Never a sheet, so a second download's panel waits its
    /// turn on the window, nor a floating video's panel.
    private static func host(for window: NSWindow?) -> NSWindow? {
        var host = (window is NSPanel ? nil : window) ?? NSApp.mainWindow ?? NSApp.keyWindow
        while let parent = host?.sheetParent { host = parent }
        return host is NSPanel ? nil : host
    }

    /// The save panel, as a sheet on the window. It asks before replacing a file.
    private static func savePanel(name: String, in folder: URL, over window: NSWindow?) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.directoryURL = folder
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        let response = if let window { await panel.beginSheetModal(for: window) } else { await panel.begin() }
        return response == .OK ? panel.url : nil
    }

    /// A file the page hands over whole (the download button on a PDF's
    /// bar): written into the downloads folder under a name not taken, or
    /// where the save panel says, marked as from the web, and listed like a
    /// download. `asking`: the panel, whatever the setting.
    func save(_ data: Data, named name: String, from origin: URL?, over window: NSWindow? = nil, asking: Bool = false) {
        let name = DownloadDelegate.safeName(name)
        let item = DownloadItem(filename: name)
        guard asking || location == .ask else {
            write(data, to: delegate.unused(name, in: folder), as: item, from: origin)
            return
        }
        Task {
            guard let chosen = await ask(name, over: window) else { return }
            write(data, to: delegate.place(item, at: chosen), as: item, from: origin)
        }
    }

    private func write(_ data: Data, to destination: URL, as item: DownloadItem, from origin: URL?) {
        delegate.reserve(destination, for: item)
        items.insert(item, at: 0)
        announce(item)
        let isScratch = Store.isScratch
        FileWriting.start { [replaced = item.replaced] in
            try FileWriting.create(destination, with: data)
            if !isScratch { Self.markFromWeb(destination, origin: origin) }
            return DownloadDelegate.settle(destination, replacing: replaced, isScratch: isScratch)
        } then: { [self] file in
            delegate.release(item)
            if case .success(let file) = file { finish(item, at: file) } else { item.state = .failed }
            ended(item)
        }
    }

    fileprivate func finish(_ item: DownloadItem, at file: URL?) {
        item.destination = file
        if let file { item.filename = file.lastPathComponent }
        item.state = .finished
        item.fraction = 1
    }

    /// As WebKit marks what it downloads, so Gatekeeper and macOS's record
    /// of downloads know where it came from. Not in test runs, which would
    /// add to that record.
    nonisolated private static func markFromWeb(_ file: URL, origin: URL?) {
        var quarantine: [String: Any] = [kLSQuarantineAgentNameKey as String: "Hop",
                                         kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        if let origin { quarantine[kLSQuarantineDataURLKey as String] = origin }
        var values = URLResourceValues()
        values.quarantineProperties = quarantine
        var marked = file
        try? marked.setResourceValues(values)
    }

    /// A new download takes the card, whatever it was showing.
    func announce(_ item: DownloadItem) {
        hiding?.cancel()
        announced = item
    }

    /// It's done, or failed: the card says so, then goes. A finished file
    /// also bounces the Downloads stack in the Dock, as Safari's do.
    func ended(_ item: DownloadItem) {
        lastEnded = item
        // Failed before asking where (the site couldn't be reached): listed,
        // not lost. One a page started by itself was never yours to miss.
        if asking.contains(where: { $0 === item }) {
            asking.removeAll { $0 === item }
            guard item.permission == nil else { return }
            items.insert(item, at: 0)
            announce(item)
        }
        if item.state == .finished, let path = item.destination?.path, !Store.isScratch {
            DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: path)
        }
        if announced === item, !held { hideAnnouncement() }
    }

    func hold(_ holding: Bool) {
        held = holding
        if holding { hiding?.cancel() } else if let announced, announced.state != .running { hideAnnouncement() }
    }

    func dismissAnnouncement() {
        hiding?.cancel()
        announced = nil
    }

    private func hideAnnouncement() {
        hiding?.cancel()
        let lingering = lingering
        hiding = Task { [weak self] in
            try? await Task.sleep(for: lingering)
            guard !Task.isCancelled else { return }
            self?.announced = nil
        }
    }

    func item(for download: WKDownload) -> DownloadItem? {
        items.first { $0.download === download } ?? asking.first { $0.download === download }
    }

    func clearFinished() {
        items.removeAll { $0.state != .running }
    }
}

/// Asks for a file as a page would, though nothing shows in it: WebKit sends
/// the site's cookies only with a page that turns out to be a file.
private final class RetryPage: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    /// Called once, with nothing if the file can't be had.
    private var answer: ((WKDownload?) -> Void)?
    private var isFile = false
    private let expectsPage: Bool
    private let address: URL?

    init(_ request: URLRequest, expectsPage: Bool, dataStore: WKWebsiteDataStore, answer: @escaping (WKDownload?) -> Void) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.applicationNameForUserAgent = SafariVersion.userAgentName
        webView = WKWebView(frame: .zero, configuration: configuration)
        self.answer = answer
        self.expectsPage = expectsPage
        address = request.url
        super.init()
        webView.navigationDelegate = self
        webView.load(request)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // Left to itself, WebKit opens another app for a link that's one's.
        if ["http", "https"].contains(action.request.url?.scheme?.lowercased()) { return .allow }
        finish(nil)
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        // An error, or a sign-in page, isn't the file and mustn't get its name.
        let status = (response.response as? HTTPURLResponse)?.statusCode ?? 200
        // A page is the file if its site says to save it, or it's the page asked for.
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        let isWanted = disposition?.lowercased().hasPrefix("attachment") == true || (expectsPage && response.response.url == address)
        isFile = status < 400 && (isWanted || response.response.mimeType != "text/html")
        if !isFile { finish(nil) }
        return isFile ? .download : .cancel
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { finish(download) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        // Turning into a download ends the page's load too.
        if !isFile { finish(nil) }
    }

    private func finish(_ download: WKDownload?) {
        let answer = answer
        self.answer = nil
        // Not from inside WebKit's call, as failing lets go of the page.
        if let download { answer?(download) } else { DispatchQueue.main.async { answer?(nil) } }
    }
}

final class DownloadDelegate: NSObject, WKDownloadDelegate {
    weak var manager: DownloadManager?
    /// Names handed out to downloads still running. WebKit creates the file
    /// a little later, so two downloads of "report.pdf" started together would
    /// otherwise both be given the same name.
    private var reserved: Set<String> = [] {
        // A private window can close before its downloads end.
        didSet { keeping = reserved.isEmpty ? nil : manager }
    }
    /// The manager, while a download of its has a file to finish or remove.
    private var keeping: DownloadManager?

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        let name = Self.safeName(suggestedFilename)
        let item = manager?.item(for: download)
        let destination: URL
        if let manager, let item {
            guard let decided = await manager.destination(for: item, named: name, over: download.webView?.window) else { return nil }
            destination = decided
        } else {
            destination = unused(name, in: Store.downloads)
        }
        if let item { reserve(destination, for: item) }
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let manager, let item = manager.item(for: download), item.state == .running else { return }
        item.watch = nil
        release(item)
        manager.finish(item, at: item.destination.map { Self.settle($0, replacing: item.replaced, isScratch: Store.isScratch) })
        manager.ended(item)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = manager?.item(for: download) else { return }
        fail(item)
    }

    fileprivate func fail(_ item: DownloadItem) {
        guard let manager, item.state == .running else { return }
        Self.removePart(of: item)
        item.state = .failed
        item.watch = nil
        release(item)
        manager.ended(item)
    }

    /// Keeps the names a download has from others until it ends.
    func reserve(_ destination: URL, for item: DownloadItem) {
        item.destination = destination
        item.filename = (item.replaced?.url ?? destination).lastPathComponent
        reserved.formUnion([destination, item.replaced?.url].compactMap(\.?.path))
    }

    func release(_ item: DownloadItem) {
        item.retryPage = nil
        guard let destination = item.destination else { return }
        reserved.subtract([destination, item.replaced?.url].compactMap(\.?.path))
    }

    func isReserved(_ file: URL) -> Bool { reserved.contains(file.path) }

    /// What has arrived of a download that stopped goes: under the file's
    /// real name, it looks finished.
    static func removePart(of item: DownloadItem) {
        // Moved away, with another file in its place.
        if let part = item.part, !part.isThere { return }
        removePart(item.destination, received: item.download?.progress.completedUnitCount ?? 0)
    }

    static func removePart(_ file: URL?, received: Int64) {
        // Nothing arrived, but there's something in the file: another app's,
        // which got to the name first and stopped this one.
        guard let file, received > 0 || (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// The page names the file; only its last part is used, so it can't
    /// point outside the folder it's saved in, and without the dots it
    /// starts with, so it can't be a hidden file (".zshenv", which zsh runs
    /// from the home folder). It shows the extension it has. One too long to
    /// save is shortened, keeping its extension.
    static func safeName(_ name: String) -> String {
        let last = tidied((name as NSString).lastPathComponent)
        // Of a name that's only slashes, the last part is a slash.
        guard !last.isEmpty, last != "/" else { return "download" }
        guard last.utf8.count > longestName else { return last }
        let (base, ext) = parts(of: last)
        return fitted(base, ext)
    }

    /// The same, ending in the extension of what's in the file: added when it
    /// isn't there, with the rest shortened to make room.
    static func safeName(_ name: String, endingIn ext: String) -> String {
        let safe = safeName(name)
        return safe.lowercased().hasSuffix("." + ext) ? safe : fitted(safe, ext)
    }

    /// A name without what it can't hold, start or end with, however long.
    /// It may still have a slash, which is for the caller to take out.
    static func tidied(_ name: String) -> String {
        // All that can't lead goes together, so no dot is left leading once
        // the rest is gone; by scalar, as a dot with an accent is a dot on disk.
        String(plain(name)
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{2800}")))
            .unicodeScalars.drop(while: cannotLead))
    }

    /// The name without what could make it read as another kind of file: a
    /// right-to-left override shows "fdp.command" as "dnammoc.pdf", a line
    /// break leaves ".command" on a line that isn't shown, and a run of
    /// spaces pushes it out of sight. Line breaks and other control characters
    /// become spaces, and a run of spaces one. Characters that don't show go,
    /// unless they shape the one before, as some are wide in some fonts. So do
    /// codes with no character yet: they can be blank, and APFS won't save a
    /// name with one. Arabic and Hebrew letters read right to left on their own.
    private static func plain(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            let category = scalar.properties.generalCategory
            if scalar.properties.isBidiControl || category == .unassigned { continue }
            let next: Unicode.Scalar = switch scalar {
            // The same two letters under codes macOS can't draw, which also
            // leave symbols after them blank.
            case "\u{FA2E}": "\u{90DE}"
            case "\u{FA2F}": "\u{96B7}"
            default: [.control, .lineSeparator, .paragraphSeparator].contains(category) ? " " : scalar
            }
            if isUnseen(next) {
                guard let last = scalars.last, shapes(next, last) else { continue }
            } else if isSpace(next), let last = scalars.last, isSpace(last) {
                continue
            }
            scalars.append(next)
        }
        return String(scalars)
    }

    /// What a name can't start with: a dot, or anything that doesn't show and
    /// could stand before one. Foundation drops a byte order mark from the
    /// front of a name, and HFS+ disks pass over most of the others.
    private static func cannotLead(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "." || isSpace(scalar) || isUnseen(scalar)
    }

    /// A space of any kind, or a blank Braille cell, which looks like one.
    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || scalar == "\u{2800}"
    }

    /// What doesn't show by itself: characters Unicode says to leave out, and
    /// the others macOS draws nothing for. Those are kana voicing marks with
    /// no kana before them, Apple's own transcoding hints, annotation marks
    /// and the object placeholder.
    private static func isUnseen(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\u{3099}", "\u{309A}", "\u{F850}"..."\u{F87F}", "\u{FFF9}"..."\u{FFFC}": true
        default: scalar.properties.isDefaultIgnorableCodePoint
        }
    }

    /// Whether a character that doesn't show by itself changes how the ones
    /// around it do: joiners (in emoji and Persian), variation selectors, the
    /// tags that make up a flag, voicing marks on kana, Mongolian's own
    /// selectors and vowel separator, and the joiner that keeps Hebrew points
    /// in order.
    private static func shapes(_ scalar: Unicode.Scalar, _ last: Unicode.Scalar) -> Bool {
        switch scalar {
        case "\u{3099}", "\u{309A}":
            switch last {
            case "\u{3041}"..."\u{3096}", "\u{309D}", "\u{30A1}"..."\u{30FA}", "\u{30FD}", "\u{31F0}"..."\u{31FF}": true
            default: false
            }
        case "\u{180B}"..."\u{180D}", "\u{180F}": ("\u{1820}"..."\u{1878}").contains(last)
        case "\u{180E}":
            switch last {
            case "\u{180B}"..."\u{180D}", "\u{180F}", "\u{1820}"..."\u{1878}": true
            default: false
            }
        case "\u{34F}": ("\u{591}"..."\u{5C7}").contains(last)
        case "\u{200C}", "\u{200D}", "\u{E0020}"..."\u{E007F}": !isSpace(last)
        default: scalar.properties.isVariationSelector && !isSpace(last)
        }
    }

    /// WebKit won't overwrite a file, so a taken name gains a number, and
    /// loses what it must of the rest to make room.
    func unused(_ name: String, in folder: URL) -> URL {
        let (base, ext) = Self.parts(of: name)
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) || reserved.contains(candidate.path) {
            candidate = folder.appendingPathComponent(Self.fitted(base, ext, number: n))
            n += 1
        }
        return candidate
    }

    /// The longest name a file can have. macOS's own disks count UTF-16
    /// units and some file shares count UTF-8 bytes; bytes are never fewer,
    /// so names are kept to 255 of them.
    static let longestName = 255

    /// A name's extension, when it's short enough to be one, and the rest.
    private static func parts(of name: String) -> (base: String, ext: String) {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, ext.utf8.count <= 16 else { return (name, "") }
        return ((name as NSString).deletingPathExtension, ext)
    }

    /// The name with its number and extension, keeping as much of its start
    /// as fits beside them, in whole characters.
    private static func fitted(_ base: String, _ ext: String, number: Int? = nil) -> String {
        let tail = (number.map { " \($0)" } ?? "") + (ext.isEmpty ? "" : ".\(ext)")
        let start = shortened(base, to: longestName - tail.utf8.count)
        return (start.isEmpty ? "download" : start) + tail
    }

    /// As much of a name's start as fits in so many bytes, in whole
    /// characters. Where it's cut, no space or dot is left at the end.
    /// Nothing, when even its first character doesn't fit.
    static func shortened(_ name: String, to room: Int) -> String {
        guard name.utf8.count > room else { return name }
        var used = 0
        let end = name.firstIndex { character in
            used += character.utf8.count
            return used > room
        } ?? name.endIndex
        var start = name[..<end]
        while let last = start.last, last.isWhitespace || last == "\u{2800}" || last == "." { start.removeLast() }
        return String(start)
    }

    /// Where the save panel said. A file there that you agreed to replace
    /// stays until this one is complete, which arrives beside it under a name
    /// with a number (see `settle`). Another download's file keeps its name,
    /// and this one its number. The name is the panel's as it is: tidied, it
    /// could be another file's.
    func place(_ item: DownloadItem, at chosen: URL) -> URL {
        let destination = unused(chosen.lastPathComponent, in: chosen.deletingLastPathComponent())
        if destination.path != chosen.path, !reserved.contains(chosen.path) { item.replaced = KnownFile(chosen) }
        return destination
    }

    /// A complete file takes the place of the one it replaces, which goes to
    /// the Trash (test runs delete theirs). One that can't be moved keeps its
    /// name, and the new file its number; so does one changed since you
    /// agreed. Where the file ended up.
    nonisolated static func settle(_ file: URL, replacing known: KnownFile?, isScratch: Bool) -> URL {
        let files = FileManager.default
        guard let known, known.url.path != file.path, files.fileExists(atPath: file.path),
              known.isUnchanged || !files.fileExists(atPath: known.url.path) else { return file }
        let replaced = known.url
        if isScratch {
            try? files.removeItem(at: replaced)
        } else {
            try? files.trashItem(at: replaced, resultingItemURL: nil)
        }
        // Fails while the old one is still there.
        guard (try? files.moveItem(at: file, to: replaced)) != nil else { return file }
        return replaced
    }
}

/// Files Hop writes out itself, off the main thread, as a large one takes
/// seconds. One at a time, so of two saves to one place the later stays.
/// Quitting waits for them.
nonisolated enum FileWriting {
    private static let queue = DispatchQueue(label: "sh.amr.hop.files", qos: .userInitiated)

    static func start<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value,
                                       then: @escaping @MainActor @Sendable (Result<Value, any Error>) -> Void) {
        queue.async {
            let result = Result { try work() }
            Task { @MainActor in then(result) }
        }
    }

    /// Blocks the main thread, as nothing on it may run again once Hop quits.
    static func waitUntilDone() { queue.sync {} }

    /// A new file with all of the data, or none: a disk that fills up would
    /// leave it cut off.
    static func create(_ file: URL, with data: Data) throws {
        do {
            try data.write(to: file, options: .withoutOverwriting)
        } catch {
            if (error as? CocoaError)?.code != .fileWriteFileExists { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }
}

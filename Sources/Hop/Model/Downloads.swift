import AppKit
import WebKit

@Observable
final class DownloadItem: Identifiable {
    enum State { case running, finished, failed }

    let id = UUID()
    var filename: String
    var destination: URL?
    var fraction = 0.0
    var state = State.running

    @ObservationIgnored var download: WKDownload?
    @ObservationIgnored var watch: NSKeyValueObservation?

    init(filename: String) { self.filename = filename }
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
    /// Downloads waiting on the save panel: listed once you pick where they go.
    @ObservationIgnored private var asking: [DownloadItem] = []
    /// The download the window shows a card for (DownloadAnnouncement): the
    /// latest, while it runs and for a few seconds after it ends.
    private(set) var announced: DownloadItem?
    private let delegate = DownloadDelegate()
    @ObservationIgnored private var hiding: Task<Void, Never>?
    /// The pointer is on the card, which stays until it leaves.
    @ObservationIgnored private var held = false
    /// How long a finished download's card stays.
    @ObservationIgnored var lingering: Duration = .seconds(6)

    init() { delegate.manager = self }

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

    func track(_ download: WKDownload) {
        let item = DownloadItem(filename: download.originalRequest?.url?.lastPathComponent ?? "Download")
        item.download = download
        item.watch = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak item] progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor in item?.fraction = fraction }
        }
        download.delegate = delegate
        if location == .ask {
            asking.append(item)
        } else {
            items.insert(item, at: 0)
            announce(item)
        }
    }

    /// Where a download goes: the folder, under a name not taken, or where
    /// the save panel says. Nil, when the panel is cancelled, stops it.
    func destination(for item: DownloadItem, named name: String, over window: NSWindow?) async -> URL? {
        guard asking.contains(where: { $0 === item }) else { return delegate.unused(name, in: folder) }
        let chosen = await ask(name, over: window)
        asking.removeAll { $0 === item }
        // It may have failed while the panel was open.
        guard let chosen, item.state == .running else { return nil }
        items.insert(item, at: 0)
        announce(item)
        return delegate.free(chosen)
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
    /// download.
    func save(_ data: Data, named name: String, from origin: URL?, over window: NSWindow? = nil) {
        let name = DownloadDelegate.safeName(name)
        guard location == .ask else {
            write(data, to: delegate.unused(name, in: folder), from: origin)
            return
        }
        Task {
            guard let chosen = await ask(name, over: window) else { return }
            write(data, to: delegate.free(chosen), from: origin)
        }
    }

    private func write(_ data: Data, to destination: URL, from origin: URL?) {
        let item = DownloadItem(filename: destination.lastPathComponent)
        item.destination = destination
        items.insert(item, at: 0)
        announce(item)
        do {
            try data.write(to: destination, options: .withoutOverwriting)
            if !Store.isScratch { Self.markFromWeb(destination, origin: origin) }
            item.state = .finished
            item.fraction = 1
        } catch {
            item.state = .failed
        }
        ended(item)
    }

    /// As WebKit marks what it downloads, so Gatekeeper and macOS's record
    /// of downloads know where it came from. Not in test runs, which would
    /// add to that record.
    private static func markFromWeb(_ file: URL, origin: URL?) {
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
        // Failed before asking where (the site couldn't be reached): listed, not lost.
        if asking.contains(where: { $0 === item }) {
            asking.removeAll { $0 === item }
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

final class DownloadDelegate: NSObject, WKDownloadDelegate {
    weak var manager: DownloadManager?
    /// Names handed out to downloads still running. WebKit creates the file
    /// a little later, so two downloads of "report.pdf" started together would
    /// otherwise both be given the same name.
    private var reserved: Set<String> = []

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
        reserved.insert(destination.path)
        item?.filename = destination.lastPathComponent
        item?.destination = destination
        return destination
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = manager?.item(for: download) else { return }
        item.state = .finished
        item.fraction = 1
        item.watch = nil
        if let path = item.destination?.path { reserved.remove(path) }
        manager?.ended(item)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = manager?.item(for: download) else { return }
        item.state = .failed
        item.watch = nil
        if let path = item.destination?.path { reserved.remove(path) }
        manager?.ended(item)
    }

    /// The page names the file; only its last part is used, so it can't
    /// point outside the folder it's saved in, and without the dots it
    /// starts with, so it can't be a hidden file (".zshenv", which zsh runs
    /// from the home folder). One too long to save is shortened, keeping its
    /// extension.
    static func safeName(_ name: String) -> String {
        // All that can't lead goes together, so no dot is left leading once
        // the rest is gone; by scalar, as a dot with an accent is a dot on disk.
        let last = String((name as NSString).lastPathComponent
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .unicodeScalars.drop(while: cannotLead))
        // Of a name that's only slashes, the last part is a slash.
        guard !last.isEmpty, last != "/" else { return "download" }
        guard last.utf8.count > longestName else { return last }
        let (base, ext) = parts(of: last)
        return fitted(base, ext)
    }

    /// What a name can't start with: a dot, or anything that doesn't show and
    /// could stand before one. Foundation drops a byte order mark from the
    /// front of a name, and HFS+ disks pass over most of the others.
    private static func cannotLead(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        return scalar == "." || properties.isWhitespace || properties.isDefaultIgnorableCodePoint
            || properties.generalCategory == .control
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
        let room = longestName - tail.utf8.count
        guard base.utf8.count > room else { return base + tail }
        var used = 0
        let end = base.firstIndex { character in
            used += character.utf8.count
            return used > room
        } ?? base.endIndex
        var start = base[..<end]
        while start.last?.isWhitespace == true { start.removeLast() }
        return (start.isEmpty ? "download" : String(start)) + tail
    }

    /// Where the save panel said, once you agreed to replace what's there.
    /// WebKit won't write over a file, so it goes to the Trash first (test
    /// runs delete theirs). A file that can't be moved, or another
    /// download's, keeps its name and this one takes a number. The name is
    /// the panel's as it is: tidied, it could be another file's.
    func free(_ chosen: URL) -> URL {
        let folder = chosen.deletingLastPathComponent()
        let name = chosen.lastPathComponent
        guard !reserved.contains(chosen.path) else { return unused(name, in: folder) }
        if FileManager.default.fileExists(atPath: chosen.path) {
            if Store.isScratch {
                try? FileManager.default.removeItem(at: chosen)
            } else {
                try? FileManager.default.trashItem(at: chosen, resultingItemURL: nil)
            }
        }
        return unused(name, in: folder)
    }
}

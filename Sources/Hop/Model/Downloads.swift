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

/// Files go to ~/Downloads. WebKit marks each one as downloaded from the web,
/// so Gatekeeper still checks an app before it first opens.
@Observable
final class DownloadManager {
    var items: [DownloadItem] = []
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

    func isDownloading(in webView: WKWebView) -> Bool {
        items.contains { $0.state == .running && $0.download?.webView === webView }
    }

    func track(_ download: WKDownload) {
        let item = DownloadItem(filename: download.originalRequest?.url?.lastPathComponent ?? "Download")
        item.download = download
        item.watch = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak item] progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor in item?.fraction = fraction }
        }
        download.delegate = delegate
        items.insert(item, at: 0)
        announce(item)
    }

    /// A file the page hands over whole (the download button on a PDF's
    /// bar): written into Downloads under a name not taken, marked as from
    /// the web, and listed like a download.
    func save(_ data: Data, named name: String, from origin: URL?) {
        let item = DownloadItem(filename: DownloadDelegate.safeName(name))
        items.insert(item, at: 0)
        announce(item)
        let destination = delegate.unused(item.filename, in: Store.downloads)
        item.filename = destination.lastPathComponent
        item.destination = destination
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
        items.first { $0.download === download }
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
        let folder = Store.downloads
        let destination = unused(Self.safeName(suggestedFilename), in: folder)
        reserved.insert(destination.path)
        if let item = manager?.item(for: download) {
            item.filename = destination.lastPathComponent
            item.destination = destination
        }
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
    /// point outside the Downloads folder.
    static func safeName(_ name: String) -> String {
        let last = (name as NSString).lastPathComponent
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ["", ".", ".."].contains(last) ? "download" : last
    }

    /// WebKit won't overwrite a file, so a taken name gains a number.
    func unused(_ name: String, in folder: URL) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) || reserved.contains(candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}

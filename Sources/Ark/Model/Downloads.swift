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
    private let delegate = DownloadDelegate()

    init() { delegate.manager = self }

    var isBusy: Bool { items.contains { $0.state == .running } }

    func track(_ download: WKDownload) {
        let item = DownloadItem(filename: download.originalRequest?.url?.lastPathComponent ?? "Download")
        item.download = download
        item.watch = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak item] progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor in item?.fraction = fraction }
        }
        download.delegate = delegate
        items.insert(item, at: 0)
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
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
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
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = manager?.item(for: download) else { return }
        item.state = .failed
        item.watch = nil
        if let path = item.destination?.path { reserved.remove(path) }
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
    private func unused(_ name: String, in folder: URL) -> URL {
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

import AppKit
import Observation
import Synchronization
import WebKit
import HopAgent
import HopJSON

/// Hop's JSON viewer on a tab: attached once a JSON page has arrived, or,
/// for a file too large for WebKit to show as text, fed from disk while the
/// page stands in for it.
extension Browser {
    /// A JSON page (or plain text that turns out to be JSON) has all
    /// arrived: its bytes from WebKit, as they came, indexed off the main
    /// thread, then the viewer over the page.
    func attachJSONViewerIfNeeded(to tab: BrowserTab, in webView: WKWebView) {
        guard settings.jsonViewer, let pageView = webView as? PageView, let candidate = tab.jsonCandidate,
              tab.jsonViewer == nil else { return }
        let generation = tab.jsonLoadGeneration
        let url = webView.url ?? tab.url
        // Back on a large file's page: its viewer as it was, or the file again.
        if let address = url.map(TabController.withoutFragment), tab.standInJSON.contains(address) {
            if let kept = tab.keptJSON, kept.sourceURL.map(TabController.withoutFragment) == address {
                mount(kept, on: pageView, for: tab)
            } else {
                reopenLargeJSON(address, in: tab, webView: webView)
            }
            return
        }
        Task { [weak self, weak tab, weak pageView] in
            guard let data = await webView.mainResourceData(), data.count <= JSONViewerModel.maxFileBytes else { return }
            if case .maybe = candidate, !JSONViewerModel.looksLikeJSON(data) { return }
            let prepared = await Task.detached(priority: .userInitiated) {
                JSONViewerModel.prepare(data: data)
            }.value
            guard let self, let tab, let pageView, self.settings.jsonViewer, tab.webView === pageView,
                  tab.jsonLoadGeneration == generation, tab.jsonViewer == nil else { return }
            // Plain text that isn't JSON stays as it is.
            if case .maybe = candidate, prepared.folding == nil { return }
            let model = JSONViewerModel(prepared: prepared, data: data, fileName: candidate.fileName, sourceURL: url)
            self.mount(model, on: pageView, for: tab)
        }
    }

    private func mount(_ model: JSONViewerModel, on pageView: PageView, for tab: BrowserTab) {
        // To whichever window the page is in now (a tab can be dragged to another).
        model.onOpenLink = { [weak self, weak tab, weak pageView] url, event in
            guard let tab, let pageView, let browser = Browser.owning(pageView) ?? self else { return }
            browser.openPDFLink(url, from: tab, in: pageView, event: event)
        }
        model.onOpenLinkInNewTab = { [weak self, weak tab, weak pageView] url in
            guard let tab, let browser = pageView.flatMap(Browser.owning) ?? self else { return }
            browser.openInNewTab(url, from: tab, background: false, picked: true)
        }
        model.onZoom = { [weak tab] scale in tab?.showZoom(scale) }
        let container = JSONViewerContainer(model: model, host: pageView)
        pageView.jsonViewer = container
        tab.jsonViewer = model
        if tab === pageTab, let window = pageView.window, !(window.firstResponder is NSTextView) {
            window.makeFirstResponder(pageView.keyTarget)
        }
    }

    func downloadJSON(_ tab: BrowserTab) {
        guard let json = tab.jsonViewer else { return }
        downloads.save(json.originalData, named: json.fileName, from: isPrivate ? nil : tab.url, over: tab.webView?.window)
    }

    func retuneJSONViewers() {
        for tab in allPages {
            guard let webView = tab.webView else { continue }
            if settings.jsonViewer {
                if tab.jsonViewer == nil, tab.jsonCandidate != nil, !webView.isLoading { attachJSONViewerIfNeeded(to: tab, in: webView) }
            } else if tab.jsonViewer?.canShowRaw != false {
                // A large file has no text of WebKit's to fall back on: it keeps its viewer.
                tab.jsonLoadGeneration += 1
                (webView as? PageView)?.jsonViewer = nil
                tab.jsonViewer = nil
            }
        }
    }

    // MARK: Large files

    /// A local JSON file too large for WebKit: read where it is, mapped
    /// into memory, so pages come in only as they're read.
    func openLargeJSON(file url: URL, response: URLResponse, in tab: BrowserTab, webView: WKWebView) {
        let load = startLargeJSON(url: url, response: response, in: tab, webView: webView)
        load.received = max(load.total, 0)
        let data = try? Data(contentsOf: url, options: .alwaysMapped)
        index(data, for: load, in: tab)
    }

    /// A JSON response too large for WebKit, turned into a download: it
    /// goes to a file of Hop's as it arrives, then is mapped into memory and
    /// the file let go at once (the mapping keeps it until the viewer
    /// closes), so nothing stays on disk.
    func receiveLargeJSON(_ download: WKDownload, response: URLResponse, in tab: BrowserTab, webView: WKWebView) {
        let load = startLargeJSON(url: response.url ?? webView.url ?? URL(fileURLWithPath: "/"), response: response, in: tab, webView: webView)
        watch(download, for: load, in: tab, webView: webView)
    }

    private func watch(_ download: WKDownload, for load: JSONLoad, in tab: BrowserTab, webView: WKWebView) {
        load.download = download
        download.delegate = load
        load.progressWatch = download.progress.observe(\.completedUnitCount) { [weak load] progress, _ in
            let done = progress.completedUnitCount
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let load, load.phase == .arriving else { return }
                    load.received = done
                    // Its size not said, or not as it turns out: stopped before it fills the disk.
                    if done > JSONViewerModel.maxLargeBytes { load.refuse() }
                }
            }
        }
        load.onFinish = { [weak self, weak load, weak tab] file in
            guard let self, let load, let tab, tab.jsonLoad === load else { return }
            let data = try? Data(contentsOf: file, options: .alwaysMapped)
            try? FileManager.default.removeItem(at: file)
            self.index(data, for: load, in: tab)
        }
    }

    /// A large file's page come back to without its viewer: the file read
    /// again into the page standing in for it, from disk, or downloaded as
    /// the page would (its cookies, from WebKit's cache when it has it).
    private func reopenLargeJSON(_ url: URL, in tab: BrowserTab, webView: WKWebView) {
        if url.isFileURL {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
            let response = URLResponse(url: url, mimeType: "application/json", expectedContentLength: Int(size), textEncodingName: nil)
            let load = startLargeJSON(url: url, response: response, in: tab, webView: webView, standIn: false)
            load.received = max(load.total, 0)
            index(try? Data(contentsOf: url, options: .alwaysMapped), for: load, in: tab)
            return
        }
        let response = URLResponse(url: url, mimeType: "application/json", expectedContentLength: -1, textEncodingName: nil)
        let load = startLargeJSON(url: url, response: response, in: tab, webView: webView, standIn: false)
        webView.startDownload(using: URLRequest(url: url)) { [weak self, weak tab, weak webView] download in
            guard let self, let tab, let webView, tab.jsonLoad === load else {
                download.cancel { _ in }
                return
            }
            self.watch(download, for: load, in: tab, webView: webView)
        }
    }

    private func startLargeJSON(url: URL, response: URLResponse, in tab: BrowserTab, webView: WKWebView, standIn: Bool = true) -> JSONLoad {
        cancelLargeJSON(in: tab)
        let name = JSONViewerModel.fileName(response.suggestedFilename, url: url)
        let load = JSONLoad(url: TabController.withoutFragment(url), fileName: name, total: response.expectedContentLength)
        tab.jsonLoad = load
        tab.standInJSON.insert(load.url)
        // Coming back to its page, the stand-in is already there.
        guard standIn else { return load }
        // The page stands for the file: its address, history and title,
        // with nothing in it for WebKit to show.
        let standIn = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                      headerFields: ["Content-Type": "application/json", "Content-Length": "0",
                                                     JSONViewerModel.standInHeader: "1"])
            ?? URLResponse(url: url, mimeType: "application/json", expectedContentLength: 0, textEncodingName: "utf-8")
        webView.loadSimulatedRequest(URLRequest(url: url), response: standIn, responseData: Data())
        return load
    }

    /// Indexes a large file off the main thread, saying how far it's got.
    private func index(_ data: Data?, for load: JSONLoad, in tab: BrowserTab) {
        guard let data else {
            load.phase = .failed("The file couldn’t be read.")
            return
        }
        guard Int64(data.count) <= JSONViewerModel.maxLargeBytes else {
            load.refuse()
            return
        }
        load.phase = .indexing(0)
        let stop = load.stop
        Task { [weak self, weak load, weak tab] in
            let prepared = await Task.detached(priority: .userInitiated) {
                JSONViewerModel.prepare(data: data) { fraction in
                    DispatchQueue.main.async { MainActor.assumeIsolated { if case .indexing = load?.phase { load?.phase = .indexing(fraction) } } }
                    return !stop.isSet
                }
            }.value
            guard let self, let load, let tab, tab.jsonLoad === load, !load.stop.isSet else { return }
            let model = JSONViewerModel(prepared: prepared, data: data, fileName: load.fileName, sourceURL: load.url, canShowRaw: false)
            load.ready = model
            self.mountLargeJSONIfReady(in: tab)
        }
    }

    /// Mounts a large file's viewer once both it and the page standing in
    /// for it are ready, whichever comes second.
    func mountLargeJSONIfReady(in tab: BrowserTab) {
        guard let load = tab.jsonLoad, let model = load.ready, let pageView = tab.webView as? PageView,
              !pageView.isLoading, pageView.url.map(TabController.withoutFragment) == load.url else { return }
        tab.jsonLoad = nil
        tab.keptJSON = model
        mount(model, on: pageView, for: tab)
    }

    /// Stops a large file still arriving or being indexed.
    func cancelLargeJSON(in tab: BrowserTab) {
        tab.jsonLoad?.cancel()
        tab.jsonLoad = nil
    }
}

/// A large JSON file on its way to the viewer: arriving, then being indexed.
@Observable
final class JSONLoad: NSObject, WKDownloadDelegate {
    enum Phase: Equatable {
        case arriving
        case indexing(Double)
        case failed(String)
    }

    let url: URL
    let fileName: String
    /// Its size, if the server said (-1 if not).
    let total: Int64
    var received: Int64 = 0
    var phase = Phase.arriving

    @ObservationIgnored let stop = StopFlag()
    @ObservationIgnored var download: WKDownload?
    @ObservationIgnored var progressWatch: NSKeyValueObservation?
    @ObservationIgnored var file: URL?
    @ObservationIgnored var onFinish: ((URL) -> Void)?
    /// The viewer, once indexed, until the page standing in for it is ready.
    @ObservationIgnored var ready: JSONViewerModel?

    init(url: URL, fileName: String, total: Int64) {
        self.url = url
        self.fileName = fileName
        self.total = total
    }

    /// Stops it arriving or being indexed, and lets go of its file.
    func cancel() {
        stop.set()
        download?.cancel { _ in }
        progressWatch = nil
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    /// Larger than the viewer takes on: stopped, and the card says why.
    func refuse() {
        cancel()
        phase = .failed(JSONViewerModel.tooLargeMessage)
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let file = JSONFiles.newFile()
        self.file = file
        return file
    }

    func downloadDidFinish(_ download: WKDownload) {
        progressWatch = nil
        guard let file else { return }
        received = max(received, total)
        onFinish?(file)
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        progressWatch = nil
        if let file { try? FileManager.default.removeItem(at: file) }
        guard !stop.isSet else { return }
        phase = .failed(error.localizedDescription)
    }
}

/// Tells work on another thread to stop.
nonisolated final class StopFlag: Sendable {
    private let value = Atomic<Bool>(false)
    var isSet: Bool { value.load(ordering: .relaxed) }
    func set() { value.store(true, ordering: .relaxed) }
}

/// Where large JSON files land while they arrive: a folder of Hop's own in
/// the temporary folder, emptied as each is mapped, and left behind only by
/// a Hop that quit mid-download (swept at the next launch).
enum JSONFiles {
    private static let prefix = "Hop-JSON-"

    static let folder: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent(prefix + "\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

    static func newFile() -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return folder.appendingPathComponent(UUID().uuidString + ".json")
    }

    static func cleanUp() {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Removes folders left by earlier Hop processes that have gone.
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

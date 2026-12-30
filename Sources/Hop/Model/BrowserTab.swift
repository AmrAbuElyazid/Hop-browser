import AppKit
import WebKit

/// One tab. Its web view exists only while it is awake: a restored or sleeping
/// tab is just an address, a title and its saved history.
@Observable
final class BrowserTab: Identifiable {
    let id: UUID
    var spaceID: UUID
    var url: URL?
    var title: String
    var pinnedURL: URL?
    var lastActive: Date
    var isLoading = false
    var progress = 0.0
    var canGoBack = false
    var canGoForward = false
    /// Opened to follow a link, and nothing has shown in it yet. If the
    /// link turns out to be a file to save, the tab goes once the download
    /// starts, as in other browsers (see TabController).
    @ObservationIgnored var followsLink = false
    /// The tab this one was opened from (⌘T, a link, a popup): closing it
    /// goes back there (see Browser.nextTab). Not saved.
    @ObservationIgnored var openedFrom: UUID?
    /// The tab, peek or Little Hop page that link was on.
    @ObservationIgnored private(set) weak var opener: BrowserTab?
    /// Which downloads here are yours, and which pages start by themselves.
    @ObservationIgnored let downloads = DownloadGate()

    /// Opened for a link on `opener`'s page: clicked there, or `picked` from
    /// a menu or viewer of Hop's.
    func follow(from opener: BrowserTab, picked: Bool = false) {
        followsLink = true
        self.opener = opener
        downloads.follow(opener.downloads, picked: picked)
    }

    /// The view a page opened with `window.open`, and can write in until its
    /// own first page shows. Not one made later, as the tab wakes.
    @ObservationIgnored private weak var openersView: WKWebView?
    var openerWrites: Bool { webView != nil && webView === openersView }
    /// The addresses of the frame that did and the page it's in.
    @ObservationIgnored private var openers: [URL] = []

    /// Until its first page shows, it's a blank one, not that page's site.
    func startBlank(openedBy openers: [URL]) {
        openersView = webView
        self.openers = openers
        url = .blank
        favicon = nil
    }

    /// Where what a blank page says comes from; none for any other.
    var writers: [URL] { openerWrites && (webView?.shownURL ?? .blank) == .blank ? openers : [] }

    /// The `Referer` the link's own click would have sent, for the tab's
    /// first load: Hop opens the link again itself, which would send none.
    @ObservationIgnored var referer: String?
    /// The page looks like an article Reader can show.
    var readerAvailable = false
    /// The page is translated, or being translated (see PageTranslation).
    /// Clearing or replacing it is the single teardown point for `liveTranslation`.
    var translation: PageTranslation.State? {
        didSet {
            if translation == nil || translation?.id != oldValue?.id {
                liveTranslation?.stop()
                liveTranslation = nil
            }
        }
    }
    /// Active session, tasks and dynamic-DOM budget for the current translation run.
    @ObservationIgnored var liveTranslation: LiveTranslation?
    /// The page is a PDF, shown by WebKit's viewer: its file name.
    var pdfName: String?
    /// All of the PDF has arrived (until then WebKit has only part of it).
    @ObservationIgnored var pdfLoaded = false
    /// Active native PDFKit viewer model for this tab, when showing a PDF in Hop's viewer.
    var pdfViewer: PDFViewerModel?
    /// Remembered page/zoom/sidebar for PDFs visited in this tab, keyed by URL without fragment.
    @ObservationIgnored var pdfPositions: [URL: PDFViewerPosition] = [:]
    /// Monotonic token to drop stale async PDF data loads after navigation.
    @ObservationIgnored var pdfLoadGeneration = 0
    /// The page is a file WebKit shows as it is (a CSV, text, an image): its name.
    @ObservationIgnored var fileName: String?
    /// All of that file has arrived.
    @ObservationIgnored var fileLoaded = false
    /// The page is JSON by its type (`.json`), or plain text that might be
    /// (`.maybe`): Hop's JSON viewer looks once all of it has arrived.
    @ObservationIgnored var jsonCandidate: JSONCandidate?
    /// Hop's JSON viewer, while it shows this tab's page.
    var jsonViewer: JSONViewerModel?
    /// Drops a JSON file still being read when the tab has moved on.
    @ObservationIgnored var jsonLoadGeneration = 0
    /// A JSON file too large for WebKit, on its way to the viewer.
    var jsonLoad: JSONLoad?
    /// The last large file's viewer, for coming back to its page (whose
    /// stand-in holds nothing to read again); let go when the tab sleeps.
    @ObservationIgnored var keptJSON: JSONViewerModel?
    /// Addresses whose page here stands in for a large file.
    @ObservationIgnored var standInJSON: Set<URL> = []
    /// Its page is in Hop's floating video window (see FloatWindow).
    var videoFloating = false
    /// It just left the screen and its video may float: its page stays in
    /// the window until that's settled.
    var floatPending = false
    /// Counts the tab's comings and goings, so a float decided on the way
    /// out is called back if the tab has come back meanwhile.
    @ObservationIgnored var floatGeneration = 0
    /// The link under the pointer on its page, for the status pill.
    var hoveredLink: HoveredLink?
    /// The percentage briefly shown after an explicit zoom.
    var zoomPercent: Int?
    @ObservationIgnored private var hideZoom: Task<Void, Never>?
    /// The page has the camera or microphone on right now.
    var usingCamera = false
    var usingMicrophone = false
    /// An element on the page (typically a video) is in HTML5 fullscreen.
    var isFullscreen = false
    /// WebKit reports the page is currently playing audio (`_isPlayingAudio`).
    var isPlayingAudio = false
    /// Page-level audio mute toggled by the user.
    var isMuted = false
    /// Paused from the sidebar audio mini-player (keeps the mini-player row up
    /// with a Play button until resumed, dismissed, or navigated).
    var miniPlayerPaused = false
    /// When sustained audio/video playback last paused, for the 2 h sleep grace.
    @ObservationIgnored var lastHeard: Date?
    /// When the current continuous audio playback stretch began (used to ignore
    /// brief notification dings for sleep grace and sort active audio bars).
    @ObservationIgnored var audioStartedAt: Date?
    /// True while a `<video>` element in the main frame is playing (used to
    /// skip scanning silent non-video pages on tab switch).
    @ObservationIgnored var hasPlayingVideo = false
    /// Subframes that played audio on this document, for Now Playing hand-back.
    @ObservationIgnored var audioFrames: [WKFrameInfo] = []
    /// Subframes that received user typing on this document, for draft protection.
    @ObservationIgnored var draftFrames: [WKFrameInfo] = []
    /// Disk-backed snapshot cover displayed briefly while a sleeping tab wakes.
    var wakePicture: KeptPicture?
    @ObservationIgnored var wakeCoverTask: Task<Void, Never>?
    /// True while this tab is presenting a JS alert/confirm/prompt/open sheet.
    @ObservationIgnored var showingDialog = false
    /// The sheet itself, to go with the tab.
    @ObservationIgnored weak var dialog: NSWindow?
    /// That sheet is "Leave this page?", or it's about to be.
    @ObservationIgnored var askingToLeave = false
    /// You asked to close it, and its page is deciding.
    @ObservationIgnored var closing: TabClosing?
    /// Set while what WebKit says about closing it is out of date (see
    /// Browser.ignoreClose).
    @ObservationIgnored var ignoringClose: UUID?
    /// An agent has used it, so its page isn't left unasked: whether you or
    /// the agent set that off can't be told.
    @ObservationIgnored var usedByAgent = false
    /// The last address you sent it to, while that waits for its page to come
    /// to the front (see Browser.load).
    @ObservationIgnored var sentElsewhere: UUID?
    @ObservationIgnored var quietTimer: Timer?
    @ObservationIgnored var timerPaceTask: Task<Void, Never>?
    @ObservationIgnored var fullTimerPace = false
    @ObservationIgnored var unthrottledPrefs: WKPreferences?
    @ObservationIgnored var pausedOcclusion = false
    @ObservationIgnored var miniPlayerSuspended = false
    var favicon: NSImage?
    var webView: WKWebView?

    @ObservationIgnored var interactionState: Data?
    /// Saved `interactionState` waiting to be applied once a newly woken webView
    /// finishes `whenInWindow` / cookie / blocker readiness. Preserved across
    /// saves, duplicates, and re-sleeps until applied so empty state never clobbers it.
    @ObservationIgnored var pendingWakeState: Data?
    /// Monotonic token incremented on wake, explicit load, and teardown so stale
    /// deferred wake closures never overwrite a newer navigation.
    @ObservationIgnored var wakeLoadGeneration = 0
    /// True once the page has committed/navigated/scrolled since the last
    /// `interactionState` capture, avoiding synchronous XPC serialization of
    /// every unchanged awake tab on 2-second debounced saves.
    @ObservationIgnored var interactionStateDirty = false
    @ObservationIgnored var controller: TabController?

    init(id: UUID = UUID(), spaceID: UUID, url: URL?, title: String = "", pinnedURL: URL? = nil,
         lastActive: Date = .now, interactionState: Data? = nil) {
        self.id = id
        self.spaceID = spaceID
        self.url = url
        self.title = title
        self.pinnedURL = pinnedURL
        self.lastActive = lastActive
        self.interactionState = interactionState
        if let host = url?.host() { favicon = Favicons.cached(host: host) }
    }

    convenience init(record: TabRecord) {
        self.init(id: record.id, spaceID: record.spaceID, url: record.url, title: record.title,
                  pinnedURL: record.pinnedURL, lastActive: record.lastActive,
                  interactionState: record.interactionState)
    }

    func snapshotRecord(forcingInteractionState force: Bool = false) -> TabRecord {
        if let pending = pendingWakeState {
            return TabRecord(id: id, spaceID: spaceID, url: url, title: title, pinnedURL: pinnedURL,
                             lastActive: lastActive, interactionState: pending)
        }
        if let webView, force || interactionStateDirty || interactionState == nil {
            if webView.url != nil || interactionState == nil,
               let state = webView.interactionState as? Data {
                interactionState = state
            }
            interactionStateDirty = false
        }
        return TabRecord(id: id, spaceID: spaceID, url: url, title: title, pinnedURL: pinnedURL,
                         lastActive: lastActive, interactionState: interactionState)
    }

    var record: TabRecord { snapshotRecord(forcingInteractionState: true) }

    /// Even at a limit, another keystroke gives the readout its full time on screen.
    func showZoom(_ scale: CGFloat) {
        zoomPercent = Int((scale * 100).rounded())
        hideZoom?.cancel()
        hideZoom = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            self?.zoomPercent = nil
            self?.hideZoom = nil
        }
    }

    var isPinned: Bool { pinnedURL != nil }
    var isAwake: Bool { webView != nil }
    /// A pinned tab or favorite that's asleep is closed already. Closing it
    /// again would only lose where it was and its back and forward history.
    var canClose: Bool { !isPinned || isAwake }
    /// Its page stays awake: its video floats or may be about to, it is in
    /// HTML5 fullscreen, it is playing sound, it has an open dialog, or it is
    /// using the camera/microphone.
    var keepsPage: Bool {
        videoFloating || floatPending || isFullscreen || isPlayingAudio || showingDialog || usingCamera || usingMicrophone
    }
    /// Its page stays in the window, out of sight, until it's known whether
    /// its video floats (see Browser.screenChanged).
    var awaitsFloat: Bool { floatPending && !videoFloating }

    /// Another window's copy of this pinned tab or favorite: the same tab,
    /// at its pinned page, without this window's history.
    var sharedCopy: TabRecord {
        TabRecord(id: id, spaceID: spaceID, url: pinnedURL ?? url, title: title, pinnedURL: pinnedURL ?? url,
                  lastActive: lastActive, interactionState: nil)
    }

    var displayTitle: String {
        if !title.isEmpty { return title }
        if let url { return URLInput.display(url, hostOnly: true) }
        return "New Tab"
    }

    /// The live page can move independently of the address saved when pinning.
    var hasLeftPinnedHome: Bool {
        guard let pinnedURL, let url, url != pinnedURL else { return false }
        return Self.pinAddress(url) != Self.pinAddress(pinnedURL)
    }

    /// What its row shows with the icon alone, for VoiceOver.
    var spokenState: String {
        [isPinned ? "Pinned" : nil, isAwake ? nil : "Asleep", hasLeftPinnedHome ? "Moved away from its pinned page" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    /// Ignore WebKit's spelling of a web origin, keeping the path, query and
    /// fragment intact. Always navigate back using the original pinned URL.
    private static func pinAddress(_ url: URL) -> URL {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.scheme = scheme
        parts.host = parts.host?.lowercased()
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        if parts.percentEncodedPath.isEmpty { parts.path = "/" }
        return parts.url ?? url
    }
}

extension BrowserTab: HandsMediaKeysBack {
    func handBackMediaKeys() {
        MediaCoordinator.shared.handBackMediaKeys(for: self)
    }
}

extension AutoplayPolicy {
    var mediaTypes: WKAudiovisualMediaTypes {
        switch self {
        case .stopWithSound: .audio
        case .never: .all
        case .allowAll: []
        }
    }
}

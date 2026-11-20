import AppKit
import Sparkle

/// Hop updating itself from amr.sh, through Sparkle (see THIRD_PARTY_NOTICES).
///
/// A released build checks once an hour. A newer version downloads quietly
/// and is installed when Hop quits: Hop never restarts on its own. Hop takes
/// that over from Sparkle, which would otherwise interrupt with an alert once
/// an update had waited a week. Each update, and the feed itself, must carry
/// the signature of Hop's update key; Sparkle checks it before unpacking
/// anything, and the new app must be signed by the same developer.
///
/// Debug builds have no feed, so the updater stays off, as it does in test
/// runs, except in Scripts/test-update.sh's builds.
@Observable
final class Updates: NSObject, SPUUpdaterDelegate {
    static let shared = Updates()

    /// Whether this build updates itself at all.
    let isOn: Bool
    /// False while a check or download is under way, or an update is waiting.
    private(set) var canCheck = false
    private(set) var lastChecked: Date?
    /// The version that's downloaded and installs when Hop quits.
    private(set) var waiting: String?
    /// Why the last check didn't get through, if it didn't.
    private(set) var problem: String?

    /// Hourly checks (Settings › General).
    var checksAutomatically = false {
        didSet { controller?.updater.automaticallyChecksForUpdates = checksAutomatically }
    }
    /// Downloading and installing on quit without asking; off, Sparkle shows
    /// each update and asks.
    var installsAutomatically = false {
        didSet { controller?.updater.automaticallyDownloadsUpdates = installsAutomatically }
    }

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var installNow: (() -> Void)?
    @ObservationIgnored private var watch: NSKeyValueObservation?

    private override init() {
        isOn = Self.shouldStart(info: Bundle.main.infoDictionary ?? [:],
                                environment: ProcessInfo.processInfo.environment)
        super.init()
        guard isOn else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        watch = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let can = updater.canCheckForUpdates
            DispatchQueue.main.async { self?.canCheck = can }
        }
        controller.startUpdater()
        checksAutomatically = controller.updater.automaticallyChecksForUpdates
        installsAutomatically = controller.updater.automaticallyDownloadsUpdates
        lastChecked = controller.updater.lastUpdateCheckDate
    }

    /// A build with a feed and a key updates itself. In debug builds, a run
    /// on throwaway data doesn't, unless it's the update test's.
    nonisolated static func shouldStart(info: [String: Any], environment: [String: String]) -> Bool {
        guard let feed = info["SUFeedURL"] as? String, !feed.isEmpty,
              let key = info["SUPublicEDKey"] as? String, !key.isEmpty else { return false }
        #if DEBUG
        let testRun = environment["ARK_DATA_DIR"] != nil || environment["ARK_SCRIPT"] != nil
        if testRun && environment["ARK_UPDATE_TEST"] != "1" { return false }
        #endif
        return true
    }

    // MARK: - What people do

    /// Hop › Check for Updates…: Sparkle's own window, with the notes.
    func check() {
        controller?.checkForUpdates(nil)
    }

    /// A check with no window, as the hourly one is.
    func checkQuietly() {
        controller?.updater.checkForUpdatesInBackground()
    }

    /// Quits, installs the waiting update and opens Hop again, once asked.
    func restartToUpdate() {
        guard let waiting, let installNow else { return }
        let alert = NSAlert()
        alert.messageText = "Restart Hop to update to \(waiting)?"
        alert.informativeText = "Your tabs and windows come back. Private windows and Little Hop windows close."
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        installNow()
    }

    /// "Hop 0.2.0", and the build it is.
    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }
    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }
    static var commit: String {
        Bundle.main.infoDictionary?["HopCommit"] as? String ?? "?"
    }

    /// For the debug driver: off, idle, ready <version> or error <why>.
    var state: String {
        if !isOn { return "off" }
        if let waiting { return "ready \(waiting)" }
        if let problem { return "error \(problem)" }
        return lastChecked == nil ? "idle" : "checked"
    }

    // MARK: - SPUUpdaterDelegate

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        waiting = item.displayVersionString
        installNow = immediateInstallHandler
        problem = nil
        // Hop installs it on quit, or when asked; never Sparkle's alert a week later.
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        lastChecked = updater.lastUpdateCheckDate
        problem = Self.problem(in: error)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        problem = Self.problem(in: error)
    }

    /// Nothing new, or a cancelled authorization, isn't a problem.
    private static func problem(in error: (any Error)?) -> String? {
        guard let error = error as NSError? else { return nil }
        if error.domain == SUSparkleErrorDomain,
           [Int(SUError.noUpdateError.rawValue), Int(SUError.installationCanceledError.rawValue)].contains(error.code) {
            return nil
        }
        return error.localizedDescription
    }
}

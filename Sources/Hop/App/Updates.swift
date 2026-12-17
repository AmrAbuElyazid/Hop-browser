import AppKit
import Sparkle

/// Hop updating itself from GitHub Releases, through Sparkle (see THIRD_PARTY_NOTICES).
///
/// A released build checks once an hour. A newer version downloads quietly
/// and is installed when Hop quits: Hop never restarts on its own. Hop takes
/// that over from Sparkle, which would otherwise interrupt with an alert once
/// an update had waited a week. Each update, and the feed itself, must carry
/// the signature of Hop's update key, which Sparkle checks before unpacking
/// anything; the key is the guarantee (the new app's code signature need only
/// be valid).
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
    /// What went wrong last time, if anything: the check, the download or
    /// the install.
    private(set) var problem: Problem?

    nonisolated struct Problem: Equatable, Sendable {
        enum Stage: Equatable, Sendable { case check, download, install }
        let stage: Stage
        let message: String
    }
    /// Sparkle's settings, read back from it (its own update window can
    /// change the second); change them with the setters below.
    private(set) var checksAutomatically = false
    private(set) var installsAutomatically = false

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var installNow: (() -> Void)?
    @ObservationIgnored private var watches: [NSKeyValueObservation] = []
    @ObservationIgnored private var toldAboutTranslocation = false

    private override init() {
        isOn = Self.shouldStart(info: Bundle.main.infoDictionary ?? [:],
                                environment: ProcessInfo.processInfo.environment)
        super.init()
        guard isOn else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        self.controller = controller
        let updater = controller.updater
        watches = [
            updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, _ in self?.refreshSoon() },
            updater.observe(\.automaticallyChecksForUpdates, options: [.new]) { [weak self] _, _ in self?.refreshSoon() },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.new]) { [weak self] _, _ in self?.refreshSoon() },
        ]
        controller.startUpdater()
        refresh()
    }

    /// A build with a feed and a key updates itself. In debug builds, a run
    /// on throwaway data doesn't, unless it's the update test's.
    nonisolated static func shouldStart(info: [String: Any], environment: [String: String]) -> Bool {
        guard let feed = info["SUFeedURL"] as? String, !feed.isEmpty,
              let key = info["SUPublicEDKey"] as? String, !key.isEmpty else { return false }
        #if DEBUG
        let testRun = environment["HOP_DATA_DIR"] != nil || environment["HOP_SCRIPT"] != nil
        if testRun && !updateTest(environment) { return false }
        #endif
        return true
    }

    #if DEBUG
    nonisolated private static func updateTest(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["HOP_UPDATE_TEST"] == "1"
    }
    #endif

    /// Reads Sparkle's state back, without writing anything to it.
    func refresh() {
        guard let updater = controller?.updater else { return }
        canCheck = updater.canCheckForUpdates
        checksAutomatically = updater.automaticallyChecksForUpdates
        installsAutomatically = updater.automaticallyDownloadsUpdates
        lastChecked = updater.lastUpdateCheckDate
    }

    private nonisolated func refreshSoon() {
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    // MARK: - What people do

    /// Hourly checks (Settings › General).
    func setChecksAutomatically(_ on: Bool) {
        controller?.updater.automaticallyChecksForUpdates = on
        refresh()
    }

    /// Downloading and installing on quit without asking; off, Sparkle shows
    /// each update and asks.
    func setInstallsAutomatically(_ on: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = on
        refresh()
    }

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
        guard let waiting, installNow != nil else { return }
        let alert = NSAlert()
        alert.messageText = "Restart Hop to update to \(waiting)?"
        alert.informativeText = "Your tabs and windows come back. Private windows and Little Hop windows close."
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        installNow?()
    }

    #if DEBUG
    /// The update test's Restart to Update, without the question.
    func installNowForTest() {
        installNow?()
    }
    #endif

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

    /// For the debug driver: off, idle, checked, ready <version> or error <why>.
    var state: String {
        if !isOn { return "off" }
        if let waiting { return "ready \(waiting)" }
        if let problem { return "error \(problem.message)" }
        return lastChecked == nil ? "idle" : "checked"
    }

    /// Settings' line under the version.
    func statusLine(now: Date = .now) -> String {
        Self.statusLine(waiting: waiting, problem: problem, lastChecked: lastChecked, now: now)
    }

    nonisolated static func statusLine(waiting: String?, problem: Problem?, lastChecked: Date?, now: Date = .now) -> String {
        if let waiting { return "Hop \(waiting) is downloaded and installs when you quit." }
        if let problem {
            let what = switch problem.stage {
            case .check: "Couldn’t check"
            case .download: "Couldn’t download the update"
            case .install: "Couldn’t install the update"
            }
            return "\(what): \(problem.message)"
        }
        guard let lastChecked else { return "Not checked yet." }
        let relative = RelativeDateTimeFormatter()
        relative.dateTimeStyle = .named
        return "Checked \(relative.localizedString(for: min(lastChecked, now), relativeTo: now))."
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

    /// Only once the update's driver is gone: an update that was waiting
    /// can't be installed from here any more (a new check finds it again).
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        waiting = nil
        installNow = nil
        refresh()
        problem = Self.problem(in: error)
        // A check by hand shows Sparkle's own alert already.
        if updateCheck == .updatesInBackground { tellAboutTranslocation(error) }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        waiting = nil
        installNow = nil
        problem = Self.problem(in: error)
    }

    /// Nothing new, or a cancelled authorization, isn't a problem. Sparkle
    /// numbers its errors by stage: below 2000 checking, then downloading,
    /// then unpacking (3000s) and installing.
    nonisolated static func problem(in error: (any Error)?) -> Problem? {
        guard let error = error as NSError? else { return nil }
        guard error.domain == SUSparkleErrorDomain else { return Problem(stage: .check, message: error.localizedDescription) }
        if [Int(SUError.noUpdateError.rawValue), Int(SUError.installationCanceledError.rawValue)].contains(error.code) {
            return nil
        }
        let stage: Problem.Stage = switch error.code {
        case ..<Int(SUError.temporaryDirectoryError.rawValue): .check
        case ..<Int(SUError.unarchivingError.rawValue): .download
        default: .install
        }
        return Problem(stage: stage, message: error.localizedDescription)
    }

    /// A copy opened where it was unzipped (Downloads) runs from a hidden
    /// copy macOS makes, which can't be updated: said once, with the way out.
    private func tellAboutTranslocation(_ error: (any Error)?) {
        guard let error = error as NSError?, error.domain == SUSparkleErrorDomain,
              error.code == Int(SUError.runningTranslocated.rawValue), !toldAboutTranslocation else { return }
        toldAboutTranslocation = true
        #if DEBUG
        if Self.updateTest() { return }
        #endif
        let alert = NSAlert()
        alert.messageText = "Move Hop to your Applications folder to keep it up to date"
        alert.informativeText = error.localizedRecoverySuggestion
            ?? "Hop can’t update itself while it runs from where it was downloaded. Quit Hop, move it to Applications, and open it from there."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

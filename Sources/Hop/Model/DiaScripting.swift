import AppKit
import CoreServices

/// Dia keeps each space's pinned tabs (the icons on top, its favorites
/// among them) in a database only Dia can read. While it runs, Dia hands
/// them out through AppleScript, so that's how Hop asks for them. macOS
/// asks you once whether Hop may; Dia is opened hidden for it if it isn't
/// running, and quit again afterwards.
enum DiaScripting {
    nonisolated static let bundleID = "company.thebrowser.dia"

    enum Outcome: Equatable {
        /// Pinned tabs by space name, in Dia's order.
        case found([String: [ArcSidebar.Item]])
        /// You told macOS that Hop may not ask Dia.
        case notAllowed
        /// Dia couldn't be reached (not installed, or it didn't answer).
        case unavailable
    }

    static func pinnedTabs() async -> Outcome {
        #if DEBUG
        // Test runs read what a made-up Dia would have said.
        if let base = ImportSource.testBase ?? scriptedBase { return fixture(base.appendingPathComponent("Dia/Pinned.json")) }
        #endif
        var launched: NSRunningApplication?
        if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return .unavailable }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.hides = true
            config.addsToRecentItems = false
            launched = try? await NSWorkspace.shared.openApplication(at: app, configuration: config)
            guard launched != nil else { return .unavailable }
        }
        defer { launched?.terminate() }

        // A Dia that has just started takes a moment to answer, and to open its window.
        for _ in 0..<30 {
            if Task.isCancelled { return .unavailable }
            switch await permission() {
            case noErr:
                if let found = ask() { return .found(found) }
            case OSStatus(errAEEventNotPermitted):
                return .notAllowed
            default:
                break
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return .unavailable
    }

    /// Whether Hop may send Dia Apple Events, asking you if macOS hasn't
    /// yet. Off the main thread: the question waits for your answer.
    private static func permission() async -> OSStatus {
        await Task.detached {
            let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
            guard let desc = target.aeDesc else { return OSStatus(procNotFound) }
            return AEDeterminePermissionToAutomateTarget(desc, AEEventClass(typeWildCard), AEEventID(typeWildCard), true)
        }.value
    }

    /// Each space's name, and its tabs' addresses, titles and whether
    /// they're pinned, in one round trip. Nil while Dia has no window. It
    /// waits for Dia's answer on the main thread, but never more than 10
    /// seconds (an answer takes a fraction of one).
    private static func ask() -> [String: [ArcSidebar.Item]]? {
        let source = """
        with timeout of 10 seconds
            tell application id "\(bundleID)"
                set found to {}
                if (count windows) is 0 then return missing value
                repeat with p in profiles of window 1
                    set end of found to {name of p, URL of tabs of p, title of tabs of p, isPinned of tabs of p}
                end repeat
                return found
            end tell
        end timeout
        """
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return nil }
        let result = script.executeAndReturnError(&error)
        guard error == nil, result.descriptorType == typeAEList else { return nil }
        return parse(result)
    }

    /// {{name, {url…}, {title…}, {pinned…}}…} → pinned tabs by space.
    static func parse(_ list: NSAppleEventDescriptor) -> [String: [ArcSidebar.Item]] {
        var found: [String: [ArcSidebar.Item]] = [:]
        guard list.numberOfItems > 0 else { return found }
        for index in 1...list.numberOfItems {
            guard let space = list.atIndex(index), space.numberOfItems == 4,
                  let name = space.atIndex(1)?.stringValue,
                  let urls = space.atIndex(2), let titles = space.atIndex(3), let pins = space.atIndex(4),
                  urls.numberOfItems == pins.numberOfItems else { continue }
            var items: [ArcSidebar.Item] = []
            for tab in stride(from: 1, through: urls.numberOfItems, by: 1) where pins.atIndex(tab)?.booleanValue == true {
                guard let url = Import.webAddress(urls.atIndex(tab)?.stringValue), !items.contains(where: { $0.url == url }) else { continue }
                let title = titles.atIndex(tab)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                items.append(.init(title: title.isEmpty ? url.host() ?? url.absoluteString : String(title.prefix(300)), url: url))
                if items.count >= 500 { break }
            }
            found[name, default: []] += items
        }
        return found
    }

    #if DEBUG
    /// UI scripts' made-up browsers live in their data folder.
    private static var scriptedBase: URL? {
        let env = ProcessInfo.processInfo.environment
        guard let data = env["HOP_DATA_DIR"], env["HOP_SCRIPT"] != nil else { return nil }
        return URL(fileURLWithPath: data).appendingPathComponent("import")
    }

    /// {"Space": [{"title": …, "url": …}]}; no file is a Dia that isn't there.
    private static func fixture(_ file: URL) -> Outcome {
        guard let data = try? Data(contentsOf: file),
              let top = try? JSONSerialization.jsonObject(with: data) as? [String: [[String: String]]] else { return .unavailable }
        return .found(top.mapValues { tabs in
            tabs.compactMap { tab in Import.webAddress(tab["url"]).map { ArcSidebar.Item(title: tab["title"] ?? "", url: $0) } }
        })
    }
    #endif
}

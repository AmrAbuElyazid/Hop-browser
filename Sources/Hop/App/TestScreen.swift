#if DEBUG
import AppKit

/// Test runs (any run on a throwaway HOP_DATA_DIR) keep their windows on the
/// Mac's own display, so they never come up over whatever is on an external
/// monitor, such as a film playing full screen there. A window shown on
/// another display would take that display out of its full-screen space.
///
/// Where macOS last saw each window is moved there before any window opens;
/// a window that still turns up elsewhere (one with no saved place, opened
/// while another display had the focus) is moved back as soon as it shows.
enum TestScreen {
    /// Off once a script puts the window on a monitor on purpose
    /// (`display`, `movetodisplay`).
    static var holding = true

    static func keepWindowsHere() {
        guard let data = ProcessInfo.processInfo.environment["HOP_DATA_DIR"], !data.isEmpty,
              let id = Bundle.main.bundleIdentifier, let area = screen?.visibleFrame else { return }
        let defaults = UserDefaults.standard
        for (key, value) in defaults.persistentDomain(forName: id) ?? [:] where key.hasPrefix("NSWindow Frame ") {
            guard let saved = value as? String, let moved = descriptor(saved, in: area) else { continue }
            defaults.set(moved, forKey: key)
        }
        for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification,
                     NSWindow.didChangeScreenNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let window = note.object as? NSWindow else { return }
                MainActor.assumeIsolated { bringBack(window) }
            }
        }
    }

    /// The Mac's own display, or the one with the menu bar.
    static var screen: NSScreen? {
        NSScreen.screens.first { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID)
                .map { CGDisplayIsBuiltin($0) != 0 } ?? false
        } ?? NSScreen.screens.first
    }

    /// A saved place ("x y w h  screen's x y w h") moved to the middle of
    /// `area`, at its size or as much of it as fits.
    static func descriptor(_ saved: String, in area: NSRect) -> String? {
        let numbers = saved.split(separator: " ").compactMap { Double($0) }
        guard numbers.count >= 4 else { return nil }
        let frame = centered(NSSize(width: numbers[2], height: numbers[3]), in: area)
        return [frame.minX, frame.minY, frame.width, frame.height, area.minX, area.minY, area.width, area.height]
            .map { String(Int($0.rounded())) }.joined(separator: " ") + " "
    }

    private static func centered(_ size: NSSize, in area: NSRect) -> NSRect {
        let width = min(size.width, area.width), height = min(size.height, area.height)
        return NSRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
    }

    private static func bringBack(_ window: NSWindow) {
        guard holding, window.isVisible, !window.styleMask.contains(.fullScreen),
              let target = screen, let current = window.screen, current != target else { return }
        window.setFrame(centered(window.frame.size, in: target.visibleFrame), display: true)
    }
}
#endif

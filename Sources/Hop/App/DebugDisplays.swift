#if DEBUG
import AppKit
import Darwin
import SwiftUI

/// Monitors coming and going, for UI scripts (see DebugDriver): each one a
/// virtual display held by Tests/Tools/vdisplay, which drive.sh builds and
/// names in HOP_VDISPLAY. Unplugging is ending its program.
@MainActor
enum DebugDisplays {
    private static var held: [String: (process: Process, id: CGDirectDisplayID)] = [:]

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// Plugs in a monitor of this size, in points, and waits until macOS has it.
    static func add(_ name: String, width: Int, height: Int, scale: Int) async throws {
        guard held[name] == nil else { throw Failure(description: "a display named \(name) is already in") }
        guard let tool = ProcessInfo.processInfo.environment["HOP_VDISPLAY"] else { throw Failure(description: "no HOP_VDISPLAY") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = [String(width), String(height), String(scale)]
        let output = Pipe(), input = Pipe()
        process.standardOutput = output
        process.standardInput = input
        try process.run()
        // Its first line is the display's id (bounded by a 10-second poll deadline so a wedged tool can't hang the run).
        let readFD = output.fileHandleForReading.fileDescriptor
        let line = await Task.detached { () -> String? in
            withExtendedLifetime(output) {
                var bytes = Data()
                let deadline = ContinuousClock.now + .seconds(10)
                while ContinuousClock.now < deadline {
                    var pfd = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
                    let rc = poll(&pfd, 1, 200)
                    if rc < 0 {
                        if errno == EINTR { continue }
                        return nil
                    }
                    if rc == 0 { continue }
                    var ch: UInt8 = 0
                    let n = Darwin.read(readFD, &ch, 1)
                    if n < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if n == 0 { break }
                    if ch == 10 { return String(decoding: bytes, as: UTF8.self) }
                    bytes.append(ch)
                }
                return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
            }
        }.value
        guard let line, let id = CGDirectDisplayID(line.trimmingCharacters(in: .whitespaces)) else {
            process.terminate()
            process.waitUntilExit()
            throw Failure(description: "vdisplay gave no display (\(line ?? "timed out"))")
        }
        held[name] = (process, id)
        // Kept so its input stays open: closing it ends the program.
        objc_setAssociatedObject(process, &inputKey, input, .OBJC_ASSOCIATION_RETAIN)
        try await waitFor("\(name) to appear") { screen(id) != nil }
        try await Task.sleep(for: .milliseconds(500))
    }

    private nonisolated(unsafe) static var inputKey = 0

    /// Unplugs it; macOS moves what was on it to a monitor still there.
    static func remove(_ name: String) async throws {
        guard let entry = held.removeValue(forKey: name) else { throw Failure(description: "no display named \(name)") }
        entry.process.terminate()
        try await waitFor("\(name) to go") { screen(entry.id) == nil }
        try await Task.sleep(for: .seconds(1))
    }

    /// Every monitor this run plugged in, unplugged (the run is ending).
    static func removeAll() {
        for (_, entry) in held { entry.process.terminate() }
        held = [:]
    }

    /// The screen named in a script: a display it plugged in, or "main"
    /// (the one with the menu bar).
    static func screen(named name: String) -> NSScreen? {
        if name == "main" { return NSScreen.screens.first }
        return held[name].flatMap { screen($0.id) }
    }

    /// The name a script knows a screen by.
    static func name(of screen: NSScreen?) -> String {
        guard let screen else { return "none" }
        if screen == NSScreen.screens.first { return "main" }
        let id = displayID(screen)
        return held.first { $0.value.id == id }?.key ?? "other"
    }

    private static func screen(_ id: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { displayID($0) == id }
    }

    private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private static func waitFor(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<100 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(description: "timed out waiting for \(what)")
    }

    // MARK: - Fit

    /// Whether the window's views fill the window, and only it: the root as
    /// big as the window, and the sidebar and pages inside it. "true", or
    /// what's out of place.
    static func fit(of window: NSWindow?, browser: Browser, sidebar: CGRect, content: CGRect?) -> String {
        guard let window, let root = window.contentView else { return "no window" }
        let size = window.contentRect(forFrameRect: window.frame).size
        var wrong: [String] = []
        if abs(root.frame.width - size.width) > 0.5 || abs(root.frame.height - size.height) > 0.5 || root.frame.origin != .zero {
            wrong.append("root \(describe(root.frame)) in \(Int(size.width))x\(Int(size.height))")
        }
        let bounds = CGRect(origin: .zero, size: size).insetBy(dx: -0.5, dy: -0.5)
        if let content, !bounds.contains(content) { wrong.append("pages \(describe(content))") }
        if browser.sidebarVisible, !bounds.contains(sidebar) { wrong.append("sidebar \(describe(sidebar))") }
        // Each page as big as its place: a page laid out for another size shows cut off.
        for tab in browser.allPages {
            guard let page = tab.webView, page.window === window, let host = page.superview else { continue }
            if abs(page.frame.width - host.bounds.width) > 0.5 || abs(page.frame.height - host.bounds.height) > 0.5 {
                wrong.append("page \(tab.displayTitle) \(describe(page.frame)) in \(describe(host.bounds))")
            }
        }
        return wrong.isEmpty ? "true" : wrong.joined(separator: "; ")
    }

    private static func describe(_ rect: CGRect) -> String {
        "(\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height)))"
    }
}
#endif

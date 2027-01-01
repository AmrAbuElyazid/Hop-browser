import AppKit
import PDFKit
import SwiftUI
import WebKit
import HopJSON

extension View {
    /// Names a view so the debug driver can find it on screen. Does nothing
    /// in release builds (autoclosure skips string formatting completely).
    func testLabel(_ label: @autoclosure () -> String) -> some View {
        #if DEBUG
        modifier(TestLabel(label: label()))
        #else
        self
        #endif
    }
}

#if DEBUG
/// A view's label can change where it stands (a split pane showing another
/// tab): the frame moves to the new name.
private struct TestLabel: ViewModifier {
    let label: String
    @State private var frame: CGRect?
    @State private var token = UUID()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                frame = $0
                // An empty label names nothing (a view labeled only some of the time).
                if !label.isEmpty { DebugLabels.set(label, frame: $0, owner: token) }
            }
            .onChange(of: label) { old, new in
                if !old.isEmpty { DebugLabels.clear(old, owner: token) }
                if let frame, !new.isEmpty { DebugLabels.set(new, frame: frame, owner: token) }
            }
            .onDisappear { if !label.isEmpty { DebugLabels.clear(label, owner: token) } }
    }
}

/// Where each labeled view is, in the window's top-left coordinates.
enum DebugLabels {
    /// Each label's frame: the view that last had it, of those still there.
    private(set) static var frames: [String: CGRect] = [:]
    /// The views with each label, the last one set last. Another window's
    /// view with the same label going away leaves this window's.
    private static var holders: [String: [(owner: UUID, frame: CGRect)]] = [:]
    /// Every view that has had each label: a view made again shows here.
    private static var everyOwner: [String: Set<UUID>] = [:]

    static func set(_ label: String, frame: CGRect, owner: UUID) {
        holders[label, default: []].removeAll { $0.owner == owner }
        holders[label, default: []].append((owner, frame))
        frames[label] = frame
        everyOwner[label, default: []].insert(owner)
    }

    /// How many views have had the label.
    static func made(_ label: String) -> Int { everyOwner[label]?.count ?? 0 }

    static func clear(_ label: String, owner: UUID) {
        holders[label]?.removeAll { $0.owner == owner }
        frames[label] = holders[label]?.last?.frame
    }
}

/// Debug builds only. Launched with HOP_SCRIPT=/path/script, Hop plays the
/// script against its own window: real key and mouse events, sent through
/// the app the way the system sends them, then reports what happened.
/// See Scripts/drive.sh. Nothing listens and nothing outside the launch can
/// start it; release builds don't contain it.
enum DebugDriver {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static var failures = 0
    private static var eventNumber = 0
    private static var pressed = NSPoint.zero
    /// What `dragin` holds over the window.
    private static var held: DebugDrag?
    private static var printed: [URL] = []
    /// The last file `saveas` wrote, or an error if writing failed.
    private static var saved: URL?
    private static var savedError: String?
    /// The last PDF written for "Open in Preview" during a UI script.
    private static var previewedPDF: URL?
    /// Set by `call faketranslation`: Translate Page uses `PageTranslation.FakeTranslator`
    /// instead of macOS's translation, whose languages may not be on this Mac.
    static var fakeTranslation = false
    /// Outcome of the most recent `Browser.cast` call.
    static var lastCast = "none"

    /// While a script runs, printing makes a PDF in its data folder instead
    /// of showing the print sheet (see Browser.printPage).
    static func nextPrintFile() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        guard environment["HOP_SCRIPT"] != nil, let data = environment["HOP_DATA_DIR"], !data.isEmpty else { return nil }
        let file = URL(fileURLWithPath: data).appendingPathComponent("printed-\(printed.count + 1).pdf")
        printed.append(file)
        return file
    }

    static func runIfAsked() {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["HOP_SCRIPT"] else { return }
        // Scripts click, drag and delete; they only ever get a throwaway copy.
        guard let data = environment["HOP_DATA_DIR"], !data.isEmpty,
              URL(fileURLWithPath: data).resolvingSymlinksInPath().standardizedFileURL
                != Store.realFolder.resolvingSymlinksInPath().standardizedFileURL else {
            log("refusing to run: HOP_DATA_DIR must name a throwaway data folder (use Scripts/drive.sh)")
            exit(2)
        }
        guard let script = try? String(contentsOfFile: path, encoding: .utf8) else {
            log("FAIL: can't read \(path)")
            exit(2)
        }
        // Record our PID in the throwaway data folder so Scripts/drive.sh can
        // reliably terminate this exact Hop instance on timeout or ^C.
        let pidURL = URL(fileURLWithPath: data).appendingPathComponent("hop.pid")
        try? "\(ProcessInfo.processInfo.processIdentifier)\n".write(to: pidURL, atomically: true, encoding: .utf8)
        PDFPreviewFiles.debugOpenHook = { url in previewedPDF = url }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            await run(script)
        }
    }

    static func log(_ text: String) {
        print("[drive] " + text)
        fflush(stdout)
    }

    private static func run(_ script: String) async {
        // Each script starts at the main window's default size. macOS keeps
        // the size the last run left (scroll.hop makes it small), and drags
        // are in points, so results would depend on which script ran before.
        window?.setContentSize(HopApp.mainWindowSize)
        window?.center()
        // Files opened from the downloads list aren't opened for real.
        DownloadManager.openFile = { openedFile = $0 }
        for (number, raw) in script.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let words = tokenize(line)
            do {
                try await perform(words)
            } catch {
                failures += 1
                log("FAIL line \(number + 1) `\(line)`: \(error)")
            }
        }
        log(failures == 0 ? "PASS" : "\(failures) FAILED")
        DebugDisplays.removeAll()
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - Commands

    private static func perform(_ words: [String]) async throws {
        guard let command = words.first else { return }
        let args = Array(words.dropFirst())
        func arg(_ i: Int) throws -> String {
            guard args.indices.contains(i) else { throw Failure("\(command) needs argument \(i + 1)") }
            return args[i]
        }
        func number(_ i: Int, _ fallback: Double) -> Double {
            args.indices.contains(i) ? Double(args[i]) ?? fallback : fallback
        }

        // Input goes to the window in front, as a person's would. If something
        // else came forward (you clicked another app), Hop comes back first.
        if ["key", "keydown", "keyup", "type", "typefast", "click", "drag", "dragonto", "dragby", "press", "popup", "hold", "rightclick", "middleclick", "move", "movefast"].contains(command) {
            await ensureKey()
        }

        switch command {
        case "wait":
            try await Task.sleep(for: .seconds(number(0, 0.5)))
        case "activate":
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(300))
            log("active=\(NSApp.isActive) key=\(window?.isKeyWindow ?? false)")
            if window?.isKeyWindow != true { await ensureKey() }
        case "key":
            try await key(arg(0))
        case "keydown", "keyup":
            // Half a press: the key held down, or let go (⌘Q held to quit).
            try await key(arg(0), phases: [command == "keydown"])
        case "type":
            for character in try arg(0) {
                try await key(String(character), literal: true)
            }
        case "typefast":
            // All at once, as a fast typist's keys arrive while the app is busy.
            for character in try arg(0) {
                try await key(String(character), literal: true, pause: false)
            }
            try await Task.sleep(for: .milliseconds(300))
        case "click":
            let point = try point(for: arg(0), fx: number(1, 0.5), fy: number(2, 0.5))
            try await click(at: point, count: Int(number(3, 1)))
        case "clickpopover":
            // clickpopover LABEL: a labeled view in the open popover, a window of its own.
            guard let popover = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible && $0.alphaValue > 0 }),
                  let host = popover.contentView.flatMap(hostingView), let frame = DebugLabels.frames[try arg(0)]
            else { throw Failure("no “\(try arg(0))” in a popover") }
            let point = host.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                mouse(type, at: point, in: popover)
                try await Task.sleep(for: .milliseconds(60))
            }
            try await Task.sleep(for: .milliseconds(150))
        case "drag", "dragonto":
            // drag FROM TO [fraction of TO's height] [extra x at the end] [hold seconds]
            // `drag` aims at where TO is once FROM is lifted, as a hand puts a
            // row where another one is (that one steps aside). `dragonto`
            // follows TO as it moves, for dropping onto a folder.
            let start = try point(for: arg(0))
            let target = try arg(1), fy = number(2, 0.5), dx = number(3, 0)
            var aim: NSPoint?
            try await drag(from: start, hold: number(4, 0.25)) {
                if command == "drag", let aim { return aim }
                var end = try point(for: target, fy: fy)
                end.x += dx
                aim = end
                return end
            }
        case "dragby":
            // dragby FROM DX DY
            let start = try point(for: arg(0))
            let end = NSPoint(x: start.x + number(1, 0), y: start.y - number(2, 0))
            try await drag(from: start, hold: 0.25) { end }
        case "press":
            // press LABEL [fy] / moveto LABEL [fy [dx]] / release: a drag in steps, to look at it midway.
            pressed = try point(for: arg(0), fy: number(1, 0.5))
            mouse(.leftMouseDown, at: pressed)
            try await Task.sleep(for: .milliseconds(80))
            pressed.y -= 6
            mouse(.leftMouseDragged, at: pressed)
            try await Task.sleep(for: .milliseconds(250))
        case "moveto":
            var end = try point(for: arg(0), fy: number(1, 0.5))
            end.x += number(2, 0)
            for i in 1...12 {
                let t = Double(i) / 12
                mouse(.leftMouseDragged, at: NSPoint(x: pressed.x + (end.x - pressed.x) * t, y: pressed.y + (end.y - pressed.y) * t))
                try await Task.sleep(for: .milliseconds(20))
            }
            pressed = end
            try await Task.sleep(for: .milliseconds(350))
        case "release":
            mouse(.leftMouseUp, at: pressed)
            try await Task.sleep(for: .milliseconds(400))
        case "cancelpress":
            // A drag begun with `press`, cut off by macOS: no mouse-up comes.
            mouse(.mouseCancelled, at: pressed)
            try await Task.sleep(for: .milliseconds(400))
        case "dragin", "dropin":
            // dropin LABEL ADDRESS [fy [dx]]: a link carried in from another app and let go
            // over a labeled view (a file, for file: addresses), coming from the page's side.
            // dragin only holds it there.
            guard let url = URL(string: expand(try arg(1))) else { throw Failure("\(command) needs an address") }
            var end = try point(for: arg(0), fy: number(2, 0.5))
            end.x += number(3, 0)
            held?.end()
            held = nil
            let drag = DebugDrag([url], in: window)
            for i in 0...12 {
                drag.move(to: NSPoint(x: end.x + 200 * (1 - Double(i) / 12), y: end.y))
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(350))
            if command == "dropin" { log("dropped=\(drag.drop())") } else { held = drag }
            try await Task.sleep(for: .milliseconds(400))
        case "swipe":
            // swipe LABEL left|right: two fingers across it on a trackpad.
            let point = try point(for: arg(0))
            let left = try arg(1) == "left"
            guard let window, let screen = NSScreen.screens.first else { throw Failure("no window") }
            let global = window.convertPoint(toScreen: point)
            let location = CGPoint(x: global.x, y: screen.frame.height - global.y)
            let phases: [Int64] = [1, 2, 2, 2, 2, 2, 4]   // began, changed…, ended
            for phase in phases {
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                       wheel1: 0, wheel2: phase == 4 ? 0 : (left ? -20 : 20), wheel3: 0) else { continue }
                cg.location = location
                cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                if let event = NSEvent(cgEvent: cg) { send(event) }
                try await Task.sleep(for: .milliseconds(16))
            }
            try await Task.sleep(for: .milliseconds(400))
        case "holdctrl", "releasekeys":
            // A modifier pressed or let go on its own, as when ⌃ is released after ⌃Tab.
            guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: command == "holdctrl") else { break }
            cg.type = .flagsChanged
            cg.flags = command == "holdctrl" ? .maskControl : []
            if let event = NSEvent(cgEvent: cg) { send(event) }
            try await Task.sleep(for: .milliseconds(150))
        case "middleclick":
            let point = try point(for: arg(0))
            mouse(.otherMouseDown, at: point)
            try await Task.sleep(for: .milliseconds(30))
            mouse(.otherMouseUp, at: point)
            try await Task.sleep(for: .milliseconds(300))
        case "sidebutton":
            // sidebutton back|forward: a mouse's side button, over the page.
            guard let webView = Browser.debugShared?.pageTab?.webView else { throw Failure("no page in front") }
            let point = webView.convert(NSPoint(x: webView.bounds.midX, y: webView.bounds.midY), to: nil)
            let button = try arg(0) == "back" ? 3 : 4
            mouse(.otherMouseDown, at: point, button: button)
            try await Task.sleep(for: .milliseconds(30))
            mouse(.otherMouseUp, at: point, button: button)
            try await Task.sleep(for: .milliseconds(300))
        case "menupick":
            // menupick TITLE: picks from the right-click menu on screen (or hold's), which closes it.
            guard let menu = PageView.openMenu ?? popUpMenu else { throw Failure("no right-click menu open") }
            guard let title = args.first else {
                menu.cancelTracking()
                throw Failure("menupick TITLE")
            }
            try await pick(title, from: menu)
        case "mainmenu":
            // mainmenu MENU ITEM: chooses an item from the menu bar, as a click does.
            guard args.count == 2, let menu = NSApp.mainMenu?.items.first(where: { $0.title == args[0] })?.submenu else {
                throw Failure("mainmenu MENU ITEM")
            }
            // Opened, as a click opens it: SwiftUI brings its items up to date then.
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.delegate?.menuWillOpen?(menu)
            menu.update()
            defer { menu.delegate?.menuDidClose?(menu) }
            guard let index = menu.items.firstIndex(where: { $0.title == args[1] }) else { throw Failure("no \(args[1]) in \(args[0])") }
            menu.performActionForItem(at: index)
            try await Task.sleep(for: .milliseconds(200))
        case "popup":
            // popup LABEL TITLE [FX]: clicks a labeled pop-up button and picks from the menu it opens.
            // FX: where across it to click (a Settings row's menu is at its right end).
            let title = try arg(1)
            let fx = args.count > 2 ? Double(args[2]) ?? 0.7 : 0.7
            // Toward its right end: a picker's frame starts with its title.
            let menu = try await menu(of: arg(0)) { try await click(at: point(for: arg(0), fx: fx), count: 1) }
            try await pick(title, from: menu)
        case "row":
            // row N click|double|menu [TITLE]: a row of the list in the window in front
            // (0 is the first, and a section's title counts), clicked, double-clicked, or
            // right-clicked with TITLE picked from its menu.
            guard let table = list, let row = Int(try arg(0)), row < table.numberOfRows else { throw Failure("no such row") }
            table.scrollRowToVisible(row)
            let frame = table.rect(ofRow: row)
            let middle = table.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
            switch try arg(1) {
            case "click": try await click(at: middle, count: 1)
            case "double": try await click(at: middle, count: 2)
            case "menu":
                // Asked for as AppKit does on a right click, from the view under it up.
                guard let window, let event = NSEvent.mouseEvent(with: .rightMouseDown, location: middle, modifierFlags: [],
                                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                                 context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { throw Failure("no event") }
                var view = window.contentView?.superview?.hitTest(middle)
                var menu: NSMenu?
                while let asked = view, menu == nil {
                    menu = asked.menu(for: event)
                    if let menu { asked.willOpenMenu(menu, with: event) }
                    view = asked.superview
                }
                guard let menu else { throw Failure("row \(row) has no menu") }
                menu.delegate?.menuNeedsUpdate?(menu)
                menu.update()
                try await pick(arg(2), from: menu)
            default: throw Failure("row N click|double|menu [TITLE]")
            }
        case "hold", "rightclick":
            // hold LABEL | rightclick LABEL: opens the menu a button has besides its
            // click, and goes on while it's open (see menupick).
            let point = try point(for: arg(0))
            _ = try await menu(of: arg(0)) { mouse(command == "hold" ? .leftMouseDown : .rightMouseDown, at: point) }
        case "scrollend":
            // The biggest scroll view in the window in front, to its end (Settings' last section).
            func scrollViews(in view: NSView) -> [NSScrollView] {
                (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
            }
            guard let content = window?.contentView,
                  let scroll = scrollViews(in: content).max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
                  let document = scroll.documentView else { throw Failure("nothing scrolls") }
            document.scroll(NSPoint(x: 0, y: document.isFlipped ? document.bounds.maxY : 0))
            try await Task.sleep(for: .milliseconds(300))
        case "deselect":
            // What the system's typing aids can do to a selection.
            guard let editor = window?.firstResponder as? NSTextView else { throw Failure("no field editing") }
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        case "move", "movefast":
            // movefast: no pause after, as a pointer passing by.
            mouse(.mouseMoved, at: try point(for: arg(0), fx: number(1, 0.5), fy: number(2, 0.5)))
            if command == "move" { try await Task.sleep(for: .milliseconds(300)) }
        case "call" where args.first == "import":
            try await importFixture(args.dropFirst().first)
        case "call":
            try call(arg(0), Array(args.dropFirst()))
            try await Task.sleep(for: .milliseconds(250))
        case "snapshot":
            await DebugSnapshot.capture(to: URL(fileURLWithPath: try arg(0)))
        case "screenshot":
            // The window as the screen shows it (the window must be on screen; see `raise`).
            do { try await DebugSnapshot.captureScreen(to: URL(fileURLWithPath: try arg(0)), panel: args.count > 1 && args[1] == "panel") }
            catch { throw Failure("screenshot: \(error)") }
        case "dump":
            for (name, value) in state().sorted(by: { $0.key < $1.key }) { log("  \(name) = \(value)") }
        case "expect":
            let name = try arg(0), expected = expand(try arg(1))
            let actual = state()[name] ?? "<none>"
            guard actual == expected else { throw Failure("\(name) is “\(actual)”, expected “\(expected)”") }
            log("ok \(name) = \(actual)")
        case "show":
            // show NAME: writes one state value to the log.
            let name = try arg(0)
            log("\(name) = \(state()[name] ?? "<none>")")
        case "waitfor":
            // waitfor NAME VALUE [seconds]: for things that take a moment to appear.
            let name = try arg(0), expected = expand(try arg(1))
            let deadline = Date.now.addingTimeInterval(number(2, 2))
            while state()[name] != expected {
                guard Date.now < deadline else { throw Failure("\(name) is “\(state()[name] ?? "<none>")”, waited for “\(expected)”") }
                try await Task.sleep(for: .milliseconds(50))
            }
            log("ok \(name) = \(expected)")
        case "clickjs", "rightclickjs":
            // clickjs CSS-SELECTOR [shift|cmd|opt|cmdshift|middle]: a real click on that element of the page in front.
            // rightclickjs CSS-SELECTOR: opens its right-click menu (see menupick), and doesn't wait for it.
            guard let webView = Browser.debugShared?.pageTab?.webView else { throw Failure("no page in front") }
            let found = try await webView.callAsyncJavaScript(
                "var e = document.querySelector(selector); if (!e) return null; var r = e.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2];",
                arguments: ["selector": try arg(0)], contentWorld: .defaultClient) as? [Double]
            guard let found, found.count == 2 else { throw Failure("nothing in the page matches \(try arg(0))") }
            let inView = NSPoint(x: found[0], y: webView.isFlipped ? found[1] : webView.bounds.height - found[1])
            let point = webView.convert(inView, to: nil)
            var flags: NSEvent.ModifierFlags = []
            var kinds: (down: NSEvent.EventType, up: NSEvent.EventType) = (.leftMouseDown, .leftMouseUp)
            switch args.count > 1 ? args[1] : "" {
            case "shift": flags = .shift
            case "cmd": flags = .command
            case "opt": flags = .option
            case "cmdshift": flags = [.command, .shift]
            case "middle": kinds = (.otherMouseDown, .otherMouseUp)
            default: break
            }
            if command == "rightclickjs" {
                // The menu runs a loop of its own; this goes on while it's open.
                mouse(.rightMouseDown, at: point)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(40))
                    mouse(.rightMouseUp, at: point)
                }
                try await Task.sleep(for: .milliseconds(600))
                break
            }
            mouse(kinds.down, at: point, flags: flags)
            try await Task.sleep(for: .milliseconds(40))
            mouse(kinds.up, at: point, flags: flags)
            try await Task.sleep(for: .milliseconds(400))
        case "js":
            // js EXPRESSION: run in the page in front (counts as a click, as Hop's own scripts do).
            guard let webView = Browser.debugShared?.pageTab?.webView else { throw Failure("no page in front") }
            _ = try await webView.callAsyncJavaScript(expand(try arg(0)), contentWorld: .defaultClient)
            try await Task.sleep(for: .milliseconds(400))
        case "expectjs", "expectjsin", "expectjsfront":
            // expectjs EXPRESSION VALUE: run in the page in front (Hop's world), compare.
            // expectjsin TAB EXPRESSION VALUE: in the page of the tab with that title.
            // expectjsfront EXPRESSION VALUE: in the page in front of the window in front.
            let offset = command == "expectjsin" ? 1 : 0
            let expression = try arg(offset), expected = try arg(offset + 1)
            let target = command == "expectjsin"
                ? Browser.debugShared?.debugTab(args[0])
                : command == "expectjsfront" ? Browser.front?.selectedTab : Browser.debugShared?.selectedTab
            guard let webView = target?.webView else { throw Failure("no page to run that in") }
            let result = try await webView.callAsyncJavaScript("return \(expression)", contentWorld: .defaultClient)
            let actual = result.map { "\($0)" } ?? "nil"
            guard actual == expected else { throw Failure("\(expression) is “\(actual)”, expected “\(expected)”") }
            log("ok \(expression) = \(actual)")
        case "expect-has":
            let name = try arg(0), expected = expand(try arg(1))
            let actual = state()[name] ?? "<none>"
            guard actual.contains(expected) else { throw Failure("\(name) is “\(actual)”, expected it to contain “\(expected)”") }
            log("ok \(name) contains \(expected)")
        case "views":
            // Every web view in the window: kind, frame, whether it's drawn.
            func walk(_ view: NSView, _ depth: Int) {
                if view is WKWebView || String(describing: type(of: view)).contains("Inspector") {
                    log("  \(String(repeating: " ", count: depth))\(type(of: view)) \(view.frame) hidden=\(view.isHiddenOrHasHiddenAncestor) alpha=\(view.alphaValue)")
                }
                view.subviews.forEach { walk($0, depth + 1) }
            }
            if let frame = window?.contentView?.superview { walk(frame, 0) }
        case "zoomto":
            // What View › Zoom does, to a scale (1 is Actual Size).
            Browser.debugShared?.zoom(to: CGFloat(number(0, 1)))
            try await Task.sleep(for: .seconds(1))
        case "magnify":
            // Where a pinch on the trackpad ends: the page magnified about its middle.
            guard let page = Browser.debugShared?.pageTab?.webView else { throw Failure("no page") }
            page.setMagnification(CGFloat(number(0, 1)), centeredAt: NSPoint(x: page.bounds.midX, y: page.bounds.midY))
            (page as? PageView)?.pinchEnded()
            try await Task.sleep(for: .seconds(1))
        case "hover":
            // The pointer moving over the page at a labeled place, handed to
            // each of the page's tracking areas that hears movement (WebKit's
            // own among them), as AppKit hands a real one over. An event made
            // here doesn't reach tracking areas through the window; only the
            // real pointer does. Needs neither the keys nor the cursor. The
            // last added goes first, ahead of WebKit's: AppKit's order isn't
            // known, and this one is the harder for the PDF's bar.
            guard let page = Browser.debugShared?.pageTab?.webView, let window = page.window else { throw Failure("no page") }
            let at = try point(for: arg(0), fx: number(1, 0.5), fy: number(2, 0.5))
            guard let event = NSEvent.mouseEvent(with: .mouseMoved, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
            else { throw Failure("no event") }
            let moved = #selector(NSResponder.mouseMoved(with:))
            let inPage = page.convert(at, from: nil)
            for area in page.trackingAreas.reversed() where area.options.contains(.mouseMoved)
                && (area.options.contains(.inVisibleRect) ? page.visibleRect : area.rect).contains(inPage) {
                if let owner = area.owner as? NSObject, owner.responds(to: moved) { owner.perform(moved, with: event) }
            }
            try await Task.sleep(for: .milliseconds(400))
        case "pdfbar":
            // pdfbar zoomin|zoomout|download|hide: a button on WebKit's PDF bar,
            // pressed as WebKit's own tests press it (Open in Preview is left
            // out: it opens Preview). `hide` lets it fade, as it does by itself.
            guard let page = Browser.debugShared?.pageTab?.webView,
                  let bar = (page.value(forKey: "_pdfHUDs") as? NSSet)?.anyObject() as? NSView else { throw Failure("no PDF bar") }
            if try arg(0) == "hide" {
                bar.perform(NSSelectorFromString("_hideForTesting"))
            } else {
                let controls = ["zoomin": "plus.magnifyingglass", "zoomout": "minus.magnifyingglass", "download": "arrow.down.circle"]
                guard let control = controls[try arg(0)] else { throw Failure("pdfbar zoomin|zoomout|download|hide") }
                bar.perform(NSSelectorFromString("_performActionForControl:"), with: control)
            }
            try await Task.sleep(for: .milliseconds(600))
        case "pip":
            try await pip(args)
        case "raise":
            // On top of every window, without taking the keys from the app in
            // front, and kept there for the rest of the run: a page no longer
            // on screen stops drawing.
            window?.level = .floating
            window?.orderFrontRegardless()
        case "expect-not":
            let name = try arg(0), unwanted = expand(try arg(1))
            let actual = state()[name] ?? "<none>"
            guard !actual.contains(unwanted) else { throw Failure("\(name) contains “\(unwanted)”") }
            log("ok \(name) doesn't contain \(unwanted)")
        case "menus":
            // Every menu item with a shortcut, to see what a key would do.
            func walk(_ menu: NSMenu, _ path: String) {
                for item in menu.items {
                    if !item.keyEquivalent.isEmpty {
                        log("  \(path)\(item.title) = \(item.keyEquivalentModifierMask.rawValue >> 16)+\(item.keyEquivalent.debugDescription) enabled=\(item.isEnabled)")
                    }
                    if let sub = item.submenu { walk(sub, path + item.title + " › ") }
                }
            }
            if let main = NSApp.mainMenu { walk(main, "") }
        case "labels":
            log(DebugLabels.frames.keys.sorted().joined(separator: ", "))
        case "log":
            log(args.joined(separator: " "))
        case "quit":
            // Quits as ⌘Q does (saving), to check what a relaunch brings back.
            log("quitting")
            DebugDisplays.removeAll()
            NSApp.terminate(nil)
        case "display":
            // display add NAME W H [SCALE] | display remove NAME: a monitor
            // plugged in (W×H points, SCALE 2 for Retina) or unplugged.
            TestScreen.holding = false
            switch try arg(0) {
            case "add":
                guard let w = Int(try arg(2)), let h = Int(try arg(3)) else { throw Failure("display add NAME W H [SCALE]") }
                try await DebugDisplays.add(try arg(1), width: w, height: h, scale: Int(number(4, 1)))
            case "remove":
                try await DebugDisplays.remove(try arg(1))
            default:
                throw Failure("display add|remove")
            }
        case "movetodisplay":
            // movetodisplay NAME|main [fill|center|W H]: the window onto that
            // monitor, filling it (as the green button or tiling's Fill), at
            // the default size in its middle, or at a size.
            guard let window, let screen = DebugDisplays.screen(named: try arg(0)) else { throw Failure("no window or no such display") }
            TestScreen.holding = false
            let area = screen.visibleFrame
            var frame: NSRect
            switch args.count > 1 ? args[1] : "center" {
            case "fill":
                frame = area
            case "center":
                let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: HopApp.mainWindowSize)).size
                frame = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
            default:
                let size = NSSize(width: number(1, 1280), height: number(2, 820))
                frame = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
            }
            window.setFrame(frame, display: true)
            try await Task.sleep(for: .milliseconds(500))
        case "fullscreen":
            // fullscreen on|off: macOS's full screen, as the green button does.
            guard let window else { throw Failure("no window") }
            let on = try arg(0) == "on"
            if window.styleMask.contains(.fullScreen) != on { window.toggleFullScreen(nil) }
            try await Task.sleep(for: .seconds(1.5))
        case "minimize":
            window?.miniaturize(nil)
            try await Task.sleep(for: .seconds(0.8))
        case "restore":
            NSApp.windows.first { $0.isMiniaturized }?.deminiaturize(nil)
            try await Task.sleep(for: .seconds(0.8))
        case "hideapp":
            NSApp.hide(nil)
            try await Task.sleep(for: .milliseconds(500))
        case "unhideapp":
            NSApp.unhide(nil)
            NSApp.activate()
            try await Task.sleep(for: .milliseconds(500))
        default:
            throw Failure("unknown command \(command)")
        }
    }

    /// Model actions, for setting up a test rather than testing input.
    /// import arc|dia: everything, from the fixtures' made-up browser data,
    /// the way the Move Over sheet reads it (Dia's pinned tabs included).
    private static func importFixture(_ name: String?) async throws {
        guard let browser = Browser.debugShared else { throw Failure("no browser") }
        let source: ImportSource = name == "dia" ? .dia : .arc
        let bundle = await ImportBundle.read(source, sidebar: true, history: true, archive: true, cookies: true)
        var result = browser.migrate(bundle)
        result.cookies = await browser.cookieImport?.value ?? 0
        log("imported \(result.spaces) spaces, \(result.tabs) tabs, \(result.favorites) favorites, \(result.history) history, \(result.archived) archived, \(result.cookies) cookies")
        try await Task.sleep(for: .milliseconds(250))
    }

    private static func call(_ action: String, _ args: [String]) throws {
        guard let browser = Browser.debugShared else { throw Failure("no browser") }
        switch action {
        case "toggleSidebar": browser.toggleSidebar()
        case "peek": browser.peekSidebar()
        case "newFolder": browser.newFolder()
        case "open":
            // {data} is this run's data folder, where the fixtures are;
            // {web} the local server drive.sh runs over it.
            guard let text = args.first.map(expand), let url = URL(string: text) else { throw Failure("open needs a URL") }
            browser.newTab(url)
        case "reader":
            browser.toggleReader()
        case "checkupdates":
            // A check with no window, as the hourly one is (Scripts/test-update.sh).
            Updates.shared.checkQuietly()
        case "installnow":
            // Restart to Update without its question (Scripts/test-update.sh).
            Updates.shared.installNowForTest()
        case "saveas":
            // saveas webarchive|source|pdf: what Save As writes, into this run's
            // data folder, without the panel. saveas file: ⇧⌘S on a file the
            // page shows, its panel answered with that folder.
            let formats: [String: SaveFormat] = ["webarchive": .webArchive, "source": .pageSource, "pdf": .pdf]
            guard let tab = browser.pageTab, let webView = tab.webView,
                  let data = ProcessInfo.processInfo.environment["HOP_DATA_DIR"] else { throw Failure("saveas webarchive|source|pdf|file") }
            let folder = URL(fileURLWithPath: data).appendingPathComponent("saved", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if args.first == "file" {
                guard tab.fileName != nil else { throw Failure("the page isn't a file") }
                saved = nil
                savedError = nil
                let downloads = browser.downloads
                let choose = downloads.choose
                downloads.choose = { name, _, _ in
                    downloads.choose = choose
                    let file = folder.appendingPathComponent(name)
                    saved = file
                    return file
                }
                browser.savePage(tab)
                break
            }
            guard let format = args.first.flatMap({ formats[$0] }) else { throw Failure("saveas webarchive|source|pdf|file") }
            let file = folder.appendingPathComponent(Browser.fileName(for: tab) + "." + (format.type.preferredFilenameExtension ?? ""))
            saved = nil
            savedError = nil
            Task {
                do {
                    try await browser.writePage(of: tab, webView: webView, as: format, to: file)
                    saved = file
                } catch {
                    failures += 1
                    savedError = error.localizedDescription
                    log("FAIL saveas \(format.rawValue): \(error.localizedDescription)")
                }
            }
        case "faketranslation":
            fakeTranslation = true
        case "cancelsheet":
            // Dismisses the sheet over the main window, or over Settings (the
            // save panel runs out of the app, so keys don't reach it).
            guard let host = [window].compactMap({ $0 }).first(where: { $0.attachedSheet != nil })
                    ?? NSApp.windows.first(where: { $0.attachedSheet != nil }),
                  let sheet = host.attachedSheet else { throw Failure("no sheet") }
            if let panel = sheet as? NSSavePanel { panel.cancel(nil) } else { host.endSheet(sheet, returnCode: .cancel) }
        case "openurl":
            // A link handed over by another app, the way macOS hands them.
            guard let url = args.first.map(expand).flatMap(URL.init(string:)) else { throw Failure("openurl URL") }
            NSWorkspace.shared.open([url], withApplicationAt: Bundle.main.bundleURL, configuration: NSWorkspace.OpenConfiguration())
        case "favorite":
            guard let title = args.first, let tab = browser.debugTab(title) else { throw Failure("no tab \(args)") }
            browser.addToFavorites(tab)
        case "favoriteurl":
            // A new tab for the URL, made a favorite.
            guard let url = args.first.map(expand).flatMap(URL.init(string:)) else { throw Failure("favoriteurl URL") }
            browser.addToFavorites(browser.newTab(url))
        case "sidebarwidth":
            guard let width = args.first.flatMap(Double.init) else { throw Failure("sidebarwidth POINTS") }
            browser.settings.sidebarWidth = min(AppSettings.widestSidebar, max(AppSettings.narrowestSidebar, width))
        case "unfavorite":
            guard let title = args.first, let tab = browser.debugTab(title) else { throw Failure("no tab \(args)") }
            browser.moveFavoriteToPinned(tab)
        case "siteblocker":
            // siteblocker HOST on|off
            guard args.count == 2 else { throw Failure("siteblocker HOST on|off") }
            browser.setBlocker(args[1] != "off", for: args[0])
        case "printpage": browser.printPage()
        case "find":
            browser.findQuery = args.first ?? ""
            browser.showFind()
            browser.find(backwards: false)
        case "openfront":
            // openfront URL: a new tab in the window in front, whichever it is.
            guard let text = args.first.map(expand), let url = URL(string: text), let front = Browser.front else {
                throw Failure("openfront needs a URL and a window")
            }
            front.newTab(url)
        case "closewindow":
            window?.performClose(nil)
        case "deletepasswords":
            Passwords.all().forEach(Passwords.delete)
        case "privateopen":
            guard let text = args.first.map(expand), let url = URL(string: text),
                  let privateBrowser = Browser.debugPrivate else { throw Failure("no private window, or no URL") }
            privateBrowser.newTab(url)
        case "split":
            // split A B [C]: select A, then split it with B (and optional C).
            guard args.count >= 2, let a = browser.debugTab(args[0]),
                  let b = browser.debugTab(args[1]) else { throw Failure("split A B [C]") }
            withAnimation(.snappy(duration: 0.25)) {
                browser.openInSplit(b, beside: a, placement: .trailing, focusIncoming: false)
                if args.count >= 3, let c = browser.debugTab(args[2]) {
                    browser.openInSplit(c, beside: b, placement: .trailing, focusIncoming: false)
                }
            }
        case "splitright":
            guard let target = args.first, let tab = browser.debugTab(target) else { throw Failure("splitright TAB") }
            browser.openInSplit(tab, placement: .trailing, focusIncoming: true)
        case "splitleft":
            guard let target = args.first, let tab = browser.debugTab(target) else { throw Failure("splitleft TAB") }
            browser.openInSplit(tab, placement: .leading, focusIncoming: true)
        case "separate":
            if let target = args.first, let tab = browser.debugTab(target) {
                browser.separatePane(tab)
            } else {
                browser.separateSplit()
            }
        case "swap":
            browser.swapPanes()
        case "focuspane":
            guard let n = args.first.flatMap(Int.init) else { throw Failure("focuspane N") }
            browser.focusPane(number: n)
        case "replacepane":
            guard args.count == 2, let a = browser.debugTab(args[0]),
                  let b = browser.debugTab(args[1]) else { throw Failure("replacepane OLD NEW") }
            browser.replacePane(a, with: b)
        case "equalize":
            browser.equalizeSplit()
        case "space":
            guard let name = args.first, let space = browser.spaces.first(where: { $0.name == name }) else { throw Failure("no space \(args)") }
            browser.switchToSpace(space)
        case "housekeeping":
            // housekeeping HOURS: the tidying up that runs every minute, as if HOURS had passed.
            browser.runHousekeeping(now: .now.addingTimeInterval((Double(args.first ?? "1") ?? 1) * 3600))
        case "deletespace":
            // Delete Space, as its menu asks it (see acceptsheet / cancelsheet).
            guard let name = args.first, let space = browser.spaces.first(where: { $0.name == name }) else { throw Failure("no space \(args)") }
            browser.confirmDelete(space)
        case "acceptsheet":
            // The sheet over the main window, answered with its first button.
            guard let window, let sheet = window.attachedSheet else { throw Failure("no sheet") }
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        case "newspace":
            let name = args.first ?? "Work"
            browser.createSpace(name: name, tint: .green, profileID: browser.currentSpace.profileID)
        case "movetospace":
            // movetospace TAB SPACE
            guard args.count == 2, let tab = browser.debugTab(args[0]),
                  let dest = browser.spaces.first(where: { $0.name == args[1] }) else { throw Failure("movetospace TAB SPACE") }
            browser.moveToSpace(.tab(tab.id), to: dest)
        case "blockads":
            browser.settings.blockAds = args.first != "off"
            if args.count < 2 { browser.reload() }
        case "defaultzoom":
            // defaultzoom 0.9: as Settings › Browsing › Page zoom sets it.
            guard let zoom = args.first.flatMap(Double.init) else { throw Failure("defaultzoom SCALE") }
            browser.settings.defaultZoom = zoom
        case "shortcut":
            // shortcut ACTION shift+cmd+e|none|default: as Settings › Shortcuts sets it.
            guard args.count == 2, let action = ShortcutAction(rawValue: args[0]) else { throw Failure("shortcut ACTION KEYS|none|default") }
            let shortcut: Shortcut?
            switch args[1] {
            case "none": shortcut = nil
            case "default": shortcut = action.defaultShortcut
            default:
                guard let typed = Shortcut(text: args[1]) else { throw Failure("can't read \(args[1])") }
                shortcut = typed
            }
            var map = ShortcutMap(changes: browser.settings.shortcuts)
            map.set(shortcut, for: action)
            browser.settings.shortcuts = map.changes
        case "holdtoquit":
            browser.settings.holdToQuit = args.first != "off"
        case "fakequit":
            // Quitting only counts (quitRequests), so the script goes on.
            quitRequests = 0
            QuitGuard.quit = { quitRequests += 1 }
        case "askquit":
            // Quits as the menu does, from outside this script, which goes on
            // while the question is up.
            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        case "answeralert":
            // answeralert TITLE: that button of the alert that's up.
            func buttons(_ view: NSView) -> [NSButton] { [view].compactMap { $0 as? NSButton } + view.subviews.flatMap(buttons) }
            guard let alert = NSApp.modalWindow?.contentView,
                  let button = buttons(alert).first(where: { $0.title == args.first }) else { throw Failure("no alert with \(args)") }
            button.performClick(nil)
        case "settingspane":
            guard let pane = args.first.flatMap(SettingsPane.init(rawValue:)) else { throw Failure("settingspane NAME") }
            SettingsNavigation.shared.pane = pane
        case "close":
            guard let title = args.first,
                  let tab = browser.debugTab(title) else { throw Failure("no tab \(args)") }
            browser.close(tab)
        case "askclose":
            // As its row's close button does.
            guard let title = args.first,
                  let tab = browser.debugTab(title) else { throw Failure("no tab \(args)") }
            browser.askToClose(tab)
        case "remove":
            // As Remove from Pinned and Remove from Favorites do.
            guard let title = args.first,
                  let tab = browser.debugTab(title) else { throw Failure("no tab \(args)") }
            browser.remove(tab)
        case "unpin":
            // As the pin button on its row does.
            guard let title = args.first,
                  let tab = browser.debugTab(title), tab.isPinned else { throw Failure("no pinned tab \(args)") }
            browser.togglePin(tab)
        case "deletefolder":
            guard let name = args.first,
                  let entry = browser.currentSpace.pinned.folders.first(where: { $0.folder.name == name }) else { throw Failure("no folder \(args)") }
            browser.deleteFolder(entry.folder.id)
        case "unopened":
            // unopened TAB HOURS: as if it was last opened HOURS ago.
            guard args.count == 2, let tab = browser.debugTab(args[0]),
                  let hours = Double(args[1]) else { throw Failure("unopened TAB HOURS") }
            tab.lastActive = .now.addingTimeInterval(-hours * 3600)
        case "closeothers":
            // As Close Other Tabs in its row's menu does.
            guard let title = args.first,
                  let tab = browser.debugTab(title) else { throw Failure("no tab \(args)") }
            browser.closeOtherTabs(than: tab)
        case "sleep":
            guard let title = args.first,
                  let tab = browser.debugTab(title) else { throw Failure("no tab \(args)") }
            browser.sleep(tab)
        case "openbehind":
            // A link opened behind the page, as the middle button opens it.
            guard let url = args.first.flatMap({ URL(string: expand($0)) }), let tab = browser.pageTab else { throw Failure("openbehind URL") }
            browser.openInNewTab(url, from: tab, background: true)
        case "select":
            guard let title = args.first,
                  let tab = browser.debugTab(title) else { throw Failure("no tab \(args)") }
            browser.select(tab)
        case "resize":
            guard args.count == 2, let w = Double(args[0]), let h = Double(args[1]), let window else { throw Failure("resize W H") }
            window.setContentSize(NSSize(width: w, height: h))
        case "suggestions":
            browser.settings.searchSuggestions = args.first != "off"
        case "copyonselect":
            browser.settings.copyOnSelect = args.first != "off"
        case "pdfviewer":
            browser.settings.pdfViewer = args.first != "webkit"
        case "jsonviewer":
            browser.settings.jsonViewer = args.first != "off"
        case "downloadfolder":
            // downloadfolder NAME: a folder in the run's data folder, picked as
            // Other… picks one (its open panel runs outside the app).
            guard let name = args.first, let data = ProcessInfo.processInfo.environment["HOP_DATA_DIR"] else { throw Failure("downloadfolder NAME") }
            let folder = URL(fileURLWithPath: data).appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            browser.settings.downloadFolder = folder.path
            browser.settings.downloadLocation = .folder
        case "jsonforget":
            // As if the tab had let go of a large file's viewer.
            browser.pageTab?.keptJSON = nil
        case "jsonmark":
            // jsonmark NAME PATH CHAR [close]: "json-mark:NAME" at that character
            // boundary on a value's row (or its closing bracket's), to click or drag to.
            guard args.count >= 3, let offset = Int(args[2]), let json = browser.pageTab?.jsonViewer,
                  let node = json.node(atPath: args[1]), let tree = json.tree,
                  tree.mark(args[0], node: node, closing: args.count > 3 && args[3] == "close", offset: offset)
            else { throw Failure("jsonmark NAME PATH CHAR [close]: no such row in view") }
        case "jsoncopylimit":
            // jsoncopylimit BYTES: the most one copy takes (0: as it is).
            guard args.count == 1, let bytes = Int(args[0]) else { throw Failure("jsoncopylimit BYTES") }
            JSONViewerModel.copyLimit = bytes > 0 ? bytes : 100 << 20
        case "jsoncopynow":
            // jsoncopynow BYTES: up to how much a copy is made at once, not off the main thread (-1: as it is).
            guard args.count == 1, let bytes = Int(args[0]) else { throw Failure("jsoncopynow BYTES") }
            JSONViewerModel.copyNowBytes = bytes >= 0 ? bytes : 1 << 20
        case "jsoncap":
            // jsoncap MB: the largest JSON file the viewer takes on (0: as the Mac's memory says).
            guard args.count == 1, let megabytes = Int64(args[0]) else { throw Failure("jsoncap MB") }
            JSONViewerModel.maxLargeBytes = megabytes > 0 ? megabytes << 20 : Int64(ProcessInfo.processInfo.physicalMemory / 2)
        case "makehistory":
            // makehistory N: N made-up pages in this space's history, "Page 0" the latest, a minute apart.
            guard let count = args.first.flatMap({ Int($0) }) else { throw Failure("makehistory N") }
            browser.history(for: browser.currentSpace.profileID).merge((0..<count).map { n in
                HistoryEntry(url: URL(string: "https://made-up.example/\(n)")!, title: "Page \(n)", lastVisit: .now.addingTimeInterval(-60 * Double(n)), visits: 1)
            })
        case "makejson":
            // makejson NAME MB: a JSON file of about that size in the data
            // folder, for the paths large files take.
            guard args.count == 2, let megabytes = Int(args[1]) else { throw Failure("makejson NAME MB") }
            let url = URL(fileURLWithPath: expand("{data}")).appendingPathComponent(args[0])
            FileManager.default.createFile(atPath: url.path, contents: nil)
            guard let file = try? FileHandle(forWritingTo: url) else { throw Failure("can't write \(url.path)") }
            var record = 0
            var chunk = Data("{\"items\":[".utf8)
            while record == 0 || Int(file.offsetInFile) + chunk.count < megabytes << 20 {
                let item = (record == 0 ? "" : ",") + #"{"id":\#(record),"name":"record \#(record)","tags":["a","b"],"ok":true}"#
                chunk.append(contentsOf: Data(item.utf8))
                record += 1
                if chunk.count > 1 << 20 {
                    file.write(chunk)
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            chunk.append(contentsOf: Data("]}".utf8))
            file.write(chunk)
            try? file.close()
        case "jsonselect":
            // A value by its JavaScript path ("" or nothing for the root).
            guard let json = browser.pageTab?.jsonViewer, let node = json.node(atPath: args.joined(separator: " ")) else {
                throw Failure("jsonselect PATH")
            }
            json.select(node, center: true)
        case "pdflink":
            guard let text = args.first.map(expand), let url = URL(string: text),
                  let tab = browser.pageTab, let webView = tab.webView else { throw Failure("pdflink URL") }
            browser.openPDFLink(url, from: tab, in: webView)
        case "pdffill":
            guard args.count >= 2, let pdf = browser.pageTab?.pdfViewer else { throw Failure("pdffill FIELD VALUE") }
            let value = args.dropFirst().joined(separator: " ")
            guard pdf.fillField(args[0], value: value) else { throw Failure("no PDF field \(args[0])") }
        case "castdryrun":
            PageCast.dryRun = args.first != "off"
        case "cast":
            browser.cast()
        case "autoplay":
            guard let policy = args.first.flatMap(AutoplayPolicy.init(rawValue:)) else {
                throw Failure("autoplay stopWithSound|never|allowAll")
            }
            browser.settings.autoplay = policy
        default: throw Failure("unknown action \(action)")
        }
    }

    /// macOS lets Hop come forward only when the app in front allows it
    /// (the one that launched the test does; one you're using doesn't). Input
    /// can't be tested from behind, so the run stops rather than reporting
    /// failures that aren't Hop's.
    private static func ensureKey() async {
        guard let window, NSApp.keyWindow !== window else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        for _ in 0..<20 where NSApp.keyWindow !== window {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard NSApp.keyWindow !== window else {
            log("(Hop lost the front and got it back)")
            return
        }
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app"
        log("STOPPED: Hop can't come to the front while \(front) is in use. Run again from the app that starts the test, without using other apps meanwhile.")
        DebugDisplays.removeAll()
        exit(3)
    }

    // MARK: - What's on screen

    /// The window in front, or the first one there is.
    /// {data} is this run's data folder, where the fixtures are; {web} the
    /// local server drive.sh runs over it.
    private static func expand(_ text: String) -> String {
        let data = ProcessInfo.processInfo.environment["HOP_DATA_DIR"] ?? ""
        let web = "http://localhost:" + (ProcessInfo.processInfo.environment["HOP_TEST_PORT"] ?? "0")
        return text.replacingOccurrences(of: "{data}", with: data).replacingOccurrences(of: "{web}", with: web)
    }

    /// The file the downloads list last opened.
    private static var openedFile: URL?

    private static func hostingView(in view: NSView) -> NSView? {
        String(describing: type(of: view)).contains("HostingView") ? view : view.subviews.lazy.compactMap(hostingView).first
    }

    /// How many times Hop would have quit since `call fakequit`.
    private static var quitRequests = 0

    private static var window: NSWindow? {
        func ours(_ window: NSWindow) -> Bool {
            window.isVisible && [.normal, .floating].contains(window.level) && window.contentView != nil && !(window is NSPanel)
        }
        if let key = NSApp.keyWindow, ours(key) { return key }
        return NSApp.windows.first(where: ours)
    }

    /// What a saved file says: a PDF's text, a web archive's page, a page's source.
    private static func savedText(_ file: URL) -> String {
        let text: String
        switch file.pathExtension {
        case "pdf":
            text = PDFDocument(url: file)?.string ?? ""
        case "webarchive":
            let archive = (try? Data(contentsOf: file)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
            let main = archive?["WebMainResource"] as? [String: Any]
            let url = main?["WebResourceURL"] as? String ?? ""
            text = url + " " + ((main?["WebResourceData"] as? Data).map { PageSource.decode($0, contentType: nil) } ?? "")
        default:
            text = (try? Data(contentsOf: file)).map { PageSource.decode($0, contentType: nil) } ?? ""
        }
        return text.replacingOccurrences(of: "\n", with: " ")
    }

    static func state() -> [String: String] {
        var out: [String: String] = [:]
        guard let browser = Browser.debugShared else { return ["error": "no browser"] }
        let window = window
        out["active"] = "\(NSApp.isActive)"
        out["key"] = "\(window?.isKeyWindow ?? false)"

        switch window?.firstResponder {
        case let editor as NSTextView where editor.isFieldEditor:
            let field = editor.delegate as? NSTextField
            out["responder"] = "field:" + (field?.identifier?.rawValue ?? "?")
            out["fieldText"] = editor.string
            out["fieldPlaceholder"] = field?.placeholderString ?? field?.placeholderAttributedString?.string ?? ""
            out["fieldSelection"] = (editor.string as NSString).substring(with: editor.selectedRange())
        case is HopPDFView:
            out["responder"] = "HopPDFView"
        case is WKWebView:
            // A page, whichever kind of view Hop makes for it.
            out["responder"] = "WKWebView"
        case let responder?:
            out["responder"] = String(describing: type(of: responder))
        case nil:
            out["responder"] = "none"
        }

        // Reader or page source has the keyboard, and the page under it doesn't.
        out["cardHasKeys"] = "\(window?.firstResponder is CardWebView)"

        let space = browser.currentSpace
        out["space"] = space.name
        out["spaces"] = browser.spaces.map(\.name).joined(separator: " | ")
        out["profiles"] = browser.profiles.map(\.name).joined(separator: " | ")
        out["spaceProfile"] = browser.profiles.first { $0.id == space.profileID }?.name ?? "?"
        out["sidebar"] = browser.sidebarVisible ? "visible" : (browser.sidebarPeeking ? "peeking" : "hidden")
        out["selected"] = browser.selectedTab?.displayTitle ?? "none"
        out["selectedURL"] = browser.selectedTab?.url?.absoluteString ?? "none"
        out["pinned"] = describe(space.pinned, browser: browser, depth: 0).joined(separator: " | ")
        out["today"] = space.today.compactMap { browser.tabs[$0]?.displayTitle }.joined(separator: " | ")
        out["renaming"] = browser.renamingFolderID.flatMap { id in space.pinned.folders.first { $0.id == id }?.folder.name } ?? "none"
        out["commandBar"] = browser.commandBar.map { "\($0)" } ?? "none"
        if let model = CommandBarModel.debugCurrent {
            let items = CommandSearch.items(for: model, in: browser, mode: browser.commandBar ?? .newTab)
            out["commandItems"] = items.map(\.title).joined(separator: " | ")
            out["commandSelection"] = "\(model.selection(in: items))"
        }
        out["zoomed"] = "\(window?.isZoomed ?? false)"
        out["fullScreen"] = "\(window?.styleMask.contains(.fullScreen) ?? false)"
        // Which monitor the window is on, and whether its views fit it (see DebugDisplays).
        out["screen"] = DebugDisplays.name(of: window?.screen)
        out["fits"] = DebugDisplays.fit(of: window, browser: browser, sidebar: DebugLabels.frames["sidebar"] ?? .zero,
                                        content: DebugLabels.frames["content"])
        out["inspector"] = browser.inspector().map { Browser.isVisible($0) ? "visible" : "hidden" } ?? "none"
        if let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor {
            out["fieldAids"] = editor.isAutomaticSpellingCorrectionEnabled || editor.isAutomaticTextCompletionEnabled
                || editor.inlinePredictionType != .no ? "on" : "off"
        }
        // Web views kept out of sight in the page area, and whether a docked inspector shows.
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let all = window?.contentView.map(views) ?? []
        out["parked"] = "\(all.filter { $0 is WKWebView && $0.isHiddenOrHasHiddenAncestor && !String(describing: type(of: $0)).hasPrefix("WKInspector") }.count)"
        out["inspectorShown"] = "\(all.contains { String(describing: type(of: $0)).hasPrefix("WKInspector") && !$0.isHiddenOrHasHiddenAncestor })"
        out["sidebarWidth"] = "\(Int(browser.settings.sidebarWidth))"
        // The favorites grid: columns and the rows it shows without scrolling.
        if let grid = DebugLabels.frames["favorites"] {
            let count = browser.currentFavorites.count
            let layout = FavoritesGrid.layout(count: count, width: grid.width)
            let rows = (count + layout.columns - 1) / layout.columns
            out["favoritesGrid"] = "\(layout.columns) columns, \(rows) rows" + (rows > 3 ? ", scrolls" : "")
        }
        // Whether the front browser knows its window, and it's the key one.
        out["frontKnowsWindow"] = Browser.front.map { $0.window == nil ? "unknown" : ($0.window === NSApp.keyWindow ? "key" : "not key") } ?? "no browser"
        out["update"] = Updates.shared.state
        out["quitHUD"] = QuitGuard.debugPhase
        out["quitRequests"] = "\(quitRequests)"
        out["shortcuts"] = browser.settings.shortcuts.isEmpty ? "default"
            : browser.settings.shortcuts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.isEmpty ? "none" : $0.value)" }.joined(separator: " ")
        out["recording"] = ShortcutRecorder.shared.action?.rawValue ?? "none"
        out["recordingProblem"] = ShortcutRecorder.shared.problem ?? "none"
        out["settingsPane"] = SettingsNavigation.shared.pane.rawValue
        out["settingsSearch"] = SettingsNavigation.shared.search
        out["settingsFound"] = SettingsNavigation.shared.found.map { "\($0)" } ?? "none"
        out["updateStatus"] = Updates.shared.statusLine()
        out["windows"] = "\(NSApp.windows.filter { $0.isVisible && [.normal, .floating].contains($0.level) && !($0 is NSPanel) && $0.contentView != nil }.count)"
        out["privateTabs"] = Browser.debugPrivate.map { $0.tabs.values.map(\.displayTitle).sorted().joined(separator: " | ") } ?? "none"
        if let main = Browser.debugShared {
            out["mainHistoryArticle"] = main.history(for: main.currentSpace.profileID).search("Long Article", limit: 5)
                .map(\.title).joined(separator: " | ")
            out["mainTabs"] = "\(main.tabs.count)"
        }
        out["keyWindow"] = NSApp.keyWindow.map { $0.title.isEmpty ? ($0.identifier?.rawValue ?? "untitled") : $0.title } ?? "none"
        out["frontPrivate"] = "\((NSApp.keyWindow?.title ?? "") == "Private")"
        out["passwordOffer"] = switch browser.passwordOffer {
        case .fill(let host, let accounts)?: "fill:\(host):" + accounts.map(\.username).joined(separator: ",")
        case .save(let credential, _, let update)?: (update ? "update:" : "save:") + "\(credential.host):\(credential.username)"
        case nil: "none"
        }
        out["pageQuestion"] = browser.pageQuestion.map { question in
            let kind = switch question.kind {
            case .capture(.camera): "camera"
            case .capture(.microphone): "microphone"
            case .capture: "camera+microphone"
            case .location: "location"
            case .openApp(let name, _): "open:" + name
            case .download(let name): "download \(name)"
            }
            return "\(kind):\(question.site)"
        } ?? "none"
        out["hoveredLink"] = browser.pageTab?.hoveredLink?.url.absoluteString ?? "none"
        out["savedPasswords"] = Passwords.all().map { "\($0.host):\($0.username)" }.joined(separator: " | ")
        out["blocking"] = browser.tabs.values.compactMap { tab in
            tab.webView.map { "\(tab.displayTitle)=\(Blocker.shared.isOn($0.configuration.userContentController))" }
        }.sorted().joined(separator: " | ")
        out["peekBlocking"] = browser.peek?.webView.map { "\(Blocker.shared.isOn($0.configuration.userContentController))" } ?? "none"
        out["findMissed"] = "\(browser.findMissed)"
        out["findCount"] = browser.findCount?.text ?? "none"
        out["findBar"] = "\(browser.findVisible)"
        // The pages the find bar and the password card are drawn over.
        for card in ["find", "password"] {
            let over = browser.allPages.filter { DebugLabels.frames["\(card)-over:\($0.id)"] != nil }
            out[card + "Over"] = over.isEmpty ? "none" : over.map(\.displayTitle).sorted().joined(separator: " | ")
        }
        out["library"] = "\(browser.showingLibrary)"
        // Which window has Move Over's sheet.
        out["movingOver"] = browser.library.browsers.first(where: \.importing).map { $0.isFirstWindow ? "first" : "other" } ?? "none"
        // The list in front: how many rows, the one selected, and whether its first is in view.
        out["listRows"] = list.map { "\($0.numberOfRows)" } ?? "none"
        out["listSelected"] = list.map { "\($0.selectedRow)" } ?? "none"
        out["listAtTop"] = list.map { "\($0.rows(in: $0.visibleRect).location == 0)" } ?? "none"
        out["switcher"] = browser.switcher.map { s in s.tabs.compactMap { browser.tabs[$0]?.displayTitle }.enumerated()
            .map { $0.offset == s.index ? "[\($0.element)]" : $0.element }.joined(separator: " | ") } ?? "none"
        out["littleTabs"] = browser.littleTabs.values.map { $0.url?.absoluteString ?? "?" }.sorted().joined(separator: " | ")
        out["favorites"] = browser.currentFavorites.map(\.displayTitle).joined(separator: " | ")
        out["awake"] = browser.tabs.values.filter(\.isAwake).map(\.displayTitle).sorted().joined(separator: " | ")
        // Every page's view still around, in any window: those playing
        // sound, and those no tab holds any more.
        let pages = PageView.all.allObjects
        out["pages"] = "\(pages.count)"
        out["openPages"] = "\(pages.filter { !$0.isClosed }.count)"
        // Closed pages whose view something still holds, and where they are.
        out["closedPages"] = pages.filter(\.isClosed).map { "\(Unmanaged.passUnretained($0).toOpaque())" }.joined(separator: " ")
        out["audioPages"] = pages.filter(\.isPlayingAudio).map { $0.title ?? "?" }.sorted().joined(separator: " | ")
        out["strayPages"] = PageLife.stray.map { $0.title ?? "?" }.sorted().joined(separator: " | ")
        let floating = browser.allPages.filter(\.videoFloating).map(\.displayTitle).sorted()
        out["floating"] = floating.isEmpty ? "none" : floating.joined(separator: " | ")
        // Hop's floating video window: its size, where it is, what's in it.
        let float = FloatWindow.shared
        if let panel = float.window {
            let frame = panel.frame
            out["float"] = "\(Int(frame.width))x\(Int(frame.height))"
            out["floatFrame"] = "\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width)),\(Int(frame.height))"
            if let screen = panel.screen ?? TestScreen.screen ?? NSScreen.main {
                let sf = screen.frame, vf = screen.visibleFrame
                out["floatRelFrame"] = "\(Int(round(frame.minX - sf.minX))),\(Int(round(sf.maxY - frame.maxY))),\(Int(round(frame.width))),\(Int(round(frame.height)))"
                out["floatInset"] = "\(Int(round(vf.maxX - frame.maxX))),\(Int(round(frame.minY - vf.minY)))"
            }
            out["floatPage"] = float.tab?.displayTitle ?? "?"
            out["floatOnTop"] = "\(panel.isVisible && panel.level == .floating && panel.occlusionState.contains(.visible))"
            out["floatScreen"] = panel.screen.map { $0 == TestScreen.screen ? "builtin" : $0.localizedName } ?? "none"
            out["floatMinimized"] = float.minimizedSide.map { $0 == .left ? "left" : "right" } ?? "no"
            if let panel = panel as? FloatPanel {
                out["floatControls"] = panel.surface.controls.isShown ? "shown" : "hidden"
                out["floatPlay"] = panel.surface.controls.playButton.symbol
                out["floatSound"] = panel.surface.controls.soundButton.isHidden ? "hidden" : panel.surface.controls.soundButton.symbol
                out["floatCrop"] = { let b = panel.stage.bounds; return "\(Int(b.minX)),\(Int(b.minY)),\(Int(b.width)),\(Int(b.height))" }()
            }
        } else {
            out["float"] = "none"
        }
        // Pages in the window, on screen or kept out of sight (not one floating).
        let home = browser.window
        out["inWindow"] = browser.tabs.values.filter { $0.webView?.window != nil && $0.webView?.window === home }
            .map(\.displayTitle).sorted().joined(separator: " | ")
        // The pages actually drawn in the window, not just chosen.
        out["onScreen"] = browser.tabs.values.filter { tab in
            tab.webView.map { $0.window != nil && $0.window === home && !$0.isHiddenOrHasHiddenAncestor && $0.bounds.width > 20 && $0.bounds.height > 20 } ?? false
        }.map(\.displayTitle).sorted().joined(separator: " | ")
        out["selectedHost"] = browser.selectedTab?.webView.map { page in
            var chain: [String] = []
            var view: NSView? = page.superview
            while let v = view, chain.count < 6 { chain.append("\(type(of: v))\(v.window == nil ? "(no window)" : "")"); view = v.superview }
            return chain.joined(separator: " < ")
        } ?? "no page"
        out["split"] = browser.visibleSplit.map { split in
            let names = split.tabs.map(\.displayTitle).joined(separator: " | ")
            if split.tabs.count == 2 {
                return "\(names) @ \(String(format: "%.2f", split.fraction))"
            }
            let widths = split.widths.map { String(format: "%.2f", $0) }.joined(separator: ", ")
            return "\(names) @ \(widths)"
        } ?? "none"
        out["splits"] = browser.currentSpace.splits.map { s in
            s.tabIDs.compactMap { browser.tabs[$0]?.displayTitle }.joined(separator: "+")
        }.joined(separator: " | ")
        out["focusedPane"] = browser.visibleSplit.map { "\($0.focusedIndex + 1)" } ?? "none"
        out["readerAvailable"] = "\(browser.selectedTab?.readerAvailable ?? false)"
        out["reader"] = browser.reader.map { "\($0.title) | \($0.site) | \($0.byline)" } ?? "none"
        out["readerHTML"] = browser.reader?.html.replacingOccurrences(of: "\n", with: " ") ?? ""
        out["source"] = browser.source.map { $0.live ? "live" : ($0.truncated ? "truncated" : "fetched") } ?? "none"
        out["sourceText"] = browser.source?.text.replacingOccurrences(of: "\n", with: " ") ?? ""
        out["translation"] = browser.pageTab?.translation.map { t in
            "\(t.from.languageCode?.identifier ?? "?") → \(t.to.languageCode?.identifier ?? "?")" + (t.finished ? "" : " …")
        } ?? "none"
        out["cast"] = lastCast
        out["windowBrowsers"] = "\(browser.library.browsers.count)"
        out["archive"] = browser.archive.map(\.title).joined(separator: " | ")
        if let front = Browser.front {
            out["frontWindow"] = front.isPrivate ? "private" : (front.isFirstWindow ? "first" : "other")
            out["frontSpace"] = front.currentSpace.name
            out["frontSelected"] = front.selectedTab?.displayTitle ?? "none"
            out["frontToday"] = front.currentSpace.today.compactMap { front.tabs[$0]?.displayTitle }.joined(separator: " | ")
            out["frontPinned"] = describe(front.currentSpace.pinned, browser: front, depth: 0).joined(separator: " | ")
        }
        out["peek"] = browser.peek?.url?.absoluteString ?? "none"
        out["pointerIgnored"] = browser.selectedTab?.webView.map { "\(($0.value(forKey: "ignoresMouseMoveEvents") as? Bool) ?? false)" } ?? "none"
        out["menu"] = PageView.openMenu?.items.map(\.title).filter { !$0.isEmpty }.joined(separator: " | ") ?? "none"
        out["announced"] = browser.downloads.announced.map { "\($0.filename) \($0.state)" } ?? "none"
        out["downloads"] = browser.downloads.items.map { "\($0.filename) \($0.state)" }.joined(separator: " | ")
        out["openedFile"] = openedFile?.lastPathComponent ?? "none"
        out["filesDownloaded"] = ((try? FileManager.default.contentsOfDirectory(atPath: Store.downloads.path)) ?? []).sorted().joined(separator: " | ")
        out["alertUp"] = "\(NSApp.modalWindow != nil)"
        out["downloadLocation"] = browser.settings.downloadLocation.rawValue
        // The folder the latest download went into.
        out["downloadedIn"] = browser.downloads.items.first?.destination?.deletingLastPathComponent().lastPathComponent ?? "none"
        out["loading"] = "\(browser.selectedTab?.isLoading ?? false)"
        out["siteZoom"] = browser.prefs(for: browser.selectedTab?.url).zoom.map { String(format: "%.1f", $0) } ?? "none"
        out["pageZoom"] = browser.selectedTab?.webView.map { String(format: "%.1f", $0.pageZoom) } ?? "none"
        if let tab = browser.pageTab, let percent = tab.zoomPercent, DebugLabels.frames["zoom:\(tab.id):\(percent)"] != nil {
            out["zoomIndicator"] = "\(percent)"
        } else {
            out["zoomIndicator"] = "none"
        }
        // The signs beside the address, as drawn.
        let signs = ["not-secure", "blocker-sign", "zoom-sign"].filter { DebugLabels.frames[$0] != nil }
        out["addressSigns"] = signs.isEmpty ? "none" : signs.joined(separator: " ")
        out["pdfName"] = browser.pageTab?.pdfName ?? "none"
        let json = browser.pageTab?.jsonViewer
        out["json"] = json.map { $0.error != nil ? "error" : "hop" } ?? (browser.pageTab?.jsonLoad != nil ? "loading" : "none")
        let load = browser.pageTab?.jsonLoad
        out["jsonLoad"] = load.map { load in
            switch load.phase {
            case .arriving: "arriving"
            case .indexing: "indexing"
            case .failed(let message): "failed: \(message)"
            }
        } ?? "none"
        out["jsonMode"] = json?.mode.rawValue ?? "none"
        out["jsonRows"] = json.map { "\($0.rowCount)" } ?? "none"
        out["jsonSelected"] = json.flatMap { j in j.selected.flatMap { node in j.document.map { JSONDocument.javaScriptPath($0.path(to: node)) } } } ?? "none"
        out["jsonCrumbs"] = json?.crumbs.map(\.title).joined(separator: " > ") ?? "none"
        out["jsonMatch"] = json?.findMatch.map { m in (json?.document.map { JSONDocument.javaScriptPath($0.path(to: m.node)) } ?? "") + (m.inKey ? " (key)" : "") } ?? "none"
        out["jsonFont"] = json.map { "\(Int($0.fontSize))" } ?? "none"
        out["jsonSpoken"] = json.flatMap { j in j.selected.map(j.spokenDescription(of:)) } ?? "none"
        out["jsonError"] = json?.error.map { "\($0.message) at \($0.line):\($0.column)" } ?? "none"
        out["jsonTitle"] = browser.pageTab?.jsonTitle ?? "none"
        // Quotes as ' and line breaks as |, as a script can write them.
        func scripted(_ text: String) -> String {
            text.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: "|")
        }
        out["jsonCopied"] = JSONViewerModel.lastCopied.map { scripted(String($0.prefix(200))) } ?? "none"
        out["jsonText"] = json?.selectedText.map { scripted(String($0.prefix(400))) } ?? "none"
        out["jsonCopying"] = "\(json?.isCopying ?? false)"
        out["jsonNotice"] = json?.notice ?? "none"
        out["pdfBar"] = browser.pageTab?.webView.map(PDFPages.barState) ?? "none"
        let activePDF = browser.pageTab?.pdfViewer
        out["pdfViewer"] = activePDF != nil ? "hop" : (browser.pageTab?.pdfName != nil ? "webkit" : "none")
        out["pdfPage"] = activePDF.map { "\($0.pageIndex + 1) of \($0.pageCount)" } ?? "none"
        out["pdfScale"] = activePDF.map { $0.autoScales ? "fit" : String(format: "%.2f", $0.scale) } ?? "none"
        out["pdfRotation"] = activePDF.map { "\($0.rotationDelta)" } ?? "none"
        out["pdfSidebar"] = activePDF?.sidebar.rawValue ?? "none"
        out["pdfOutline"] = activePDF?.outline.map(\.title).joined(separator: " | ") ?? "none"
        out["pdfEdited"] = activePDF.map { "\($0.isEdited)" } ?? "none"
        out["openedInPreview"] = previewedPDF?.lastPathComponent ?? "none"
        // Whether any of the window shows: WebKit stops drawing (and drops a PDF's bar) when none does.
        out["windowVisible"] = "\(window?.occlusionState.contains(.visible) ?? false)"
        out["dragging"] = "\(browser.sidebarDragging)"
        out["spaceTarget"] = TabDragSession.debugCurrent?.spaceTarget.flatMap { browser.space($0)?.name } ?? "none"
        let prints = printed.compactMap { PDFDocument(url: $0) }
        out["printed"] = "\(prints.count)"
        out["printedPages"] = prints.last.map { "\($0.pageCount)" } ?? "0"
        out["printedText"] = prints.last?.string?.replacingOccurrences(of: "\n", with: " ") ?? ""
        out["saved"] = savedError.map { "error: \($0)" } ?? saved?.lastPathComponent ?? "none"
        out["savedText"] = saved.map(savedText) ?? ""
        if let saved, saved.pathExtension.lowercased() == "pdf", let doc = PDFDocument(url: saved) {
            let value = (0..<doc.pageCount)
                .compactMap { doc.page(at: $0)?.annotations.first(where: { $0.type == "Widget" })?.widgetStringValue }
                .first ?? ""
            out["savedFieldValue"] = value
        }
        // Page Source saves the bytes the server sent: the fixture's own.
        // A PDF or a CSV saves as the file itself.
        if let saved, ["html", "pdf", "csv"].contains(saved.pathExtension), let page = browser.pageTab?.url,
           let data = ProcessInfo.processInfo.environment["HOP_DATA_DIR"] {
            let served = URL(fileURLWithPath: data).appendingPathComponent(page.lastPathComponent)
            out["savedSameAsServed"] = "\(FileManager.default.contentsEqual(atPath: saved.path, andPath: served.path))"
        }
        // A sheet over a window: the print sheet, a save or open panel.
        out["sheetOpen"] = "\(NSApp.windows.contains { $0.attachedSheet != nil })"
        // What an alert over a window asks: its bold line.
        func boldLine(_ view: NSView) -> String? {
            if let field = view as? NSTextField, !field.stringValue.isEmpty,
               field.font?.fontDescriptor.symbolicTraits.contains(.bold) == true { return field.stringValue }
            return view.subviews.lazy.compactMap(boldLine).first
        }
        out["question"] = NSApp.windows.lazy.compactMap { $0.attachedSheet?.contentView.flatMap(boldLine) }.first ?? "none"
        // The sidebar: made once, however often it hides and shows, and
        // where drops land in it (nowhere while it's out of sight).
        out["sidebarsMade"] = "\(DebugLabels.made("sidebar"))"
        out["dropSidebar"] = TabDragSession.debugCurrent.map { session in
            session.sidebarFrame.isEmpty ? "none" : "x \(Int(session.sidebarFrame.minX)) width \(Int(session.sidebarFrame.width))"
        } ?? "no session"
        out["buttons"] = (window?.standardWindowButton(.closeButton)?.isHidden ?? true) ? "hidden" : "shown"
        return out
    }

    private static func describe(_ nodes: [PinnedNode], browser: Browser, depth: Int) -> [String] {
        let indent = String(repeating: ">", count: depth)
        return nodes.flatMap { node -> [String] in
            switch node {
            case .tab(let id):
                return [indent + (browser.tabs[id]?.displayTitle ?? "?")]
            case .folder(let folder):
                return [indent + "[\(folder.name)\(folder.isOpen ? "" : " closed")]"]
                    + describe(folder.children, browser: browser, depth: depth + 1)
            }
        }
    }

    private static func point(for label: String, fx: Double = 0.5, fy: Double = 0.5) throws -> NSPoint {
        guard let window, let content = window.contentView else { throw Failure("no window") }
        // Only what's in the window: the hidden sidebar is there, out of sight past its edge.
        let bounds = CGRect(origin: .zero, size: content.bounds.size)
        let onScreen = DebugLabels.frames.filter { $0.value.intersects(bounds) }
        guard let frame = onScreen[label] else {
            throw Failure("nothing labeled “\(label)” on screen; have: " + onScreen.keys.sorted().joined(separator: ", "))
        }
        let x = frame.minX + frame.width * fx
        let y = frame.minY + frame.height * fy
        return NSPoint(x: x, y: content.bounds.height - y)
    }

    // MARK: - The floating video window

    /// pip hover | click close|minimize|back|play|sound | tab | doubleclick | dragby DX DY |
    /// resize EDGE DX DY (EDGE: left, right, top, bottom, topleft, …) |
    /// place X Y W: the floating window, by hand. DY grows downward, as in
    /// `dragby`. Events go straight to that window (it never takes the keys).
    private static func pip(_ args: [String]) async throws {
        guard let panel = FloatWindow.shared.window as? FloatPanel else { throw Failure("nothing floats") }
        let surface = panel.surface
        func number(_ i: Int) throws -> Double {
            guard args.indices.contains(i), let value = Double(args[i]) else { throw Failure("pip \(args.first ?? "") needs a number at \(i + 1)") }
            return value
        }
        /// A point in the window (its own coordinates, y up) as fractions of its size.
        func spot(_ fx: Double, _ fy: Double) -> NSPoint {
            NSPoint(x: surface.bounds.width * fx, y: surface.bounds.height * fy)
        }
        func send(_ type: NSEvent.EventType, screen point: NSPoint, count: Int = 1) {
            eventNumber += 1
            guard let event = NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point), modifierFlags: [],
                                                 timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                 context: nil, eventNumber: eventNumber, clickCount: count,
                                                 pressure: type == .leftMouseUp ? 0 : 1) else { return }
            panel.sendEvent(event)
        }
        func drag(from local: NSPoint, by delta: CGVector) async throws {
            let start = panel.convertPoint(toScreen: local)
            send(.leftMouseDown, screen: start)
            try await Task.sleep(for: .milliseconds(60))
            for i in 1...20 {
                let t = Double(i) / 20
                send(.leftMouseDragged, screen: NSPoint(x: start.x + delta.dx * t, y: start.y + delta.dy * t))
                try await Task.sleep(for: .milliseconds(16))
            }
            send(.leftMouseUp, screen: NSPoint(x: start.x + delta.dx, y: start.y + delta.dy))
            try await Task.sleep(for: .milliseconds(250))
        }
        switch args.first {
        case "hover":
            surface.controls.show()
            try await Task.sleep(for: .milliseconds(300))
        case "click":
            let controls = surface.controls
            let buttons = ["close": controls.closeButton, "minimize": controls.minimizeButton, "back": controls.backButton,
                           "play": controls.playButton, "sound": controls.soundButton]
            guard args.count > 1, let button = buttons[args[1]] else { throw Failure("pip click close|minimize|back|play|sound") }
            controls.show()
            try await Task.sleep(for: .milliseconds(300))
            let center = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            send(.leftMouseDown, screen: panel.convertPoint(toScreen: center))
            try await Task.sleep(for: .milliseconds(40))
            send(.leftMouseUp, screen: panel.convertPoint(toScreen: center))
            try await Task.sleep(for: .milliseconds(400))
        case "tab":
            // A click on a minimized window's tab, the part left on screen.
            guard let side = FloatWindow.shared.minimizedSide else { throw Failure("not minimized") }
            let tab = FloatGeometry.tab / surface.bounds.width
            let point = panel.convertPoint(toScreen: spot(side == .left ? 1 - tab / 2 : tab / 2, 0.5))
            send(.leftMouseDown, screen: point)
            try await Task.sleep(for: .milliseconds(40))
            send(.leftMouseUp, screen: point)
            try await Task.sleep(for: .milliseconds(500))
        case "doubleclick":
            let point = panel.convertPoint(toScreen: spot(0.3, 0.3))
            for count in 1...2 {
                send(.leftMouseDown, screen: point, count: count)
                try await Task.sleep(for: .milliseconds(30))
                send(.leftMouseUp, screen: point, count: count)
                try await Task.sleep(for: .milliseconds(60))
            }
            try await Task.sleep(for: .milliseconds(400))
        case "dragby":
            try await drag(from: spot(0.3, 0.3), by: CGVector(dx: try number(1), dy: -(try number(2))))
        case "resize":
            guard args.count > 1 else { throw Failure("pip resize EDGE DX DY") }
            let w = surface.bounds.width, h = surface.bounds.height
            let points: [String: NSPoint] = [
                "left": NSPoint(x: 2, y: h / 2), "right": NSPoint(x: w - 2, y: h / 2),
                "top": NSPoint(x: w / 2, y: h - 2), "bottom": NSPoint(x: w / 2, y: 2),
                "topleft": NSPoint(x: 2, y: h - 2), "topright": NSPoint(x: w - 2, y: h - 2),
                "bottomleft": NSPoint(x: 2, y: 2), "bottomright": NSPoint(x: w - 2, y: 2),
            ]
            guard let start = points[args[1]] else { throw Failure("no edge “\(args[1])”") }
            try await drag(from: start, by: CGVector(dx: try number(2), dy: -(try number(3))))
        case "place":
            // place X Y W: its top left at X, Y from the top left of the screen it's on, W wide.
            guard let screen = panel.screen ?? TestScreen.screen ?? NSScreen.main else { throw Failure("no screen") }
            let width = try number(3), height = (width / FloatWindow.shared.aspect).rounded()
            let frame = NSRect(x: screen.frame.minX + (try number(1)), y: screen.frame.maxY - (try number(2)) - height,
                               width: width, height: height)
            panel.setFrame(frame, display: true)
            FloatWindow.shared.save()
        default:
            throw Failure("pip hover|click|tab|doubleclick|dragby|resize|place")
        }
    }

    // MARK: - Sending events

    private static func send(_ event: NSEvent) {
        guard let window else { return }
        if NSApp.keyWindow === window {
            // AppKit can discard synthetic key equivalents queued during
            // a drag. Give the key window's menus a chance to handle them.
            if event.type == .keyDown, Browser.front?.sidebarDragging == true,
               !event.modifierFlags.intersection([.command, .control]).isEmpty,
               NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
            // Into the app's queue, as the system delivers them, so views
            // that track the mouse in a loop of their own still see the rest.
            NSApp.postEvent(event, atStart: false)
            return
        }
        // Not the key window (Hop wasn't allowed to come forward): route the
        // way NSApplication would, so shortcuts still reach the menus.
        if event.type == .keyDown, !event.modifierFlags.intersection([.command, .control]).isEmpty {
            if window.performKeyEquivalent(with: event) { return }
            if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
        }
        window.sendEvent(event)
    }

    private static func key(_ combo: String, literal: Bool = false, pause: Bool = true, phases: [Bool] = [true, false]) async throws {
        guard let window else { throw Failure("no window") }
        var flags: NSEvent.ModifierFlags = []
        var name = combo
        if !literal {
            let parts = combo.split(separator: "+").map(String.init)
            name = parts.last ?? combo
            for part in parts.dropLast() {
                switch part.lowercased() {
                case "cmd": flags.insert(.command)
                case "shift": flags.insert(.shift)
                case "opt", "alt": flags.insert(.option)
                case "ctrl": flags.insert(.control)
                default: throw Failure("unknown modifier \(part)")
                }
            }
        }
        guard let (code, characters, special) = keyInfo(literal ? name : name.lowercased(), literal: literal) else {
            throw Failure("unknown key \(name)")
        }
        // During a drag macOS drops keys, and the drag looks for Escape itself (see TabDragSession).
        if code == 53, !literal, TabDragSession.debugCurrent?.isActive == true || TabDragSession.debugEscapeKey != nil {
            if phases.contains(true) { TabDragSession.debugEscapeKey = { true } }
            if phases.count == 2 { try await Task.sleep(for: .milliseconds(80)) }
            if phases.contains(false) { TabDragSession.debugEscapeKey = nil }
            return
        }
        // The Apple menu is in Hop's menu bar too: these would log you out
        // of the Mac running the test, or lock its screen.
        let session: [(String, NSEvent.ModifierFlags)] = [
            ("q", [.command, .shift]), ("q", [.command, .shift, .option]), ("q", [.command, .control]),
        ]
        if session.contains(where: { $0.0 == name.lowercased() && flags.intersection([.command, .shift, .option, .control]) == $0.1 }) {
            throw Failure("refusing \(combo): it's macOS's, for the whole session")
        }
        if special { flags.formUnion([.function, .numericPad]) }
        // A shortcut is made from the key itself, as the keyboard makes it, so
        // macOS works out its characters (and which menu item it means) the
        // way it does for a real press.
        if !literal, !flags.intersection([.command, .control, .option, .shift]).isEmpty {
            for down in phases {
                guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
                var cgFlags: CGEventFlags = []
                if flags.contains(.command) { cgFlags.insert(.maskCommand) }
                if flags.contains(.shift) { cgFlags.insert(.maskShift) }
                if flags.contains(.option) { cgFlags.insert(.maskAlternate) }
                if flags.contains(.control) { cgFlags.insert(.maskControl) }
                if special { cgFlags.insert(.maskSecondaryFn); cgFlags.insert(.maskNumericPad) }
                cg.flags = cgFlags
                if let event = NSEvent(cgEvent: cg) { send(event) }
            }
            try await Task.sleep(for: .milliseconds(pause ? 40 : 0))
            return
        }
        if literal, let first = name.first, first.isUppercase { flags.insert(.shift) }
        let shown = flags.contains(.shift) && !literal ? characters.uppercased() : characters
        let ignoring = literal ? characters.lowercased() : characters
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil,
                                               characters: shown, charactersIgnoringModifiers: ignoring,
                                               isARepeat: false, keyCode: code)
            else { throw Failure("couldn't make key event") }
            send(event)
        }
        if pause { try await Task.sleep(for: .milliseconds(40)) }
    }

    private static func keyInfo(_ name: String, literal: Bool) -> (UInt16, String, Bool)? {
        func function(_ value: Int) -> String { String(UnicodeScalar(value)!) }
        if !literal {
            switch name {
            case "return", "enter": return (36, "\r", false)
            case "escape", "esc": return (53, "\u{1b}", false)
            case "tab": return (48, "\t", false)
            case "delete", "backspace": return (51, "\u{7f}", false)
            case "space": return (49, " ", false)
            case "up": return (126, function(NSUpArrowFunctionKey), true)
            case "down": return (125, function(NSDownArrowFunctionKey), true)
            case "left": return (123, function(NSLeftArrowFunctionKey), true)
            case "right": return (124, function(NSRightArrowFunctionKey), true)
            case "end": return (119, function(NSEndFunctionKey), true)
            default: break
            }
        }
        guard name.count == 1, let character = name.first else { return nil }
        let codes: [Character: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
            "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
            "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34,
            "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46,
            ".": 47, " ": 49, "`": 50,
        ]
        return (codes[Character(character.lowercased())] ?? 0, String(character), false)
    }

    private static func mouse(_ type: NSEvent.EventType, at point: NSPoint, count: Int = 1, flags: NSEvent.ModifierFlags = [],
                              button: Int = 2, in other: NSWindow? = nil) {
        guard let window = other ?? window else { return }
        eventNumber += 1
        guard var event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil,
                                             eventNumber: eventNumber, clickCount: count,
                                             pressure: type == .leftMouseUp ? 0 : 1)
        else { return }
        // The middle button is button 2 (the side ones 3 and 4), which an event made this way doesn't say.
        if type == .otherMouseDown || type == .otherMouseUp, let cg = event.cgEvent {
            cg.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
            event = NSEvent(cgEvent: cg) ?? event
        }
        send(event)
    }

    /// The list in the window in front (the Library's, Settings' results).
    private static var list: NSTableView? {
        func find(_ view: NSView) -> NSTableView? { view as? NSTableView ?? view.subviews.lazy.compactMap(find).first }
        return window?.contentView.flatMap(find)
    }

    /// The menu `popup`, `hold` or `rightclick` opened, while it's open.
    private static weak var popUpMenu: NSMenu?

    /// The menu `press` opens from the view labeled `label`.
    private static func menu(of label: String, press: () async throws -> Void) async throws -> NSMenu {
        let watch = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            let menu = note.object as? NSMenu
            MainActor.assumeIsolated { popUpMenu = menu }
        }
        defer { NotificationCenter.default.removeObserver(watch) }
        popUpMenu = nil
        try await press()
        let deadline = ContinuousClock.now + .seconds(3)
        while popUpMenu == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        guard let menu = popUpMenu else { throw Failure("“\(label)” opened no menu") }
        return menu
    }

    /// Picks an item of an open menu by its title, which closes it.
    private static func pick(_ title: String, from menu: NSMenu) async throws {
        guard let index = menu.items.firstIndex(where: { $0.title == title }) else {
            menu.cancelTracking()
            throw Failure("the menu has no “\(title)”")
        }
        menu.performActionForItem(at: index)
        menu.cancelTracking()
        try await Task.sleep(for: .milliseconds(400))
    }

    private static func click(at point: NSPoint, count: Int) async throws {
        for n in 1...max(1, count) {
            mouse(.leftMouseDown, at: point, count: n)
            try await Task.sleep(for: .milliseconds(30))
            mouse(.leftMouseUp, at: point, count: n)
            try await Task.sleep(for: .milliseconds(60))
        }
        try await Task.sleep(for: .milliseconds(150))
    }

    /// Presses, moves in small steps the way a hand does, holds, and lets go.
    /// `target` is asked again at every step, since what's aimed at can move.
    private static func drag(from start: NSPoint, hold: Double, target: () throws -> NSPoint) async throws {
        mouse(.leftMouseDown, at: start)
        try await Task.sleep(for: .milliseconds(80))
        // Lift it first, as a hand does before aiming.
        var current = NSPoint(x: start.x, y: start.y - 6)
        mouse(.leftMouseDragged, at: current)
        try await Task.sleep(for: .milliseconds(250))
        let steps = 30
        for i in 1...steps {
            let end = try target()
            let remaining = Double(steps - i + 1)
            current = NSPoint(x: current.x + (end.x - current.x) / remaining, y: current.y + (end.y - current.y) / remaining)
            mouse(.leftMouseDragged, at: current)
            try await Task.sleep(for: .milliseconds(20))
        }
        // Settle on where the target ended up once things stopped moving.
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(150))
            current = try target()
            mouse(.leftMouseDragged, at: current)
        }
        try await Task.sleep(for: .seconds(hold))
        mouse(.leftMouseUp, at: current)
        try await Task.sleep(for: .milliseconds(400))
    }

    private static func tokenize(_ line: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quoted = false
        var hasWord = false
        for character in line {
            if character == "\"" {
                quoted.toggle()
                hasWord = true
            } else if character == " ", !quoted {
                if hasWord { words.append(current) }
                current = ""
                hasWord = false
            } else {
                current.append(character)
                hasWord = true
            }
        }
        if hasWord { words.append(current) }
        return words
    }
}
#endif

#if DEBUG
extension Browser {
    /// A tab by its title, or by the start of it (pages rename themselves as they load).
    func debugTab(_ title: String) -> BrowserTab? {
        tabs.values.first { $0.displayTitle == title } ?? tabs.values.first { $0.displayTitle.hasPrefix(title) }
    }
}
#endif

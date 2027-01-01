import AppKit
import SwiftUI
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// The list on Back and Forward, the press that opens it, and ⌥-clicking Reload.
    @MainActor @Suite(.serialized) struct BackForwardListTests {
        init() { _ = Scratch.folder }

        /// Answers any address with a page titled after its path, and keeps what was asked.
        private nonisolated final class Site: @unchecked Sendable {
            private let listener: LoopbackListener
            private let lock = NSLock()
            private var asked: [String] = []

            init() throws {
                listener = try LoopbackListener()
                listener.start(on: DispatchQueue(label: "sh.amr.hop.tests.back-forward", attributes: .concurrent)) { [weak self] client in
                    defer { Darwin.close(client) }
                    var buffer = [UInt8](repeating: 0, count: 8192)
                    let request = String(decoding: buffer[0..<max(0, Darwin.read(client, &buffer, buffer.count))], as: UTF8.self)
                    guard let self, let path = request.split(separator: " ").dropFirst().first else { return }
                    lock.withLock { self.asked.append(request.lowercased()) }
                    let title = path == "/untitled" ? "" : "<title>Page \(path.dropFirst())</title>"
                    let body = "<!doctype html>\(title)<p>\(path)</p>"
                    let answer = Array(("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nCache-Control: max-age=600\r\n"
                        + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)").utf8)
                    _ = Darwin.write(client, answer, answer.count)
                }
            }

            func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port)/\(path)")! }
            func requests(for path: String) -> [String] { lock.withLock { asked.filter { $0.hasPrefix("get /\(path) ") } } }
            func stop() { listener.stop() }
        }

        private func until(_ met: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(15)
            while !met() {
                guard ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        /// Opens each page in turn, so the tab ends on the last. The one it was made
        /// with is only waited for: Hop loads that itself, perhaps a moment later.
        private func visit(_ paths: [String], of site: Site, in tab: BrowserTab) async throws {
            let webView = try #require(tab.webView)
            for path in paths {
                if tab.url != site.url(path) { webView.load(URLRequest(url: site.url(path))) }
                try #require(await until { webView.url == site.url(path) && !webView.isLoading })
            }
        }

        /// Until a press begun before this would have been held long enough: a timer
        /// set later on the same run loop fires after the press's own.
        private func holdTimePasses() async {
            await withCheckedContinuation { done in
                RunLoop.main.add(Timer(timeInterval: PressView.holdTime + 0.05, repeats: false) { _ in done.resume() }, forMode: .common)
            }
        }

        private func titles(_ entries: [ActionMenu.Entry]) -> [String] {
            entries.compactMap { if case .item(let title, _, _, _, _) = $0 { title } else { nil } }
        }

        private func choose(_ title: String, from entries: [ActionMenu.Entry]) throws {
            for case .item(title, _, _, _, let action) in entries { return action() }
            Issue.record("no \(title) in \(titles(entries))")
        }

        @Test func pagesAreListedNearestFirstAndChoosingOneGoesStraightThere() async throws {
            let site = try Site(), browser = Scratch.browser()
            defer { site.stop(); browser.teardownForTests() }
            let tab = browser.newTab(site.url("1"))
            try await visit(["1", "untitled", "3", "4"], of: site, in: tab)

            let untitled = URLInput.display(site.url("untitled"))
            #expect(titles(browser.pageEntries(forward: false)) == ["Page 3", untitled, "Page 1"])
            #expect(browser.pageEntries(forward: true).isEmpty)

            try choose("Page 1", from: browser.pageEntries(forward: false))
            #expect(await until { tab.webView?.url == site.url("1") && tab.webView?.isLoading == false })
            #expect(browser.pageEntries(forward: false).isEmpty)
            #expect(titles(browser.pageEntries(forward: true)) == [untitled, "Page 3", "Page 4"])
        }

        @Test func aLongHistoryAndALongTitleAreCutShort() async throws {
            let site = try Site(), browser = Scratch.browser()
            defer { site.stop(); browser.teardownForTests() }
            let long = String(repeating: "x", count: 200)
            let tab = browser.newTab(site.url("1"))
            try await visit((1...14).map(String.init) + [long, "end"], of: site, in: tab)
            let listed = titles(browser.pageEntries(forward: false))
            #expect(listed.count == 12)
            #expect(listed.first?.count == 60 && listed.first?.hasSuffix("…") == true)
            #expect(listed.last == "Page 4")
        }

        /// macOS hides a menu item's image unless the item says otherwise.
        @Test func pagesShowTheirIconsAndOtherMenusStayAsTheyWere() async throws {
            let site = try Site(), browser = Scratch.browser()
            defer { site.stop(); browser.teardownForTests() }
            let tab = browser.newTab(site.url("1"))
            try await visit(["1", "2", "3"], of: site, in: tab)
            let pages = ActionMenu.menu(of: browser.pageEntries(forward: false)).menu.items
            #expect(pages.map(\.title) == ["Page 2", "Page 1"])
            #expect(pages.allSatisfy { $0.image != nil && $0.preferredImageVisibility == .visible })

            let others = ActionMenu.menu(of: [.item("Swap Panes") {}, .divider, .item("Copy Link", enabled: false) {}]).menu.items
            #expect(others.allSatisfy { $0.image == nil && $0.preferredImageVisibility == .automatic })
        }

        @Test func aTabThatSleptListsItsSavedPages() async throws {
            let site = try Site(), browser = Scratch.browser()
            defer { site.stop(); browser.teardownForTests() }
            let tab = browser.newTab(site.url("1"))
            try await visit(["1", "2", "3"], of: site, in: tab)
            browser.sleep(tab)
            #expect(browser.pageEntries(forward: false).isEmpty)
            browser.wake(tab)
            try #require(await until { tab.canGoBack && tab.webView?.isLoading == false })
            #expect(titles(browser.pageEntries(forward: false)) == ["Page 2", "Page 1"])
            try choose("Page 1", from: browser.pageEntries(forward: false))
            #expect(await until { tab.webView?.url == site.url("1") })
        }

        @Test func theListIsThePageTheButtonsActOn() async throws {
            let site = try Site(), browser = Scratch.browser()
            defer { site.stop(); browser.teardownForTests() }
            let left = browser.newTab(site.url("left"))
            try await visit(["left", "left2"], of: site, in: left)
            let right = browser.newTab(site.url("right"))
            try await visit(["right", "right2"], of: site, in: right)

            // A split: the pane you're in.
            browser.openInSplit(left, beside: right)
            #expect(titles(browser.pageEntries(forward: false)) == ["Page left"])
            browser.focusPane(right)
            let ofTheTab = browser.pageEntries(forward: false)
            #expect(titles(ofTheTab) == ["Page right"])

            // A peek over it.
            browser.peek(site.url("peek"), from: right)
            let peek = try #require(browser.peek)
            try await visit(["peek", "peek2"], of: site, in: peek)
            #expect(titles(browser.pageEntries(forward: false)) == ["Page peek"])

            // A Little Hop window in front of both.
            let id = browser.openLittle(site.url("little"))
            browser.activeLittleID = id
            let little = try #require(browser.littleTab(id))
            try await visit(["little", "little2"], of: site, in: little)
            #expect(titles(browser.pageEntries(forward: false)) == ["Page little"])

            // A list from before the page in front changed goes nowhere.
            try choose("Page right", from: ofTheTab)
            // The page answers only once anything asked of it before has begun.
            _ = try await little.webView?.evaluateJavaScript("1")
            #expect(little.webView?.url == site.url("little2") && little.webView?.isLoading == false)
            #expect(titles(browser.pageEntries(forward: false)) == ["Page little"])
            browser.activeLittleID = nil
            browser.closePeek()
            #expect(right.webView?.url == site.url("right2") && right.webView?.isLoading == false)
            #expect(titles(browser.pageEntries(forward: false)) == ["Page right"])
        }

        @Test func aPrivateWindowListsItsOwnPages() async throws {
            let site = try Site(), browser = Browser.makePrivate(settings: AppSettings())
            defer { site.stop(); browser.teardownForTests() }
            let tab = browser.newTab(site.url("1"))
            try await visit(["1", "2"], of: site, in: tab)
            #expect(titles(browser.pageEntries(forward: false)) == ["Page 1"])
        }

        // MARK: The press

        /// A button-sized press area in a window, and what it did.
        private final class Press {
            let view = PressView(frame: NSRect(x: 20, y: 20, width: 26, height: 26))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
            var did: [String] = []

            init() {
                window.isReleasedWhenClosed = false
                window.contentView?.addSubview(view)
                // AppKit only hands presses to a window on screen: clear, and out of the way.
                window.alphaValue = 0
                window.orderBack(nil)
                view.onClick = { [unowned self] in did.append("click") }
                view.onMenu = { [unowned self] in did.append("menu") }
            }

            func close() { window.close() }

            func send(_ type: NSEvent.EventType, x: Double = 33, flags: NSEvent.ModifierFlags = []) throws {
                window.sendEvent(try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: 33), modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)))
            }
        }

        @Test func aClickActsAsItLetsGoAndNeverOpensTheMenu() async throws {
            let press = Press()
            defer { press.close() }
            // The first click in a window that isn't in front counts too.
            #expect(press.view.acceptsFirstMouse(for: nil))
            try press.send(.leftMouseDown)
            #expect(press.did.isEmpty)
            try press.send(.leftMouseUp)
            #expect(press.did == ["click"])
            // Let go somewhere else, it's called off.
            try press.send(.leftMouseDown)
            try press.send(.leftMouseUp, x: 90)
            await holdTimePasses()
            #expect(press.did == ["click"])
        }

        @Test func draggingOffCallsThePressOff() async throws {
            let press = Press()
            defer { press.close() }
            var pressed: [Bool] = []
            press.view.onPress = { pressed.append($0) }
            try press.send(.leftMouseDown)
            try press.send(.leftMouseDragged, x: 90)
            #expect(pressed == [true, false])
            await holdTimePasses()
            #expect(press.did.isEmpty)
            // Back over it, letting go clicks, as on any button.
            try press.send(.leftMouseDragged)
            try press.send(.leftMouseUp)
            #expect(press.did == ["click"])
        }

        @Test func holdingOrRightClickingOpensTheMenuInstead() async throws {
            let press = Press()
            defer { press.close() }
            try press.send(.leftMouseDown)
            #expect(await until { press.did == ["menu"] })
            try press.send(.leftMouseUp)
            #expect(press.did == ["menu"])
            try press.send(.rightMouseDown)
            #expect(press.did == ["menu", "menu"])
            try press.send(.leftMouseDown, flags: .control)
            try press.send(.leftMouseUp, flags: .control)
            #expect(press.did == ["menu", "menu", "menu"])
            // With nowhere to go, the press isn't its own.
            press.view.enabled = false
            #expect(press.view.hitTest(NSPoint(x: 33, y: 33)) == nil)
        }

        /// VoiceOver finds one button, which it presses, or opens the menu of.
        @Test func voiceOverReachesTheClickAndTheMenu() async throws {
            var did: [String] = []
            let host = NSHostingView(rootView: SidebarIconButton(symbol: "chevron.left", help: "Back (⌘[)", menu: { did.append("menu"); return [] }) {
                did.append("click")
            })
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 60, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            // SwiftUI describes its views only once something like VoiceOver asks.
            func setListening(_ on: Bool) {
                NSApp.perform(Selector(("accessibilitySetValue:forAttribute:")), with: on as NSNumber, with: "AXEnhancedUserInterface")
            }
            setListening(true)
            defer { setListening(false) }
            // Its elements answer to the protocol's methods without adopting it.
            func buttons(in element: AnyObject) -> [AnyObject] {
                let inside = (element.accessibilityChildren?() ?? []).flatMap { buttons(in: $0 as AnyObject) }
                return (element.accessibilityRole?() == .button ? [element] : []) + inside
            }
            try #require(await until { !buttons(in: host).isEmpty })
            let found = buttons(in: host)
            #expect(found.map { $0.accessibilityLabel?() } == ["Back (⌘[)"])
            #expect(found[0].accessibilityPerformPress?() == true)
            #expect(found[0].accessibilityPerformShowMenu?() == true)
            #expect(did == ["click", "menu"])
        }

        /// The sidebar's button itself, with real presses in its middle.
        @Test func theButtonTakesItsPresses() async throws {
            var did: [String] = []
            for disabled in [false, true] {
                let host = NSHostingView(rootView: SidebarIconButton(symbol: "chevron.left", disabled: disabled, menu: { did.append("menu"); return [] }) {
                    did.append("click")
                })
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 60, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                window.alphaValue = 0
                window.orderBack(nil)
                defer { window.close() }
                host.layoutSubtreeIfNeeded()
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp, .rightMouseDown] {
                    window.sendEvent(try #require(NSEvent.mouseEvent(
                        with: type, location: NSPoint(x: 30, y: 30), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                }
                #expect(did == ["click", "menu"])
            }
        }

        // MARK: Reload

        @Test func optionClickingReloadSkipsTheCache() async throws {
            let site = try Site(), browser = Scratch.browser()
            defer { site.stop(); browser.teardownForTests() }
            let tab = browser.newTab(site.url("1"))
            try await visit(["1"], of: site, in: tab)
            // Plain, and as VoiceOver presses it.
            for (count, flags) in [NSEvent.ModifierFlags(), [.control, .option]].enumerated() {
                browser.reloadClicked(with: flags)
                try #require(await until { site.requests(for: "1").count == count + 2 && tab.webView?.isLoading == false })
                #expect(site.requests(for: "1").last?.contains("no-cache") == false)
            }
            browser.reloadClicked(with: [.option, .capsLock])
            try #require(await until { site.requests(for: "1").count == 4 })
            #expect(site.requests(for: "1").last?.contains("cache-control: no-cache") == true)
        }
    }
}

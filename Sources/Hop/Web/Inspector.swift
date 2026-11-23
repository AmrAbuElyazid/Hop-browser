// Adapted from Search (https://github.com/driceroland/Search), Inspector.swift.
// Copyright (c) 2026 Office Commun. MIT License; see THIRD_PARTY_NOTICES.md.

import AppKit
import WebKit

// WebKit's own Web Inspector, for the tab in front: from the Develop menu,
// or Inspect Element in a page's right-click menu. The keys are Chrome's and
// Arc's: ⌥⌘I the inspector, ⌥⌘J the console, ⌥⌘C pick an element.
//
// WebKit offers its inspector only through names outside its public
// interface, so each is asked for before it's used; a WebKit without them
// leaves the menu doing nothing rather than Hop falling over.

extension Browser {
    /// ⌥⌘I: shows the inspector, or puts it away.
    func toggleInspector() {
        guard let inspector = inspector() else { return }
        send(inspector, Self.isVisible(inspector) ? "close" : "show")
    }

    /// ⌥⌘J: the inspector, at its console.
    func showConsole() {
        guard let inspector = inspector() else { return }
        send(inspector, "showConsole")
    }

    /// ⌥⌘C: the inspector, and the next click on the page picks what it shows.
    func inspectElement() {
        guard let inspector = inspector() else { return }
        if !Self.isVisible(inspector) { send(inspector, "show") }
        send(inspector, "toggleElementSelection")
    }

    /// The inspector for the page in front; none for an empty or sleeping tab.
    func inspector() -> NSObject? {
        guard let webView = pageTab?.webView else { return nil }
        return Self.inspector(of: webView)
    }

    static func inspector(of webView: WKWebView) -> NSObject? {
        let get = NSSelectorFromString("_inspector")
        guard webView.responds(to: get) else { return nil }
        return webView.perform(get)?.takeUnretainedValue() as? NSObject
    }

    static func isVisible(_ inspector: NSObject) -> Bool {
        let selector = NSSelectorFromString("isVisible")
        guard inspector.responds(to: selector) else { return false }
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(inspector.method(for: selector), to: Getter.self)(inspector, selector)
    }

    private func send(_ inspector: NSObject, _ name: String) {
        let selector = NSSelectorFromString(name)
        guard inspector.responds(to: selector) else { return }
        inspector.perform(selector)
    }
}

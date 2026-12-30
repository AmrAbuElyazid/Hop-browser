import AppKit
import SwiftUI
import WebKit

/// A button that also has a menu: a click acts as it lets go, as any button
/// does, while holding it, right-clicking it or VoiceOver's Open Menu shows
/// the menu. SwiftUI's own Menu can't: its items are made ahead, and the list
/// of pages changes without anything telling the view.
struct HoldMenu: ViewModifier {
    let disabled: Bool
    let click: () -> Void
    let entries: () -> [ActionMenu.Entry]
    @State private var pressed = false
    @State private var anchor = Anchor()

    /// Where the menu opens.
    final class Anchor { weak var view: NSView? }

    func body(content: Content) -> some View {
        content
            .accessibilityAction(.showMenu, showMenu)
            .overlay(PressArea(anchor: anchor, enabled: !disabled, click: click, menu: showMenu) { pressed = $0 })
            .animation(pressed ? Motion.quick : Motion.pop) { view in
                view.scaleEffect(Motion.giveScale(pressed: pressed, depth: Motion.Give.icon))
            }
    }

    private func showMenu() {
        let entries = entries()
        guard !entries.isEmpty, let view = anchor.view, view.window != nil else { return }
        ActionMenu.popUp(entries, under: view)
    }
}

private struct PressArea: NSViewRepresentable {
    let anchor: HoldMenu.Anchor
    let enabled: Bool
    let click: () -> Void
    let menu: () -> Void
    let pressed: (Bool) -> Void

    func makeNSView(context: Context) -> PressView {
        let view = PressView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: PressView, context: Context) {
        view.enabled = enabled
        view.onClick = click
        view.onMenu = menu
        view.onPress = pressed
    }
}

/// Takes the mouse for the button under it.
final class PressView: NSView {
    static let holdTime = 0.4

    var enabled = true
    var onClick: () -> Void = {}
    var onMenu: () -> Void = {}
    var onPress: (Bool) -> Void = { _ in }
    private var holding = false

    override var mouseDownCanMoveWindow: Bool { false }
    /// A click in a window that isn't in front counts, as on SwiftUI's buttons.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { enabled ? super.hitTest(point) : nil }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return onMenu() }
        holding = true
        onPress(true)
        perform(#selector(held), with: nil, afterDelay: Self.holdTime, inModes: [.common])
    }

    /// Off the button, it won't open the menu; back over it, it can still click.
    override func mouseDragged(with event: NSEvent) {
        guard holding else { return }
        let inside = isOver(event)
        if !inside { NSObject.cancelPreviousPerformRequests(withTarget: self) }
        onPress(inside)
    }

    override func mouseUp(with event: NSEvent) {
        guard holding else { return }
        letGo()
        if isOver(event) { onClick() }
    }

    private func isOver(_ event: NSEvent) -> Bool { bounds.contains(convert(event.locationInWindow, from: nil)) }

    override func rightMouseDown(with event: NSEvent) { onMenu() }

    /// The menu takes the rest of the press: this view never hears it end.
    @objc private func held() {
        // Hop was busy and the click is already over, only not heard yet. (Asked
        // in a test, which doesn't run the app, this would end the test's run loop.)
        if NSApp.isRunning, window?.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false) != nil { return }
        holding = false
        onMenu()
        onPress(false)
    }

    private func letGo() {
        NSObject.cancelPreviousPerformRequests(withTarget: self)
        holding = false
        onPress(false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, holding { letGo() }
    }
}

extension Browser {
    /// What Back or Forward lists: the pages that way, nearest first.
    func pageEntries(forward: Bool) -> [ActionMenu.Entry] {
        pages(forward: forward).map { item in
            var title = item.title ?? ""
            if title.isEmpty { title = URLInput.display(item.url) }
            // A menu is as wide as its longest item.
            if title.count > 60 { title = title.prefix(59) + "…" }
            let icon = item.url.host().flatMap(Favicons.cached)?.copy() as? NSImage
                ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
            icon?.size = NSSize(width: 16, height: 16)
            return .item(title, image: icon) { [weak self] in self?.go(to: item) }
        }
    }
}

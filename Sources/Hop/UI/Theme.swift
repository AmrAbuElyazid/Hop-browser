import AppKit
import SwiftUI
import WebKit

extension SpaceTint {
    var color: Color {
        switch self {
        case .blue: Color(red: 0.24, green: 0.48, blue: 0.96)
        case .purple: Color(red: 0.55, green: 0.36, blue: 0.93)
        case .pink: Color(red: 0.93, green: 0.36, blue: 0.62)
        case .red: Color(red: 0.92, green: 0.30, blue: 0.27)
        case .orange: Color(red: 0.96, green: 0.56, blue: 0.20)
        case .yellow: Color(red: 0.93, green: 0.76, blue: 0.20)
        case .green: Color(red: 0.25, green: 0.72, blue: 0.42)
        case .teal: Color(red: 0.18, green: 0.68, blue: 0.72)
        case .graphite: Color(red: 0.50, green: 0.52, blue: 0.56)
        }
    }

    var name: String { rawValue.capitalized }

    private static var menuDotCache: [SpaceTint: NSImage] = [:]

    /// A non-template colored dot for menus and command rows (AppKit menus
    /// render template images in monochrome). Cached once per tint.
    var menuDotImage: NSImage {
        if let cached = Self.menuDotCache[self] { return cached }
        let size = NSSize(width: 10, height: 10)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor(self.color).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        Self.menuDotCache[self] = image
        return image
    }
}

/// The desktop showing through, as in a Mac sidebar — using a 4-pane cutout
/// (`GlassPanes`) around the settled opaque page card to eliminate ~92% of
/// WindowServer's per-frame behind-window GPU blur while scrolling or watching
/// video (adapted from Search, Glass.swift).
struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> GlassPanes { GlassPanes() }

    func updateNSView(_ view: GlassPanes, context: Context) {
        view.unsettle()
    }
}

/// Four behind-window `NSVisualEffectView` panes arranged around a cutout hole
/// well inside the settled opaque single-pane `WebHost`. Goes whole immediately
/// whenever anything moves (resize, sidebar slide, space/tab switch, split) and
/// re-cuts once the window has settled for `calm` seconds.
final class GlassPanes: NSView {
    static let inset: CGFloat = 16
    static let calm: TimeInterval = 0.3

    private let panes = (0..<4).map { _ in GlassPanes.makePane() }
    private var settleTicket = 0
    private(set) var hole: CGRect?
    private static let all = NSHashTable<GlassPanes>.weakObjects()

    static func makePane() -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        // Keep glass alive when unfocused so the window doesn't flash flat grey.
        view.state = .active
        return view
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for pane in panes { addSubview(pane) }
        Self.all.add(self)
        whole()
    }

    required init?(coder: NSCoder) { fatalError("GlassPanes is made in code") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func unsettle(_ window: NSWindow?) {
        guard let window else { return }
        for glass in all.allObjects where glass.window === window { glass.unsettle() }
    }

    func unsettle() {
        settleTicket += 1
        whole()
        let ticket = settleTicket
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.calm) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, ticket == self.settleTicket else { return }
                self.cut()
            }
        }
    }

    override func layout() {
        super.layout()
        unsettle()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        unsettle()
    }

    private func whole() {
        hole = nil
        panes[0].frame = bounds
        for pane in panes.dropFirst() { pane.frame = .zero }
    }

    #if DEBUG
    func cutNowForTests() { cut() }
    #endif

    private func cut() {
        guard let found = Self.opaquePage(in: window, under: self) else { whole(); return }
        let rect = found.insetBy(dx: Self.inset, dy: Self.inset).intersection(bounds)
        guard rect.width > 40, rect.height > 40 else { whole(); return }
        hole = rect
        // Top and bottom span full width; left and right sit between them.
        panes[0].frame = CGRect(x: 0, y: 0, width: bounds.width, height: rect.minY)
        panes[1].frame = CGRect(x: 0, y: rect.maxY, width: bounds.width, height: bounds.height - rect.maxY)
        panes[2].frame = CGRect(x: 0, y: rect.minY, width: rect.minX, height: rect.height)
        panes[3].frame = CGRect(x: rect.maxX, y: rect.minY, width: bounds.width - rect.maxX, height: rect.height)
    }

    static func opaquePage(in window: NSWindow?, under view: NSView) -> CGRect? {
        guard let window, !window.styleMask.contains(.fullScreen), let content = window.contentView,
              let mine = view.layer else { return nil }
        var hosts: [WebHost] = []
        func walk(_ v: NSView) {
            if let host = v as? WebHost {
                if !host.isHidden, host.alphaValue >= 1, host.frame.width > 0, host.frame.height > 0 {
                    hosts.append(host)
                }
                return
            }
            for sub in v.subviews { walk(sub) }
        }
        walk(content)
        // Only cut a hole for a single settled opaque pane (never Split View or empty state).
        guard hosts.count == 1, let host = hosts.first, !host.isHiddenOrHasHiddenAncestor,
              let hostLayer = host.layer else { return nil }
        let pages = host.subviews.compactMap { $0 as? WKWebView }.filter { !$0.isHidden && $0.alphaValue >= 1 }
        guard let page = pages.last, page.frame.contains(host.bounds.insetBy(dx: 1, dy: 1)) else { return nil }
        let drawsBackground: Bool
        if page.responds(to: NSSelectorFromString("_drawsBackground")) || page.responds(to: NSSelectorFromString("drawsBackground")) {
            drawsBackground = (page.value(forKey: "drawsBackground") as? Bool) != false
        } else {
            drawsBackground = true
        }
        guard drawsBackground else { return nil }
        var layer: CALayer? = hostLayer
        while let at = layer {
            if at.opacity < 1 || at.isHidden { return nil }
            layer = at.superlayer
        }
        return mine.convert(hostLayer.bounds, from: hostLayer)
    }
}

/// The window behind everything: translucent, tinted with the space's color.
struct SpaceBackdrop: View {
    let tint: SpaceTint
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            VisualEffectBackground()
            let dark = scheme == .dark
            (dark ? Color(red: 0.09, green: 0.11, blue: 0.16) : Color.white).opacity(dark ? 0.60 : 0.43)
            LinearGradient(colors: [tint.color.opacity(dark ? 0.26 : 0.20), tint.color.opacity(0.055),
                                    tint.color.opacity(0.13)], startPoint: .top, endPoint: .bottom)
            Grain()
        }
        .animation(.easeInOut(duration: 0.3), value: tint)
    }
}

struct SidebarIconButton: View {
    let symbol: String
    var help: String = ""
    var disabled = false
    /// What holding or right-clicking it shows.
    var menu: (() -> [ActionMenu.Entry])?
    let action: () -> Void

    var body: some View {
        Group {
            if let menu {
                button.modifier(HoldMenu(disabled: disabled, click: action, entries: menu))
            } else {
                button
            }
        }
        .modifier(IconButtonChrome(disabled: disabled))
        .help(help)
        .accessibilityLabel(help)
    }

    private var button: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
    }
}

/// The small buttons inside a row (pin, close, mute).
struct RowButton: View {
    let symbol: String
    var help: String = ""
    var tint: Color? = nil
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableIconStyle(scale: Motion.Give.icon))
        .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.primary.opacity(hovering ? 0.1 : 0)))
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A sidebar row's highlight: selected, hovered, or a folder a drag is over.
struct RowBackground: View {
    @Environment(\.colorScheme) private var scheme
    var selected: Bool
    var hovering: Bool
    var targeted = false

    var body: some View {
        let dark = scheme == .dark
        let fill = selected ? (dark ? 0.16 : 0.62) : hovering ? (dark ? 0.08 : 0.28) : 0
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.white.opacity(fill))
            .shadow(color: .black.opacity(selected && !dark ? 0.06 : 0), radius: 1, y: 0.5)
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(targeted ? 0.85 : 0), lineWidth: 1.5))
    }
}

/// The single gliding selection highlight behind the active sidebar row.
struct SelectionPill: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let dark = scheme == .dark
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.white.opacity(dark ? 0.16 : 0.8))
            .shadow(color: .black.opacity(dark ? 0 : 0.07), radius: 2, y: 1)
            .overlay {
                if contrast == .increased {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.35), lineWidth: 1)
                } else if dark {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
                }
            }
            .allowsHitTesting(false)
    }
}

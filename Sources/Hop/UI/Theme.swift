import AppKit
import SwiftUI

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

    /// A non-template colored dot for menus and command rows (AppKit menus
    /// render template images in monochrome).
    var menuDotImage: NSImage {
        let size = NSSize(width: 10, height: 10)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor(self.color).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// The desktop showing through, as in a Mac sidebar.
struct VisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// The window behind everything: translucent, tinted with the space's color.
struct SpaceBackdrop: View {
    let tint: SpaceTint

    var body: some View {
        ZStack {
            VisualEffectBackground()
            LinearGradient(colors: [tint.color.opacity(0.34), tint.color.opacity(0.14)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
        .animation(.easeInOut(duration: 0.25), value: tint)
    }
}

struct SidebarIconButton: View {
    let symbol: String
    var help: String = ""
    var disabled = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? .tertiary : .secondary)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.primary.opacity(hovering && !disabled ? 0.08 : 0)))
        .onHover { hovering = $0 }
        .disabled(disabled)
        .help(help)
    }
}

/// The small buttons inside a row (close, back to pinned page, mute).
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
        .buttonStyle(.plain)
        .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color.primary.opacity(hovering ? 0.1 : 0)))
        .onHover { hovering = $0 }
        .help(help)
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

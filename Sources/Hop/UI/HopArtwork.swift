import SwiftUI

/// The start page and space editor share a trail drawn at the destination
/// size. The left bank stays clear for the space editor's title.
struct HopLandscape: View {
    let tint: Color
    @Environment(\.colorScheme) private var scheme

    static func sky(dark: Bool) -> Color {
        dark ? Color(red: 0.10, green: 0.12, blue: 0.22) : Color(red: 0.93, green: 0.96, blue: 1)
    }

    var body: some View {
        let dark = scheme == .dark
        Canvas { canvas, size in
            let w = size.width, h = size.height
            let bounds = Path(CGRect(origin: .zero, size: size))
            let ink = Color(red: 0.09, green: 0.12, blue: 0.29)
            canvas.fill(bounds, with: .color(Self.sky(dark: dark)))
            canvas.fill(bounds, with: .radialGradient(
                Gradient(colors: [tint.opacity(dark ? 0.60 : 0.44), tint.opacity(0)]),
                center: CGPoint(x: w * 0.82, y: h * 0.8), startRadius: 0, endRadius: h * 1.6))

            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * w, y: y * h) }
            func disc(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: Color) {
                let r = radius * h
                let rect = CGRect(x: x * w - r, y: y * h - r, width: r * 2, height: r * 2)
                canvas.fill(Path(ellipseIn: rect), with: .color(color))
            }
            disc(0.83, 0.45, 0.34, .white.opacity(0.06))
            disc(0.83, 0.45, 0.26, .white.opacity(0.11))
            disc(0.83, 0.45, 0.195, dark ? Color(red: 1, green: 0.89, blue: 0.68) : Color(red: 1, green: 0.75, blue: 0.39))

            for (x, y) in [(0.43, 0.32), (0.50, 0.64), (0.57, 0.19), (0.73, 0.39), (0.94, 0.21)] {
                let center = point(x, y)
                let star = Path { path in
                    path.move(to: center.applying(.init(translationX: -2, y: 0)))
                    path.addLine(to: center.applying(.init(translationX: 2, y: 0)))
                    path.move(to: center.applying(.init(translationX: 0, y: -2)))
                    path.addLine(to: center.applying(.init(translationX: 0, y: 2)))
                }
                canvas.stroke(star, with: .color(.white.opacity(0.75)), lineWidth: 1)
            }

            // Three ridgelines, each closer and darker than the last.
            func ridge(_ start: CGFloat, _ end: CGFloat, _ c1: CGPoint, _ c2: CGPoint, _ shade: Double) {
                var path = Path()
                path.move(to: point(0, start))
                path.addCurve(to: point(1, end), control1: c1, control2: c2)
                path.addLine(to: point(1, 1))
                path.addLine(to: point(0, 1))
                path.closeSubpath()
                canvas.fill(path, with: .color(tint))
                canvas.fill(path, with: .color(ink.opacity(shade)))
            }
            ridge(1.32, 0.39, point(0.66, 1.04), point(0.69, 0.34), 0.12)
            ridge(1.18, 0.82, point(0.59, 1.11), point(0.46, 0.31), 0.36)
            ridge(1.03, 0.53, point(0.84, 0.99), point(0.79, 0.95), 0.66)

            let trail = Path { path in
                path.move(to: point(0.36, 0.91))
                path.addQuadCurve(to: point(0.44, 0.85), control: point(0.40, 0.56))
                path.addQuadCurve(to: point(0.56, 0.72), control: point(0.49, 0.12))
                path.addQuadCurve(to: point(0.67, 0.21), control: point(0.60, 0.15))
            }
            let trailColor = dark ? Color.white : ink
            canvas.stroke(trail, with: .color(trailColor.opacity(0.68)),
                          style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [1, 5]))
            disc(0.67, 0.21, 0.053, trailColor)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Shortcut hints follow edits in Settings and disappear when unassigned.
struct KeyHint: View {
    let text: String

    var body: some View {
        if !text.isEmpty {
            Text(text)
                .font(.system(size: 11, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(.primary.opacity(0.055), in: .rect(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.09), lineWidth: 0.5))
        }
    }
}

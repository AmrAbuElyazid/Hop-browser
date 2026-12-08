import AppKit
import QuartzCore
import SwiftUI

/// Core Animation spinning arc for per-row and per-tile loading feedback.
/// Runs entirely on the render server (zero per-frame SwiftUI invalidation) and
/// keeps spinning under Reduce Motion as an active progress indicator.
struct LoadingRing: NSViewRepresentable {
    var size: CGFloat = 12

    func makeNSView(context: Context) -> LoadingRingView {
        LoadingRingView()
    }

    func updateNSView(_ nsView: LoadingRingView, context: Context) {
        nsView.ensureSpinning()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LoadingRingView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }

    final class LoadingRingView: NSView {
        private let ring = CAShapeLayer()
        private static let spinKey = "hop.loadingRing.spin"
        private static let strokeWidth: CGFloat = 1.4

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.masksToBounds = false
            ring.fillColor = nil
            ring.lineWidth = Self.strokeWidth
            ring.lineCap = .round
            ring.strokeStart = 0
            ring.strokeEnd = 0.78
            ring.actions = [
                "bounds": NSNull(),
                "position": NSNull(),
                "path": NSNull(),
                "strokeColor": NSNull(),
            ]
            layer?.addSublayer(ring)
            resolveColor()
        }

        required init?(coder: NSCoder) { fatalError("LoadingRingView is made in code") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let inset = Self.strokeWidth / 2
            let rect = bounds.insetBy(dx: inset, dy: inset)
            ring.bounds = bounds
            ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
            if rect.width > 0, rect.height > 0 {
                ring.path = CGPath(ellipseIn: rect, transform: nil)
            }
            CATransaction.commit()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                resolveColor()
                ensureSpinning()
            } else {
                ring.removeAnimation(forKey: Self.spinKey)
            }
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            resolveColor()
        }

        private func resolveColor() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                ring.strokeColor = NSColor.secondaryLabelColor.withAlphaComponent(0.7).cgColor
                CATransaction.commit()
            }
        }

        func ensureSpinning() {
            guard window != nil, ring.animation(forKey: Self.spinKey) == nil else { return }
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = 0.0
            anim.toValue = -Double.pi * 2
            anim.duration = 0.9
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .linear)
            anim.isRemovedOnCompletion = false
            ring.add(anim, forKey: Self.spinKey)
        }
    }
}

/// Shared hover highlight, disabled foreground, and press-give chrome for
/// sidebar icon buttons (both standard symbols and custom glyphs like Downloads).
struct IconButtonChrome: ViewModifier {
    var disabled = false
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .buttonStyle(PressableIconStyle(scale: Motion.Give.icon))
            .foregroundStyle(disabled ? .tertiary : .secondary)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(hovering && !disabled ? 0.08 : 0)))
            .onHover { hovering = $0 }
            .disabled(disabled)
    }
}

/// Compact clickable speaker badge for a tab row, with symbol replacement and
/// a quiet 15pt circular hover wash.
struct TabSpeakerButton: View {
    let isMuted: Bool
    let tint: Color
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 9, weight: .semibold))
                .contentTransition(.symbolEffect(.replace.downUp))
                .frame(width: 15, height: 15)
                .background(Circle().fill(Color.primary.opacity(hovering ? 0.07 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(PressableIconStyle(scale: Motion.Give.icon))
        .foregroundStyle(isMuted ? AnyShapeStyle(.secondary) : AnyShapeStyle(tint))
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// Pure keyframe timings for the downloads-button pulse when a download starts.
/// Always uses strictly positive durations (zero-duration keyframes can produce
/// NaN transforms in AppKit); under Reduce Motion, peak stays at 1.0.
enum DownloadPulse {
    struct Keyframes: Equatable {
        let peak: CGFloat
        let up: TimeInterval
        let down: TimeInterval
    }

    static func keyframes(reduced: Bool, light: Bool) -> Keyframes {
        let span: TimeInterval = light ? 0.16 : 0.3
        return Keyframes(peak: reduced ? 1 : 1.3, up: span * 0.4, down: span * 0.6)
    }
}

/// Downloads button glyph: arrow at rest, radial progress ring while active,
/// 1.2s checkmark on completion, and a small scale pulse when a download begins.
struct DownloadsGlyph: View {
    let downloads: DownloadManager
    @State private var showDone = false
    @State private var doneTask: Task<Void, Never>?
    @State private var beat = 0
    @State private var lastCount = 0
    @State private var wasBusy = false

    /// Mean progress across currently running downloads, or `nil` when idle.
    static func fraction(of items: [DownloadItem]) -> Double? {
        let running = items.filter { $0.state == .running }
        guard !running.isEmpty else { return nil }
        let sum = running.reduce(0.0) { $0 + min(max($1.fraction, 0), 1) }
        return sum / Double(running.count)
    }

    var body: some View {
        let activeFraction = Self.fraction(of: downloads.items)
        Group {
            if let fraction = activeFraction {
                ZStack {
                    Circle()
                        .stroke(Color.secondary.opacity(0.3), lineWidth: 1.5)
                    Circle()
                        .trim(from: 0, to: max(0.05, fraction))
                        .stroke(Color.primary.opacity(0.7), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.2), value: fraction)
                }
                .frame(width: 13, height: 13)
            } else {
                Image(systemName: showDone ? "checkmark.circle.fill" : "arrow.down.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(showDone ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .keyframeAnimator(initialValue: CGFloat(1), trigger: beat) { content, scale in
            content.scaleEffect(scale)
        } keyframes: { _ in
            let k = DownloadPulse.keyframes(reduced: Motion.reduced, light: Motion.light)
            CubicKeyframe(k.peak, duration: k.up)
            CubicKeyframe(1, duration: k.down)
        }
        .onAppear {
            lastCount = downloads.items.count
            wasBusy = downloads.isBusy
        }
        .onChange(of: downloads.items.count) { _, newCount in
            if newCount > lastCount { beat += 1 }
            lastCount = newCount
        }
        .onChange(of: downloads.isBusy) { _, busy in
            if busy {
                doneTask?.cancel()
                doneTask = nil
                showDone = false
            } else if wasBusy, downloads.items.first?.state == .finished {
                withAnimation(Motion.quick ?? Motion.fade) { showDone = true }
                doneTask?.cancel()
                doneTask = Task {
                    try? await Task.sleep(for: .milliseconds(1200))
                    guard !Task.isCancelled else { return }
                    withAnimation(Motion.quick ?? Motion.fade) { showDone = false }
                    doneTask = nil
                }
            }
            wasBusy = busy
        }
        .onDisappear {
            doneTask?.cancel()
            doneTask = nil
        }
    }
}

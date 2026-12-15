import SwiftUI

/// A name on one line that fades out where it's cut rather than ending in
/// "…", and, held under the pointer a moment, slides along to show the rest,
/// gliding back when the pointer leaves. Under Reduce Motion it stays put and
/// the whole name is in its tooltip instead. Takes the width it's given.
struct SweepingTitle: View {
    let text: String
    var font: Font = .system(size: 13)
    /// The pointer is on the row it's in.
    let hovering: Bool
    @State private var full: CGFloat = 0
    @State private var room: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var swept = false

    /// How wide the fades are, at either end.
    private static let edge: CGFloat = 14
    /// How long the pointer rests before the name moves.
    private static let dwell: Duration = .milliseconds(450)
    /// Reading speed, in points a second.
    private static let speed: CGFloat = 55

    var body: some View {
        let overflow = max(0, full - room)
        let cut = overflow > 0.5
        Text(text)
            .font(font)
            .lineLimit(1)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { full = $0 }
            .offset(x: -offset)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { room = $0 }
            .clipped()
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: swept ? Self.edge : 0)
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: cut ? Self.edge : 0)
                }
            }
            .help(cut && Motion.reduced ? text : "")
            .task(id: hovering) {
                guard hovering, !Motion.reduced else { return settle() }
                try? await Task.sleep(for: Self.dwell)
                let distance = max(0, full - room)
                guard !Task.isCancelled, distance > 0.5 else { return }
                // Past the cut by a fade's width, so the name's end is clear of it.
                let travel = distance + Self.edge
                withAnimation(.easeOut(duration: 0.18)) { swept = true }
                withAnimation(.linear(duration: min(max(Double(travel / Self.speed), 0.5), 4))) { offset = travel }
            }
            .onChange(of: text) { settle(animated: false) }
            .onChange(of: room) { settle(animated: false) }
    }

    private func settle(animated: Bool = true) {
        guard offset != 0 || swept else { return }
        withAnimation(animated ? .smooth(duration: 0.35) : nil) {
            offset = 0
            swept = false
        }
    }
}

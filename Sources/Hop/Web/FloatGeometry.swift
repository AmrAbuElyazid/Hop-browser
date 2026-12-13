import CoreGraphics

/// Where the floating video window goes and how it changes size: free to
/// go anywhere (nothing snaps), resized from any edge or corner at the
/// video's shape, and never lost off screen. Screen points, AppKit's way
/// up (y grows upward), so frames are NSWindow frames.
nonisolated enum FloatGeometry {
    /// The edges a drag can resize from: one side, or two at a corner.
    struct Edge: OptionSet, Hashable, Sendable {
        let rawValue: Int
        static let left = Edge(rawValue: 1)
        static let right = Edge(rawValue: 2)
        static let bottom = Edge(rawValue: 4)
        static let top = Edge(rawValue: 8)
    }

    /// How close to an edge the pointer must be to resize from it, and how
    /// far along from a corner counts as the corner. Wider than macOS's
    /// own floating window, whose border is hard to catch.
    static let margin: CGFloat = 9
    static let corner: CGFloat = 22
    /// The window's smallest width, and its share of the screen at most.
    static let narrowest: CGFloat = 200
    static let largestShare: CGFloat = 0.9
    /// A new window's width, and its distance from the screen's edges.
    static let startWidth: CGFloat = 420
    static let inset: CGFloat = 20

    /// The edges under a point in a window of `size` (the point in the
    /// window's own coordinates, y up), or none: the middle moves it.
    static func edge(at point: CGPoint, in size: CGSize) -> Edge {
        guard point.x >= 0, point.y >= 0, point.x <= size.width, point.y <= size.height else { return [] }
        var edge: Edge = []
        let nearLeft = point.x <= margin, nearRight = point.x >= size.width - margin
        let nearBottom = point.y <= margin, nearTop = point.y >= size.height - margin
        let cornerLeft = point.x <= corner, cornerRight = point.x >= size.width - corner
        let cornerBottom = point.y <= corner, cornerTop = point.y >= size.height - corner
        if nearLeft || (cornerLeft && (nearBottom || nearTop)) { edge.insert(.left) }
        if nearRight || (cornerRight && (nearBottom || nearTop)) { edge.insert(.right) }
        if nearBottom || (cornerBottom && (nearLeft || nearRight)) { edge.insert(.bottom) }
        if nearTop || (cornerTop && (nearLeft || nearRight)) { edge.insert(.top) }
        return edge
    }

    /// The widths a window may have on a screen whose usable area is `visible`.
    static func widths(aspect: CGFloat, in visible: CGRect) -> ClosedRange<CGFloat> {
        let widest = max(narrowest, min(visible.width * largestShare, visible.height * largestShare * aspect))
        return narrowest...widest
    }

    /// `frame` resized by dragging `edge` by `delta`, keeping the video's
    /// shape (`aspect`, width over height). The opposite edge stays put; for
    /// a single edge, so does the middle of the other two.
    static func resized(_ frame: CGRect, edge: Edge, by delta: CGVector, aspect: CGFloat,
                        widths: ClosedRange<CGFloat>) -> CGRect {
        guard aspect > 0, !edge.isEmpty else { return frame }
        var fromX: CGFloat?, fromY: CGFloat?
        if edge.contains(.right) { fromX = frame.width + delta.dx }
        if edge.contains(.left) { fromX = frame.width - delta.dx }
        if edge.contains(.top) { fromY = (frame.height + delta.dy) * aspect }
        if edge.contains(.bottom) { fromY = (frame.height - delta.dy) * aspect }
        let wanted: CGFloat
        switch (fromX, fromY) {
        case let (x?, y?): wanted = abs(x - frame.width) >= abs(y - frame.width) ? x : y
        case let (x?, nil): wanted = x
        case let (nil, y?): wanted = y
        default: return frame
        }
        let width = min(max(wanted, widths.lowerBound), widths.upperBound)
        let size = CGSize(width: width, height: width / aspect)
        let x: CGFloat
        if edge.contains(.left) { x = frame.maxX - size.width }
        else if edge.contains(.right) { x = frame.minX }
        else { x = frame.midX - size.width / 2 }
        let y: CGFloat
        if edge.contains(.bottom) { y = frame.maxY - size.height }
        else if edge.contains(.top) { y = frame.minY }
        else { y = frame.midY - size.height / 2 }
        return CGRect(origin: CGPoint(x: x, y: y), size: size).integral(keepingSize: size)
    }

    /// The window at a new shape (the video's changed): the same width, and
    /// the corner nearest the screen's corner stays where it is, so a
    /// window tucked into a corner stays tucked in.
    static func reshaped(_ frame: CGRect, aspect: CGFloat, in visible: CGRect) -> CGRect {
        guard aspect > 0 else { return frame }
        let range = widths(aspect: aspect, in: visible)
        let width = min(max(frame.width, range.lowerBound), range.upperBound)
        let size = CGSize(width: width, height: width / aspect)
        let right = frame.midX > visible.midX, top = frame.midY > visible.midY
        let origin = CGPoint(x: right ? frame.maxX - size.width : frame.minX,
                             y: top ? frame.maxY - size.height : frame.minY)
        return kept(CGRect(origin: origin, size: size).integral(keepingSize: size), on: [visible])
    }

    /// Whether a frame (from a change of shape) differs enough to bother:
    /// a video's sharpness changing keeps its shape, give or take rounding.
    static func shapeChanged(_ old: CGFloat, _ new: CGFloat) -> Bool {
        guard old > 0, new > 0 else { return old != new }
        return abs(old - new) / old > 0.02
    }

    /// Where a new window goes: where the last one was left, at its width,
    /// if that's still on a screen; otherwise the bottom right of `home`,
    /// the usable area of the screen the browser window is on.
    static func placed(saved: CGRect?, aspect: CGFloat, home: CGRect, screens: [CGRect]) -> CGRect {
        let aspect = aspect > 0 ? aspect : 16 / 9
        if let saved, saved.width > 0,
           let screen = screens.max(by: { overlap(saved, $0) < overlap(saved, $1) }), overlap(saved, screen) > 0 {
            let range = widths(aspect: aspect, in: screen)
            let width = min(max(saved.width, range.lowerBound), range.upperBound)
            let size = CGSize(width: width, height: width / aspect)
            // The saved top left stays (the window grows down and right, as
            // a window does), then it's kept on its screen.
            let frame = CGRect(x: saved.minX, y: saved.maxY - size.height, width: size.width, height: size.height)
            return kept(frame.integral(keepingSize: size), on: [screen])
        }
        let range = widths(aspect: aspect, in: home)
        let width = min(max(startWidth, range.lowerBound), range.upperBound)
        let size = CGSize(width: width, height: width / aspect)
        let frame = CGRect(x: home.maxX - inset - size.width, y: home.minY + inset, width: size.width, height: size.height)
        return frame.integral(keepingSize: size)
    }

    /// A frame left mostly off every screen comes back onto the one it's
    /// most on, whole. One at least half on a screen is left where it is:
    /// nothing snaps.
    static func kept(_ frame: CGRect, on screens: [CGRect]) -> CGRect {
        guard let screen = screens.max(by: { overlap(frame, $0) < overlap(frame, $1) }) ??
                screens.first else { return frame }
        let area = frame.width * frame.height
        if area > 0, screens.contains(where: { overlap(frame, $0) >= area / 2 }) { return frame }
        let target = overlap(frame, screen) > 0 ? screen : (screens.min { distance(frame, $0) < distance(frame, $1) } ?? screen)
        let x = min(max(frame.minX, target.minX), target.maxX - frame.width)
        let y = min(max(frame.minY, target.minY), target.maxY - frame.height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: frame.width, height: frame.height)
    }

    // MARK: - Minimized

    /// What stays on screen of a minimized window: a tab to bring it back by.
    static let tab: CGFloat = 22

    /// The side of the screen a minimized window goes off.
    enum Side: Sendable { case left, right }

    /// The side a window minimizes to: the nearer side of the screen it's
    /// most on, unless another screen is beyond it there (the window would
    /// only go onto that one) and not beyond the other.
    static func side(for frame: CGRect, on screens: [CGRect]) -> Side {
        guard let screen = screen(for: frame, in: screens) else { return .right }
        let nearer: Side = frame.midX > screen.midX ? .right : .left
        func open(_ side: Side) -> Bool {
            let beyond = CGRect(x: side == .right ? screen.maxX : screen.minX - frame.width, y: frame.minY,
                                width: frame.width, height: frame.height)
            return !screens.contains { $0 != screen && overlap(beyond, $0) > 0 }
        }
        if !open(nearer) {
            let other: Side = nearer == .right ? .left : .right
            if open(other) { return other }
        }
        return nearer
    }

    /// `frame` minimized to `side`: all but a tab off the side of its
    /// screen, at the same height (kept on the screen).
    static func minimized(_ frame: CGRect, to side: Side, on screens: [CGRect]) -> CGRect {
        guard let screen = screen(for: frame, in: screens) else { return frame }
        let x = side == .right ? screen.maxX - tab : screen.minX - frame.width + tab
        let y = min(max(frame.minY, screen.minY), screen.maxY - frame.height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: frame.width, height: frame.height)
    }

    /// The screen a frame is most on, or the nearest.
    static func screen(for frame: CGRect, in screens: [CGRect]) -> CGRect? {
        if let most = screens.max(by: { overlap(frame, $0) < overlap(frame, $1) }), overlap(frame, most) > 0 { return most }
        return screens.min { distance(frame, $0) < distance(frame, $1) }
    }

    /// The part of a page to show, `crop` (page points, from its top left),
    /// as a view's bounds so it fills `size`: scaled alike both ways, any
    /// sliver of difference in shape cut evenly from both sides.
    static func stageBounds(crop: CGRect, size: CGSize) -> CGRect {
        guard crop.width > 0, crop.height > 0, size.width > 0, size.height > 0 else {
            return CGRect(origin: .zero, size: size)
        }
        let scale = max(size.width / crop.width, size.height / crop.height)
        let shown = CGSize(width: size.width / scale, height: size.height / scale)
        return CGRect(x: crop.midX - shown.width / 2, y: crop.midY - shown.height / 2, width: shown.width, height: shown.height)
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        return i.isNull ? 0 : i.width * i.height
    }

    private static func distance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        hypot(a.midX - b.midX, a.midY - b.midY)
    }
}

nonisolated private extension CGRect {
    /// Whole points. The size comes from the width and the shape each
    /// time, never from a rounded frame, so rounding doesn't drift.
    func integral(keepingSize size: CGSize) -> CGRect {
        CGRect(x: origin.x.rounded(), y: origin.y.rounded(), width: size.width.rounded(), height: size.height.rounded())
    }
}

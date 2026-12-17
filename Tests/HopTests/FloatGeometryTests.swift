import CoreGraphics
import Testing
@testable import Hop

/// The floating video window: where it goes, and how it changes size.
@Suite nonisolated struct FloatGeometryTests {
        typealias G = FloatGeometry
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 944)

        @Test func edgesAndCornersAreEasyToCatch() {
            let size = CGSize(width: 400, height: 225)
            #expect(G.edge(at: CGPoint(x: 200, y: 110), in: size) == [])
            #expect(G.edge(at: CGPoint(x: 4, y: 110), in: size) == .left)
            #expect(G.edge(at: CGPoint(x: 396, y: 110), in: size) == .right)
            #expect(G.edge(at: CGPoint(x: 200, y: 221), in: size) == .top)
            #expect(G.edge(at: CGPoint(x: 200, y: 3), in: size) == .bottom)
            // A corner reaches along both edges from it.
            #expect(G.edge(at: CGPoint(x: 18, y: 222), in: size) == [.top, .left])
            #expect(G.edge(at: CGPoint(x: 397, y: 15), in: size) == [.bottom, .right])
            #expect(G.edge(at: CGPoint(x: 500, y: 110), in: size) == [])
        }

        @Test func resizingKeepsTheShapeAndTheFarEdge() {
            let frame = CGRect(x: 100, y: 100, width: 400, height: 225)
            let widths = G.widths(aspect: 16 / 9, in: screen)
            let wider = G.resized(frame, edge: .right, by: CGVector(dx: 80, dy: 37), aspect: 16 / 9, widths: widths)
            #expect(wider == CGRect(x: 100, y: 78, width: 480, height: 270))
            let fromLeft = G.resized(frame, edge: .left, by: CGVector(dx: 80, dy: 0), aspect: 16 / 9, widths: widths)
            #expect(fromLeft.maxX == frame.maxX)
            #expect(fromLeft.width == 320)
            // A corner: whichever way the pointer went further, the far corner stays.
            let corner = G.resized(frame, edge: [.bottom, .left], by: CGVector(dx: -10, dy: -90), aspect: 16 / 9, widths: widths)
            #expect(corner.maxX == frame.maxX)
            #expect(corner.maxY == frame.maxY)
            #expect(corner.height == 315)
            // Never smaller than the smallest, nor bigger than most of the screen.
            #expect(G.resized(frame, edge: .right, by: CGVector(dx: -1000, dy: 0), aspect: 16 / 9, widths: widths).width == G.narrowest)
            #expect(G.resized(frame, edge: .right, by: CGVector(dx: 5000, dy: 0), aspect: 16 / 9, widths: widths).width
                    <= screen.width * G.largestShare + 1)
        }

        @Test func aNewShapeKeepsTheWidthAndTheTuckedInCorner() {
            // Tucked into the bottom right.
            let frame = CGRect(x: 1072, y: 20, width: 420, height: 236)
            #expect(G.reshaped(frame, aspect: 4 / 3, in: screen) == CGRect(x: 1072, y: 20, width: 420, height: 315))
            // Top left: the top left stays.
            let high = CGRect(x: 20, y: 700, width: 420, height: 236)
            let reshaped = G.reshaped(high, aspect: 4 / 3, in: screen)
            #expect(reshaped.minX == 20)
            #expect(reshaped.maxY == high.maxY)
            #expect(!G.shapeChanged(1.7778, 1.7700))
            #expect(G.shapeChanged(1.7778, 4 / 3))
        }

        @Test func aNewWindowGoesWhereTheLastWasLeft() {
            let first = G.placed(saved: nil, aspect: 16 / 9, home: screen, screens: [screen])
            #expect(first == CGRect(x: 1072, y: 20, width: 420, height: 236))
            // At the saved width and top left, in this video's shape.
            let saved = CGRect(x: 300, y: 400, width: 500, height: 281)
            #expect(G.placed(saved: saved, aspect: 4 / 3, home: screen, screens: [screen]) == CGRect(x: 300, y: 306, width: 500, height: 375))
            // Saved on a monitor that's gone: back to the start.
            let gone = CGRect(x: 3000, y: 400, width: 500, height: 281)
            #expect(G.placed(saved: gone, aspect: 16 / 9, home: screen, screens: [screen]) == first)
        }

        @Test func nothingSnapsButItIsNeverLost() {
            // Half off the screen: left where it is.
            let half = CGRect(x: 1300, y: 100, width: 400, height: 225)
            #expect(G.kept(half, on: [screen]) == half)
            // Mostly off: back on, whole.
            let lost = CGRect(x: 1450, y: -150, width: 400, height: 225)
            #expect(G.kept(lost, on: [screen]) == CGRect(x: 1112, y: 0, width: 400, height: 225))
            // Between two screens, on neither much (< 50% on both): clamped onto the one it's most on.
            let right = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
            let between = CGRect(x: 1400, y: 930, width: 400, height: 225)
            let clamped = G.kept(between, on: [screen, right])
            #expect(clamped != between)
            #expect(right.contains(clamped))
        }

        @Test func theStageShowsTheVideoAndFillsTheWindow() {
            let crop = CGRect(x: 100, y: 150, width: 640, height: 360)
            #expect(G.stageBounds(crop: crop, size: CGSize(width: 320, height: 180)) == crop)
            // A sliver of difference in shape is cut evenly from both sides.
            let bounds = G.stageBounds(crop: crop, size: CGSize(width: 320, height: 179))
            #expect(abs(bounds.midY - crop.midY) < 0.001)
            #expect(bounds.width == 640)
            #expect(bounds.height < 360)
        }

        @Test func minimizingLeavesATabOnTheNearerSide() {
            let right = CGRect(x: 1000, y: 100, width: 400, height: 225)
            #expect(G.side(for: right, on: [screen]) == .right)
            #expect(G.minimized(right, to: .right, on: [screen]) == CGRect(x: 1512 - G.tab, y: 100, width: 400, height: 225))
            let left = CGRect(x: 100, y: 500, width: 400, height: 225)
            #expect(G.side(for: left, on: [screen]) == .left)
            #expect(G.minimized(left, to: .left, on: [screen]) == CGRect(x: G.tab - 400, y: 500, width: 400, height: 225))
            // Partly off the top: the tab comes down onto the screen.
            let high = CGRect(x: 1000, y: 850, width: 400, height: 225)
            #expect(G.minimized(high, to: .right, on: [screen]).maxY == screen.maxY)
        }

        @Test func minimizingPassesOverASideWithAScreenBeyond() {
            // Another screen to the right: the window goes off the left instead.
            let beside = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
            let frame = CGRect(x: 1000, y: 100, width: 400, height: 225)
            #expect(G.side(for: frame, on: [screen, beside]) == .left)
            // One beyond each side: the nearer one, as there's no better.
            let other = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
            #expect(G.side(for: frame, on: [screen, beside, other]) == .right)
            // A screen beyond, but not at the window's height: still that side.
            let above = CGRect(x: 1512, y: 944, width: 1920, height: 1080)
            #expect(G.side(for: frame, on: [screen, above]) == .right)
        }
    }

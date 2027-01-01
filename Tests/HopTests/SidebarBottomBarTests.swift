import AppKit
import SwiftUI
import Testing
@testable import Hop

extension AllTests {
    /// The bar at the bottom of the sidebar: its space dots and the plus beside them.
    @MainActor @Suite(.serialized) struct SidebarBottomBarTests {
        init() { _ = Scratch.folder }

        /// The strongest contrast any part of a space's dot has against a
        /// sidebar this light, from the dot as it's drawn.
        private func contrast(of space: Space, in browser: Browser, ground: Double, scheme: ColorScheme) throws -> Double {
            // The gray with this luminance.
            let gray = ground <= 0.0031308 ? ground * 12.92 : 1.055 * pow(ground, 1 / 2.4) - 0.055
            let renderer = ImageRenderer(content: SpaceDot(space: space, drift: SpaceDrift())
                .background(Color(red: gray, green: gray, blue: gray))
                .environment(browser)
                .environment(TabDragSession())
                .environment(\.colorScheme, scheme))
            renderer.scale = 2
            let picture = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            var best = 1.0
            for x in 0..<picture.pixelsWide {
                for y in 0..<picture.pixelsHigh {
                    let color = try #require(picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    best = max(best, IconContrast.contrast(
                        IconContrast.luminance(color.redComponent, color.greenComponent, color.blueComponent), ground))
                }
            }
            return best
        }

        @Test func everySpaceDotStandsOutFromTheSidebar() throws {
            let browser = Scratch.browser()
            let home = browser.currentSpace
            for tint in SpaceTint.allCases {
                let other = browser.createSpace(name: tint.name, tint: tint, profileID: home.profileID)
                browser.switchToSpace(home)
                for (scheme, ground) in [(ColorScheme.light, IconContrast.lightGround), (.dark, IconContrast.darkGround)] {
                    let found = try contrast(of: other, in: browser, ground: ground, scheme: scheme)
                    #expect(found >= 3, "\(tint) in \(scheme): \(found)")
                }
            }
        }

        @Test func dotsLeaveRoomForThePlusAndKeepTheCurrentSpaceInView() {
            // About what the narrowest sidebar leaves, the usual one, and the widest.
            for width: CGFloat in [110, 146, 310] {
                for count in 1...40 {
                    for active in 0..<count {
                        let shown = SidebarBottomBar.shownDots(of: count, active: active, width: width)
                        #expect(CGFloat(shown.count + 1) * SidebarBottomBar.slot <= width)
                        #expect(shown.lowerBound >= 0 && shown.upperBound <= count)
                        // The current space, and the ones a swipe either way goes to.
                        #expect(shown.contains(active))
                        #expect(active == 0 || shown.contains(active - 1))
                        #expect(active == count - 1 || shown.contains(active + 1))
                    }
                }
            }
            // Before the width is known: the current space, nothing broken.
            #expect(SidebarBottomBar.shownDots(of: 5, active: 3, width: 0) == 3..<4)
        }
    }
}

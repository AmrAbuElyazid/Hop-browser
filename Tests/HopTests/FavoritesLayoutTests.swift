import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// How many favorites a row holds as the sidebar narrows.
    @MainActor @Suite struct FavoritesLayoutTests {
        // The narrowest sidebar leaves the grid about 208 points.
        let narrow: CGFloat = 208

        @Test func roomyTilesWhileEverythingFits() {
            let layout = FavoritesGrid.layout(count: 9, width: narrow)
            #expect(layout.columns == 3)
            #expect(layout.tileHeight == 42)
            // Few favorites keep the roomy columns.
            #expect(FavoritesGrid.layout(count: 2, width: narrow).columns == 3)
            #expect(FavoritesGrid.layout(count: 4, width: 400).columns == 7)
        }

        @Test func moreColumnsInsteadOfScrolling() {
            // Twelve in a narrow sidebar: four columns, three rows, nothing to scroll.
            let twelve = FavoritesGrid.layout(count: 12, width: narrow)
            #expect(twelve.columns == 4)
            #expect(twelve.tileHeight == 42)
            // Fifteen: five narrower tiles, as tall as they're wide.
            let fifteen = FavoritesGrid.layout(count: 15, width: narrow)
            #expect(fifteen.columns == 5)
            #expect(fifteen.tileHeight >= FavoritesGrid.narrowestTile && fifteen.tileHeight < 42)
            #expect(fifteen.tallest == 3 * fifteen.tileHeight + 2 * FavoritesGrid.spacing)
        }

        @Test func scrollsOnlyPastTheNarrowestTiles() {
            // Thirty can't fit three rows of tiles at least 34 wide: they scroll.
            let thirty = FavoritesGrid.layout(count: 30, width: narrow)
            #expect(thirty.columns == 5)
            #expect(thirty.tileHeight >= FavoritesGrid.narrowestTile)
            // Before the width is known: one column, nothing broken.
            #expect(FavoritesGrid.layout(count: 5, width: 0).columns >= 1)
        }
    }
}

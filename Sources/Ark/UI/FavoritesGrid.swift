import SwiftUI

/// The favorites: site icons in rows above the pinned tabs, the same in
/// every space of the profile. Drag one to reorder; right-click for more.
struct FavoritesGrid: View {
    @Environment(Browser.self) private var browser
    @State private var height: CGFloat = 42
    /// Three rows show; more scroll, so the sidebar fits a small window.
    private let tallest: CGFloat = 3 * 42 + 2 * 6

    var body: some View {
        let favorites = browser.currentFavorites
        if !favorites.isEmpty {
            ScrollView(.vertical) { grid(favorites) }
                .scrollIndicators(.automatic)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(height, tallest))
        }
    }

    private func grid(_ favorites: [BrowserTab]) -> some View {
        Group {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 48, maximum: 80), spacing: 6)], spacing: 6) {
                ForEach(favorites) { tab in
                    FavoriteTile(tab: tab)
                        .draggable(tab.id.uuidString)
                        .dropDestination(for: String.self) { items, _ in
                            guard let id = items.first.flatMap(UUID.init(uuidString:)),
                                  let moving = browser.tabs[id], browser.isFavorite(moving) else { return false }
                            browser.moveFavorite(moving, before: tab)
                            return true
                        }
                }
            }
            .padding(.horizontal, 2)
            .animation(.snappy(duration: 0.22), value: favorites.map(\.id))
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
    }
}

struct FavoriteTile: View {
    @Environment(Browser.self) private var browser
    @Environment(\.colorScheme) private var scheme
    let tab: BrowserTab
    @State private var hovering = false

    var body: some View {
        let selected = browser.currentSpace.selectedTabID == tab.id
        let dark = scheme == .dark
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(selected ? (dark ? 0.2 : 0.75) : hovering ? (dark ? 0.12 : 0.45) : (dark ? 0.06 : 0.25)))
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(browser.currentSpace.tint.color.opacity(selected ? 0.7 : 0), lineWidth: 1.5)
            Favicon(tab: tab)
                .scaleEffect(1.25)
            if tab.usingCamera || tab.usingMicrophone {
                Circle().fill(.red).frame(width: 6, height: 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .padding(5)
            }
        }
        .frame(height: 42)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onTapGesture { browser.select(tab) }
        .onHover { hovering = $0 }
        .help(tab.displayTitle)
        .contextMenu {
            Button("Copy Link") {
                guard let url = tab.url else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(url.absoluteString, forType: .string)
            }
            if tab.hasLeftPinnedHome {
                Button("Back to Favorite’s Page") { browser.returnHome(tab) }
            }
            Divider()
            Button("Move to Pinned") { browser.moveFavoriteToPinned(tab) }
            if tab.isAwake { Button("Unload") { browser.close(tab) } }
            Button("Remove from Favorites", role: .destructive) { browser.remove(tab) }
        }
        .accessibilityLabel(tab.displayTitle)
        .accessibilityAddTraits(.isButton)
        .testLabel("fav:" + tab.displayTitle)
    }
}

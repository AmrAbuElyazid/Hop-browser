import SwiftUI

/// The ⌃Tab list, over the window while ⌃ is held.
struct TabSwitcherView: View {
    @Environment(Browser.self) private var browser
    let switcher: Switcher
    @State private var appeared = false

    var body: some View {
        let tabs = switcher.tabs.compactMap { browser.tabs[$0] }
        // Ten at a time, always including the chosen one.
        let start = max(0, min(switcher.index - 4, tabs.count - 10))
        let shown = Array(tabs.enumerated()).dropFirst(start).prefix(10)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(shown), id: \.element.id) { _, tab in
                let members: [BrowserTab] = {
                    if let split = browser.split(of: tab) {
                        let resolved = split.tabIDs.compactMap { browser.tabs[$0] }
                        if resolved.count >= 2 { return resolved }
                    }
                    return [tab]
                }()
                HStack(spacing: 10) {
                    if members.count >= 2 {
                        HStack(spacing: 3) {
                            ForEach(members) { Favicon(tab: $0) }
                        }
                        Text(members.map(\.displayTitle).joined(separator: " · "))
                            .font(.system(size: 13)).lineLimit(1)
                    } else {
                        Favicon(tab: tab)
                        Text(tab.displayTitle).font(.system(size: 13)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if members.count == 1, let url = tab.url {
                        Text(URLInput.display(url, hostOnly: true)).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                    } else if members.count >= 2 {
                        Image(systemName: "rectangle.split.2x1")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
            }
        }
        .background(alignment: .topLeading) {
            if tabs.indices.contains(switcher.index) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(browser.currentSpace.tint.color.opacity(0.25))
                    .frame(height: 32)
                    .offset(y: HighlightMath.offset(index: switcher.index, start: start, row: 32, spacing: 2))
                    .allowsHitTesting(false)
                    .animation(Motion.snap, value: switcher.index - start)
            }
        }
        .padding(8)
        .frame(width: 420)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .shadow(color: .black.opacity(0.18), radius: 24, y: 10)
        .scaleEffect(appeared || Motion.reduced ? 1 : 0.96)
        .opacity(appeared ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityLabel("Recent tabs")
        .onAppear {
            withAnimation(Motion.settle ?? Motion.fade) { appeared = true }
        }
    }
}

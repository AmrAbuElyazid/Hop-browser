import SwiftUI

/// The link under the pointer, as WebKit tells it (see TabController).
struct HoveredLink: Equatable {
    let url: URL
    /// The pointer is down by the page's bottom left corner, where the pill
    /// sits: it moves to the other corner so it never covers what you point at.
    var trailing = false
}

/// Where a link goes, in a small pill in the page's bottom corner while the
/// pointer is on it, as browsers show it in their status bar. The site in
/// full, the rest dimmer; it stays a moment after the pointer leaves, so
/// moving between links doesn't make it blink.
struct LinkStatus: View {
    let tab: BrowserTab
    @State private var shown: HoveredLink?
    @State private var hiding: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: shown?.trailing == true ? .bottomTrailing : .bottomLeading) {
                Color.clear
                if let shown {
                    Text(Self.text(for: shown.url))
                        .font(.system(size: 11.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .glassEffect(.regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.72)), in: .capsule)
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
                        .frame(maxWidth: max(geometry.size.width * 0.6, 120), alignment: shown.trailing ? .trailing : .leading)
                        .padding(6)
                        .transition(.opacity)
                        .testLabel("link-status")
                }
            }
        }
        .allowsHitTesting(false)
        .animation(Motion.fade, value: shown == nil)
        // Out of sight: what was under the pointer then isn't when it's back.
        .onDisappear {
            hiding?.cancel()
            if tab.hoveredLink != nil { tab.hoveredLink = nil }
        }
        .onChange(of: tab.hoveredLink, initial: true) { _, link in
            hiding?.cancel()
            if let link {
                shown = link
            } else if shown != nil {
                hiding = Task {
                    try? await Task.sleep(for: .milliseconds(180))
                    guard !Task.isCancelled else { return }
                    shown = nil
                }
            }
        }
    }

    /// The address as you'd type it: the site in full strength, the rest dimmer.
    static func text(for url: URL) -> AttributedString {
        let display = URLInput.display(url)
        var text = AttributedString(display)
        if let host = url.host(), !host.isEmpty {
            let site = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            if let range = text.range(of: site), range.lowerBound == text.startIndex {
                text[range.upperBound...].foregroundColor = .secondary
                return text
            }
        }
        return text
    }
}

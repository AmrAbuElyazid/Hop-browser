import SwiftUI

/// Where a tab's page would be while its video floats: the page itself is
/// in the floating window (see FloatWindow), and comes back from here.
struct FloatPlaceholder: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 12) {
                Image(systemName: "pip")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(.white.opacity(0.55))
                Text("Playing in Picture in Picture")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Button("Bring Back") { browser.returnFloatingVideo(of: tab) }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .colorScheme(.dark)
                    .testLabel("float-bring-back")
            }
            .padding(24)
        }
        .testLabel("float-placeholder")
    }
}

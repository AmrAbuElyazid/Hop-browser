import SwiftUI

// One look for everything that comes up beside a page: a password to save
// or fill, a question from the page (camera, location, another app). A card
// in the page's top right corner, the way macOS shows a notification: an
// icon, a line or two, its buttons on their own row. Never a strip across
// the page.

extension View {
    /// The glass a floating card sits on, as the command bar's, but filled
    /// in with the window's own colour: over a page (mostly white, whatever
    /// the Mac's appearance) clear glass turns a muddy grey.
    func noticeSurface(cornerRadius: CGFloat = 16) -> some View {
        glassEffect(.regular.tint(Color(nsColor: .windowBackgroundColor).opacity(0.72)),
                    in: .rect(cornerRadius: cornerRadius))
            .shadow(color: .black.opacity(0.16), radius: 18, y: 6)
    }
}

/// A card's icon: a symbol on a tile in its own colour, or an app's icon.
enum NoticeIcon {
    case symbol(String, Color)
    case image(NSImage)
}

private struct NoticeIconView: View {
    let icon: NoticeIcon

    var body: some View {
        switch icon {
        case .symbol(let name, let color):
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.gradient)
                .overlay {
                    Image(systemName: name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 0.5)
                }
                .frame(width: 30, height: 30)
        case .image(let image):
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: 32, height: 32)
                .padding(-1)
        }
    }
}

/// The card itself: icon, title, a line under it, and whatever it offers.
struct NoticeCard<Content: View>: View {
    let icon: NoticeIcon
    let title: String
    var detail: String?
    /// The line under the title says something went wrong.
    var failed = false
    /// Puts a close button in its corner.
    var onClose: (() -> Void)?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 11) {
                NoticeIconView(icon: icon)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 11.5))
                            .foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, detail == nil ? 6 : 0)
                Spacer(minLength: 0)
                if let onClose {
                    RowButton(symbol: "xmark", help: "Close", action: onClose)
                        .padding(.top, -3)
                        .padding(.trailing, -5)
                        .testLabel("notice-close")
                }
            }
            content
        }
        .font(.system(size: 12.5))
        .controlSize(.regular)
        .padding(14)
        .frame(maxWidth: 320)
        .noticeSurface()
        .transition(Motion.reduced ? .opacity : .scale(scale: 0.96, anchor: .topTrailing).combined(with: .opacity))
    }
}

/// What sits in a page's top right corner: its find bar, then its cards
/// (a question it asked, a password to save or fill), one under another.
struct PageNotices: View {
    @Environment(Browser.self) private var browser
    let tab: BrowserTab
    var find = false
    /// The password card, if there is one, is for this page.
    var password = false
    /// Room left at the top for what's there already (a PDF's bar, an agent's pill).
    var top: CGFloat = 0

    var body: some View {
        let question = browser.pageQuestion.flatMap { $0.tabID == tab.id ? $0 : nil }
        VStack(alignment: .trailing, spacing: 8) {
            if find {
                FindBar().testLabel("find-over:\(tab.id)")
                    // Other words to search: a JSON file's text or its tree,
                    // a PDF in the other viewer, the page as its translation
                    // starts, finishes or goes.
                    .onChange(of: tab.jsonViewer?.mode) { browser.forgetFindAnswer(over: tab.id) }
                    .onChange(of: tab.pdfViewer == nil) { browser.forgetFindAnswer(over: tab.id) }
                    .onChange(of: tab.translation) { browser.forgetFindAnswer(over: tab.id) }
            }
            if let question { QuestionCard(question: question).id(question.id) }
            if password, let offer = browser.passwordOffer { PasswordCard(offer: offer).testLabel("password-over:\(tab.id)") }
        }
        .padding(10)
        .padding(.top, top)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .overlay(alignment: .bottom) {
            ZoomIndicator(tab: tab)
                .padding(.bottom, 36)
                .allowsHitTesting(false)
        }
    }
}

/// Over the pane that changed, clear of the link address at the bottom.
private struct ZoomIndicator: View {
    let tab: BrowserTab

    var body: some View {
        ZStack {
            if let percent = tab.zoomPercent {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Text("\(percent)%")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(percent)))
                        .animation(Motion.quick, value: percent)
                }
                .foregroundStyle(.white)
                .frame(width: 92, height: 36)
                .background(Capsule().fill(.black.opacity(0.62)))
                .glassEffect(.regular, in: .capsule)
                .overlay(Capsule().strokeBorder(.white.opacity(0.17), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Zoom \(percent)%")
                .testLabel("zoom:\(tab.id):\(percent)")
                .transition(.opacity)
            }
        }
        .animation(Motion.fade, value: tab.zoomPercent == nil)
        .onDisappear { if tab.zoomPercent != nil { tab.zoomPercent = nil } }
    }
}

/// Has VoiceOver say what came up: a card doesn't take the keyboard, so
/// nothing else would tell you it's there.
enum Spoken {
    #if DEBUG
    /// Tests listen in here.
    static var heard: ((String) -> Void)?
    #endif

    static func announce(_ text: String) {
        #if DEBUG
        heard?(text)
        #endif
        var said = AttributedString(text)
        said.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(said).post()
    }
}

/// A page's question: may it use the camera, know where you are, open an app.
struct QuestionCard: View {
    @Environment(Browser.self) private var browser
    let question: PageQuestion
    @State private var remember = true
    /// Brief arming delay so a page can't time a permission card under an in-progress click.
    @State private var armed = false

    var body: some View {
        NoticeCard(icon: icon, title: title, detail: detail) {
            HStack(spacing: 8) {
                if question.remembers {
                    Toggle("Remember", isOn: $remember)
                        .toggleStyle(.checkbox)
                        .help("Remember the answer for \(question.site)")
                        .testLabel("question-remember")
                }
                Spacer(minLength: 0)
                Button(isApp ? "Cancel" : "Don’t Allow") { answer(false) }
                    .buttonStyle(.glass)
                    .testLabel("question-deny")
                Button(isApp ? "Open" : "Allow") { answer(true) }
                    .buttonStyle(.glassProminent)
                    .disabled(!armed)
                    .testLabel("question-allow")
            }
        }
        .testLabel("question")
        .task(id: question.id) {
            Spoken.announce(title)
            armed = false
            try? await Task.sleep(for: .milliseconds(600))
            armed = true
        }
    }

    private func answer(_ allowed: Bool) {
        browser.answerQuestion(PageAnswer(allowed: allowed, remember: question.remembers && remember))
    }

    private var isApp: Bool {
        if case .openApp = question.kind { return true }
        return false
    }

    private var icon: NoticeIcon {
        switch question.kind {
        case .capture(.camera): .symbol("video.fill", .green)
        case .capture(.microphone): .symbol("mic.fill", .orange)
        case .capture: .symbol("video.fill", .green)
        case .location: .symbol("location.fill", .blue)
        case .openApp(_, let app): .image(NSWorkspace.shared.icon(forFile: app.path))
        case .download: .symbol("arrow.down", .indigo)
        }
    }

    private var title: String {
        switch question.kind {
        case .capture(.camera): "Allow \(question.site) to use your camera?"
        case .capture(.microphone): "Allow \(question.site) to use your microphone?"
        case .capture: "Allow \(question.site) to use your camera and microphone?"
        case .location: "Allow \(question.site) to know your location?"
        case .openApp(let name, _): "Open \(name)?"
        case .download: "Allow \(question.site.isEmpty ? "this page" : question.site) to download files?"
        }
    }

    private var detail: String {
        switch question.kind {
        case .capture, .location: "You can change this later from the lock in the address bar."
        case .openApp(let name, _): "\(question.site.isEmpty ? "This page" : question.site) wants to open \(name)."
        case .download(let name): "It started saving “\(name)” by itself."
        }
    }
}

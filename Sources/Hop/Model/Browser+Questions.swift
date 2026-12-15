import AppKit
import SwiftUI
import WebKit

/// A question a page put to you, on a card in its corner (see QuestionCard):
/// may it use the camera or microphone, know where you are, or open another
/// app. The page waits for the answer; the window doesn't. One at a time.
struct PageQuestion: Identifiable {
    enum Kind: Equatable {
        case capture(WKMediaCaptureType)
        case location
        /// Another app on this Mac, by its name and where it is.
        case openApp(name: String, app: URL)
    }

    let id = UUID()
    let tabID: UUID
    /// The site asking: as the site panel names it, or its address's host.
    let site: String
    let kind: Kind
    /// Offers to remember the answer for the site (never in a private window).
    let remembers: Bool
}

/// The card's answer. A question that goes unanswered (its page left, its
/// tab closed or another chosen) is a no, remembered nowhere.
struct PageAnswer: Equatable {
    var allowed: Bool
    var remember = false

    static let unanswered = PageAnswer(allowed: false)
}

extension Browser {
    /// Asks on a card over `tab`'s page and waits for the answer. Any
    /// question before it goes unanswered.
    func ask(_ kind: PageQuestion.Kind, site: String, tab: BrowserTab) async -> PageAnswer {
        answerQuestion(.unanswered)
        let remembers: Bool = switch kind {
        case .capture, .location: !isPrivate
        case .openApp: false
        }
        return await withCheckedContinuation { reply in
            questionReply = reply
            withAnimation(Motion.settle) {
                pageQuestion = PageQuestion(tabID: tab.id, site: site, kind: kind, remembers: remembers)
            }
        }
    }

    /// The card's answer, or none (see `PageAnswer.unanswered`).
    func answerQuestion(_ answer: PageAnswer) {
        guard let reply = questionReply else { return }
        questionReply = nil
        withAnimation(Motion.settle) { pageQuestion = nil }
        reply.resume(returning: answer)
    }

    /// `tab`'s page went (closed, asleep, another page in its place): its
    /// question goes unanswered.
    func dropQuestion(for tab: BrowserTab) {
        if pageQuestion?.tabID == tab.id { answerQuestion(.unanswered) }
    }

    /// The browser and tab a page belongs to: a window's tab, its peek or a
    /// Little Hop window's.
    static func owner(of webView: WKWebView) -> (browser: Browser, tab: BrowserTab)? {
        for browser in all.allObjects {
            let candidates = Array(browser.tabs.values) + Array(browser.littleTabs.values) + [browser.peek].compactMap { $0 }
            if let tab = candidates.first(where: { $0.webView === webView }) { return (browser, tab) }
        }
        return nil
    }
}

import Foundation
import WebKit

/// How many matches a search has, and which one you're on.
struct FindCount: Equatable {
    /// Matches are counted up to here. Past it, Find only says there are more.
    nonisolated static let limit = 1000

    /// One more than the limit stands for any number past it.
    let total: Int
    /// From 0.
    let index: Int

    /// The match after this one, or before it, wrapping around.
    func stepped(backwards: Bool) -> FindCount {
        FindCount(total: total, index: (index + (backwards ? total - 1 : 1)) % total)
    }

    var text: String {
        total > Self.limit ? "More than \(Self.limit.formatted())" : "\((index + 1).formatted()) of \(total.formatted())"
    }
}

/// Counts a page's matches after WebKit's own search has moved to one.
///
/// WebKit's public search only says whether it found something. Its private
/// `_findString:options:maxCount:` gives a position too, but only by adding
/// one for each search: wrong as you type, and wrong from the middle of a
/// page. Safari's way is a list of the matches with the first one after the
/// selection, which the search has just put on the match you're on. Listing
/// changes nothing on the page.
///
/// WebKit's functions for this are exported but not declared anywhere Swift
/// can see, so they're looked up by name; if one is missing, there's no count.
enum FindCounter {
    private typealias Ref = UnsafeRawPointer

    private struct FindC {
        let find: @convention(c) (Ref, Ref, UInt32, UInt32) -> Void
        let setClient: @convention(c) (Ref, UnsafeRawPointer) -> Void
        let size: @convention(c) (Ref) -> Int
        let string: @convention(c) (CFString) -> Ref?
        let release: @convention(c) (Ref) -> Void

        static let loaded: FindC? = {
            let webkit = dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_NOW)
            func f<T>(_ name: String) -> T? { dlsym(webkit, name).map { unsafeBitCast($0, to: T.self) } }
            guard let find: @convention(c) (Ref, Ref, UInt32, UInt32) -> Void = f("WKPageFindStringMatches"),
                  let setClient: @convention(c) (Ref, UnsafeRawPointer) -> Void = f("WKPageSetPageFindMatchesClient"),
                  let size: @convention(c) (Ref) -> Int = f("WKArrayGetSize"),
                  let string: @convention(c) (CFString) -> Ref? = f("WKStringCreateWithCFString"),
                  let release: @convention(c) (Ref) -> Void = f("WKRelease")
            else { return nil }
            return FindC(find: find, setClient: setClient, size: size, string: string, release: release)
        }()
    }

    /// WKPageFindMatchesClientV0, laid out by hand: a version (int), the
    /// client's pointer, then didFindStringMatches and didGetImageForMatchResult.
    private static let client: UnsafeRawPointer = {
        let found: @convention(c) (Ref?, Ref?, Ref?, Int32, UnsafeRawPointer?) -> Void = { page, _, matches, index, _ in
            guard let page, let matches else { return }
            MainActor.assumeIsolated { FindCounter.listed(matches, index: Int(index), on: page) }
        }
        let table = UnsafeMutableRawPointer.allocate(byteCount: 16 + 2 * 8, alignment: 8)
        table.initializeMemory(as: UInt8.self, repeating: 0, count: 16 + 2 * 8)
        table.storeBytes(of: unsafeBitCast(found, to: UnsafeRawPointer.self), toByteOffset: 16, as: UnsafeRawPointer.self)
        return UnsafeRawPointer(table)
    }()

    private struct Request {
        /// The first match after the selection, once WebKit has said: nil in it for none.
        var next: Int??
        let done: (_ total: Int, _ next: Int?, _ previous: Int?) -> Void
    }

    /// The request each page is answering. WebKit answers in turn, so by the
    /// time a page's next search has finished, this one's answers are in.
    private static var requests: [Ref: Request] = [:]

    /// Counts the matches for `query` around the one selected in `webView`.
    /// Call it as a search finishes. With nothing to list (a PDF in WebKit's
    /// viewer), `done` is never called.
    static func count(_ query: String, in webView: WKWebView,
                      done: @escaping (_ total: Int, _ next: Int?, _ previous: Int?) -> Void) {
        let get = NSSelectorFromString("_pageRefForTransitionToWKWebView")
        guard let c = FindC.loaded, webView.responds(to: get) else { return }
        typealias Getter = @convention(c) (NSObject, Selector) -> Ref?
        guard let page = unsafeBitCast(webView.method(for: get), to: Getter.self)(webView, get),
              let string = c.string(query as CFString) else { return }
        defer { c.release(string) }
        c.setClient(page, client)
        requests[page] = Request(done: done)
        // kWKFindOptionsCaseInsensitive, then with kWKFindOptionsBackwards.
        for options: UInt32 in [1, 1 | 8] { c.find(page, string, options, UInt32(FindCount.limit + 1)) }
    }

    /// WebKit's answers: the matches after the selection first, then those before.
    private static func listed(_ matches: Ref, index: Int, on page: Ref) {
        guard let c = FindC.loaded, let request = requests[page] else { return }
        let match = index < 0 ? nil : index
        guard let next = request.next else {
            requests[page]?.next = .some(match)
            return
        }
        requests[page] = nil
        let total = c.size(matches)
        // The page can drop them all while it's being counted.
        if total > 0 { request.done(total, next, match) }
    }

    /// Which match is selected, given the closest ones apart from it on each
    /// side. That settles it, except among matches that touch ("ll") and
    /// around frames, whose matches have no order between them: then it's
    /// the one a step from the last (`expected`), if it can be.
    // ponytail: with no last one to go by, the nearest end. Off only for a
    // search started inside a frame or a run like "lll"; the next press corrects it.
    static func index(total: Int, next: Int?, previous: Int?, expected: Int?, backwards: Bool) -> Int {
        // Nothing is selected any more: the search went a step on, or began at an end.
        if let next, let previous, next <= previous { return min(expected ?? (backwards ? total : 0), total - 1) }
        let first = previous.map { $0 + 1 } ?? 0
        let last = min(next.map { $0 - 1 } ?? total, total - 1)
        if let expected, first <= expected, expected <= last { return expected }
        return min(max(backwards ? last : first, 0), total - 1)
    }
}

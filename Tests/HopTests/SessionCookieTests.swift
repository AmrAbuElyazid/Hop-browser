import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Session cookies are saved when WebKit says they changed, and read no
    /// more than that: reading them all takes the main thread's time.
    @MainActor @Suite(.serialized) struct SessionCookieTests {
        init() { _ = Scratch.folder }

        /// A store of its own, in memory, with a page that has just loaded. The
        /// page stays open, as in Hop: with none, WebKit now and then takes
        /// many seconds to answer a read.
        private func watching(timer: Bool = true) async throws -> (SessionCookies, WKWebsiteDataStore, WKWebView) {
            let cookies = SessionCookies()
            let store = WKWebsiteDataStore.nonPersistent()
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = store
            let page = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
            try await PageLoader.load("<p>Hi", in: page)
            cookies.watch(store)
            await store.httpCookieStore.setCookie(cookie("sid"))
            if timer { cookies.arm("default") }
            return (cookies, store, page)
        }

        /// Ends the network process, this test process's own by the number
        /// WebKit gives for it, and waits for WebKit to notice.
        private func endNetworkProcess(of store: WKWebsiteDataStore) async throws {
            let process = SessionCookies.networkProcess(of: store)
            try #require(process > 1)
            kill(process, SIGKILL)
            #expect(await until { SessionCookies.networkProcess(of: store) != process })
        }

        private func cookie(_ name: String, _ value: String = "1") -> HTTPCookie {
            HTTPCookie(properties: [.name: name, .value: value, .domain: "cookies.example.test", .path: "/"])!
        }

        private func saved() -> [String] {
            guard let data = try? Data(contentsOf: SessionCookies.file("default")),
                  let saved = try? JSONDecoder().decode(SavedCookies.self, from: data) else { return [] }
            return saved.cookies.map { "\($0.name)=\($0.value)" }
        }

        private func until(_ limit: Duration = .seconds(20), _ isTrue: () async -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + limit
            while ContinuousClock.now < deadline {
                if await isTrue() { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return await isTrue()
        }

        private func expectSaved(_ expected: [String], from store: WKWebsiteDataStore,
                                 sourceLocation: SourceLocation = #_sourceLocation) async {
            let isSaved = await until { saved() == expected }
            guard !isSaved else { return }
            let has = await store.httpCookieStore.allCookies().map(\.name).sorted()
            #expect(saved() == expected, "WebKit's store has \(has)", sourceLocation: sourceLocation)
        }

        @Test func aPageThatChangesNoCookiesHasNoneRead() async throws {
            let (cookies, store, page) = try await watching()
            defer {
                cookies.drop("default", erased: true)
                page.closePage()
            }
            await expectSaved(["sid=1"], from: store)

            let reads = try CookieReads()
            defer { reads.stop() }
            // As many as the timer has in the minute after a page.
            for _ in 0..<12 { await cookies.poll() }
            #expect(reads.count == 0)
        }

        @Test func aChangeIsSavedWithoutTheTimer() async throws {
            let (cookies, store, page) = try await watching(timer: false)
            defer {
                cookies.drop("default", erased: true)
                page.closePage()
            }
            await expectSaved(["sid=1"], from: store)
            await store.httpCookieStore.setCookie(cookie("sid", "2"))
            await expectSaved(["sid=2"], from: store)
        }

        /// The timer coming between a change and its save saves it, once.
        @Test func aChangeIsReadOnceWhenTheTimerGetsToItFirst() async throws {
            let (cookies, store, page) = try await watching()
            defer {
                cookies.drop("default", erased: true)
                page.closePage()
            }
            await expectSaved(["sid=1"], from: store)
            let reads = try CookieReads()
            defer { reads.stop() }
            cookies.changed("default")
            await cookies.poll()
            // Past the pause a change waits for.
            try await Task.sleep(for: .milliseconds(800))
            #expect(reads.count == 1)
        }

        /// A site that changes a cookie several times a second never leaves
        /// the pause Hop waits for, so the timer saves what it has.
        @Test func cookiesThatNeverSettleAreSavedByTheTimer() async throws {
            let (cookies, store, page) = try await watching()
            defer {
                cookies.drop("default", erased: true)
                page.closePage()
            }
            await expectSaved(["sid=1"], from: store)
            await store.httpCookieStore.setCookie(cookie("sid", "2"))
            #expect(await until {
                cookies.changed("default")   // Still changing.
                await cookies.poll()
                return saved() == ["sid=2"]
            })
        }

        /// The network process takes the session cookies with it, and WebKit
        /// tells the observer nothing about the next one until it's added again.
        @Test func aRestartedNetworkProcessGetsItsCookiesBackAndIsWatched() async throws {
            let (cookies, store, page) = try await watching()
            defer {
                cookies.drop("default", erased: true)
                page.closePage()
            }
            await expectSaved(["sid=1"], from: store)
            await cookies.poll()

            try await endNetworkProcess(of: store)
            await cookies.poll()
            #expect(await until { await store.httpCookieStore.allCookies().map(\.name) == ["sid"] })

            // The read after the restore may be what finds the first change;
            // only the observer can tell of the second.
            await store.httpCookieStore.setCookie(cookie("next"))
            await expectSaved(["next=1", "sid=1"], from: store)
            await store.httpCookieStore.setCookie(cookie("later"))
            await expectSaved(["later=1", "next=1", "sid=1"], from: store)
        }

        /// With nothing to bring back, the new process is still watched.
        @Test func aRestartWithNothingSavedIsStillWatched() async throws {
            let (cookies, store, page) = try await watching()
            defer {
                cookies.drop("default", erased: true)
                page.closePage()
            }
            await expectSaved(["sid=1"], from: store)
            await store.httpCookieStore.deleteCookie(cookie("sid"))
            await expectSaved([], from: store)
            await cookies.poll()

            try await endNetworkProcess(of: store)
            await cookies.poll()
            await store.httpCookieStore.setCookie(cookie("next"))
            await expectSaved(["next=1"], from: store)
            await store.httpCookieStore.setCookie(cookie("later"))
            await expectSaved(["later=1", "next=1"], from: store)
        }

        /// The process can go before Hop has ever looked which one it is.
        @Test func aRestartBeforeTheFirstSaveIsStillWatched() async throws {
            let (cookies, store, page) = try await watching()
            defer {
                cookies.drop("default", erased: true)
                page.closePage()
            }
            try await endNetworkProcess(of: store)
            await store.httpCookieStore.setCookie(cookie("next"))
            await expectSaved(["next=1"], from: store)
            await store.httpCookieStore.setCookie(cookie("later"))
            await expectSaved(["later=1", "next=1"], from: store)
        }

        /// The next process can go too, while the cookies are being put back.
        @Test func aSecondRestartDuringTheFirstOnesRestoreLosesNothing() async throws {
            let (cookies, store, page) = try await watching()
            defer {
                cookies.drop("default", erased: true)
                page.closePage()
            }
            await expectSaved(["sid=1"], from: store)
            try await endNetworkProcess(of: store)
            await cookies.poll()
            #expect(await until { SessionCookies.networkProcess(of: store) > 1 })
            try await endNetworkProcess(of: store)
            #expect(await until {
                await cookies.poll()
                return await store.httpCookieStore.allCookies().map(\.name) == ["sid"]
            })
            await store.httpCookieStore.setCookie(cookie("next"))
            await expectSaved(["next=1", "sid=1"], from: store)
            await store.httpCookieStore.setCookie(cookie("later"))
            await expectSaved(["later=1", "next=1", "sid=1"], from: store)
        }
    }
}

/// Counts how often every cookie in a store is read, while it lasts.
@MainActor private final class CookieReads {
    private(set) var count = 0
    private let method: Method
    private let original: IMP

    init() throws {
        let selector = NSSelectorFromString("getAllCookies:")
        method = try #require(class_getInstanceMethod(WKHTTPCookieStore.self, selector))
        original = method_getImplementation(method)
        typealias Read = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        let read = unsafeBitCast(original, to: Read.self)
        let counted: @convention(block) (AnyObject, AnyObject) -> Void = { [weak self] store, done in
            MainActor.assumeIsolated { self?.count += 1 }
            read(store, selector, done)
        }
        let counting = imp_implementationWithBlock(counted)
        method_setImplementation(method, counting)
    }

    func stop() { imp_removeBlock(method_setImplementation(method, original)) }
}

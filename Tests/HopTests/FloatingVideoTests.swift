import AppKit
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// Which video floats by itself, and which by hand.
    @MainActor @Suite(.serialized) struct FloatingVideoTests {
        init() { _ = Scratch.folder }

        private final class LoadWaiter: NSObject, WKNavigationDelegate {
            var continuation: CheckedContinuation<Void, Never>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                continuation?.resume()
                continuation = nil
            }
        }

        private func page(_ html: String, base: String = "https://example.test/") async -> (WKWebView, LoadWaiter) {
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                webView.loadHTMLString(html, baseURL: URL(string: base))
            }
            return (webView, waiter)
        }

        /// Gives each video the state the test wants (playing, muted, how
        /// long), in Hop's script world, where the float script looks.
        private func set(_ webView: WKWebView, _ states: [String: String]) async {
            let lines = states.map { id, props in
                "Object.entries({\(props)}).forEach(([k, v]) => Object.defineProperty(document.getElementById('\(id)'), k, { value: v, configurable: true }));"
            }.joined(separator: "\n")
            _ = try? await webView.evaluateJavaScript(lines, in: nil, contentWorld: .defaultClient)
        }

        private func pick(_ webView: WKWebView, byHand: Bool) async -> String {
            await FloatingVideo.run(FloatingVideo.float(byHand: byHand, dryRun: true), in: webView)
        }

        private static let playing = "paused: false, ended: false, readyState: 4, muted: false, volume: 1, duration: 600"

        @Test func onlyAVideoYoudMissFloatsByItself() async {
            let (webView, waiter) = await page("""
                <!doctype html><html><head><style>video { position: absolute; left: 0; top: 0 }</style></head><body>
                <video id="preview" width="900" height="500"></video>
                <video id="tiny" width="160" height="90"></video>
                <video id="clip" width="640" height="360"></video>
                <video id="main" width="640" height="360"></video>
                <video id="below" width="900" height="500" style="top:2000px"></video>
                <video id="optout" width="900" height="500" disablepictureinpicture></video>
                </body></html>
                """)
            _ = waiter
            // A muted preview, a tiny one, a short clip and one the page says
            // mustn't float: none of them. Of the two left, the one on screen.
            await set(webView, [
                "preview": "paused: false, ended: false, readyState: 4, muted: true, volume: 1, duration: 600",
                "tiny": Self.playing,
                "clip": "paused: false, ended: false, readyState: 4, muted: false, volume: 1, duration: 8",
                "main": Self.playing,
                "below": Self.playing,
                "optout": Self.playing,
            ])
            #expect(await pick(webView, byHand: false) == "would-pick:main")

            // Volume all the way down counts as muted. Scrolled out of view
            // (reading the comments under it) still floats.
            await set(webView, ["main": "paused: false, ended: false, readyState: 4, muted: false, volume: 0, duration: 600"])
            #expect(await pick(webView, byHand: false) == "would-pick:below")

            // Paused: never by itself.
            await set(webView, ["below": "paused: true, ended: false, readyState: 4, muted: false, volume: 1, duration: 600"])
            #expect(await pick(webView, byHand: false) == "none")

            // A live stream has no end: it floats.
            await set(webView, ["main": "paused: false, ended: false, readyState: 4, muted: false, volume: 1, duration: Infinity"])
            #expect(await pick(webView, byHand: false) == "would-pick:main")
        }

        @Test func byHandTakesPlayingFirstThenTheBiggestOnScreen() async {
            let (webView, waiter) = await page("""
                <!doctype html><html><head><style>video { position: absolute; left: 0; top: 0 }</style></head><body>
                <video id="big" width="900" height="500"></video>
                <video id="small" width="320" height="180"></video>
                <video id="below" width="900" height="500" style="top:2000px"></video>
                </body></html>
                """)
            _ = waiter
            let paused = "paused: true, ended: false, readyState: 4, muted: false, volume: 1, duration: 600"
            await set(webView, ["big": paused, "small": paused, "below": paused])
            #expect(await pick(webView, byHand: true) == "would-pick:big")
            // A muted video that's playing beats a bigger paused one.
            await set(webView, ["small": "paused: false, ended: false, readyState: 4, muted: true, volume: 1, duration: 5"])
            #expect(await pick(webView, byHand: true) == "would-pick:small")
        }
    }
}

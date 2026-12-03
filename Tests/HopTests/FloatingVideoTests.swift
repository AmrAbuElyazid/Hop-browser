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
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: .forTests)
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
            await FloatingVideo.run(FloatingVideo.pick(byHand: byHand, dryRun: true), in: webView)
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

        @Test func aVideoInsideAPlayersShadowRootIsFound() async {
            let (webView, waiter) = await page("""
                <!doctype html><html><body><div id="player"></div>
                <script>
                  const root = document.getElementById('player').attachShadow({ mode: 'open' });
                  root.innerHTML = '<video id="inner" width="640" height="360"></video>';
                </script></body></html>
                """)
            _ = waiter
            _ = try? await webView.evaluateJavaScript("""
                Object.entries({\(Self.playing)}).forEach(([k, v]) => Object.defineProperty(
                  document.getElementById('player').shadowRoot.getElementById('inner'), k, { value: v, configurable: true }));
                """, in: nil, contentWorld: .defaultClient)
            #expect(await pick(webView, byHand: false) == "would-pick:inner")
        }

        /// What the window shows: the video's picture, not the bars round it.
        @Test func theMeasureIsThePictureWithoutItsBars() async throws {
            let (webView, waiter) = await page("""
                <!doctype html><html><head><style>
                  body { margin: 0 }
                  video { position: absolute; left: 50px; top: 20px; border: 5px solid red; padding: 3px; width: 400px; height: 400px }
                </style></head><body><video id="v"></video></body></html>
                """)
            _ = waiter
            // A 16:9 picture in a square box: bars above and below.
            _ = try? await webView.evaluateJavaScript("""
                var v = document.getElementById('v');
                Object.defineProperty(v, 'videoWidth', { value: 1600 }); Object.defineProperty(v, 'videoHeight', { value: 900 });
                window.__hopFloat = v;
                """, in: nil, contentWorld: .defaultClient)
            let picture = try #require(FloatingVideo.Picture(await FloatingVideo.run(FloatingVideo.track, in: webView)))
            #expect(picture.crop == CGRect(x: 58, y: 115.5, width: 400, height: 225))
            #expect(picture.viewport == CGSize(width: 1000, height: 800))
            #expect(picture.videoSize == CGSize(width: 1600, height: 900))
            // Gone from the page: so the window knows.
            _ = try? await webView.evaluateJavaScript("document.getElementById('v').remove()", in: nil, contentWorld: .defaultClient)
            #expect(await FloatingVideo.run(FloatingVideo.track, in: webView) == "gone")
        }

        @Test func picturesReadFromScripts() {
            let picture = FloatingVideo.Picture("[10,20,640,360,1920,1080,1,0,1280,800]")
            #expect(picture?.crop == CGRect(x: 10, y: 20, width: 640, height: 360))
            #expect(picture?.paused == true)
            #expect(picture?.muted == false)
            #expect(picture?.crop(inViewOf: 640) == CGRect(x: 5, y: 10, width: 320, height: 180))
            #expect(FloatingVideo.Picture("none") == nil)
            #expect(FloatingVideo.Picture("gone") == nil)
            // Nothing to show: out of view.
            #expect(FloatingVideo.Picture("[0,0,0,0,1920,1080,0,0,1280,800]") == nil)
        }

        /// The page's own picture in picture calls, as its world sees them.
        @Test func pagesAskingGetHopsWindow() async throws {
            let configuration = WKWebViewConfiguration.forTests
            FloatingVideo.scripts.forEach(configuration.userContentController.addUserScript)
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
            let waiter = LoadWaiter()
            webView.navigationDelegate = waiter
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                webView.loadHTMLString("<video id='v'></video><video id='no' disablepictureinpicture></video>",
                                       baseURL: URL(string: "https://example.test/"))
            }
            func page(_ script: String) async throws -> String {
                let result = try await webView.callAsyncJavaScript(script, contentWorld: .page)
                return result.map { "\($0)" } ?? "nil"
            }
            #expect(try await page("return String(document.pictureInPictureEnabled)") == "true")
            #expect(try await page("return String(document.getElementById('v').webkitSupportsPresentationMode('picture-in-picture'))") == "true")
            #expect(try await page("return String(document.getElementById('no').webkitSupportsPresentationMode('picture-in-picture'))") == "false")
            #expect(try await page("return document.getElementById('v').webkitPresentationMode") == "inline")
            #expect(try await page("return String(document.pictureInPictureElement)") == "null")
            // Turned off by the page: refused, as WebKit would.
            #expect(try await page("try { await document.getElementById('no').requestPictureInPicture(); return 'yes'; } catch (e) { return e.name; }")
                    == "InvalidStateError")
            // Nothing floating: nothing to leave.
            #expect(try await page("try { await document.exitPictureInPicture(); return 'yes'; } catch (e) { return e.name; }")
                    == "InvalidStateError")
            // While Hop floats it, the page sees it in picture in picture.
            _ = try await webView.callAsyncJavaScript("document.getElementById('v').setAttribute('\(FloatingVideo.mark)', '')",
                                                      contentWorld: .defaultClient)
            #expect(try await page("return document.getElementById('v').webkitPresentationMode") == "picture-in-picture")
            #expect(try await page("return String(document.pictureInPictureElement === document.getElementById('v'))") == "true")
        }
    }
}

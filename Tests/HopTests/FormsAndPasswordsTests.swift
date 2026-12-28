import Foundation
import Testing
import WebKit
@testable import Hop

/// Pure origin checks for sign-in forms.
@Suite struct FormsOriginTests {
    @Test func allowsHTTPSAndLocalhostOnly() {
        #expect(Forms.isAllowed(scheme: "https", host: "example.com"))
        #expect(Forms.isAllowed(scheme: "HTTPS", host: "Login.Example.com"))
        #expect(Forms.isAllowed(scheme: "http", host: "localhost"))
        #expect(Forms.isAllowed(scheme: "http", host: "127.0.0.1"))
        #expect(Forms.isAllowed(scheme: "http", host: "LOCALHOST"))

        // Cleartext remote HTTP, file://, data:, empty host are always refused.
        #expect(!Forms.isAllowed(scheme: "http", host: "example.com"))
        #expect(!Forms.isAllowed(scheme: "file", host: ""))
        #expect(!Forms.isAllowed(scheme: "https", host: ""))
        #expect(!Forms.isAllowed(scheme: "data", host: "example.com"))
        #expect(!Forms.isAllowed(scheme: "http", host: "localhost.evil.com"))

        // A site opened in spite of its certificate counts as http.
        #expect(!Forms.isAllowed(scheme: "https", host: "example.com", isExcepted: true))
        #expect(Forms.isAllowed(scheme: "https", host: "localhost", isExcepted: true))
    }
}

extension AllTests {
    /// Sign-in form detection/fill script in headless WKWebView and Browser password offer flow.
    @MainActor @Suite(.serialized) struct FormsAndPasswordsTests {
        init() { _ = Scratch.folder }

        @Test func signInOfferLifecycleRespectsPrivateNeverSaveBackgroundAndUpdates() {
            Passwords.forTests = true
            Passwords.all().forEach(Passwords.delete)
            defer { Passwords.all().forEach(Passwords.delete) }

            let browser = Scratch.browser()
            let tab1 = browser.newTab(URL(string: "https://signin.example/login")!)
            let tab2 = browser.newTab(URL(string: "https://other.example/")!)
            browser.select(tab1)
            let wv1 = tab1.webView!
            let wv2 = tab2.webView!

            // Background tab submission never puts an offer over the active tab.
            browser.signInSent(host: "other.example", username: "bob", password: "secret", in: wv2)
            #expect(browser.passwordOffer == nil)

            // Active tab submission creates a `.save` offer with `update: false`.
            browser.signInSent(host: "signin.example", username: "ada", password: "pw1", in: wv1)
            let cred = Credential(host: "signin.example", username: "ada")
            #expect(browser.passwordOffer == .save(cred, password: "pw1", update: false))

            // Saving persists to test keychain and clears offer.
            browser.savePassword()
            #expect(browser.passwordOffer == nil)
            #expect(Passwords.password(for: cred) == "pw1")

            // Submitting the exact same unchanged password suppresses the offer.
            browser.signInSent(host: "signin.example", username: "ada", password: "pw1", in: wv1)
            #expect(browser.passwordOffer == nil)

            // Submitting a new password offers `.save(..., update: true)`.
            browser.signInSent(host: "signin.example", username: "ada", password: "pw2", in: wv1)
            #expect(browser.passwordOffer == .save(cred, password: "pw2", update: true))

            // Choosing "Never for This Site" marks prefs and blocks future offers.
            browser.neverSavePasswords()
            #expect(browser.passwordOffer == nil)
            #expect(browser.prefs(for: URL(string: "https://signin.example")!).neverSavePasswords)
            browser.signInSent(host: "signin.example", username: "ada", password: "pw3", in: wv1)
            #expect(browser.passwordOffer == nil)

            // Private window never offers to save passwords.
            let priv = Browser.makePrivate(settings: browser.settings)
            defer { priv.library.teardownForTests() }
            let privTab = priv.newTab(URL(string: "https://fresh.example/login")!)
            priv.signInSent(host: "fresh.example", username: "ada", password: "secret", in: privTab.webView!)
            #expect(priv.passwordOffer == nil)
        }

        private final class FrameCatcher: NSObject, WKScriptMessageHandler {
            var frame: WKFrameInfo?
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                frame = message.frameInfo
            }
        }

        /// The offer to fill a form in a peek goes as the peek closes: the
        /// page under it isn't the one that asked. One to save stays.
        @Test func aPeeksFillOfferGoesWithIt() async throws {
            Passwords.forTests = true
            Passwords.all().forEach(Passwords.delete)
            defer { Passwords.all().forEach(Passwords.delete) }
            let cred = Credential(host: "signin.example", username: "ada")
            let browser = Scratch.browser()
            let under = browser.newTab(URL(string: "about:blank#under"))
            defer {
                browser.closePeek()
                browser.close(under)
            }
            browser.peek(try #require(URL(string: "about:blank#peek")), from: under)
            let page = try #require(browser.peek?.webView)
            let catcher = FrameCatcher()
            page.configuration.userContentController.add(catcher, contentWorld: .defaultClient, name: "frame")
            let deadline = ContinuousClock.now + .seconds(10)
            while catcher.frame == nil, ContinuousClock.now < deadline {
                _ = try? await page.evaluateJavaScript("webkit.messageHandlers.frame.postMessage(1)", in: nil, contentWorld: .defaultClient)
                try await Task.sleep(for: .milliseconds(20))
            }
            let frame = try #require(catcher.frame)

            browser.signInSent(host: cred.host, username: cred.username, password: "pw", in: page)
            #expect(browser.passwordOffer == .save(cred, password: "pw", update: false))
            browser.savePassword()
            browser.signInFocused(host: cred.host, frame: frame, in: page)
            #expect(browser.passwordOffer == .fill(host: cred.host, accounts: [cred]))
            browser.closePeek()
            #expect(browser.passwordOffer == nil)
            #expect(browser.fillTarget == nil)

            browser.peek(try #require(URL(string: "about:blank#again")), from: under)
            browser.signInSent(host: cred.host, username: "bob", password: "pw", in: try #require(browser.peek?.webView))
            browser.closePeek()
            #expect(browser.passwordOffer != nil)
        }

        private final class FormRecorder: NSObject, WKScriptMessageHandler {
            var messages: [[String: Any]] = []
            func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
                if let body = message.body as? [String: Any] { messages.append(body) }
            }
        }

        @Test func formsScriptDetectsFocusSubmitIgnoresToggleAndFillsSafely() async throws {
            let recorder = FormRecorder()
            let controller = WKUserContentController()
            controller.addUserScript(Forms.script)
            controller.add(recorder, contentWorld: .defaultClient, name: Forms.handlerName)
            let config = WKWebViewConfiguration()
            config.userContentController = controller
            config.websiteDataStore = .nonPersistent()
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
            defer {
                controller.removeScriptMessageHandler(forName: Forms.handlerName, contentWorld: .defaultClient)
                webView.closePage()
            }

            let html = """
            <!doctype html><html><body>
              <form id="f" onsubmit="event.preventDefault()">
                <input id="q" name="search" type="text">
                <input id="u" type="email" autocomplete="username">
                <input id="p" type="password">
                <button id="reveal" type="button" aria-label="Show password">Show</button>
                <button id="submit" type="submit">Sign In</button>
              </form>
            </body></html>
            """
            try await PageLoader.load(html, base: "https://auth.example/login", in: webView)

            // Focusing the password field sends a focus event; clicking the "Show password" toggle does NOT trigger submit.
            _ = try await webView.callAsyncJavaScript("""
                document.getElementById('p').dispatchEvent(new FocusEvent('focusin', { bubbles: true }));
                document.getElementById('u').value = 'ada@example.com';
                document.getElementById('p').value = 's3cr3t';
                document.getElementById('reveal').click();
                """, contentWorld: .page)

            let deadlineFocus = ContinuousClock.now + .seconds(2)
            while !recorder.messages.contains(where: { $0["type"] as? String == "focus" }), ContinuousClock.now < deadlineFocus {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(recorder.messages.contains { $0["type"] as? String == "focus" })
            #expect(!recorder.messages.contains { $0["type"] as? String == "submit" })

            // Clicking the real Sign In button posts username + password (ignoring the search input).
            _ = try await webView.callAsyncJavaScript("document.getElementById('submit').click();", contentWorld: .page)
            let deadlineSubmit = ContinuousClock.now + .seconds(2)
            while !recorder.messages.contains(where: { $0["type"] as? String == "submit" }), ContinuousClock.now < deadlineSubmit {
                try await Task.sleep(for: .milliseconds(20))
            }
            let submitMsg = try #require(recorder.messages.first { $0["type"] as? String == "submit" })
            #expect(submitMsg["username"] as? String == "ada@example.com")
            #expect(submitMsg["password"] as? String == "s3cr3t")

            // Forms.fill refuses a mismatched host and succeeds on the matching HTTPS host.
            let wrongHost = try await webView.callAsyncJavaScript(
                Forms.fill,
                arguments: ["username": "new@example.com", "secret": "newpw", "host": "other.example"],
                contentWorld: .defaultClient
            ) as? Bool
            #expect(wrongHost == false)

            let rightHost = try await webView.callAsyncJavaScript(
                Forms.fill,
                arguments: ["username": "new@example.com", "secret": "newpw", "host": "auth.example"],
                contentWorld: .defaultClient
            ) as? Bool
            #expect(rightHost == true)
            let filled = try await webView.callAsyncJavaScript(
                "return [document.getElementById('u').value, document.getElementById('p').value];",
                contentWorld: .page
            ) as? [String]
            #expect(filled == ["new@example.com", "newpw"])
        }
    }
}

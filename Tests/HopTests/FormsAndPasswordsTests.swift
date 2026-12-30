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

        /// A page with the form script in it, and what the script has said.
        private final class FormPage {
            let recorder = FormRecorder()
            let webView: WKWebView

            init(_ body: String) async throws {
                let controller = WKUserContentController()
                controller.addUserScript(Forms.script)
                controller.add(recorder, contentWorld: .defaultClient, name: Forms.handlerName)
                let config = WKWebViewConfiguration()
                config.userContentController = controller
                config.websiteDataStore = .nonPersistent()
                webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
                try await PageLoader.load("<!doctype html><html><body>\(body)</body></html>", base: "https://auth.example/login", in: webView)
            }

            func close() {
                webView.configuration.userContentController.removeScriptMessageHandler(forName: Forms.handlerName, contentWorld: .defaultClient)
                webView.closePage()
            }

            @discardableResult
            func run(_ js: String) async throws -> Any? {
                try await webView.callAsyncJavaScript(js, contentWorld: .page)
            }

            /// The next message of that type, or nil if none comes. Messages
            /// arrive in order, so one from the script's world marks the end.
            func said(_ type: String) async throws -> [String: Any]? {
                _ = try await webView.callAsyncJavaScript("webkit.messageHandlers.hopForms.postMessage({ type: 'end' })", contentWorld: .defaultClient)
                let deadline = ContinuousClock.now + .seconds(5)
                while !recorder.messages.contains(where: { $0["type"] as? String == "end" }), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try #require(recorder.messages.contains { $0["type"] as? String == "end" })
                defer { recorder.messages = [] }
                return recorder.messages.first { $0["type"] as? String == type }
            }
        }

        /// The second screen of a two-step sign-in shows only the password; the
        /// name from the first is in a field out of sight.
        @Test(arguments: [
            (#"<input type="text" autocomplete="username" value="ada" style="display:none">"#, "ada"),
            (#"<input type="hidden" autocomplete="username" value="ada">"#, "ada"),
            (#"<div style="display:none"><input type="email" value="ada@example.com"></div>"#, "ada@example.com"),
            (#"<input type="hidden" name="csrf" value="token"><input type="text" name="trap" value="x" style="display:none">"#, ""),
            (#"<input type="email" value="old@example.com" style="display:none"><input type="text" value="ada">"#, "ada"),
            (#"<input type="hidden" autocomplete="section-email one-time-code" value="123456">"#, ""),
        ])
        func aNameOutOfSightIsSentWithThePassword(fields: String, name: String) async throws {
            let page = try await FormPage("""
                <form onsubmit="event.preventDefault()">\(fields)
                  <input id="p" type="password" value="s3cr3t"><button id="go">Sign In</button>
                </form>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('go').click()")
            let sent = try #require(try await page.said("submit"))
            #expect(sent["username"] as? String == name)
            #expect(sent["password"] as? String == "s3cr3t")
        }

        /// An email asked for in plain sight after the password isn't the name.
        @Test func anEmailInSightAfterThePasswordIsNotTheName() async throws {
            let page = try await FormPage("""
                <form onsubmit="event.preventDefault()"><input type="password" value="s3cr3t">
                  <input type="email" value="recovery@example.com"><button id="go">Sign In</button></form>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('go').click()")
            #expect(try await page.said("submit")?["username"] as? String == "")
        }

        /// Without a name there's no telling whose password it is, so it never
        /// takes the place of another one.
        @Test func aSignInWithNoNameNeverReplacesAnother() {
            Passwords.forTests = true
            Passwords.all().forEach(Passwords.delete)
            defer { Passwords.all().forEach(Passwords.delete) }
            let browser = Scratch.browser()
            defer { browser.library.teardownForTests() }
            let page = browser.newTab(URL(string: "about:blank")!).webView!
            let nameless = Credential(host: "signin.example", username: "")

            // A named one on the site isn't mistaken for it.
            #expect(Passwords.save("ada's", for: Credential(host: "signin.example", username: "ada")))
            #expect(Passwords.password(for: nameless) == nil)

            // One saved from another window while this offer was up stays too,
            // and the offer says it couldn't be saved.
            browser.signInSent(host: "signin.example", username: "", password: "late", in: page)
            #expect(Passwords.save("early", for: nameless))
            browser.savePassword()
            #expect(Passwords.password(for: nameless) == "early")
            #expect(browser.passwordSaveFailed)
            // The next offer starts afresh.
            browser.signInSent(host: "signin.example", username: "eve", password: "eve's", in: page)
            #expect(!browser.passwordSaveFailed)
            browser.dismissPasswordOffer()
            Passwords.delete(nameless)

            browser.signInSent(host: "signin.example", username: "", password: "first", in: page)
            #expect(browser.passwordOffer == .save(nameless, password: "first", update: false))
            browser.savePassword()

            browser.signInSent(host: "signin.example", username: "", password: "second", in: page)
            #expect(browser.passwordOffer == nil)
            #expect(Passwords.password(for: nameless) == "first")

            browser.signInSent(host: "signin.example", username: "bob", password: "second", in: page)
            #expect(browser.passwordOffer == .save(Credential(host: "signin.example", username: "bob"), password: "second", update: false))
        }

        @Test func credentialsAreTheOnesForThatSite() {
            Passwords.forTests = true
            Passwords.all().forEach(Passwords.delete)
            defer { Passwords.all().forEach(Passwords.delete) }
            for (host, name) in [("signin.example", "bob"), ("signin.example", ""), ("signin.example", "ada"),
                                 ("my.signin.example", "eve"), ("signin.example.org", "eve")] {
                #expect(Passwords.save("pw", for: Credential(host: host, username: name)))
            }
            #expect(Passwords.credentials(for: "SignIn.example").map(\.username) == ["", "ada", "bob"])
            #expect(Passwords.credentials(for: "example").isEmpty)
        }

        /// With no name beside it, one in a form of its own will do.
        @Test func aPasswordInNoFormTakesANameFromAFormBeforeIt() async throws {
            let page = try await FormPage("""
                <form><input id="u" type="email" value="ada@example.com"></form>
                <input type="password" value="s3cr3t"><button id="go">Sign In</button>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('go').click()")
            #expect(try await page.said("submit")?["username"] as? String == "ada@example.com")
        }

        /// A search field in no form isn't nearer than the name right before the password.
        @Test func aStrayTextFieldIsNotTheNameOfAPasswordInNoForm() async throws {
            let page = try await FormPage("""
                <input type="text" value="lemon cake"><form><input type="email" value="ada@example.com"></form>
                <input type="password" value="s3cr3t"><button id="go">Sign In</button>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('go').click()")
            #expect(try await page.said("submit")?["username"] as? String == "ada@example.com")
        }

        /// An empty password field in no form doesn't hide the filled one in a form.
        @Test func aButtonOutsideTheFormSendsTheFilledPassword() async throws {
            let page = try await FormPage("""
                <input type="password" style="visibility:hidden">
                <form><input type="text" value="ada"><input type="password" value="s3cr3t"></form><button id="go">Sign In</button>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('go').click()")
            let sent = try await page.said("submit")
            #expect(sent?["username"] as? String == "ada")
            #expect(sent?["password"] as? String == "s3cr3t")
        }

        /// A button outside the form still sends what's in it.
        @Test func aButtonOutsideTheFormSendsIt() async throws {
            let page = try await FormPage("""
                <form><input type="text" value="ada"><input type="password" value="s3cr3t"></form><button id="go">Sign In</button>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('go').click()")
            #expect(try await page.said("submit")?["username"] as? String == "ada")
        }

        /// Another account's password chosen on the second screen is still
        /// that account's, whatever name the first screen left behind.
        @Test func aFilledPasswordKeepsTheNameItCameWith() async throws {
            let page = try await FormPage("""
                <form id="f" onsubmit="event.preventDefault()"><input type="hidden" autocomplete="username" value="ada">
                  <input id="p" type="password"></form>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('p').dispatchEvent(new FocusEvent('focusin', { bubbles: true }))")
            _ = try await page.webView.callAsyncJavaScript(
                Forms.fill, arguments: ["username": "bob", "secret": "bob's", "host": "auth.example"], contentWorld: .defaultClient)
            // The page saying it changed, when it didn't, makes no difference.
            try await page.run("""
                document.getElementById('p').dispatchEvent(new Event('input', { bubbles: true }));
                document.getElementById('f').requestSubmit();
                """)
            #expect(try await page.said("submit")?["username"] as? String == "bob")
            // With another password in it, it's the page's name again; a script
            // that puts one there says nothing.
            try await page.run("document.getElementById('p').value = 'typed'; document.getElementById('f').requestSubmit()")
            #expect(try await page.said("submit")?["username"] as? String == "ada")
        }

        /// A page that sends its form the moment the password is in it hears of
        /// the account that was picked, not the name left from the first screen.
        @Test(arguments: ["input", "change"])
        func aPageThatSendsAsItIsFilledSendsTheAccountPicked(event: String) async throws {
            let page = try await FormPage("""
                <form id="f" onsubmit="event.preventDefault()"><input type="hidden" autocomplete="username" value="ada">
                  <input id="p" type="password" on\(event)="this.form.requestSubmit()"></form>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('p').dispatchEvent(new FocusEvent('focusin', { bubbles: true }))")
            _ = try await page.webView.callAsyncJavaScript(
                Forms.fill, arguments: ["username": "bob", "secret": "bob's", "host": "auth.example"], contentWorld: .defaultClient)
            let sent = try await page.said("submit")
            #expect(sent?["username"] as? String == "bob")
            #expect(sent?["password"] as? String == "bob's")
        }

        /// The first filled password on the page is the one sent, not one in no form after it.
        @Test func aButtonOutsideTheFormSendsTheFirstFilledPassword() async throws {
            let page = try await FormPage("""
                <form><input type="text" value="ada"><input type="password" value="s3cr3t"></form>
                <button id="go">Sign In</button><input type="password" value="other">
                """)
            defer { page.close() }
            try await page.run("document.getElementById('go').click()")
            let sent = try await page.said("submit")
            #expect(sent?["username"] as? String == "ada")
            #expect(sent?["password"] as? String == "s3cr3t")
        }

        /// A PIN box in a web component before the sign-in is no part of it.
        @Test func aPINBoxInAComponentIsNeitherFilledNorSent() async throws {
            let page = try await FormPage("""
                <pin-box></pin-box><input id="u" type="text" autocomplete="username"><input id="p" type="password"><button id="go">Sign In</button>
                <script>document.querySelector('pin-box').attachShadow({ mode: 'open' }).innerHTML = '<input type="password">'</script>
                """)
            defer { page.close() }
            try await page.run("document.getElementById('u').dispatchEvent(new FocusEvent('focusin', { bubbles: true }))")
            _ = try await page.webView.callAsyncJavaScript(
                Forms.fill, arguments: ["username": "ada", "secret": "s3cr3t", "host": "auth.example"], contentWorld: .defaultClient)
            let values = try await page.run("""
                const pin = document.querySelector('pin-box').shadowRoot.querySelector('input');
                const values = [document.getElementById('u').value, document.getElementById('p').value, pin.value];
                pin.value = '1234';
                document.getElementById('go').click();
                return values;
                """) as? [String]
            #expect(values == ["ada", "s3cr3t", ""])
            let sent = try await page.said("submit")
            #expect(sent?["username"] as? String == "ada")
            #expect(sent?["password"] as? String == "s3cr3t")
        }
    }
}

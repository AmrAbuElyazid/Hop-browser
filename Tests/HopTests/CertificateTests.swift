import Foundation
import HopAgent
import Network
import Testing
import WebKit
@testable import Hop

/// An HTTPS server on this Mac whose certificate it made up itself, as a
/// router's or a dev server's is. The certificate and its key live in memory
/// and in a folder deleted at once, never in the Keychain.
nonisolated final class SelfSignedServer: @unchecked Sendable {
    let port: UInt16
    let identity: SecIdentity
    private let listener: NWListener
    private let queue = DispatchQueue(label: "sh.amr.hop.tests.tls")
    private let pages: [String: String]
    private let lock = NSLock()
    private let keepsConnections: Bool
    private var seen: [String] = []
    private var connections: [NWConnection] = []

    var baseURL: String { "https://127.0.0.1:\(port)" }

    /// `keepsConnections`: as servers do, so WebKit doesn't ask about the
    /// certificate again; without it, every request is a new connection.
    init(pages: [String: String], port: UInt16 = 0, keepsConnections: Bool = true, identity: SecIdentity? = nil) async throws {
        self.pages = pages
        self.keepsConnections = keepsConnections
        let tls = NWProtocolTLS.Options()
        self.identity = try identity ?? Self.madeUpIdentity()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try #require(sec_identity_create(self.identity)))
        // Every connection shows its certificate again.
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
        let parameters = NWParameters(tls: tls)
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let queue = queue
        self.port = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: queue)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            lock.lock()
            connections.append(connection)
            lock.unlock()
            connection.start(queue: queue)
            serve(connection)
        }
    }

    deinit { stop() }

    func stop() {
        listener.cancel()
        lock.lock()
        defer { lock.unlock() }
        connections.forEach { $0.cancel() }
        connections = []
    }

    func hits(_ path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return seen.count { $0 == path }
    }

    private func serve(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data else { return connection.cancel() }
            let target = String(decoding: data, as: UTF8.self).split(separator: " ").dropFirst().first ?? "/"
            let path = String(target.split(separator: "?").first ?? "/")
            lock.lock()
            seen.append(path)
            lock.unlock()
            let body = pages[path]
            let head = "HTTP/1.1 \(body == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: text/html\r\n"
                + "Cache-Control: no-store\r\nContent-Length: \((body ?? "").utf8.count)\r\nConnection: \(keepsConnections ? "keep-alive" : "close")\r\n\r\n"
            connection.send(content: Data((head + (body ?? "")).utf8), completion: .contentProcessed { [weak self] _ in
                if let self, keepsConnections { serve(connection) } else { connection.cancel() }
            })
        }
    }

    /// A new certificate for 127.0.0.1 each time, that nothing vouches for.
    private static func madeUpIdentity() throws -> SecIdentity {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hop-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("[req]\ndistinguished_name=dn\nx509_extensions=ext\nprompt=no\n[dn]\nCN=127.0.0.1\n[ext]\nsubjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n".utf8)
            .write(to: folder.appendingPathComponent("made-up.cnf"))
        func openssl(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = folder
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "30", "-config", "made-up.cnf",
                    "-keyout", "key.pem", "-out", "cert.pem")
        try openssl("pkcs12", "-export", "-inkey", "key.pem", "-in", "cert.pem", "-out", "both.p12", "-passout", "pass:made-up")
        let options = [kSecImportExportPassphrase: "made-up", kSecImportToMemoryOnly: true] as CFDictionary
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: folder.appendingPathComponent("both.p12")) as CFData, options, &items)
        try #require(status == errSecSuccess)
        let first = try #require((items as? [[String: Any]])?.first)
        return try #require(first[kSecImportItemIdentity as String]) as! SecIdentity
    }
}

extension AllTests {
    /// Open Anyway, on the card for a page whose certificate nothing vouches for.
    @MainActor @Suite(.serialized) struct CertificateTests {
        private func eventually(_ timeout: Duration = .seconds(10), _ condition: () async -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while !(await condition()) {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }

        private func close(_ browser: Browser) {
            for tab in Array(browser.tabs.values) { browser.close(tab) }
        }

        /// The card's words, once it's up.
        private func card(in tab: BrowserTab) async throws -> String {
            let webView = try #require(tab.webView)
            #expect(await eventually { webView.shownURL == PageError.cardURL && !webView.isLoading })
            return try await webView.callAsyncJavaScript("return document.body.innerText", contentWorld: .defaultClient) as? String ?? ""
        }

        private func offers(_ tab: BrowserTab) async throws -> Bool {
            try await card(in: tab).contains("Open Anyway")
        }

        /// Counts as your click, as all Hop's own scripts do.
        private func clickOpenAnyway(in tab: BrowserTab) async throws {
            _ = try await tab.webView?.callAsyncJavaScript("document.getElementById('open').click()", contentWorld: .defaultClient)
        }

        private func shows(_ title: String, in tab: BrowserTab) async -> Bool {
            await eventually { tab.title == title && tab.webView?.shownURL?.scheme == "https" && tab.webView?.isLoading == false }
        }

        @Test func aPageOpensInSpiteOfItsCertificateOnlyOnceYouSaySo() async throws {
            let server = try await SelfSignedServer(pages: ["/": "<title>Router</title>", "/more": "<title>More</title>"])
            let other = try await SelfSignedServer(pages: ["/": "<title>Other</title>"])
            let browser = Scratch.browser()
            defer { close(browser); server.stop(); other.stop() }
            let url = try #require(URL(string: server.baseURL + "/")), more = try #require(URL(string: server.baseURL + "/more"))

            let tab = browser.newTab(url)
            #expect(try await offers(tab))
            // Trying again gets the same card.
            _ = try await tab.webView?.callAsyncJavaScript("window.isOldCard = true; document.getElementById('retry').click()", contentWorld: .defaultClient)
            #expect(await eventually {
                (try? await tab.webView?.callAsyncJavaScript("return !window.isOldCard", contentWorld: .defaultClient) as? Bool) == true
            })
            #expect(try await offers(tab))
            #expect(server.hits("/") == 0)
            try await clickOpenAnyway(in: tab)
            #expect(await shows("Router", in: tab))
            #expect(tab.url == url)
            #expect(!browser.isSecure(url))

            // Remembered for the site, in every tab, but for no other: not
            // one on another port, nor in a private window.
            #expect(await shows("More", in: browser.newTab(more)))
            #expect(try await offers(browser.newTab(try #require(URL(string: other.baseURL + "/")))))
            let priv = Browser.makePrivate(settings: browser.settings)
            defer { priv.closeEverything() }
            #expect(try await offers(priv.newTab(url)))
        }

        @Test func whatYouAllowedASiteBeforeDoesntCountThere() async throws {
            let server = try await SelfSignedServer(pages: ["/": "<title>Router</title>"])
            let browser = Scratch.browser()
            defer { close(browser); server.stop() }
            browser.updateSite("127.0.0.1") {
                $0.camera = true
                $0.microphone = false
                $0.location = true
                $0.downloads = true
            }
            let tab = browser.newTab(try #require(URL(string: server.baseURL + "/")))
            #expect(try await offers(tab))
            let webView = try #require(tab.webView)
            #expect(await browser.askForCapture(.camera, host: "127.0.0.1", tab: tab, in: webView) == .grant)
            #expect(browser.downloadsAnswer(for: "127.0.0.1", in: tab) == true)
            try await clickOpenAnyway(in: tab)
            #expect(await shows("Router", in: tab))
            // With no window here to ask over, asking comes to a no.
            #expect(await browser.askForCapture(.camera, host: "127.0.0.1", tab: tab, in: webView) == .deny)
            #expect(await browser.askForLocation(host: "127.0.0.1", tab: tab, in: webView) == .deny)
            #expect(browser.downloadsAnswer(for: "127.0.0.1", in: tab) == nil)
            // A no still is one, and what was remembered stays for the real site.
            browser.updateSite("127.0.0.1") { $0.downloads = false }
            #expect(browser.downloadsAnswer(for: "127.0.0.1", in: tab) == false)
            #expect(browser.prefs(for: tab.url).camera == true)
            // An answer now isn't kept.
            let asking = Task { await browser.ask(.location, site: "127.0.0.1", tab: tab) }
            #expect(await eventually { browser.pageQuestion != nil })
            #expect(browser.pageQuestion?.remembers == false)
            browser.answerQuestion(.unanswered)
            _ = await asking.value
        }

        /// A yes is WebKit's to remember too, and mustn't be good for more than its site.
        @Test(arguments: [true, false])
        func theSameCertificateIsAskedAboutAtAnyOtherSite(inTheSameTab: Bool) async throws {
            let server = try await SelfSignedServer(pages: ["/": "<title>Router</title>"], keepsConnections: false)
            let other = try await SelfSignedServer(pages: ["/": "<title>Other</title>"], keepsConnections: false, identity: server.identity)
            let browser = Scratch.browser()
            defer { close(browser); server.stop(); other.stop() }
            let tab = browser.newTab(try #require(URL(string: server.baseURL + "/")))
            #expect(try await offers(tab))
            try await clickOpenAnyway(in: tab)
            #expect(await shows("Router", in: tab))
            for address in ["https://127.0.0.1:\(other.port)/", "https://localhost:\(other.port)/"] {
                let url = try #require(URL(string: address))
                let next = inTheSameTab ? tab : browser.newTab(url)
                if inTheSameTab { browser.load(url, in: tab) }
                #expect(try await offers(next), "\(address)")
            }
            #expect(other.hits("/") == 0)
        }

        @Test func aYesInTheTabToASitesDownloadsDoesntCountThereEither() throws {
            let browser = Scratch.browser()
            defer { close(browser) }
            let tab = browser.newTab(.blank)
            let site = try #require(CertificateExceptions.Site(URL(string: "https://nas.example.com")))
            try #require(browser.certificates(for: tab)).accept(.init(site: site, certificate: Data([1])))
            // Said on www.example.com, and good for the whole site in this tab.
            tab.downloads.answers["example.com"] = true
            #expect(browser.downloadsAnswer(for: "www.example.com", in: tab) == true)
            #expect(browser.downloadsAnswer(for: "nas.example.com", in: tab) == nil)
            tab.downloads.answers["example.com"] = false
            #expect(browser.downloadsAnswer(for: "nas.example.com", in: tab) == false)
            browser.updateSite("nas.example.com") { $0.downloads = true }
            #expect(browser.downloadsAnswer(for: "nas.example.com", in: tab) == false)
        }

        @Test func aYesToADownloadThereIsntKeptForTheRestOfTheSite() async throws {
            let browser = Scratch.browser()
            let tab = browser.newTab(URL(string: "about:blank#ask"))
            let webView = try #require(tab.webView)
            // Seen by nobody, but there to ask over.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = webView
            window.alphaValue = 0
            window.orderBack(nil)
            defer { browser.answerQuestion(.unanswered); close(browser); window.close() }
            #expect(await eventually { webView.url != nil && !webView.isLoading })
            let site = try #require(CertificateExceptions.Site(URL(string: "https://nas.example.com")))
            try #require(browser.certificates(for: tab)).accept(.init(site: site, certificate: Data([1])))

            for isAllowed in [true, false] {
                async let answer = browser.mayDownload("file.zip", for: "nas.example.com", in: tab)
                try #require(await eventually { browser.pageQuestion != nil })
                browser.answerQuestion(PageAnswer(allowed: isAllowed))
                #expect(await answer == isAllowed)
                #expect(browser.downloadsAnswer(for: "app.example.com", in: tab) == (isAllowed ? nil : false))
            }
        }

        @Test func anIPv6AddressIsTheSameHostWithItsBracketsOrWithout() throws {
            let exceptions = CertificateExceptions()
            let site = try #require(CertificateExceptions.Site(URL(string: "https://[fe80::1]:8443")))
            exceptions.accept(.init(site: site, certificate: Data([1])))
            #expect(exceptions.covers(host: "[fe80::1]"))
            #expect(exceptions.covers(host: "fe80::1"))
            #expect(!exceptions.covers(host: "fe80::2"))
        }

        @Test func anotherProfileIsAskedForItself() async throws {
            let server = try await SelfSignedServer(pages: ["/": "<title>Router</title>"])
            let browser = Scratch.browser()
            defer { close(browser); server.stop() }
            let url = try #require(URL(string: server.baseURL + "/"))
            let tab = browser.newTab(url)
            #expect(try await offers(tab))
            try await clickOpenAnyway(in: tab)
            #expect(await shows("Router", in: tab))
            let mine = try #require(browser.certificates(for: tab)), site = CertificateExceptions.Site(url)
            #expect(mine.covers(site))
            #expect(!browser.library.certificates(for: UUID()).covers(site))
        }

        /// As a router does when you type its address without https.
        @Test func aRedirectToASiteYouLetThroughOpensIt() async throws {
            let server = try await SelfSignedServer(pages: ["/": "<title>Router</title>"])
            let plain = try LiveTestHTTPServer(routes: ["/": (302, "text/html", Data(), 0)], headers: ["/": ["Location": server.baseURL + "/"]])
            let browser = Scratch.browser()
            defer { close(browser); server.stop(); plain.stop() }
            let url = try #require(URL(string: plain.baseURL + "/"))
            let tab = browser.newTab(url)
            #expect(try await offers(tab))
            try await clickOpenAnyway(in: tab)
            #expect(await shows("Router", in: tab))
            #expect(await shows("Router", in: browser.newTab(url)))
        }

        @Test func aChangedCertificateIsRefusedWithoutAnOffer() async throws {
            let first = try await SelfSignedServer(pages: ["/": "<title>Router</title>"])
            let browser = Scratch.browser()
            defer { close(browser); first.stop() }
            let tab = browser.newTab(try #require(URL(string: first.baseURL + "/")))
            #expect(try await offers(tab))
            try await clickOpenAnyway(in: tab)
            #expect(await shows("Router", in: tab))

            first.stop()
            var second: SelfSignedServer?
            #expect(await eventually {
                second = try? await SelfSignedServer(pages: ["/": "<title>Impostor</title>"], port: first.port)
                return second != nil
            })
            defer { second?.stop() }
            browser.reload()
            let words = try await card(in: tab)
            #expect(words.contains("isn’t using the certificate you opened it with before"))
            #expect(!words.contains("Open Anyway"))
            #expect(second?.hits("/") == 0)
        }

        @Test func whatAPageTakesFromElsewhereIsStillRefused() async throws {
            let other = try await SelfSignedServer(pages: ["/x.js": "window.fromElsewhere = true"], keepsConnections: false)
            let server = try await SelfSignedServer(pages: [
                "/": "<title>Router</title><script src='/own.js'></script><script src='\(other.baseURL)/x.js'></script>",
                "/own.js": "window.own = true",
            ])
            let browser = Scratch.browser()
            defer { close(browser); server.stop(); other.stop() }
            // Even from a site you let through, when that one is the page.
            for base in [other.baseURL + "/none", server.baseURL + "/"] {
                let tab = browser.newTab(try #require(URL(string: base)))
                #expect(try await offers(tab))
                try await clickOpenAnyway(in: tab)
                #expect(await eventually { tab.webView?.shownURL?.scheme == "https" && tab.webView?.isLoading == false })
            }
            let webView = try #require(browser.pageTab?.webView)
            let loaded = try await webView.callAsyncJavaScript(
                "return [window.own === true, window.fromElsewhere === true]", contentWorld: .page) as? [Bool]
            #expect(loaded == [true, false])
            #expect(other.hits("/x.js") == 0)
        }

        @Test func anotherSitesPageCantShowOneYouLetThrough() async throws {
            let router = try await SelfSignedServer(pages: ["/": "<title>Router</title>", "/framed": "framed", "/own": "own",
                                                            "/frames": "<title>Frames</title><iframe src='/own'></iframe>"])
            let page = try LinkTestServer(pages: ["/": "<title>Page</title><iframe src='\(router.baseURL)/framed'></iframe>"])
            let browser = Scratch.browser()
            defer { close(browser); router.stop(); page.stop() }
            let tab = browser.newTab(try #require(URL(string: router.baseURL + "/")))
            #expect(try await offers(tab))
            try await clickOpenAnyway(in: tab)
            #expect(await shows("Router", in: tab))
            // Its own pages may.
            #expect(await shows("Frames", in: browser.newTab(try #require(URL(string: router.baseURL + "/frames")))))
            #expect(router.hits("/own") == 1)
            let other = browser.newTab(try #require(URL(string: page.baseURL + "/")))
            #expect(await eventually { other.title == "Page" && other.webView?.isLoading == false })
            #expect(router.hits("/framed") == 0)
        }

        /// The button's address is no secret, so a page could send you there.
        @Test func onlyTheCardItselfCanSayYouClicked() async throws {
            let server = try await SelfSignedServer(pages: ["/": "<title>Router</title>"])
            let opener = try LinkTestServer(pages: ["/": "<title>Opener</title>"])
            let browser = Scratch.browser()
            defer { close(browser); server.stop(); opener.stop() }
            let tab = browser.newTab(try #require(URL(string: opener.baseURL + "/")))
            #expect(await eventually { tab.title == "Opener" && tab.webView?.isLoading == false })
            let webView = try #require(tab.webView)
            _ = try await webView.callAsyncJavaScript("window.other = window.open(url); return 1",
                                                      arguments: ["url": server.baseURL + "/"], contentWorld: .page)
            #expect(await eventually { browser.tabs.count == 2 })
            let popup = try #require(browser.tabs.values.first { $0 !== tab })
            #expect(try await offers(popup))
            let site = CertificateExceptions.Site(URL(string: server.baseURL))
            #expect(site != nil)
            // Run by Hop, so it counts as a click, but the opener's.
            _ = try await webView.callAsyncJavaScript("window.other.location = url; return 1",
                                                      arguments: ["url": PageError.openAnywayURL.absoluteString], contentWorld: .page)
            _ = try await webView.callAsyncJavaScript("location = url; return 1",
                                                      arguments: ["url": PageError.openAnywayURL.absoluteString], contentWorld: .page)
            try await Task.sleep(for: .milliseconds(300))
            #expect(!(browser.certificates(for: tab)?.covers(site) == true))
            #expect(server.hits("/") == 0)
            // The card's own button still works after that.
            try await clickOpenAnyway(in: popup)
            #expect(await shows("Router", in: popup))
        }

        @Test func anAgentIsNeverOfferedItNorUsesYours() async throws {
            let server = try await SelfSignedServer(pages: ["/": "<title>Router</title>"])
            let other = try await SelfSignedServer(pages: ["/": "<title>Other</title>"])
            let browser = Scratch.browser()
            let folder = URL(fileURLWithPath: "/tmp/hc-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer {
                close(browser)
                browser.settings.agentEnabled = false
                server.stop()
                other.stop()
                try? FileManager.default.removeItem(at: folder)
            }
            let socket = folder.appendingPathComponent("live.sock")
            browser.library.liveAgentSocketOverride = socket
            browser.settings.agentEnabled = true
            try #require(browser.liveAgentServer).approvalHandler = { _ in
                AgentApprovalDecision(approved: true, scope: .currentSpace, readOnly: false, allowEval: false, allowFiles: false, debug: false)
            }
            func send(_ request: AgentRequest) async throws -> AgentResponse {
                try await Task.detached { try AgentSocketClient(socketURL: socket).send(request, timeout: 15) }.value
            }
            let token = try #require(try await send(AgentRequest(method: "request_session")).result?["token"]?.stringValue)
            /// The tab an agent opens for an address, in your own space and
            /// profile, and what it's told.
            func agentTab(_ url: URL) async throws -> (tab: BrowserTab, error: String?) {
                let before = Set(browser.tabs.keys)
                let response = try await send(AgentRequest(method: "open", params: ["url": .string(url.absoluteString), "newTab": .bool(true)],
                                                 token: token))
                let tab = try #require(browser.tabs.values.first { !before.contains($0.id) })
                #expect(browser.isAgentControlled(tab))
                return (tab, response.error?.code)
            }

            // You let one through; the agent's tab still can't go there.
            let url = try #require(URL(string: server.baseURL + "/"))
            let yours = browser.newTab(url)
            #expect(!browser.isAgentControlled(yours))
            #expect(try await offers(yours))
            try await clickOpenAnyway(in: yours)
            #expect(await shows("Router", in: yours))
            #expect(server.hits("/") == 1)
            let refused = try await agentTab(url)
            #expect(refused.error == "policy_blocked")
            #expect(refused.tab.url != url)
            #expect(server.hits("/") == 1)
            // Nor use the tab you have it in, which it isn't shown either.
            let tabs = try await send(AgentRequest(method: "tabs", token: token)).result?["tabs"]?.arrayValue ?? []
            #expect(!tabs.contains { $0["id"]?.stringValue == yours.id.uuidString })
            #expect(try await send(AgentRequest(method: "tab", params: ["id": .string(yours.id.uuidString)], token: token)).ok == false)
            #expect(!browser.isAgentControlled(yours))

            // For one you haven't, there's no button.
            let otherURL = try #require(URL(string: other.baseURL + "/"))
            let tab = try await agentTab(otherURL).tab
            #expect(try await !offers(tab))

            // A card that was up before the agent came: its button only tries again.
            let page = try #require(tab.webView as? PageView), site = try #require(CertificateExceptions.Site(otherURL))
            let failed = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
            PageError.show(.failed(failed), for: otherURL, certificate: .mayOpen(.init(site: site, certificate: Data([1]))), in: page)
            #expect(await eventually { (try? await offers(tab)) == true })
            try await clickOpenAnyway(in: tab)
            #expect(await eventually { (try? await offers(tab)) == false })
            #expect(!(browser.certificates(for: tab)?.covers(site) == true))
            #expect(other.hits("/") == 0)
        }

        @Test func sitesThatForbidItAreKnown() async {
            let store = WKWebsiteDataStore.nonPersistent()
            // In the list macOS comes with: nothing is asked of the site.
            for host in ["accounts.google.com", "github.com", "GitHub.com", "github.com."] {
                #expect(await CertificateExceptions.isStrict(host, in: store), "\(host)")
            }
            for host in ["127.0.0.1", "::1", "localhost", "nas.local", "example.com"] {
                #expect(await !CertificateExceptions.isStrict(host, in: store), "\(host)")
            }
        }

        @Test func aHostIsPartOfItsSiteHoweverItsWritten() {
            for host in ["example.com", "nas.example.com", "NAS.Example.com", "example.com.", "nas.example.com."] {
                #expect(CertificateExceptions.isPart(host, of: "example.com"), "\(host)")
            }
            for host in ["badexample.com", "example.org", "com"] {
                #expect(!CertificateExceptions.isPart(host, of: "example.com"), "\(host)")
            }
        }

        @Test func aSiteIsItsHostAndPort() {
            func site(_ text: String) -> CertificateExceptions.Site? { .init(URL(string: text)) }
            #expect(site("https://NAS.local/a") == site("https://nas.local:443/b"))
            #expect(site("https://nas.local") != site("https://nas.local:5001"))
            #expect(site("https://[::1]:8443")?.host == "::1")
            #expect(site("http://nas.local") == nil)
            #expect(site("about:blank") == nil)
        }
    }
}

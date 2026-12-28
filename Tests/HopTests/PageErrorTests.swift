import Foundation
import Testing
@testable import Hop

/// Error classification and XSS-safe HTML rendering for unreachable/crashed pages.
@Suite struct PageErrorTests {
    @Test func shouldShowIgnoresCancelledAndWebKitHandoffErrors() {
        let cancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        #expect(!PageError.shouldShow(cancelled))

        let downloadHandoff = NSError(domain: "WebKitErrorDomain", code: 102)
        let pluginHandoff = NSError(domain: "WebKitErrorDomain", code: 204)
        #expect(!PageError.shouldShow(downloadHandoff))
        #expect(!PageError.shouldShow(pluginHandoff))

        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let webKitOther = NSError(domain: "WebKitErrorDomain", code: 101)
        #expect(PageError.shouldShow(offline))
        #expect(PageError.shouldShow(webKitOther))
    }

    @Test func failingURLExtractsFromUserInfo() {
        let target = URL(string: "https://example.com/missing")!
        let err = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                          userInfo: [NSURLErrorFailingURLErrorKey: target])
        #expect(PageError.failingURL(err) == target)
        #expect(PageError.failingURL(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)) == nil)
    }

    @Test func titleAndMessageClassifyMajorNetworkAndCrashCases() {
        #expect(PageError.title(.crashed) == "This Page Stopped Working")
        #expect(PageError.message(.crashed, host: "example.com").contains("example.com"))

        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        #expect(PageError.title(.failed(offline)) == "You’re Not Connected to the Internet")
        #expect(PageError.message(.failed(offline), host: "example.com").contains("Wi‑Fi"))

        let dns = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        #expect(PageError.title(.failed(dns)) == "Can’t Find This Site")
        #expect(PageError.message(.failed(dns), host: "nope.invalid").contains("nope.invalid"))

        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        #expect(PageError.title(.failed(timeout)) == "Can’t Reach This Site")
        #expect(PageError.message(.failed(timeout), host: "slow.example").contains("slow.example"))

        let tls = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        #expect(PageError.title(.failed(tls)) == "This Connection Isn’t Secure")
        #expect(PageError.message(.failed(tls), host: "badtls.example").contains("secure connection"))

        let custom = NSError(domain: "CustomDomain", code: 42, userInfo: [NSLocalizedDescriptionKey: "Boom"])
        #expect(PageError.title(.failed(custom)) == "Can’t Open This Page")
        #expect(PageError.message(.failed(custom), host: "example.com") == "Boom")
    }

    @Test func htmlEscapesMaliciousURLAndErrorMessagesAgainstXSS() throws {
        let payload = "https://example.com/path?a=%22%3E%3Cscript%3Ealert(1)%3C/script%3E&b=1"
        let url = try #require(URL(string: payload))
        let err = NSError(
            domain: "CustomDomain",
            code: 9,
            userInfo: [NSLocalizedDescriptionKey: "<img src=x onerror=\"alert(1)\"> & <script>evil()</script>"]
        )
        let html = PageError.htmlForTests(.failed(err), url: url)

        #expect(!html.contains("<script>evil()</script>"))
        #expect(!html.contains("<img src=x"))
        #expect(html.contains("&lt;script&gt;evil()&lt;/script&gt;"))
        #expect(html.contains("&lt;img src=x onerror=&quot;alert(1)&quot;&gt;"))
        // JSONSerialization escapes `/` as `\/` and `escape()` turns `"` into `&quot;`.
        #expect(html.contains("location.replace(&quot;https:\\/\\/example.com\\/path?"))
    }

    @Test func onlyACertificateYouMayDecideOnOffersToOpenAnyway() throws {
        let url = try #require(URL(string: "https://nas.example/"))
        let site = try #require(CertificateExceptions.Site(url))
        let untrusted = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        #expect(!PageError.htmlForTests(.failed(untrusted), url: url).contains("Open Anyway"))
        #expect(!PageError.htmlForTests(.failed(untrusted), url: url, certificate: .changed).contains("Open Anyway"))
        #expect(PageError.htmlForTests(.failed(untrusted), url: url, certificate: .mayOpen(.init(site: site, certificate: Data())))
            .contains("Open Anyway"))
        // No certificate came with it, so there's none to let through.
        #expect(CertificateExceptions().verdict(on: untrusted) == .none)
    }
}

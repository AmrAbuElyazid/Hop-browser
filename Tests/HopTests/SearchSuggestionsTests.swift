import Foundation
import Testing
@testable import Hop

/// Search suggestion privacy filters and query encoding.
@Suite struct SearchSuggestionsTests {
    @Test func shouldAskKeepsSchemesPathsLocalhostAndLongTextLocal() {
        // Normal search queries are eligible.
        #expect(SearchSuggestions.shouldAsk("swift"))
        #expect(SearchSuggestions.shouldAsk("how to bake sourdough"))
        #expect(SearchSuggestions.shouldAsk("café au lait"))
        #expect(SearchSuggestions.shouldAsk(String(repeating: "a", count: 120)))

        // Empty or overly long queries never leave the Mac.
        #expect(!SearchSuggestions.shouldAsk(""))
        #expect(!SearchSuggestions.shouldAsk(String(repeating: "a", count: 121)))

        // Local paths and localhost stay local.
        #expect(!SearchSuggestions.shouldAsk("/etc/hosts"))
        #expect(!SearchSuggestions.shouldAsk("~/Documents"))
        #expect(!SearchSuggestions.shouldAsk("./notes/plan.json"))
        #expect(!SearchSuggestions.shouldAsk("../notes/plan.csv"))
        #expect(!SearchSuggestions.shouldAsk("localhost"))
        #expect(!SearchSuggestions.shouldAsk("LOCALHOST:3000/app"))
        #expect(!SearchSuggestions.shouldAsk("app.localhost:3000"))
        #expect(!SearchSuggestions.shouldAsk("nas:5000"))
        #expect(!SearchSuggestions.shouldAsk("[::1]:3000"))
        #expect(!SearchSuggestions.shouldAsk("192.168.1.20/admin"))
        #expect(!SearchSuggestions.shouldAsk("printer.local"))
        #expect(!SearchSuggestions.shouldAsk("printer.local./status"))
        #expect(!SearchSuggestions.shouldAsk("app.localhost.:3000/a?b=c"))
        // Not even when a space in the path makes it a search.
        #expect(!SearchSuggestions.shouldAsk("nas:5000/my reports"))
        #expect(!SearchSuggestions.shouldAsk("192.168.1.20/my reports/a.pdf"))
        #expect(!SearchSuggestions.shouldAsk("nas:5000?q=my reports"))
        // Nor while the port is being changed.
        #expect(!SearchSuggestions.shouldAsk("[::1]:/admin?a=b"))
        #expect(!SearchSuggestions.shouldAsk("[::1]:99999/admin"))
        #expect(!SearchSuggestions.shouldAsk("nas:500000/admin"))
        #expect(!SearchSuggestions.shouldAsk("3d-printer:/admin?a=b"))
        #expect(!SearchSuggestions.shouldAsk("::1"))
        #expect(!SearchSuggestions.shouldAsk("2001:db8::1"))
        #expect(!SearchSuggestions.shouldAsk("router.home.arpa./admin?a=b"))

        // Explicit schemes stay local.
        #expect(!SearchSuggestions.shouldAsk("https://example.com"))
        #expect(!SearchSuggestions.shouldAsk("http://example.com/a"))
        #expect(!SearchSuggestions.shouldAsk("mailto:user@example.com"))
        #expect(!SearchSuggestions.shouldAsk("data:text/html,hi"))
        #expect(!SearchSuggestions.shouldAsk("javascript:alert(1)"))
        #expect(!SearchSuggestions.shouldAsk("about:blank"))
        #expect(!SearchSuggestions.shouldAsk("file:///tmp/secret"))
        #expect(!SearchSuggestions.shouldAsk("file:2026/report.pdf"))
        #expect(!SearchSuggestions.shouldAsk("file:20261226/report.pdf"))
        #expect(!SearchSuggestions.shouldAsk("tel:5551234567"))
        #expect(!SearchSuggestions.shouldAsk("custom+scheme:"))
        #expect(!SearchSuggestions.shouldAsk("custom+scheme:1234?a=b"))

        // Ports and prose colons are NOT schemes and still ask.
        #expect(SearchSuggestions.shouldAsk("example.com:8080"))
        #expect(SearchSuggestions.shouldAsk("example.com:8080/path?a=1"))
        #expect(SearchSuggestions.shouldAsk("note: buy milk"))
        #expect(SearchSuggestions.shouldAsk("12:30 standup"))
        #expect(SearchSuggestions.shouldAsk(":leading"))
    }

    @Test func suggestionURLsEncodeReservedQueryCharacters() throws {
        #expect(SearchEngine.ecosia.suggestionURL(for: "trees") == nil)

        for engine in SearchEngine.allCases where engine != .ecosia {
            let url = try #require(engine.suggestionURL(for: "a+b&c=d?e#f/g"))
            #expect(url.scheme == "https")
            let raw = url.absoluteString
            #expect(raw.contains("a%2Bb%26c%3Dd%3Fe%23f%2Fg"))
        }
    }

    @Test func searchURLTrimsBlankAndEncodesPlus() throws {
        #expect(SearchEngine.google.url(for: "   \n ") == nil)
        for engine in SearchEngine.allCases {
            let url = try #require(engine.url(for: " c++ & swift "))
            #expect(url.scheme == "https")
            #expect(url.absoluteString.contains("c%2B%2B%20%26%20swift"))
        }
    }
}

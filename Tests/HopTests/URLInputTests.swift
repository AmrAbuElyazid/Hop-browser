import Foundation
import Testing
@testable import Hop

/// What the command bar takes for an address, and what for a search.
@Suite struct URLInputTests {
        @Test func addressesAndSearches() {
            #expect(URLInput.directURL("example.com")?.absoluteString == "https://example.com")
            #expect(URLInput.directURL("example.com/a/b")?.absoluteString == "https://example.com/a/b")
            // A query or fragment straight after the site is still an address.
            #expect(URLInput.directURL("example.com?x=1")?.absoluteString == "https://example.com?x=1")
            #expect(URLInput.directURL("example.com#top")?.absoluteString == "https://example.com#top")
            #expect(URLInput.directURL("localhost:3000")?.absoluteString == "http://localhost:3000")
            // An email address is something to search for, not a site to sign in to.
            #expect(URLInput.directURL("amr@example.com") == nil)
            #expect(URLInput.directURL("javascript:alert(1)") == nil)
            #expect(URLInput.directURL("DATA:text/html,hi") == nil)
            #expect(URLInput.directURL("hello world") == nil)
            #expect(URLInput.directURL("swiftui") == nil)
            // IPv4, .local, file://, about:, and invalid IPv4 octets.
            #expect(URLInput.directURL("127.0.0.1:8080/api")?.absoluteString == "http://127.0.0.1:8080/api")
            #expect(URLInput.directURL("printer.local/status")?.absoluteString == "http://printer.local/status")
            #expect(URLInput.directURL("about:blank")?.absoluteString == "about:blank")
            #expect(URLInput.directURL("file:///tmp/a.html")?.absoluteString == "file:///tmp/a.html")
            #expect(URLInput.directURL("999.0.0.1") == nil)
            #expect(URLInput.directURL("http://") == nil)
        }

        @Test func displayStripsSchemeWwwAndTrailingSlash() {
            #expect(URLInput.display(URL(string: "https://www.example.com/")!) == "example.com")
            #expect(URLInput.display(URL(string: "http://www.example.com/a/b/")!) == "example.com/a/b")
            #expect(URLInput.display(URL(string: "https://www.example.com/path?x=1")!, hostOnly: true) == "example.com")
            #expect(URLInput.display(URL(string: "https://docs.example.com/path")!, hostOnly: true) == "docs.example.com")
        }
    }

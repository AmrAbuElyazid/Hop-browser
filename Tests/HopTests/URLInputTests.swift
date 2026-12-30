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

        @Test(arguments: [
            "node.js", "package.json", "index.html", "notes.txt", "Photo.JPG", "main.swift:42", "node.js/api", "a.min.js",
        ])
        func aFileNameIsASearch(name: String) {
            #expect(URLInput.directURL(name) == nil)
        }

        /// Endings that are both a file's and a real domain's still open, and so does anything with a scheme.
        @Test func aSiteNamedLikeAFileStillOpens() {
            #expect(URLInput.directURL("bun.sh")?.absoluteString == "https://bun.sh")
            #expect(URLInput.directURL("docs.rs/serde")?.absoluteString == "https://docs.rs/serde")
            #expect(URLInput.directURL("example.com/index.html")?.absoluteString == "https://example.com/index.html")
            #expect(URLInput.directURL("https://node.js")?.absoluteString == "https://node.js")
        }

        @Test(arguments: [
            "nas:5000", "nas:5000/photos?all=1", "my-nas2:80", "[::1]:3000", "[::1]", "[fe80::1]/status",
            "app.localhost:3000", "app.localhost", "app.localhost.:3000/a?b=c", "printer.local./status", "[::1]:65535", "router.home.arpa",
        ])
        func anAddressOnYourNetworkOpensOverHTTP(address: String) {
            #expect(URLInput.directURL(address)?.absoluteString == "http://" + address)
        }

        @Test(arguments: [
            "nas", "nas:", "nas:0", "nas:99999", "nas:5000x", "12:30", "16:9", "c++:11", "python:3.12", "note: 5",
            "[todo]", "[1]:2", "[::1", "[::1]x", "[::1]:0", "[::1]:65536", "::1", "example.com:65536", "nas:99999999999999999999",
        ])
        func textWithAColonOrBracketsIsASearch(text: String) {
            #expect(URLInput.directURL(text) == nil)
        }

        @Test func internationalDomainsOpenInTheirEncodedForm() {
            #expect(URLInput.directURL("xn--e1afmkfd.xn--p1ai")?.absoluteString == "https://xn--e1afmkfd.xn--p1ai")
            #expect(URLInput.directURL("xn--p1ai") == nil)
        }

        @Test func aPastedAddressMayHaveSpaces() {
            #expect(URLInput.directURL("https://example.com/my file.pdf")?.absoluteString == "https://example.com/my%20file.pdf")
            #expect(URLInput.directURL("https://example.com/a%20b c?q=d e")?.absoluteString == "https://example.com/a%20b%20c?q=d%20e")
            #expect(URLInput.directURL("https://example.com/café au lait")?.absoluteString == "https://example.com/caf%C3%A9%20au%20lait")
            #expect(URLInput.directURL("https://example.com/50% off {a%20b}")?.absoluteString == "https://example.com/50%25%20off%20%7Ba%20b%7D")
            #expect(URLInput.directURL("https://bücher.de/a b#c d")?.absoluteString == "https://xn--bcher-kva.de/a%20b#c%20d")
            #expect(URLInput.directURL("file:///tmp/my file.html")?.absoluteString == "file:///tmp/my%20file.html")
            // Not in the site's name, and not without a scheme.
            #expect(URLInput.directURL("https://example.com is down") == nil)
            #expect(URLInput.directURL("https://how do I open this") == nil)
            #expect(URLInput.directURL("https://example.com is down @other.example/") == nil)
            #expect(URLInput.directURL("example.com/my file.pdf") == nil)
            #expect(URLInput.directURL("about: the author") == nil)
            #expect(URLInput.directURL("file: a complaint") == nil)
            #expect(URLInput.directURL("javascript://x alert(1)") == nil)
        }

        @Test func displayStripsSchemeWwwAndTrailingSlash() {
            #expect(URLInput.display(URL(string: "https://www.example.com/")!) == "example.com")
            #expect(URLInput.display(URL(string: "http://www.example.com/a/b/")!) == "example.com/a/b")
            #expect(URLInput.display(URL(string: "https://www.example.com/path?x=1")!, hostOnly: true) == "example.com")
            #expect(URLInput.display(URL(string: "https://docs.example.com/path")!, hostOnly: true) == "docs.example.com")
        }
    }

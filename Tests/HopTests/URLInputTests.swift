import Foundation
import Testing
@testable import Hop

extension AllTests {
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
            #expect(URLInput.directURL("hello world") == nil)
            #expect(URLInput.directURL("swiftui") == nil)
        }
    }
}

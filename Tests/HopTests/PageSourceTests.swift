import Foundation
import Testing
import WebKit
@testable import Hop

extension AllTests {
    /// View Page Source: reading the bytes in the right encoding, and colouring them.
    @Suite(.serialized) struct PageSourceTests {
        @Test func theEncodingComesFromTheServerThenThePage() {
            let latin = Data("<p>café</p>".data(using: .windowsCP1252)!)
            // The server's word first.
            #expect(PageSource.decode(latin, contentType: "text/html; charset=ISO-8859-1") == "<p>café</p>")
            #expect(PageSource.charset(in: "text/html; Charset=\"utf-8\"") == "utf-8")
            #expect(PageSource.charset(in: "text/html") == nil)
            // Else the page's own <meta>, either way of writing it.
            let meta = Data("<meta charset=windows-1252><p>café</p>".data(using: .windowsCP1252)!)
            #expect(PageSource.decode(meta, contentType: "text/html") == "<meta charset=windows-1252><p>café</p>")
            let equiv = Data(#"<meta http-equiv="Content-Type" content="text/html; charset=windows-1252">"#.utf8)
            #expect(PageSource.metaCharset(in: equiv) == "windows-1252")
            // Else UTF-8, and a character the size cap split doesn't spoil the rest.
            var cut = Data("<p>naïve é".utf8)
            cut.removeLast()
            #expect(PageSource.decode(cut, contentType: nil).hasPrefix("<p>naïve "))
            // A byte-order mark says it first: a UTF-16 file reads as one.
            var utf16 = Data([0xFF, 0xFE])
            utf16.append("<p>café</p>".data(using: .utf16LittleEndian)!)
            #expect(PageSource.decode(utf16, contentType: "text/html; charset=utf-8") == "<p>café</p>")
        }

        @MainActor @Test func wrappingChangesInPlace() async throws {
            // The source's view runs no page scripts, but Hop's own still run there.
            let configuration = WKWebViewConfiguration.forTests
            configuration.defaultWebpagePreferences.allowsContentJavaScript = false
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
            let page = SourcePage(tabID: UUID(), url: nil, text: "<p>one</p>", truncated: false, live: false)
            view.loadHTMLString(PageSource.document(for: page, wraps: true), baseURL: nil)
            for _ in 0..<100 where view.isLoading || view.url == nil { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(100))
            let wraps = { try await view.callAsyncJavaScript("return document.body.classList.contains('wrap')", contentWorld: .defaultClient) as? Bool }
            #expect(try await wraps() == true)
            _ = try await view.callAsyncJavaScript("document.body.classList.toggle('wrap', wraps)", arguments: ["wraps": false], contentWorld: .defaultClient)
            #expect(try await wraps() == false)
        }

        @Test func markupIsColouredAndScriptsAreText() {
            let source = """
                <!doctype html>
                <!-- a comment
                over two lines -->
                <a href="/x" data-n=3 hidden>1 < 2 & more</a>
                <script>if (a < b) document.write("<b>")</script>
                """
            let kinds = PageSource.tokens(source)
            #expect(kinds.first! == (.doctype, "<!doctype html>"))
            #expect(kinds.contains { $0 == (.comment, "<!-- a comment\nover two lines -->") })
            #expect(kinds.contains { $0 == (.attribute, "href") })
            #expect(kinds.contains { $0 == (.value, "\"/x\"") })
            #expect(kinds.contains { $0 == (.value, "3") })
            #expect(kinds.contains { $0 == (.attribute, "hidden") })
            // Inside a script, a "<b>" is the script's text, not a tag.
            #expect(kinds.contains { $0 == (.text, "if (a < b) document.write(\"<b>\")") })
            #expect(!kinds.contains { $0 == (.tag, "<b") })

            // A comment over two lines still makes two numbered rows; everything is escaped.
            let html = PageSource.lines(highlighting: source)
            #expect(html.components(separatedBy: "<div class=\"l\">").count - 1 == 5)
            #expect(html.contains("<span class=\"c\">&lt;!-- a comment</span></div><div class=\"l\"><span class=\"c\">over two lines --&gt;</span>"))
            #expect(html.contains("1 &lt; 2 &amp; more"))
            #expect(!html.contains("<b>"))
        }

        @Test func aPageThatCantBeFetchedSaysSo() {
            let page = SourcePage(tabID: UUID(), url: URL(string: "https://example.com/"), text: "<p>now</p>", truncated: true, live: true)
            let document = PageSource.document(for: page, wraps: true)
            #expect(document.contains("as it is now"))
            #expect(document.contains("Only the first 8 MB"))
            // Nothing in it runs or loads.
            #expect(document.contains("default-src 'none'"))
        }
    }
}

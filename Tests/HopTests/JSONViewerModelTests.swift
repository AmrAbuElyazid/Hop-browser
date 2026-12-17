import Foundation
import Testing
@testable import Hop
@testable import HopJSON

/// Pure JSON viewer model logic: MIME/sniff detection, error caret math,
/// file naming, tree expand/collapse selection handling, crumbs, and VoiceOver text.
@Suite struct JSONViewerModelTests {
    @Test func mimeAndSniffDetection() {
        #expect(JSONViewerModel.isJSON(mimeType: "application/json"))
        #expect(JSONViewerModel.isJSON(mimeType: "APPLICATION/JSON"))
        #expect(JSONViewerModel.isJSON(mimeType: "text/json"))
        #expect(JSONViewerModel.isJSON(mimeType: "application/x-json"))
        #expect(JSONViewerModel.isJSON(mimeType: "application/problem+json"))
        #expect(JSONViewerModel.isJSON(mimeType: "application/ld+json"))
        #expect(!JSONViewerModel.isJSON(mimeType: "text/plain"))
        #expect(!JSONViewerModel.isJSON(mimeType: "text/html"))
        #expect(!JSONViewerModel.isJSON(mimeType: nil))

        #expect(JSONViewerModel.mightBeJSON(mimeType: "text/plain"))
        #expect(JSONViewerModel.mightBeJSON(mimeType: "TEXT/PLAIN"))
        #expect(!JSONViewerModel.mightBeJSON(mimeType: "application/json"))

        // UTF-8 BOM + whitespace before `{` or `[`.
        #expect(JSONViewerModel.looksLikeJSON(Data("  \n\t{\"a\":1}".utf8)))
        #expect(JSONViewerModel.looksLikeJSON(Data([0xEF, 0xBB, 0xBF, 0x20, 0x5B, 0x5D])))
        #expect(!JSONViewerModel.looksLikeJSON(Data("hello".utf8)))
        #expect(!JSONViewerModel.looksLikeJSON(Data("42".utf8)))
        #expect(!JSONViewerModel.looksLikeJSON(Data()))
    }

    @Test func largeResponseAndStandInHeaderDetection() throws {
        let jsonURL = URL(string: "https://example.com/data.json")!
        let txtURL = URL(string: "https://example.com/notes.txt")!

        let largeJSON = URLResponse(url: jsonURL, mimeType: "application/json",
                                    expectedContentLength: Int(JSONViewerModel.largeBytes) + 1, textEncodingName: nil)
        #expect(JSONViewerModel.isLarge(largeJSON))

        let smallJSON = URLResponse(url: jsonURL, mimeType: "application/json",
                                    expectedContentLength: Int(JSONViewerModel.largeBytes), textEncodingName: nil)
        #expect(!JSONViewerModel.isLarge(smallJSON))

        let largePlainJSON = URLResponse(url: jsonURL, mimeType: "text/plain",
                                         expectedContentLength: Int(JSONViewerModel.largeBytes) + 100, textEncodingName: nil)
        #expect(JSONViewerModel.isLarge(largePlainJSON))

        let largePlainTxt = URLResponse(url: txtURL, mimeType: "text/plain",
                                        expectedContentLength: Int(JSONViewerModel.largeBytes) + 100, textEncodingName: nil)
        #expect(!JSONViewerModel.isLarge(largePlainTxt))

        let standIn = try #require(HTTPURLResponse(
            url: jsonURL,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [JSONViewerModel.standInHeader: "1"]
        ))
        let regular = try #require(HTTPURLResponse(url: jsonURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]))
        #expect(JSONViewerModel.isStandIn(standIn))
        #expect(!JSONViewerModel.isStandIn(regular))
    }

    @Test func fileNameSanitizesAndAppendsJSONExtension() {
        #expect(JSONViewerModel.fileName("report", url: nil) == "report.json")
        #expect(JSONViewerModel.fileName("report.JSON", url: nil) == "report.JSON")
        #expect(JSONViewerModel.fileName("../../etc/passwd", url: nil) == "passwd.json")
        #expect(JSONViewerModel.fileName(nil, url: URL(string: "https://api.example.com/v1/users%20list")!) == "users list.json")
        #expect(JSONViewerModel.fileName(nil, url: URL(string: "https://api.example.com/")!) == "download.json")
        #expect(JSONViewerModel.fileName("..", url: URL(string: "https://api.example.com/items")!) == "items.json")
    }

    @Test func errorInfoComputesMultibyteAndTabCaretCorrectly() throws {
        // UTF-8 multibyte chars ("café") + tab before syntax error on line 2.
        let bad = Data("{\"ok\": true,\n\t\"café\": @}".utf8)
        let prepared = JSONViewerModel.prepare(data: bad)
        #expect(prepared.folding == nil)
        let info = try #require(prepared.error)
        #expect(info.line == 2)
        #expect(info.excerpt == " \"café\": @}")
        // Tab replaced with space, caret points at `@` (index 9 in characters).
        let caretIdx = info.excerpt.index(info.excerpt.startIndex, offsetBy: info.caret)
        #expect(info.excerpt[caretIdx] == "@")
    }

    @Test func modelSelectionCrumbsCollapseAndVoiceOverDescriptions() throws {
        let json = Data("""
        {
          "owner": {
            "name": "Ada",
            "tags": ["swift", "webkit"]
          },
          "empty": {},
          "count": 3
        }
        """.utf8)
        let prepared = JSONViewerModel.prepare(data: json)
        let model = JSONViewerModel(prepared: prepared, data: json, fileName: "test.json", sourceURL: nil)
        #expect(model.mode == .tree)
        #expect(model.error == nil)
        #expect(model.chromeHeight == JSONViewerModel.barHeight)
        #expect(model.rowCount > 0)

        let doc = try #require(model.document)
        let root = 0
        let owner = doc.children(of: root).first { doc.key($0) == "owner" }!
        let name = doc.children(of: owner).first { doc.key($0) == "name" }!
        let empty = doc.children(of: root).first { doc.key($0) == "empty" }!

        model.select(name, scroll: false)
        #expect(model.selected == name)
        #expect(model.crumbs.map(\.title) == ["{ }", "owner", "name"])
        #expect(model.spokenDescription(of: name) == "name: Ada")
        #expect(model.spokenDescription(of: empty) == "empty, object, 0 keys")

        // Collapsing `owner` while `name` is selected moves selection up to `owner`.
        model.collapse(owner)
        #expect(model.selected == owner)
        #expect(model.spokenDescription(of: owner) == "owner, object, 2 keys, closed")

        // Re-expanding via toggle restores open state.
        model.toggle(owner)
        #expect(model.spokenDescription(of: owner) == "owner, object, 2 keys, open")

        // Error model defaults to `.raw` and adds error strip height.
        let broken = Data("{bad".utf8)
        let errModel = JSONViewerModel(prepared: JSONViewerModel.prepare(data: broken), data: broken, fileName: "bad.json", sourceURL: nil)
        #expect(errModel.mode == .raw)
        #expect(errModel.error != nil)
        #expect(errModel.chromeHeight == JSONViewerModel.barHeight + JSONViewerModel.errorHeight)
    }
}

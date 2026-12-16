import Foundation
import Testing
@testable import HopJSON

extension AllTests {
    /// Selecting text in the JSON viewer: each row's text as drawn, and what
    /// a selection across rows copies (JSON, without what the tree adds).
    @Suite struct JSONSelectionTests {
        let sample = #"{"name": "Hop", "tags": ["a", "b"], "owner": {"login": "x", "repos": [{"n": 1}, {"n": 2}]}, "point": [1.5, -2.25], "empty": {}, "ok": true}"#

        func folding(_ text: String, open: Bool = true) throws -> JSONFolding {
            var f = JSONFolding(document: try JSONDocument.parse(Data(text.utf8)).get())
            if open { f.expandAll() }
            return f
        }

        func rows(_ f: JSONFolding) -> [String] {
            (0..<f.rowCount).map { f.rowText(atRow: $0).text }
        }

        /// A place on a row: at `offset`, or where `text` starts on it (or ends, with `after`).
        func at(_ f: JSONFolding, _ row: Int, _ offset: Int = 0) -> JSONTextPosition {
            JSONTextPosition(entry: f.node(atRow: row), offset: offset)
        }

        func at(_ f: JSONFolding, _ row: Int, _ text: String, after: Bool = false) -> JSONTextPosition {
            let range = (f.rowText(atRow: row).text as NSString).range(of: text)
            precondition(range.location != NSNotFound, "\(text) isn't on row \(row)")
            return at(f, row, after ? range.location + range.length : range.location)
        }

        func end(_ f: JSONFolding, _ row: Int) -> JSONTextPosition {
            at(f, row, f.rowText(atRow: row).length)
        }

        @Test func rowsReadAsDrawn() throws {
            let f = try folding(sample)
            #expect(rows(f) == [
                "{   6 keys",
                #""name": "Hop","#,
                #""tags": [   2 items"#,
                #"0: "a","#,
                #"1: "b""#,
                "],",
                #""owner": {   2 keys"#,
                #""login": "x","#,
                #""repos": [   2 items"#,
                "0: {   1 key",
                #""n": 1"#,
                "},",
                "1: {   1 key",
                #""n": 2"#,
                "}",
                "]",
                "},",
                #""point": [1.5, -2.25],"#,
                #""empty": {},"#,
                #""ok": true"#,
                "}",
            ])
            var closed = f
            closed.collapse(f.node(atRow: 6))
            let owner = closed.rowText(atRow: 6)
            #expect(owner.text == #""owner": { "login": "x", "repos": […] },   2 keys"#)
            #expect(owner.glance == 10..<38)
            #expect(owner.abbreviation == 9..<39)
            #expect(owner.content == 0..<40)
            // Find highlights by where a key or value is in the file.
            let name = f.rowText(atRow: 1)
            #expect(name.pieces.map(\.role) == [.key, .colon, .string, .punctuation])
            let keySource = try #require(name.pieces[0].source)
            #expect(f.document.withBytes { p, _ in String(decoding: UnsafeBufferPointer(start: p + keySource.lowerBound, count: keySource.count), as: UTF8.self) } == #""name""#)
            #expect(f.rowText(atRow: 17).pieces.filter { $0.role == .number }.map(\.text) == ["1.5", "-2.25"])
        }

        @Test func wholeRowsIndentFromTheShallowest() throws {
            let f = try folding(sample)
            #expect(f.text(from: at(f, 2), to: end(f, 5)) == """
            "tags": [
              "a",
              "b"
            ],
            """)
            // An item's index isn't JSON: starting on it is starting the row.
            #expect(f.text(from: at(f, 3), to: end(f, 4)) == "\"a\",\n\"b\"")
            #expect(f.text(from: at(f, 3, "\"a\""), to: end(f, 4)) == "\"a\",\n\"b\"")
            // Nor is how much an object holds.
            #expect(f.text(from: at(f, 9), to: end(f, 11)) == "{\n  \"n\": 1\n},")
            #expect(f.text(from: at(f, 0), to: end(f, 0)) == "{")
        }

        @Test func partRowsAtEitherEnd() throws {
            let f = try folding(sample)
            #expect(f.text(from: at(f, 1, "Hop"), to: at(f, 7, "gin")) == """
            Hop",
            "tags": [
              "a",
              "b"
            ],
            "owner": {
              "lo
            """)
            // Within a row; either way round.
            #expect(f.text(from: at(f, 1, "Hop"), to: at(f, 1, "Hop", after: true)) == "Hop")
            #expect(f.text(from: at(f, 1, "Hop", after: true), to: at(f, 1, "Hop")) == "Hop")
            // From the end of one row: the rows after it.
            #expect(f.text(from: end(f, 1), to: end(f, 2)) == "\n\"tags\": [")
            #expect(f.text(from: at(f, 1, 3), to: at(f, 1, 3)) == "")
        }

        @Test func aClosedValueSelectedWholeIsAllOfIt() throws {
            var f = try folding(sample)
            let ownerNode = f.node(atRow: 6)
            let ownerText = f.document.text(of: ownerNode)
            f.collapse(ownerNode)
            // Its row alone.
            #expect(f.text(from: at(f, 6), to: end(f, 6)) == "\"owner\": " + ownerText + ",")
            #expect(f.text(from: at(f, 6, "{"), to: at(f, 6, "}", after: true)) == ownerText)
            // With the rows around it: its lines as deep as they'd be open.
            #expect(f.text(from: at(f, 5), to: end(f, 7)) == "],\n\"owner\": " + ownerText + ",\n\"point\": [1.5, -2.25],")
            // A row deeper in: from the shallowest row of the selection.
            #expect(f.text(from: at(f, 3), to: end(f, 6)) == "  \"a\",\n  \"b\"\n],\n\"owner\": " + ownerText + ",")
            // Part of its glance is the glance, as it reads.
            #expect(f.text(from: at(f, 6, "\"login\""), to: at(f, 6, "\"x\"", after: true)) == #""login": "x""#)
        }

        @Test func everythingSelectedIsTheFormattedFile() throws {
            let whole = try folding(sample).document.text(of: 0)
            var f = try folding(sample)
            func all() -> String? { f.text(from: at(f, 0), to: end(f, f.rowCount - 1)) }
            #expect(all() == whole)
            for node in [f.value(atRow: 8), f.value(atRow: 6), f.value(atRow: 2)] {
                f.collapse(node)
                #expect(all() == whole)
            }
            f.collapseAll()
            #expect(all() == whole)
            f.collapse(0)
            #expect(f.rowCount == 1)
            #expect(all() == whole)
            f.expandToFit()
            #expect(all() == whole)
        }

        @Test func aLongStringSelectedWholeIsAllOfIt() throws {
            let long = String(repeating: "x", count: 3000)
            let f = try folding(#"{"s": "\#(long)", "t": 1}"#)
            let row = f.rowText(atRow: 1)
            #expect(row.abbreviation != nil)
            #expect(row.text.count < 2100)
            #expect(f.text(from: at(f, 1), to: end(f, 1)) == #""s": "\#(long)","#)
            #expect(f.text(from: at(f, 1), to: end(f, 2)) == "\"s\": \"\(long)\",\n\"t\": 1")
            // Part of it is the part that shows.
            #expect(f.text(from: at(f, 1, "x"), to: at(f, 1, 9)) == "xxx")
        }

        @Test func textPastTheLimitIsRefused() throws {
            let f = try folding(sample)
            let from = at(f, 0), to = end(f, f.rowCount - 1)
            #expect(f.text(from: from, to: to, limit: 20) == nil)
            #expect(f.text(from: from, to: to, limit: 10_000) != nil)
            #expect(f.text(from: from, to: to, cancelled: { true }) == nil)
            #expect(f.span(from: from, to: to) == f.document.end(of: 0))
            var closed = f
            closed.collapse(0)
            #expect(closed.text(from: at(closed, 0), to: end(closed, 0), limit: 20) == nil)
        }

        @Test func endingAtTheStartOfARowTakesOnlyTheLineBreak() throws {
            let f = try folding(sample)
            // Down the left edge from "a" to the start of "],": "a" and "b" as deep as each other.
            #expect(f.text(from: at(f, 3, "\"a\""), to: at(f, 5)) == "\"a\",\n\"b\"\n")
            #expect(f.text(from: at(f, 2), to: at(f, 3)) == "\"tags\": [\n")
            #expect(f.text(from: at(f, 2), to: at(f, 3, "\"a\"")) == "\"tags\": [\n")
        }

        @Test func spanCountsOnlyWhatsSelected() throws {
            var f = try folding(sample)
            let size = f.document.end(of: 0)
            #expect(f.span(from: at(f, 0), to: end(f, f.rowCount - 1)) == size)
            // The root's opening bracket is one byte, not the whole file.
            #expect(f.span(from: at(f, 0), to: end(f, 0)) == 1)
            #expect(f.span(from: at(f, 1), to: end(f, 2)) < 30)
            let owner = f.node(atRow: 6)
            f.collapse(owner)
            // A closed value counts when it's selected whole, not for its key or a glance.
            #expect(f.span(from: at(f, 6), to: end(f, 6)) >= f.document.rawLength(owner))
            #expect(f.span(from: at(f, 6), to: at(f, 6, ":")) < 5)
            #expect(f.span(from: at(f, 6, "\"login\""), to: at(f, 6, "\"x\"")) < 5)
            #expect(f.span(from: at(f, 5), to: at(f, 6, ":")) < 15)
            #expect(f.span(from: at(f, 6, ","), to: end(f, 7)) < 40)
        }

        @Test func formattingStopsAtTheLimit() throws {
            let doc = try folding(sample).document
            let whole = doc.text(of: 0)
            #expect(doc.text(of: 0, limit: whole.utf8.count) == whole)
            #expect(doc.text(of: 0, limit: whole.utf8.count - 1) == nil)
            #expect(doc.text(of: 0, limit: .max, cancelled: { true }) == nil)
            #expect(doc.text(of: 0, baseDepth: 1, limit: .max) == whole.replacingOccurrences(of: "\n", with: "\n  "))
            let long = try folding(#"["\#(String(repeating: "x", count: 5000))"]"#).document
            #expect(long.text(of: 0, limit: 100) == nil)
        }

        @Test func multibyteTextSplitsOnCharacters() throws {
            let f = try folding(#"["日本語", "a😀b"]"#)
            #expect(f.text(from: at(f, 1, "本"), to: at(f, 1, "語", after: true)) == "本語")
            #expect(f.text(from: at(f, 2, "😀"), to: at(f, 2, "b")) == "😀")
        }
    }
}

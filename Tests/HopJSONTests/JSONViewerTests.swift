import Foundation
import Testing
@testable import HopJSON

/// Deterministic PRNG so generated test documents and fuzz runs are reproducible.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The JSON viewer's index: what it reads, what it refuses and why, and
/// what it writes back out.
@Suite struct JSONDocumentTests {
        func parse(_ text: String) throws -> JSONDocument {
            try JSONDocument.parse(Data(text.utf8)).get()
        }

        func error(_ text: String) -> JSONSyntaxError? {
            if case .failure(let error) = JSONDocument.parse(Data(text.utf8)) { return error }
            return nil
        }

        @Test func valuesKeepTheirOrderAndPlace() throws {
            let doc = try parse(#" {"a": 1, "b": [true, false, null, "x"], "c": {}, "d": []} "#)
            // Nine values, and a closing entry each for the root and "b".
            #expect(doc.nodes.count == 11)
            #expect(doc.isClosing(7) && doc.isClosing(10))
            #expect(doc.count(10) == 0 && doc.count(0) == 4)
            #expect(doc.kind(0) == .object)
            #expect(doc.count(0) == 4)
            #expect(doc.children(of: 0).map { doc.key($0) } == ["a", "b", "c", "d"])
            let b = doc.children(of: 0)[1]
            #expect(doc.kind(b) == .array)
            #expect(doc.children(of: b).map { doc.raw($0) } == ["true", "false", "null", #""x""#])
            #expect(doc.children(of: b).map { doc.index($0) } == [0, 1, 2, 3])
            #expect(doc.children(of: b).map { doc.parent($0) } == [b, b, b, b])
            // A subtree is one jump: past b's children to c.
            #expect(Int(doc.nodes[b].next) == doc.children(of: 0)[2])
            #expect(doc.count(doc.children(of: 0)[2]) == 0)
            #expect(Int(doc.nodes[doc.nodes.count - 1].next) == doc.nodes.count)
            #expect(doc.raw(0) == #"{"a": 1, "b": [true, false, null, "x"], "c": {}, "d": []}"#)
        }

        @Test func numbersAndKeysStayExactlyAsSent() throws {
            let doc = try parse(#"{"id": 12345678901234567890, "id": -0.10e+02, "π": 3.141592653589793238462643383279}"#)
            let values = doc.children(of: 0)
            // JSON.parse would give 12345678901234567000, and only the second "id".
            #expect(values.map { doc.raw($0) } == ["12345678901234567890", "-0.10e+02", "3.141592653589793238462643383279"])
            #expect(values.map { doc.key($0) } == ["id", "id", "π"])
        }

        @Test func stringsDecodeOnlyWhenAsked() throws {
            let doc = try parse(#"["plain", "a\"b\\c\/d\n\t", "café 😀", "\ud800 lone", "日本"]"#)
            let items = doc.children(of: 0)
            #expect(!doc.isEscaped(items[0]))
            #expect(doc.isEscaped(items[1]))
            #expect(items.map { doc.string($0) } == ["plain", "a\"b\\c/d\n\t", "café 😀", "\u{FFFD} lone", "日本"])
            // Long strings: the 8-byte scan finds quotes at any position.
            for length in 0..<40 {
                let body = String(repeating: "x", count: length)
                let d = try parse("[\"\(body)\", \"\(body)\\\"\(body)\"]")
                #expect(d.children(of: 0).map { d.string($0) } == [body, body + "\"" + body])
            }
        }

        @Test func anyValueCanBeTheWholeFile() throws {
            #expect(try parse("42").raw(0) == "42")
            #expect(try parse(" \"hi\" ").string(0) == "hi")
            #expect(try parse("null").kind(0) == .null)
            // A byte-order mark is skipped.
            #expect(try JSONDocument.parse(Data([0xEF, 0xBB, 0xBF]) + Data("[1]".utf8)).get().count(0) == 1)
        }

        @Test func deepNestingDoesntRunOutOfStack() throws {
            let depth = 200_000
            let doc = try parse(String(repeating: "[", count: depth) + String(repeating: "]", count: depth))
            // The innermost array is empty: no closing entry of its own.
            #expect(doc.nodes.count == depth * 2 - 1)
            #expect(doc.path(to: depth - 1).count == depth - 1)
            #expect(doc.text(of: 0, indent: nil).count == depth * 2)
        }

        @Test func mistakesSayWhatAndWhere() {
            let cases: [(String, String, Int)] = [
                ("", "Empty file", 0),
                ("   ", "Empty file", 3),
                ("[1, 2,]", "Expected a value after the comma, found “]”", 6),
                (#"{"a": 1,}"#, "Expected a key after the comma, found “}”", 8),
                (#"{"a" 1}"#, "Expected “:” after the key, found “1”", 5),
                ("{a: 1}", "Expected a key in quotes, found “a”", 1),
                ("[1 2]", "Expected “,” or “]”, found “2”", 3),
                (#"{"a": 1"#, "Expected “,” or “}”, found the end of the file", 7),
                ("[01]", "A number can't start with 0", 1),
                ("[1.]", "Expected a digit after the point, found “]”", 3),
                ("[1e]", "Expected a digit in the exponent, found “]”", 3),
                ("[-]", "Expected a digit, found “]”", 2),
                ("[tru]", "Expected a value, found “t”", 1),
                ("['a']", "Expected a value, found “'”", 1),
                ("\"abc", "This string never ends", 0),
                ("\"a\nb\"", "This string never ends on its line", 2),
                ("\"a\u{01}\"", "A control character in a string must be escaped", 2),
                (#""\x""#, #"A backslash must be followed by one of \" \\ / b f n r t u"#, 1),
                (#""\u12G4""#, "“\\u” needs four hex digits", 1),
                ("[1] [2]", "Expected the end of the file, found “[”", 4),
                ("[1]\n// note", "Expected the end of the file, found “/”", 4),
            ]
            for (text, message, offset) in cases {
                let e = error(text)
                #expect(e?.message == message, "\(text)")
                #expect(e?.offset == offset, "\(text)")
            }
            #expect(JSONDocument.lineAndColumn(in: Data("[\n  1,\n  é x".utf8), of: 12) == (3, 5))
        }

        @Test func agreesWithFoundationOnWhatIsJSON() throws {
            // Thousands of near-misses: valid documents with a byte changed,
            // dropped or doubled. ASCII only and no \u, where Foundation
            // is stricter about what's inside strings than JSON itself.
            var generator = SplitMix64(state: 0xF00D_CAFE_2026)
            let seeds = [
                #"{"a": [1, -2.5e3, true, false, null, "x\"y"], "b": {"c": {}}, "d": []}"#,
                #"[0, 1.25, -0, 1E+2, "", " ", {"k": "v"}, [[]]]"#,
                #"{"long": "abcdefghijklmnopqrstuvwxyz0123456789", "n": 123456789}"#,
            ]
            let alphabet = Array(#"{}[],:"\ 0123456789.-+eEtrufalsn/x"#.utf8)
            var disagreements: [String] = []
            for _ in 0..<6000 {
                var bytes = Array(seeds.randomElement(using: &generator)!.utf8)
                for _ in 0..<Int.random(in: 1...3, using: &generator) {
                    let at = Int.random(in: 0..<bytes.count, using: &generator)
                    switch Int.random(in: 0..<3, using: &generator) {
                    case 0: bytes[at] = alphabet.randomElement(using: &generator)!
                    case 1: bytes.remove(at: at)
                    default: bytes.insert(bytes[at], at: at)
                    }
                    if bytes.isEmpty { bytes = [0x30] }
                }
                let data = Data(bytes)
                let ours = (try? JSONDocument.parse(data).get()) != nil
                let theirs = (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) != nil
                let text = String(decoding: bytes, as: UTF8.self)
                // Foundation refuses numbers too big or small for a Double; JSON
                // doesn't, and the viewer shows them as sent.
                if ours, !theirs, text.range(of: #"[eE][+-]?[0-9]{3,}"#, options: .regularExpression) != nil { continue }
                // Foundation lets a comma end an object or array; JSON
                // doesn't, and the viewer says so.
                if !ours, theirs, text.range(of: #",\s*[\]}]"#, options: .regularExpression) != nil { continue }
                if ours != theirs { disagreements.append(text) }
            }
            #expect(disagreements.isEmpty, "\(disagreements.prefix(5))")
        }

        @Test func writesFormattedAndMinifiedWithValuesUntouched() throws {
            let doc = try parse(#"{ "a" : [ 1.50 , {"b":null}, [] ], "e":{ }, "s" : "x\ty" }"#)
            #expect(doc.text(of: 0, indent: nil) == #"{"a":[1.50,{"b":null},[]],"e":{},"s":"x\ty"}"#)
            #expect(doc.text(of: 0) == """
                {
                  "a": [
                    1.50,
                    {
                      "b": null
                    },
                    []
                  ],
                  "e": {},
                  "s": "x\\ty"
                }
                """)
            let a = doc.children(of: 0)[0]
            #expect(doc.text(of: a, indent: 4) == "[\n    1.50,\n    {\n        \"b\": null\n    },\n    []\n]")
            #expect(doc.text(of: doc.children(of: a)[0]) == "1.50")
            // What it writes reads back the same.
            let again = try JSONDocument.parse(Data(doc.text(of: 0).utf8)).get()
            #expect(again.text(of: 0, indent: nil) == doc.text(of: 0, indent: nil))
        }

        @Test func pathsReadInJavaScriptAndJq() throws {
            let doc = try parse(#"{"items": [{"first name": {"$id": [7, "x"]}}]}"#)
            let seven = try #require(doc.nodes.indices.first { doc.raw($0) == "7" })
            let parts = doc.path(to: seven)
            #expect(parts == [.key("items"), .index(0), .key("first name"), .key("$id"), .index(0)])
            #expect(JSONDocument.javaScriptPath(parts) == #"items[0]["first name"].$id[0]"#)
            #expect(JSONDocument.jqPath(parts) == #".items[0]."first name"."$id"[0]"#)
            #expect(JSONDocument.jqPath([]) == ".")
            #expect(JSONDocument.javaScriptPath([.index(2), .key("a\"b")]) == #"[2]["a\"b"]"#)
        }

        @Test func searchFindsKeysAndValuesNotPunctuation() throws {
            let text = #"{"Name": "Ada", "list": [1, "ada lovelace"], "n": 1815}"#
            let doc = try parse(text)
            let name = doc.children(of: 0)[0]
            let list = doc.children(of: 0)[1]
            // Case doesn't matter; it goes on from where it is, and wraps.
            let first = doc.find("ada", from: 0)
            #expect(first == JSONDocument.Match(node: name, inKey: false, range: 10..<13))
            let second = doc.find("ada", from: first!.range.lowerBound + 1)
            #expect(second?.node == doc.children(of: list)[1])
            #expect(doc.find("ada", from: second!.range.lowerBound + 1)?.node == name)
            #expect(doc.find("ada", from: first!.range.lowerBound, backwards: true)?.node == doc.children(of: list)[1])
            // Keys, quotes and all.
            #expect(doc.find(#""name""#, from: 0) == JSONDocument.Match(node: name, inKey: true, range: 1..<7))
            #expect(doc.find("181", from: 0)?.node == doc.children(of: 0)[2])
            // Not across a key and its value, nor in the punctuation.
            #expect(doc.find(#"name": "#, from: 0) == nil)
            #expect(doc.find(", ", from: 0) == nil)
            #expect(doc.find("missing", from: 0) == nil)
        }

        @Test func searchSkipsAheadInBothCases() throws {
            // A rare lower case first letter among common upper case ones,
            // which once sent the search back to the end of the file at each.
            let items = (0..<2000).map { #""Z\#($0)""# }.joined(separator: ",")
            let doc = try parse("[\(items), \"zq here\", \"ZQ there\"]")
            let last = doc.children(of: 0)
            #expect(doc.find("zq", from: 0)?.node == last[2000])
            #expect(doc.find("zq", from: doc.find("zq", from: 0)!.range.upperBound)?.node == last[2001])
            #expect(doc.find("zq", from: doc.offset(of: last[2001]) + 2)?.node == last[2000])
            #expect(doc.find("Zz", from: 0) == nil)
        }

        @Test func everyMatchIsListedOnceUpToALimit() throws {
            let doc = try parse(#"{"Ada": "ada", "list": ["aaa", 11, "x"], "a: [": 1}"#)
            // The same ones, in the same order, as going from one to the next.
            for query in ["a", "aa", "ada", "1", ": [", "missing", ""] {
                let starts = doc.matchStarts(query, limit: 100)
                var walked: [Int] = []
                var next = doc.find(query, from: 0)
                while let match = next, match.range.lowerBound > walked.last ?? -1 {
                    walked.append(match.range.lowerBound)
                    next = doc.find(query, from: match.range.lowerBound + 1)
                }
                #expect(starts == walked)
            }
            #expect(doc.matchStarts("a", limit: 100).count == 8)
            #expect(doc.matchStarts("a", limit: 3) == Array(doc.matchStarts("a", limit: 100).prefix(3)))
        }

        @Test func matchesInOneLongValueAreListedInOnePass() throws {
            // Reading the whole value again for each match takes seconds here.
            let filler = String(repeating: "x", count: 20_000_000)
            let numbers = String(repeating: "1,", count: 10_000_000) + "1"
            let doc = try parse("{\"text\": \"\(String(repeating: "a", count: 1001))\(filler)\", \"list\": [\(numbers)]}")
            let clock = ContinuousClock()
            for query in ["a", "1"] {
                var starts: [Int] = []
                let time = clock.measure { starts = doc.matchStarts(query, limit: 1001) }
                #expect(starts.count == 1001)
                #expect(time < .seconds(2), "\(query): \(time)")
            }
        }

        @Test func swarStringScanAtEveryAlignmentLengthAndBufferEnd() throws {
            // Valid plain, escaped, and UTF-8 strings across alignments 0..<32 and lengths 0..<48.
            for align in 0..<32 {
                let pad = String(repeating: " ", count: align)
                for len in [0, 1, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33, 47] {
                    let body = String(repeating: "a", count: len)
                    let doc = try parse("\(pad)\"\(body)\"")
                    #expect(doc.string(0) == body)
                }
                // High-bit UTF-8 bytes at every alignment must never trip specialBytes.
                let utf8 = "é日本語😀café"
                let doc = try parse("\(pad)\"\(utf8)\"")
                #expect(doc.string(0) == utf8)
            }

            // Every valid escape kind at every byte offset 0..<18 inside a string.
            let escapes: [(String, String)] = [
                (#"\""#, "\""), (#"\\"#, "\\"), (#"\/"#, "/"),
                (#"\b"#, "\u{08}"), (#"\f"#, "\u{0C}"), (#"\n"#, "\n"),
                (#"\r"#, "\r"), (#"\t"#, "\t"), (#"\u0041"#, "A"),
                (#"\u00e9"#, "é"), (#"\u00E9"#, "é"),
            ]
            for pos in 0..<18 {
                let prefix = String(repeating: "x", count: pos)
                for (esc, expected) in escapes {
                    let text = "\"\(prefix)\(esc)z\""
                    let doc = try parse(text)
                    #expect(doc.string(0) == prefix + expected + "z")
                }
            }

            // Malformed strings at every byte offset 0..<18 and near buffer end.
            for pos in 0..<18 {
                let prefix = String(repeating: "a", count: pos)
                let e1 = error("\"\(prefix)")
                #expect(e1 == JSONSyntaxError(message: "This string never ends", offset: 0))

                let e2 = error("\"\(prefix)\\")
                #expect(e2 == JSONSyntaxError(message: "This string never ends", offset: 0))

                let e3 = error("\"\(prefix)\\q\"")
                #expect(e3 == JSONSyntaxError(message: #"A backslash must be followed by one of \" \\ / b f n r t u"#, offset: 1 + pos))

                let e4 = error("\"\(prefix)\\u12G4\"")
                #expect(e4 == JSONSyntaxError(message: "“\\u” needs four hex digits", offset: 1 + pos))

                let e5 = error("\"\(prefix)\\u123\"")
                #expect(e5 == JSONSyntaxError(message: "“\\u” needs four hex digits", offset: 1 + pos))

                let e6 = error("\"\(prefix)\n\"")
                #expect(e6 == JSONSyntaxError(message: "This string never ends on its line", offset: 1 + pos))

                // Every non-newline control character 0x00...0x1F.
                for ctrl: UInt8 in [0x00, 0x01, 0x08, 0x09, 0x0D, 0x1F] {
                    var bytes = Array("\"\(prefix)".utf8)
                    bytes.append(ctrl)
                    bytes.append(0x22)
                    let res = JSONDocument.parse(Data(bytes))
                    if case .failure(let err) = res {
                        #expect(err == JSONSyntaxError(message: "A control character in a string must be escaped", offset: 1 + pos))
                    } else {
                        Issue.record("Expected control-char error for byte \(ctrl) at pos \(pos)")
                    }
                }
            }
        }

        @Test func swarNumberScanCoversBoundariesAndErrors() throws {
            // Integer lengths 1...24, fractional lengths 0...20 (including k==7 and k==8 boundaries),
            // both standalone (near EOF) and padded (> 16 bytes remaining).
            let samples = [
                "0", "-0", "0.0", "-0.0", "0.1234567890123456789", "0e0", "0E+12", "-0e-05",
                "1", "-1", "42", "-122.0207336", "37.3899794",
                "1234567.8", "1234567.89012345", "12345678.9", "123456789012345678901234",
                "1234567890123456.7890123456789012", "-12345678901234567890.0123456789e+123",
                "1e0", "1E-0", "1.5e+2", "1234567.8e-9", "12345678.9E+10",
            ]
            for num in samples {
                // Standalone: exercises tail < 16 bytes.
                #expect(try parse(num).raw(0) == num)
                // With trailing padding 0...20 spaces: crosses the 16-byte SWAR threshold.
                for tail in [0, 1, 7, 8, 15, 16, 17, 20] {
                    let padded = "[\(num)]" + String(repeating: " ", count: tail)
                    let doc = try parse(padded)
                    #expect(doc.raw(1) == num)
                }
            }

            // Every byte 0x00...0xFF immediately after a digit must terminate cleanly (only 0x30...0x39 are digits).
            for b in UInt8(0)...UInt8(255) {
                let isDigit = b >= 0x30 && b <= 0x39
                var bytes = Array("[12345".utf8)
                bytes.append(b)
                bytes.append(contentsOf: Array("]                ".utf8))
                let parsed = (try? JSONDocument.parse(Data(bytes)).get())
                if isDigit {
                    #expect(parsed?.raw(1) == "12345\(Character(UnicodeScalar(b)))")
                } else if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                    #expect(parsed?.raw(1) == "12345")
                } else if b == 0x5D {
                    // "]" closes the array, followed by another "]" -> trailing token error.
                    #expect(parsed == nil)
                } else {
                    #expect(parsed == nil)
                }
            }

            // Malformed numbers across both 16-byte SWAR and scalar-tail paths.
            let bad: [(String, String, Int)] = [
                ("-", "Expected a digit, found the end of the file", 1),
                ("-                    ", "Expected a digit, found a space", 1),
                ("[-]", "Expected a digit, found “]”", 2),
                ("[-                  ]", "Expected a digit, found a space", 2),
                ("00", "A number can't start with 0", 0),
                ("01                  ", "A number can't start with 0", 0),
                ("-01                 ", "A number can't start with 0", 1),
                ("0.", "Expected a digit after the point, found the end of the file", 2),
                ("0.                  ", "Expected a digit after the point, found a space", 2),
                ("1.                  ", "Expected a digit after the point, found a space", 2),
                ("1234567.            ", "Expected a digit after the point, found a space", 8),
                ("12345678.           ", "Expected a digit after the point, found a space", 9),
                ("1234567890123456.   ", "Expected a digit after the point, found a space", 17),
                ("1e", "Expected a digit in the exponent, found the end of the file", 2),
                ("1e+                 ", "Expected a digit in the exponent, found a space", 3),
                ("1.5e-               ", "Expected a digit in the exponent, found a space", 5),
                ("1234567.8e+         ", "Expected a digit in the exponent, found a space", 11),
                ("12345678.9E-        ", "Expected a digit in the exponent, found a space", 12),
            ]
            for (text, message, offset) in bad {
                let err = error(text)
                #expect(err == JSONSyntaxError(message: message, offset: offset), "\(text)")
            }
        }

        @Test func whitespaceKeysLiteralsAndXssiGuard() throws {
            // Indentation runs of every length 0...40 with spaces, tabs, CR, LF.
            for n in 0...40 {
                let ws = "\n" + String(repeating: " ", count: n)
                let doc = try parse("\(ws){\(ws)\"k\"\(ws):\(ws)[true,\(ws)false,\(ws)null]\(ws)}\(ws)")
                #expect(doc.count(0) == 1)
                let arr = doc.children(of: 0)[0]
                // Three literals in under 128 bytes: packed, one entry.
                #expect(doc.isPacked(arr) && doc.packedItems(arr) == ["true", "false", "null"])
            }
            // Non-whitespace control bytes inside whitespace must fail at exact offset.
            for ctrl: UInt8 in [0x00, 0x0B, 0x0C, 0x1F] {
                var bytes = Array("    \n        ".utf8)
                let badOffset = bytes.count
                bytes.append(ctrl)
                bytes.append(contentsOf: Array("1".utf8))
                if case .failure(let err) = JSONDocument.parse(Data(bytes)) {
                    #expect(err == JSONSyntaxError(message: "Expected a value, found an unexpected character", offset: badOffset))
                } else {
                    Issue.record("Expected error for control byte \(ctrl)")
                }
            }
            // XSSI prefix )]}' with optional comma and newline.
            #expect(try parse(")]}'\n{\"a\":1}").count(0) == 1)
            #expect(try parse(")]}',\n[1,2]").count(0) == 2)
            #expect(error(")]}'\n") == JSONSyntaxError(message: "Empty file", offset: 5))
            // Literal near-misses.
            #expect(error("tru") == JSONSyntaxError(message: "Expected a value, found “t”", offset: 0))
            #expect(error("trux") == JSONSyntaxError(message: "Expected a value, found “t”", offset: 0))
            #expect(error("fals") == JSONSyntaxError(message: "Expected a value, found “f”", offset: 0))
            #expect(error("falsx") == JSONSyntaxError(message: "Expected a value, found “f”", offset: 0))
            #expect(error("nul") == JSONSyntaxError(message: "Expected a value, found “n”", offset: 0))
            #expect(error("nulx") == JSONSyntaxError(message: "Expected a value, found “n”", offset: 0))
        }

        @Test func packingRulesAndBoundaries() throws {
            // Coordinate pairs, triples and literals pack into their opening entry.
            let pair = try parse("[-122.4194, 37.7749]")
            #expect(pair.nodes.count == 1)
            #expect(pair.isPacked(0))
            #expect(!pair.hasChildren(0))
            #expect(Int(pair.nodes[0].next) == 1)

            let literals = try parse("[true, false, null, -0, 1.5e+2]")
            #expect(literals.nodes.count == 1)
            #expect(literals.isPacked(0))
            #expect(literals.count(0) == 5)

            // Exact 16-item boundary: 16 packs, 17 does not (even when under 128 bytes).
            let sixteen = try parse("[" + (1...16).map(String.init).joined(separator: ",") + "]")
            #expect(sixteen.isPacked(0))
            #expect(sixteen.nodes.count == 1)
            #expect(sixteen.count(0) == 16)

            let seventeen = try parse("[" + (1...17).map(String.init).joined(separator: ",") + "]")
            #expect(!seventeen.isPacked(0))
            #expect(seventeen.hasChildren(0))
            #expect(seventeen.nodes.count == 19)
            #expect(seventeen.count(0) == 17)

            // Exact 128-byte boundary (from `[` through `]`): 128 packs, 129 does not.
            let exact128 = "[" + String(repeating: "9", count: 126) + "]"
            #expect(exact128.utf8.count == 128)
            let doc128 = try parse(exact128)
            #expect(doc128.isPacked(0))
            #expect(doc128.nodes.count == 1)
            #expect(doc128.rawLength(0) == 128)

            let exact129 = "[" + String(repeating: "9", count: 127) + "]"
            #expect(exact129.utf8.count == 129)
            let doc129 = try parse(exact129)
            #expect(!doc129.isPacked(0))
            #expect(doc129.hasChildren(0))
            #expect(doc129.nodes.count == 3)
            #expect(doc129.rawLength(0) == 129)

            // Whitespace counts toward the 128-byte limit.
            let spaced128 = "[" + String(repeating: " ", count: 125) + "1]"
            #expect(spaced128.utf8.count == 128)
            #expect(try parse(spaced128).isPacked(0))
            let spaced129 = "[" + String(repeating: " ", count: 126) + "1]"
            #expect(spaced129.utf8.count == 129)
            #expect(try !parse(spaced129).isPacked(0))

            // Pretty-printed arrays with newlines and tabs still pack when within limits.
            let pretty = try parse("[\n  -122.4,\r\n\t37.7,\n  true,\n  null\n]")
            #expect(pretty.isPacked(0))
            #expect(pretty.nodes.count == 1)
            #expect(pretty.count(0) == 4)
            #expect(pretty.packedItems(0) == ["-122.4", "37.7", "true", "null"])

            // Strings, objects and nested arrays are never packed into their parent.
            for text in [#"["a"]"#, #"[1, "x"]"#, #"[{}]"#, #"[1, {}]"#, #"[1, {"a": 2}]"#, #"[1, []]"#, #"{"a": 1, "b": 2}"#] {
                let d = try parse(text)
                #expect(!d.isPacked(0), "\(text)")
                #expect(d.hasChildren(0), "\(text)")
            }

            // Nested arrays: inner arrays pack, outer array does not.
            let nested = try parse("[[1, 2], [3, 4]]")
            #expect(!nested.isPacked(0))
            #expect(nested.hasChildren(0))
            #expect(nested.count(0) == 2)
            #expect(nested.nodes.count == 4) // outer [, inner 0, inner 1, outer ]
            let inner = nested.children(of: 0)
            #expect(inner.count == 2)
            #expect(nested.isPacked(inner[0]) && nested.isPacked(inner[1]))

            // Empty arrays stay unpacked with zero items.
            for emptyText in ["[]", "[ \n\t ]"] {
                let empty = try parse(emptyText)
                #expect(empty.nodes.count == 1)
                #expect(!empty.isPacked(0))
                #expect(!empty.hasChildren(0))
                #expect(empty.isContainer(0))
                #expect(empty.kind(0) == .array)
                #expect(empty.count(0) == 0)
                #expect(empty.packedItems(0) == [])
                #expect(empty.children(of: 0) == [])
            }
        }

        @Test func packedArrayAPI() throws {
            let source = #"{"pt": [ -0.10e+02 , 1.50 , true , false , null ], "ring": [[1, 2], [3, 4]], "empty": [ ], "str": ["1"]}"#
            let doc = try parse(source)
            let top = doc.children(of: 0)
            let pt = top[0], ring = top[1], empty = top[2], str = top[3]
            let closing = doc.nodes.count - 1

            #expect(doc.isPacked(pt))
            #expect(!doc.isPacked(0) && !doc.isPacked(ring) && !doc.isPacked(empty) && !doc.isPacked(str) && !doc.isPacked(closing))
            #expect(doc.kind(pt) == .array)
            #expect(doc.isContainer(pt))
            #expect(!doc.hasChildren(pt))
            #expect(!doc.isClosing(pt))
            #expect(doc.count(pt) == 5)
            #expect(doc.children(of: pt) == [])
            #expect(doc.packedItems(pt) == ["-0.10e+02", "1.50", "true", "false", "null"])
            #expect(doc.packedItems(empty) == [])
            #expect(doc.packedItems(ring) == [])
            #expect(doc.packedItems(str) == [])
            #expect(doc.packedItems(0) == [])
            #expect(doc.packedItems(closing) == [])

            #expect(doc.raw(pt) == "[ -0.10e+02 , 1.50 , true , false , null ]")
            #expect(doc.rawLength(pt) == doc.raw(pt).utf8.count)
            #expect(doc.end(of: pt) == doc.offset(of: pt) + doc.rawLength(pt))
            #expect(doc.rawPrefix(pt, limit: 12) == ("[ -0.10e+02 ", true))
            #expect(doc.rawPrefix(pt, limit: 100) == (doc.raw(pt), false))
            #expect(doc.key(pt) == "pt")
            #expect(doc.path(to: pt) == [.key("pt")])

            let ringItems = doc.children(of: ring)
            #expect(ringItems.map { doc.index($0) } == [0, 1])
            #expect(!doc.isLast(ringItems[0]) && doc.isLast(ringItems[1]))
            #expect(doc.path(to: ringItems[1]) == [.key("ring"), .index(1)])

            // Formatting writes packed arrays on one line with normalized spacing.
            #expect(doc.text(of: pt, indent: nil) == "[-0.10e+02,1.50,true,false,null]")
            #expect(doc.text(of: pt, indent: 2) == "[-0.10e+02, 1.50, true, false, null]")
            #expect(doc.text(of: 0, indent: nil) == #"{"pt":[-0.10e+02,1.50,true,false,null],"ring":[[1,2],[3,4]],"empty":[],"str":["1"]}"#)
            #expect(doc.text(of: 0) == """
                {
                  "pt": [-0.10e+02, 1.50, true, false, null],
                  "ring": [
                    [1, 2],
                    [3, 4]
                  ],
                  "empty": [],
                  "str": [
                    "1"
                  ]
                }
                """)
            let reparsed = try parse(doc.text(of: 0))
            #expect(reparsed.text(of: 0, indent: nil) == doc.text(of: 0, indent: nil))

            // Search matches numbers and literals inside packed arrays, forward and backward.
            let m1 = try #require(doc.find("1.50", from: 0))
            #expect(m1.node == pt && !m1.inKey)
            #expect(String(decoding: doc.bytes[m1.range], as: UTF8.self) == "1.50")

            let mNull = try #require(doc.find("NULL", from: 0))
            #expect(mNull.node == pt && !mNull.inKey)
            #expect(String(decoding: doc.bytes[mNull.range], as: UTF8.self) == "null")

            let mBack = try #require(doc.find("3", from: doc.bytes.count, backwards: true))
            #expect(mBack.node == ringItems[1] && !mBack.inKey)

            // Search does not cross out of a packed array, nor between its
            // numbers (its commas and spacing are punctuation, as elsewhere),
            // and still ignores empty containers.
            #expect(doc.find("null ],", from: 0) == nil)
            #expect(doc.find(", ", from: 0) == nil)
            #expect(doc.find("1.50,", from: 0) == nil)
            let emptyOnly = try parse(#"{"a": [], "b": {}}"#)
            #expect(emptyOnly.find("[", from: 0) == nil)
            #expect(emptyOnly.find("{", from: 0) == nil)
        }
    }

/// Parallel parsing must produce the exact same node table, `highStarts`,
/// and syntax errors as the sequential parser, no matter where chunk
/// boundaries land.
@Suite struct JSONParallelTests {
        /// Verifies that parallel parsing across `chunkSizes` produces results
        /// byte-for-byte identical to a single `parseSequential` reference pass.
        func expectExactParity(_ data: Data, chunkSizes: [Int], label: String = "") {
            let seq = JSONDocument.parseSequential(data)
            for chunkSize in chunkSizes {
                expectExactParity(data, sequential: seq, chunkSize: chunkSize, label: label)
            }
        }

        func expectExactParity(_ data: Data, chunkSize: Int, label: String = "") {
            expectExactParity(data, sequential: JSONDocument.parseSequential(data), chunkSize: chunkSize, label: label)
        }

        private func expectExactParity(
            _ data: Data,
            sequential seq: Result<JSONDocument, JSONSyntaxError>,
            chunkSize: Int,
            label: String
        ) {
            let par = JSONDocument.parse(data, parallelChunkSize: chunkSize)
            switch (seq, par) {
            case (.success(let sDoc), .success(let pDoc)):
                #expect(pDoc.nodes.count == sDoc.nodes.count, "\(label) chunk=\(chunkSize): node count mismatch")
                #expect(pDoc.highStarts == sDoc.highStarts, "\(label) chunk=\(chunkSize): highStarts mismatch")
                let count = min(sDoc.nodes.count, pDoc.nodes.count)
                let bytes = count * MemoryLayout<JSONDocument.Node>.stride
                if bytes > 0 && memcmp(sDoc.nodes.pointer, pDoc.nodes.pointer, bytes) != 0 {
                    var firstDiff = -1
                    for i in 0..<count {
                        let a = sDoc.nodes[i], b = pDoc.nodes[i]
                        if a.start != b.start || a.next != b.next || a.parent != b.parent || a.key != b.key {
                            firstDiff = i
                            break
                        }
                    }
                    let a = sDoc.nodes[firstDiff], b = pDoc.nodes[firstDiff]
                    Issue.record("\(label) chunk=\(chunkSize): node[\(firstDiff)] seq=(\(a.start),\(a.next),\(a.parent),\(a.key)) par=(\(b.start),\(b.next),\(b.parent),\(b.key))")
                }
            case (.failure(let sErr), .failure(let pErr)):
                #expect(pErr == sErr, "\(label) chunk=\(chunkSize): error mismatch seq=\(sErr) par=\(pErr)")
            case (.success, .failure(let pErr)):
                Issue.record("\(label) chunk=\(chunkSize): sequential succeeded, parallel failed with \(pErr)")
            case (.failure(let sErr), .success):
                Issue.record("\(label) chunk=\(chunkSize): sequential failed with \(sErr), parallel succeeded")
            }
        }

        @Test func smallChunksLandInsideStringsEscapesNumbersKeysAndBrackets() {
            let body = """
            {
              "plain": "hello, world",
              "escapes": "a\\"b\\\\c\\\\\\"d\\\\\\\\\\"e\\n\\t\\/\\u0022\\uD83D\\uDE00",
              "fake_json": "prefix, [1, 2, 3], {\\"k\\": 4}, 10, 20, 30, true, false, null, suffix",
              "fake_nums": "1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16",
              "key, with [brackets] and \\"quotes\\"": [
                -0, 0, 12345678901234567890, -0.10e+02, 3.141592653589793238462643383279,
                true, false, null, {}, {   }, [], [ \n\t ],
                {"nested": ["x", "y, z", {"deep": [1, 2, {"a": 3, "b": 4}], "dup": 1, "dup": 2}]}
              ],
              "utf8": "café naïve 東京 😀",
              "tail": [[], {}, [1], {"z": "end"}]
            }
            """
            let variants: [(String, Data)] = [
                ("plain", Data(body.utf8)),
                ("bom", Data([0xEF, 0xBB, 0xBF]) + Data(body.utf8)),
                ("xssi", Data(")]}'\n".utf8) + Data(body.utf8)),
                ("xssi_comma", Data([0xEF, 0xBB, 0xBF]) + Data(")]}',\n ".utf8) + Data(body.utf8)),
            ]
            for (name, data) in variants {
                expectExactParity(data, chunkSizes: [1, 2, 3, 4, 5, 7, 11, 13, 17, 29, 64, 128], label: name)
            }
        }

        @Test func generatedDocumentShapesMatchByteForByte() {
            // 1. Flat array of many primitives (tests array index accumulation).
            let flatArray = "[" + (0..<2000).map { i -> String in
                switch i % 5 {
                case 0: return "\(i)"
                case 1: return "\"item_\(i), [1,2], \\\"q\\\"\""
                case 2: return "true"
                case 3: return "false"
                default: return "null"
                }
            }.joined(separator: ",") + "]"
            expectExactParity(Data(flatArray.utf8), chunkSizes: [17, 64, 257, 1024, 4096], label: "flatArray")

            // 2. Flat object with many keys (tests object child count & key distances).
            let flatObject = "{" + (0..<1500).map { i in
                "\"key_\\\"\((i * 37) % 997)_\\u0041_\(i)\": \(i % 2 == 0 ? "\"v,\(i)\"" : "\(i).\(i % 10)e+\(i % 5)")"
            }.joined(separator: ", ") + "}"
            expectExactParity(Data(flatObject.utf8), chunkSizes: [19, 73, 512, 4096], label: "flatObject")

            // 3. Deep nesting: arrays, objects, and alternating containers.
            let deepArrays = String(repeating: "[", count: 4000) + "42" + String(repeating: "]", count: 4000)
            let deepEmptyArrays = String(repeating: "[", count: 4000) + String(repeating: "]", count: 4000)
            let deepObjects = String(repeating: "{\"k\":", count: 1500) + "null" + String(repeating: "}", count: 1500)
            let deepMixed = (0..<1000).map { $0 % 2 == 0 ? "{\"a\":[" : "[{\"b\":" }.joined()
                + "1,2,3"
                + (0..<1000).reversed().map { $0 % 2 == 0 ? "]}" : "}]" }.joined()
            for (name, text) in [("deepArrays", deepArrays), ("deepEmptyArrays", deepEmptyArrays),
                                 ("deepObjects", deepObjects), ("deepMixed", deepMixed)] {
                expectExactParity(Data(text.utf8), chunkSizes: [7, 31, 128, 1024], label: name)
            }

            // 3b. Oversized chunk exceeding temp buffer capacity (exercises frontier repair + reconnect).
            let pad = (0..<400).map(String.init).joined(separator: ",")
            let deepMiddle = String(repeating: "[", count: 70_000) + "9" + String(repeating: "]", count: 70_000)
            let overflowDoc = "[\(pad),\(deepMiddle),\(pad)]"
            expectExactParity(Data(overflowDoc.utf8), chunkSize: 1024, label: "overflowRepair")

            // 4. Multi-chunk strings spanning many boundaries (forces overshoot + frontier repair).
            let longPlain = String(repeating: "abcdefghij", count: 4000)
            let longCommas = (0..<2000).map { "\($0), [\($0)], {\"x\": \($0)}" }.joined(separator: ", ")
            let longEscapes = String(repeating: #"a\"b\\c\\\"d\\\\"#, count: 1500)
            let giantStrings = #"{"a":"\#(longPlain)","b":[1,"\#(longCommas)",2],"c":"\#(longEscapes)","d":{"e":3,"f":[4,5,6]}}"#
            expectExactParity(Data(giantStrings.utf8), chunkSizes: [64, 256, 1024, 4096], label: "giantStrings")

            // 5. GeoJSON-like number-dense nested arrays.
            let geo = "{\"type\":\"FeatureCollection\",\"features\":[" + (0..<200).map { i in
                let coords = (0..<25).map { j in
                    "[\(-122.4 - Double(j) * 0.001),\(37.7 + Double(i) * 0.001),0]"
                }.joined(separator: ",")
                return "{\"type\":\"Feature\",\"id\":\(i),\"geometry\":{\"type\":\"Polygon\",\"coordinates\":[[\(coords)]]}}"
            }.joined(separator: ",") + "]}"
            expectExactParity(Data(geo.utf8), chunkSizes: [23, 127, 1024, 8192], label: "geo")

            // 6. Scalar roots, empty containers, and consecutive array strings/closings at chunk start.
            let edgeCases = [
                "12345678901234567890",
                "\"hello, world, [1,2,3]\"",
                "true", "false", "null", "{}", "{   }", "[]", "[  ]",
                #"{"a": ["s1", "s2", "s3"], "b": [["x"], ["y", "z"]], "c": [[[[1]]]], "d": {"e": {"f": 2}}, "g": "ok"}"#,
                #"[[[["a","b"],["c"]]],[["d"]],["e","f","g"]]"#,
            ]
            for text in edgeCases {
                expectExactParity(Data(text.utf8), chunkSizes: [1, 2, 3, 4, 5, 8], label: "edge")
            }

            // 7. Seeded random JSON trees.
            var rng = SplitMix64(state: 0xC0FFEE_1234_5678)
            func randomString(_ rng: inout SplitMix64) -> String {
                let fragments = ["abc", "x, y", "[1,2]", #"\"q\""#, #"\\"#, "café", "1, 2, 3", #"{"a":1}"#, ""]
                let parts = Int(rng.next() % 4) + 1
                return "\"" + (0..<parts).map { _ in fragments[Int(rng.next() % UInt64(fragments.count))] }.joined() + "\""
            }
            func randomJSON(_ rng: inout SplitMix64, depth: Int) -> String {
                if depth >= 4 {
                    switch rng.next() % 5 {
                    case 0: return "\(Int64(bitPattern: rng.next()) % 1_000_000)"
                    case 1: return randomString(&rng)
                    case 2: return "true"
                    case 3: return "false"
                    default: return "null"
                    }
                }
                switch rng.next() % 6 {
                case 0, 1:
                    let n = Int(rng.next() % 6)
                    return "[" + (0..<n).map { _ in randomJSON(&rng, depth: depth + 1) }.joined(separator: ",") + "]"
                case 2, 3:
                    let n = Int(rng.next() % 6)
                    return "{" + (0..<n).map { i in "\"k\(i)\":\(randomJSON(&rng, depth: depth + 1))" }.joined(separator: ",") + "}"
                default:
                    return randomJSON(&rng, depth: 4)
                }
            }
            for treeIdx in 0..<25 {
                let doc = "[" + (0..<15).map { _ in randomJSON(&rng, depth: 0) }.joined(separator: ",") + "]"
                expectExactParity(Data(doc.utf8), chunkSizes: [5, 19, 64, 256], label: "randomTree_\(treeIdx)")
            }
        }

        @Test func invalidDocumentsMatchSequentialErrorExactly() {
            let prefixObj = (0..<20).map { "\"k\($0)\": \($0)" }.joined(separator: ", ")
            let prefixArr = (0..<20).map { "\($0)" }.joined(separator: ", ")
            let suffixObj = (0..<20).map { "\"s\($0)\": \($0)" }.joined(separator: ", ")
            let suffixArr = (0..<20).map { "\($0)" }.joined(separator: ", ")

            let invalidCases: [String] = [
                // Cross-chunk container mismatches
                "[\(prefixArr), 1, 2, 3}",
                "{\(prefixObj), \"a\": 1]",
                // Object syntax mistakes after a chunk boundary
                "{\(prefixObj), \"b\" 2}",
                "{\(prefixObj), \"b\"}",
                "{\(prefixObj), \"b\", \"c\": 2}",
                "{\(prefixObj), \"b\"]",
                "{\(prefixObj), 123: 456}",
                "{\(prefixObj), 123}",
                "{\(prefixObj), 123]",
                "{\(prefixObj), \"a\": 1,}",
                // Array syntax mistakes after a chunk boundary
                "[\(prefixArr), \"key\": 1]",
                "[\(prefixArr), 1, 2,]",
                "[\(prefixArr), 1 2]",
                // Extra closings / trailing tokens after root closes
                "[\(prefixArr)]]",
                "{\(prefixObj)}}",
                "[\(prefixArr)], 99",
                "[\(prefixArr)] [1, 2]",
                "{\(prefixObj)} garbage",
                "{\(prefixObj)} , \"extra\": 1",
                // Unclosed containers at EOF
                "{\(prefixObj), \"nested\": [\(prefixArr)",
                "[\(prefixArr), {\(prefixObj)",
                // Invalid primitives / escapes embedded between valid chunks
                "{\(prefixObj), \"bad\": [01], \(suffixObj)}",
                "{\(prefixObj), \"bad\": [1.], \(suffixObj)}",
                "{\(prefixObj), \"bad\": [1e+], \(suffixObj)}",
                "{\(prefixObj), \"bad\": [tru], \(suffixObj)}",
                "{\(prefixObj), \"bad\": \"\\x\", \(suffixObj)}",
                "{\(prefixObj), \"bad\": \"\\u12G4\", \(suffixObj)}",
                "{\(prefixObj), \"bad\": \"a\nb\", \(suffixObj)}",
                "{\(prefixObj), \"bad\": \"a\u{01}\", \(suffixObj)}",
                "{\(prefixObj), \"bad\": \"unterminated",
                "[\(prefixArr), \"unterminated, \(suffixArr)]",
                // Bad token inside the first chunk with valid later chunks
                "[01, \(suffixArr)]",
                "{\"a\" 1, \(suffixObj)}",
                "   ",
                "   )]}'   ",
            ]
            for (idx, text) in invalidCases.enumerated() {
                expectExactParity(Data(text.utf8), chunkSizes: [3, 7, 16, 32, 64], label: "invalid_\(idx)")
            }

            // Randomized byte mutations of a multi-chunk document.
            var rng = SplitMix64(state: 0xDEAD_BEEF_42)
            let base = Data((#"{"items":["# + (0..<30).map { i in
                #"{"id":\#(i),"name":"n\"\#(i),x","vals":[1,-2.5e2,true,false,null,{}]}"#
            }.joined(separator: ",") + "]}").utf8)
            let alphabet = Array(#"{}[],:"\ 0123456789.-+eEtrufalsn/x"#.utf8)
            for m in 0..<250 {
                var bytes = Array(base)
                let edits = Int(rng.next() % 3) + 1
                for _ in 0..<edits {
                    let at = Int(rng.next() % UInt64(bytes.count))
                    switch rng.next() % 3 {
                    case 0: bytes[at] = alphabet[Int(rng.next() % UInt64(alphabet.count))]
                    case 1: bytes.remove(at: at)
                    default: bytes.insert(bytes[at], at: at)
                    }
                }
                let data = Data(bytes)
                let chunk = [11, 29, 64, 128][m % 4]
                expectExactParity(data, chunkSize: chunk, label: "mut_\(m)")
            }
        }

        @Test func progressReportsMonotonicallyAndStopsWhenCancelled() throws {
            // Use a small injectable cadence so we verify multiple reports and
            // cancellation cleanly without allocating hundreds of megabytes.
            let unit = Data(#"{"id":123456,"name":"alpha beta gamma","tags":["a","b","c"],"ok":true},"#.utf8)
            var bytes = Data()
            bytes.reserveCapacity(300 << 10)
            bytes.append(0x5B) // [
            while bytes.count < (256 << 10) {
                bytes.append(unit)
            }
            bytes.append(contentsOf: Data("0]".utf8))

            var seen: [Double] = []
            let ok = JSONDocument.parse(bytes, parallelChunkSize: 16 << 10, progressCadence: 48 << 10) { fraction in
                seen.append(fraction)
                return true
            }
            _ = try ok.get()
            // Parallel stitching may coalesce multiple finished chunks in one lock pass,
            // so assert at least one report and strict monotonic ordering here; the
            // sequential check below enforces deterministic multi-step cadence.
            #expect(!seen.isEmpty)
            for i in 1..<seen.count {
                #expect(seen[i] > seen[i - 1])
            }
            for f in seen {
                #expect(f > 0 && f <= 1)
            }

            let cancelled = JSONDocument.parse(bytes, parallelChunkSize: 16 << 10, progressCadence: 48 << 10) { _ in false }
            if case .failure(let error) = cancelled {
                #expect(error.message == "Stopped")
            } else {
                Issue.record("Expected Stopped error when progress returns false")
            }

            // Also verify sequential progress and cancellation.
            var seqSeen: [Double] = []
            _ = try JSONDocument.parseSequential(bytes, progressCadence: 64 << 10) { fraction in
                seqSeen.append(fraction)
                return true
            }.get()
            #expect(seqSeen.count >= 3)
            for i in 1..<seqSeen.count {
                #expect(seqSeen[i] > seqSeen[i - 1])
            }
            let seqCancelled = JSONDocument.parseSequential(bytes, progressCadence: 64 << 10) { _ in false }
            if case .failure(let error) = seqCancelled {
                #expect(error.message == "Stopped")
            } else {
                Issue.record("Expected Stopped error when sequential progress returns false")
            }
        }

        @Test func packedArraysMatchSequentialAcrossTinyChunks() {
            // GeoJSON-like rings mixed with boundary-sized arrays (16 vs 17 items,
            // 128 vs 129 bytes), pretty-printed coordinate arrays, literals,
            // strings, empty arrays, and nested containers.
            let exact128 = "[" + String(repeating: "7", count: 126) + "]"
            let exact129 = "[" + String(repeating: "7", count: 127) + "]"
            let sixteen = "[" + (1...16).map(String.init).joined(separator: ",") + "]"
            let seventeen = "[" + (1...17).map(String.init).joined(separator: ",") + "]"
            let prettyCoord = "[\n  -122.4194155,\n  37.7749295,\n  0\n]"

            let features = (0..<60).map { i -> String in
                let coords = (0..<12).map { j -> String in
                    if j == 5 { return prettyCoord }
                    return "[\(-122.4 - Double(j) * 0.001),\(37.7 + Double(i) * 0.001),0]"
                }.joined(separator: ",")
                let extra: String
                switch i % 6 {
                case 0: extra = sixteen
                case 1: extra = seventeen
                case 2: extra = exact128
                case 3: extra = exact129
                case 4: extra = "[true,false,null,-0.5e2]"
                default: extra = #"[[],[1,2],["s",3],{},[4]]"#
                }
                return #"{"type":"Feature","id":\#(i),"extra":\#(extra),"geometry":{"type":"Polygon","coordinates":[[\#(coords)]]}}"#
            }.joined(separator: ",")
            let geoDoc = Data(#"{"type":"FeatureCollection","features":[\#(features)]}"#.utf8)

            expectExactParity(geoDoc, chunkSizes: [1, 2, 3, 5, 7, 11, 13, 17, 23, 31, 47, 64, 127, 128, 129, 256, 512], label: "geoPacked")

            // Root packed array and tail packed array (where the last interior boundary
            // lands inside the final packable array near EOF).
            let rootPacked = Data("[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16]".utf8)
            expectExactParity(rootPacked, chunkSizes: [1, 2, 3, 4, 5, 8, 13, 20], label: "rootPacked")

            let tailPacked = Data(("[" + (0..<10).map { "[\($0),\($0 + 1),\($0 + 2)]" }.joined(separator: ",") + "]").utf8)
            expectExactParity(tailPacked, chunkSizes: [2, 3, 4, 5, 6, 7, 9, 11, 15, 21, 30], label: "tailPacked")

            // Verify packing actually happened on the generated GeoJSON document.
            let seq = try! JSONDocument.parseSequential(geoDoc).get()
            let packedCount = seq.nodes.indices.filter { seq.isPacked($0) }.count
            #expect(packedCount > 60 * 12)
        }

        @Test func invalidDocumentsAroundPackableArraysMatchSequentialError() {
            let validCoords = (0..<20).map { "[\($0).1,\($0).2,0]" }.joined(separator: ",")
            let cases: [String] = [
                "[\(validCoords),[1,2,]]",
                "[\(validCoords),[1,01]]",
                "[\(validCoords),[1,tru]]",
                "[\(validCoords),[1 2]]",
                "[\(validCoords),[1,2}]",
                "[\(validCoords),[1,2",
                "[\(validCoords),[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,01]]",
                "[\(validCoords),[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,]]",
                "[\(validCoords),[\(String(repeating: "1", count: 126)),]]",
                "[\(validCoords),[\(String(repeating: "1", count: 127)),01]]",
                "[1,2,3] 4",
                "[1,2,3,]",
                "[1,2",
            ]
            for (idx, text) in cases.enumerated() {
                expectExactParity(Data(text.utf8), chunkSizes: [2, 3, 5, 7, 13, 29, 64], label: "invalidPacked_\(idx)")
            }
        }
    }

/// Which rows show as values open and close.
@Suite struct JSONFoldingTests {
        func folding(_ text: String) throws -> JSONFolding {
            JSONFolding(document: try JSONDocument.parse(Data(text.utf8)).get())
        }

        /// Rows as text: a value by its key or index, a closing row as "/" and its key.
        func describe(_ f: JSONFolding) -> [String] {
            let doc = f.document
            return (0..<f.rowCount).map { row in
                let node = f.value(atRow: row)
                let name = doc.key(node) ?? doc.index(node).map(String.init) ?? "$"
                return String(repeating: " ", count: f.depth(atRow: row)) + (f.isClosingRow(row) ? "/" + name : name)
            }
        }

        /// What `rows(for:)` would build from scratch, to check the
        /// rewritten rows against.
        func rebuilt(_ f: JSONFolding) -> [String] {
            var copy = f
            copy.reveal(0)
            var fresh = JSONFolding(document: f.document)
            for node in f.document.nodes.indices where f.isOpen(node) && f.canOpen(node) {
                fresh.expand(node)
            }
            return describe(fresh)
        }

        let sample = #"{"a": {"b": [1, {"c": 2}]}, "d": [], "e": [3, [4, [5]]]}"#

        @Test func opensAndClosesInPlace() throws {
            var f = try folding(sample)
            #expect(describe(f) == ["$"])
            f.expand(0)
            #expect(describe(f) == ["$", " a", " d", " e", "/$"])
            let e = f.node(atRow: 3)
            f.expand(e)
            #expect(describe(f) == ["$", " a", " d", " e", "  0", "  1", " /e", "/$"])
            // Closed values keep what was open inside them.
            f.expand(f.node(atRow: 5))
            f.collapse(e)
            #expect(describe(f) == ["$", " a", " d", " e", "/$"])
            f.expand(e)
            #expect(describe(f) == ["$", " a", " d", " e", "  0", "  1", "   0", "   1", "  /1", " /e", "/$"])
            // An empty array has nothing to open.
            f.expand(f.node(atRow: 2))
            #expect(!f.canOpen(f.node(atRow: 2)))
            #expect(f.rowCount == 11)
        }

        @Test func everythingInsideAtOnce() throws {
            var f = try folding(sample)
            f.expand(0)
            let a = f.node(atRow: 1)
            f.toggle(a, inside: true)
            #expect(describe(f) == ["$", " a", "  b", "   0", "   1", "    c", "   /1", "  /b", " /a", " d", " e", "/$"])
            #expect(f.allOpen(inside: a))
            // Again, all of it closes, so it opens a level at a time after.
            f.toggle(a, inside: true)
            #expect(describe(f) == ["$", " a", " d", " e", "/$"])
            f.expand(a)
            #expect(describe(f) == ["$", " a", "  b", " /a", " d", " e", "/$"])
        }

        @Test func findsRowsAndBlocks() throws {
            var f = try folding(#"[[[["1"]]], 2]"#)
            f.expandAll()
            #expect(describe(f) == ["$", " 0", "  0", "   0", "    0", "   /0", "  /0", " /0", " 1", "/$"])
            // With everything open, a row for each entry, in order.
            #expect(f.runs == [JSONFolding.Run(start: 0, end: f.document.nodes.count)])
            for node in f.document.nodes.indices {
                let row = try #require(f.row(of: node))
                #expect(row == node && f.node(atRow: row) == node)
            }
            #expect(f.closingRow(of: 1) == 7)
            #expect(f.closingRow(of: 3) == 5)
            f.collapse(2)
            #expect(describe(f) == ["$", " 0", "  0", " /0", " 1", "/$"])
            #expect(f.row(of: 3) == nil)
        }

        @Test func revealOpensJustTheWayDown() throws {
            var f = try folding(sample)
            f.expand(0)
            let c = try #require(f.document.nodes.indices.first { f.document.key($0) == "c" })
            f.reveal(c)
            #expect(f.row(of: c) != nil)
            #expect(describe(f) == ["$", " a", "  b", "   0", "   1", "    c", "   /1", "  /b", " /a", " d", " e", "/$"])
            #expect(describe(f) == rebuilt(f))
        }

        @Test func opensWhatReadsAtAGlance() throws {
            // Small: all of it.
            var small = try folding(sample)
            small.expandToFit()
            #expect(small.rowCount == 18) // 12 entries ([5] is packed), 6 closing rows
            // Large: whole levels while they fit.
            let items = (0..<3000).map { #"{"id": \#($0), "tags": ["x"]}"# }.joined(separator: ",")
            var large = try folding(#"{"meta": {"n": 1}, "items": [\#(items)]}"#)
            large.expandToFit(allUpTo: 1000, levelRows: 1000)
            #expect(describe(large).prefix(4) == ["$", " meta", " items", "/$"])
            large.expandToFit(allUpTo: 1000, levelRows: 5000)
            #expect(describe(large).prefix(6) == ["$", " meta", "  n", " /meta", " items", "  0"])
            #expect(large.rowCount == 3007)
            // A lone value is its own row.
            var scalar = try folding("7")
            scalar.expandToFit()
            #expect(describe(scalar) == ["$"])
        }

        @Test func randomOpeningMatchesBuildingFresh() throws {
            let text = #"{"a": [1, [2, [3, {"x": [4]}]], {}], "b": {"c": {"d": [5, 6]}, "e": [[], [7]]}, "f": [[[[8]]]]}"#
            var f = try folding(text)
            var generator = SplitMix64(state: 0xF01D_2026)
            for _ in 0..<400 {
                let node = Int.random(in: f.document.nodes.indices, using: &generator)
                switch Int.random(in: 0..<4, using: &generator) {
                case 0: f.expand(node)
                case 1: f.collapse(node)
                case 2: f.toggle(node, inside: true)
                default: f.reveal(node)
                }
                #expect(describe(f) == rebuilt(f))
            }
        }

        @Test func packedArraysShowInlineAndCannotOpen() throws {
            var f = try folding(#"{"rings": [[1, 2], [3, 4]], "solo": [5]}"#)
            f.expand(0)
            let rings = f.node(atRow: 1)
            let solo = f.node(atRow: 2)
            #expect(f.document.isPacked(solo))
            #expect(!f.canOpen(solo))
            #expect(!f.isOpen(solo))
            #expect(f.closingRow(of: solo) == nil)
            let before = f.rowCount
            f.expand(solo)
            f.toggle(solo)
            f.collapse(solo)
            #expect(f.rowCount == before)

            f.expand(rings)
            let coord0 = f.node(atRow: 2)
            #expect(f.document.isPacked(coord0))
            #expect(!f.canOpen(coord0))
            #expect(describe(f) == ["$", " rings", "  0", "  1", " /rings", " solo", "/$"])

            // Reveal opens ancestors of a packed array without opening the packed array itself.
            f.collapseAll()
            f.reveal(coord0)
            #expect(f.row(of: coord0) != nil)
            #expect(!f.isOpen(coord0))
            #expect(describe(f) == rebuilt(f))

            // A packed array at the root shows as one unopenable row.
            var rootPacked = try folding("[1, 2, 3]")
            #expect(rootPacked.document.isPacked(0))
            #expect(!rootPacked.canOpen(0))
            rootPacked.expandToFit(allUpTo: 0, levelRows: 10)
            #expect(describe(rootPacked) == ["$"])
            rootPacked.expandAll()
            #expect(describe(rootPacked) == ["$"])
            #expect(!rootPacked.isOpen(0))
            rootPacked.collapseAll()
            #expect(describe(rootPacked) == ["$"])
        }
    }

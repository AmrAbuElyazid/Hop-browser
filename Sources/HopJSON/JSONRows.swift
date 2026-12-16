import Foundation

/// One row of the tree as it reads, in pieces by what each is: what the
/// viewer draws (each piece in its colour), finds the character under the
/// pointer in, and copies from, so the three never disagree.
package nonisolated struct JSONRowText: Sendable {
    package enum Role: Sendable, Equatable {
        case key, colon, index, string, number, literal, punctuation, glance, summary

        /// Shown, but not part of the JSON (an item's index, "3 keys"):
        /// left out of what's copied, and of a selection's highlight.
        package var isDecoration: Bool { self == .index || self == .summary }
    }

    package struct Piece: Sendable, Equatable {
        package var text: String
        package var role: Role
        /// Where it starts in the row, in UTF-16 units (as AppKit counts).
        package var location: Int
        package var length: Int
        /// Where its text is in the file, for a key or a value.
        package var source: Range<Int>?
        package var range: Range<Int> { location..<location + length }
    }

    /// The entry the row shows (a closing bracket's own entry, for its row).
    package let entry: Int
    /// The value it stands for (what a closing bracket closes, for its row).
    package let node: Int
    package let depth: Int
    package private(set) var pieces: [Piece] = []
    /// In UTF-16 units.
    package private(set) var length = 0
    /// Characters standing for more than they show: a closed object or
    /// array (its brackets and glance), or the start of a long string.
    /// Selected whole, the value they stand for is copied whole.
    package fileprivate(set) var abbreviation: Range<Int>?

    package var text: String { pieces.map(\.text).joined() }
    /// What's inside a closed object or array, at a glance: the pill that opens it.
    package var glance: Range<Int>? { pieces.first { $0.role == .glance }?.range }
    /// From the first character that's JSON to just past the last.
    package var content: Range<Int> {
        let json = pieces.filter { !$0.role.isDecoration }
        guard let first = json.first, let last = json.last else { return length..<length }
        return first.location..<last.range.upperBound
    }

    fileprivate init(entry: Int, node: Int, depth: Int) {
        self.entry = entry
        self.node = node
        self.depth = depth
    }

    fileprivate mutating func add(_ text: String, _ role: Role, source: Range<Int>? = nil) {
        let count = text.utf16.count
        pieces.append(Piece(text: text, role: role, location: length, length: count, source: source))
        length += count
    }

    /// The JSON in `range` of the row: decoration left out, and what an
    /// abbreviation stands for when all of it is in the range (`whole`
    /// writes it, the row's depth less the selection's shallowest).
    fileprivate func json(in range: Range<Int>, whole: (Int, inout [UInt8]) -> Void, into out: inout [UInt8]) {
        let abbreviated = abbreviation.map { range.lowerBound <= $0.lowerBound && $0.upperBound <= range.upperBound } ?? false
        var wroteWhole = false
        for piece in pieces where !piece.role.isDecoration {
            if abbreviated, let abbreviation, abbreviation.contains(piece.location) {
                if !wroteWhole { whole(node, &out) }
                wroteWhole = true
                continue
            }
            let lo = max(range.lowerBound, piece.location), hi = min(range.upperBound, piece.range.upperBound)
            guard lo < hi else { continue }
            if lo == piece.location, hi == piece.range.upperBound {
                out.append(contentsOf: piece.text.utf8)
            } else {
                let units = Array(piece.text.utf16)[(lo - piece.location)..<(hi - piece.location)]
                out.append(contentsOf: String(decoding: units, as: UTF16.self).utf8)
            }
        }
    }
}

/// A place in the rows' text: an entry's row (so it stays put as rows above
/// it open and close) and a character on it, in UTF-16 units.
package nonisolated struct JSONTextPosition: Comparable, Hashable, Sendable {
    package var entry: Int
    package var offset: Int

    package init(entry: Int, offset: Int) {
        self.entry = entry
        self.offset = offset
    }

    package static func < (a: Self, b: Self) -> Bool {
        a.entry != b.entry ? a.entry < b.entry : a.offset < b.offset
    }
}

extension JSONFolding {
    // MARK: A row's text

    /// The row as it reads: key or index, value (or bracket), comma, and
    /// for an object or array how much is in it.
    package func rowText(atRow row: Int) -> JSONRowText {
        let entry = node(atRow: row)
        let closing = document.isClosing(entry)
        // A closing bracket's row belongs to what it closes.
        let node = closing ? Int(document.nodes[entry].parent) : entry
        var out = JSONRowText(entry: entry, node: node, depth: depth(of: node))
        let kind = document.kind(node)
        let last = document.isLast(node)
        let isObject = kind == .object

        if closing {
            out.add(isObject ? "}" : "]", .punctuation)
            if !last { out.add(",", .punctuation) }
            return out
        }
        if let parent = document.parent(node), document.kind(parent) == .object, let start = document.keyOffset(node) {
            let key = document.rawKey(node) ?? ""
            out.add(key, .key, source: start..<start + key.utf8.count)
            out.add(": ", .colon)
        } else if let index = document.index(node) {
            out.add("\(index): ", .index)
        }
        switch kind {
        case .array where document.isPacked(node):
            // A few numbers (a coordinate, say): on its row, as a value.
            out.add("[", .punctuation)
            for (i, item) in packedItems(node).enumerated() {
                if i > 0 { out.add(", ", .punctuation) }
                let first = item.text.utf8.first
                let literal = first == 0x74 || first == 0x66 || first == 0x6E
                out.add(item.text, literal ? .literal : .number, source: item.source)
            }
            out.add("]", .punctuation)
            if !last { out.add(",", .punctuation) }
        case .object, .array:
            let open = isObject ? "{" : "["
            let close = isObject ? "}" : "]"
            let count = document.count(node)
            if count == 0 {
                out.add(open + close, .punctuation)
                if !last { out.add(",", .punctuation) }
            } else if isOpen(node) {
                out.add(open, .punctuation)
                out.add("   " + Self.summary(kind, count), .summary)
            } else {
                // Closed: a glance at what's inside, in the pill that opens it.
                let from = out.length
                out.add(open, .punctuation)
                out.add(" " + preview(node, isObject: isObject) + " ", .glance)
                out.add(close, .punctuation)
                out.abbreviation = from..<out.length
                if !last { out.add(",", .punctuation) }
                out.add("   " + Self.summary(kind, count), .summary)
            }
        default:
            let start = document.offset(of: node)
            let (text, cut) = document.rawPrefix(node, limit: 2048)
            let role: JSONRowText.Role = kind == .string ? .string : kind == .number ? .number : .literal
            let from = out.length
            out.add(text, role, source: start..<start + text.utf8.count)
            if cut { out.abbreviation = from..<out.length }
            if !last { out.add(",", .punctuation) }
        }
        return out
    }

    /// The first few keys and values of a closed object or array, short:
    /// `"id": 7, "name": "Ada", "tags": […], …`.
    private func preview(_ node: Int, isObject: Bool) -> String {
        var parts: [String] = []
        var length = 0
        var child = node + 1
        let close = Int(document.nodes[node].next) - 1
        while child < close, length < 80, parts.count < 8 {
            var part = isObject ? (document.rawKey(child, limit: 40) ?? "") + ": " : ""
            switch document.kind(child) {
            case .object: part += document.hasChildren(child) ? "{…}" : "{}"
            case .array where document.isPacked(child): part += "[" + packedItems(child).map(\.text).joined(separator: ", ") + "]"
            case .array: part += document.hasChildren(child) ? "[…]" : "[]"
            default:
                let (text, cut) = document.rawPrefix(child, limit: 32)
                part += cut ? text + "…" : text
            }
            parts.append(part)
            length += part.count + 2
            child = Int(document.nodes[child].next)
        }
        return parts.joined(separator: ", ") + (child < close ? ", …" : "")
    }

    package static func summary(_ kind: JSONDocument.Kind, _ count: Int) -> String {
        let text = count.formatted()
        return kind == .object ? (count == 1 ? "1 key" : "\(text) keys") : (count == 1 ? "1 item" : "\(text) items")
    }

    /// The items of a packed array, as sent, and where each is in the file.
    private func packedItems(_ node: Int) -> [(text: String, source: Range<Int>)] {
        let from = document.offset(of: node), to = document.end(of: node)
        return document.withBytes { p, _ in
            var items: [(String, Range<Int>)] = []
            var i = from + 1
            while i < to - 1 {
                let c = p[i]
                if c == 0x2C || c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 {
                    i += 1
                    continue
                }
                let start = i
                while i < to - 1, p[i] != 0x2C, p[i] != 0x20, p[i] != 0x0A, p[i] != 0x0D, p[i] != 0x09, p[i] != 0x5D { i += 1 }
                items.append((String(decoding: UnsafeBufferPointer(start: p + start, count: i - start), as: UTF8.self), start..<i))
            }
            return items
        }
    }

    // MARK: Selected text

    /// About how many bytes of the file a selection takes in, to tell a few
    /// lines from most of a large file before copying: a closed object or
    /// array (or a long string) on its first or last row counts only when
    /// it's selected whole.
    package func span(from a: JSONTextPosition, to b: JSONTextPosition) -> Int {
        let (start, end) = a <= b ? (a, b) : (b, a)
        guard let firstRow = row(of: start.entry), let lastRow = row(of: end.entry) else { return 0 }
        let first = rowText(atRow: firstRow)
        let last = firstRow == lastRow ? first : rowText(atRow: lastRow)
        func whole(_ row: JSONRowText, _ range: Range<Int>) -> Bool {
            row.abbreviation.map { range.lowerBound <= $0.lowerBound && $0.upperBound <= range.upperBound } ?? false
        }
        let from = first.abbreviation == nil || whole(first, start.offset..<(firstRow == lastRow ? end.offset : first.length))
            ? document.offset(of: start.entry) : document.end(of: first.node)
        let to = last.abbreviation == nil ? document.ownEnd(of: end.entry)
            : whole(last, (firstRow == lastRow ? start.offset : 0)..<end.offset) ? document.end(of: last.node)
            : document.offset(of: last.node) + 1
        return max(0, to - from)
    }

    /// The text between two places in the rows, as JSON: what an item's
    /// index or "3 keys" adds to a row is left out, whole rows are
    /// indented from the shallowest of them, and a closed object or array
    /// (or a string too long for its row) selected whole is all of it. Nil
    /// past `limit` bytes, or when `cancelled` says so.
    package func text(from a: JSONTextPosition, to b: JSONTextPosition, limit: Int = .max,
                      cancelled: () -> Bool = { false }) -> String? {
        let (start, end) = a <= b ? (a, b) : (b, a)
        guard start != end, let firstRow = row(of: start.entry), let lastRow = row(of: end.entry) else { return "" }
        var out: [UInt8] = []
        var over = false
        /// A value an abbreviation stands for, whole, unless it's past the limit.
        func whole(_ node: Int, depth: Int, into out: inout [UInt8]) {
            if !write(node, depth: depth, into: &out, limit: limit, cancelled: cancelled) { over = true }
        }
        let first = rowText(atRow: firstRow)

        if firstRow == lastRow {
            first.json(in: start.offset..<end.offset, whole: { whole($0, depth: 0, into: &$1) }, into: &out)
            return !over && out.count <= limit ? String(decoding: out, as: UTF8.self) : nil
        }

        let last = rowText(atRow: lastRow)
        // A row counts whole when nothing of its JSON is left out.
        let firstWhole = start.offset <= first.content.lowerBound
        let lastWhole = end.offset >= last.content.upperBound
        // Ending at the start of a row takes in only the line break before it.
        let lastEmpty = end.offset <= last.content.lowerBound
        // Whole rows in between: their entries, with everything inside those
        // closed among them.
        let wholeFrom = firstWhole ? first.entry : node(atRow: firstRow + 1)
        let wholeThrough = extent(of: lastWhole ? last.entry : node(atRow: lastRow - 1))
        let hasWhole = wholeFrom <= wholeThrough

        // Indented from the shallowest row written from its start.
        var base = lastWhole || lastEmpty ? Int.max : last.depth
        if hasWhole {
            guard document.span(from: wholeFrom, through: wholeThrough) / 2 <= limit else { return nil }
            base = min(base, document.shallowest(from: wholeFrom, through: wholeThrough, depth: depth(of: wholeFrom)))
        }
        if base == .max { base = first.depth }

        if !firstWhole {
            first.json(in: start.offset..<first.length, whole: { whole($0, depth: first.depth - base, into: &$1) }, into: &out)
        }
        if hasWhole {
            if !firstWhole { out.append(0x0A) }
            guard document.writeRows(from: wholeFrom, through: wholeThrough, depth: depth(of: wholeFrom) - base,
                                     into: &out, limit: limit, cancelled: cancelled) else { return nil }
        }
        if !lastWhole {
            out.append(0x0A)
            if !lastEmpty {
                out.append(contentsOf: repeatElement(0x20, count: (last.depth - base) * 2))
                last.json(in: 0..<end.offset, whole: { whole($0, depth: last.depth - base, into: &$1) }, into: &out)
            }
        }
        guard !over, out.count <= limit, !cancelled() else { return nil }
        return String(decoding: out, as: UTF8.self)
    }

    /// The last entry of what an entry's row shows: everything inside a
    /// closed object or array is on its row.
    private func extent(of entry: Int) -> Int {
        guard document.hasChildren(entry), !document.isClosing(entry), !isOpen(entry) else { return entry }
        return Int(document.nodes[entry].next) - 1
    }

    /// A value whole, as formatted JSON, its lines after the first `depth`
    /// levels in. False, writing nothing, when that would pass `limit`.
    private func write(_ node: Int, depth: Int, into out: inout [UInt8], limit: Int, cancelled: () -> Bool) -> Bool {
        let room = limit - out.count
        if document.isContainer(node) {
            guard let text = document.text(of: node, indent: 2, baseDepth: max(0, depth), limit: room, cancelled: cancelled) else { return false }
            out.append(contentsOf: text.utf8)
        } else {
            // A string too long for its row: as it arrived.
            guard document.rawLength(node) <= room else { return false }
            out.append(contentsOf: document.raw(node).utf8)
        }
        return true
    }
}

extension JSONDocument {
    /// The bytes of the file from an entry's start to the end of another's
    /// own text (an object or array's opening bracket, for its entry).
    package func span(from first: Int, through last: Int) -> Int {
        max(0, ownEnd(of: last) - offset(of: first))
    }

    /// Just past an entry's own text: a value's, a closing bracket's, or an
    /// object or array's opening bracket (its children are entries of their own).
    package func ownEnd(of entry: Int) -> Int {
        hasChildren(entry) && !isClosing(entry) ? offset(of: entry) + 1 : end(of: entry)
    }

    /// How deep the shallowest of a run of entries is, the first `depth` deep.
    fileprivate func shallowest(from first: Int, through last: Int, depth: Int) -> Int {
        var lowest = depth, depth = depth
        for i in first..<last {
            // From each entry to the next: into an object or array, out at its end.
            if hasChildren(i), !isClosing(i) { depth += 1 }
            if isClosing(i + 1) { depth -= 1 }
            lowest = min(lowest, depth)
        }
        return lowest
    }

    /// A run of entries as the tree's rows read when all of them are open:
    /// a line each, `depth` levels in for the first (2 spaces a level),
    /// keys, values and commas, no indexes or counts. False past `limit`.
    fileprivate func writeRows(from first: Int, through last: Int, depth: Int, into out: inout [UInt8],
                               limit: Int, cancelled: () -> Bool) -> Bool {
        withBytes { p, count in
            var depth = depth
            for i in first...last {
                if i > first { out.append(0x0A) }
                out.append(contentsOf: repeatElement(0x20, count: max(0, depth) * 2))
                let start = offset(of: i)
                if isClosing(i) {
                    out.append(p[start])
                    if !isLast(Int(nodes[i].parent)) { out.append(0x2C) }
                } else {
                    if let open = keyOffset(i) {
                        out.append(contentsOf: UnsafeBufferPointer(start: p + open, count: Self.endOfString(p, from: open + 1, count: count) - open))
                        out.append(contentsOf: [0x3A, 0x20])
                    }
                    if hasChildren(i) {
                        out.append(p[start])
                    } else if isContainer(i) {
                        // Empty or packed: as its row shows it, on one line.
                        out.append(contentsOf: text(of: i, indent: 2).utf8)
                        if !isLast(i) { out.append(0x2C) }
                    } else {
                        // A long string would go well past the limit before the check below.
                        let end = end(of: i)
                        guard out.count + end - start <= limit else { return false }
                        out.append(contentsOf: UnsafeBufferPointer(start: p + start, count: end - start))
                        if !isLast(i) { out.append(0x2C) }
                    }
                }
                guard out.count <= limit else { return false }
                if i & 0xFFFF == 0, cancelled() { return false }
                if i < last {
                    if hasChildren(i), !isClosing(i) { depth += 1 }
                    if isClosing(i + 1) { depth -= 1 }
                }
            }
            return true
        }
    }
}

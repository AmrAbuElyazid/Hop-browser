import Darwin
import Dispatch
import Foundation

/// A JSON file indexed for Hop's JSON viewer.
///
/// Parsing doesn't build values: it notes where each one sits in the bytes
/// that arrived, in one flat table, in the order they appear. A file of any
/// size (5 GB and more) costs one pass and 16 bytes a value, and numbers,
/// key order and duplicate keys stay exactly as sent (`JSON.parse` would
/// round 12345678901234567890 and keep only the last of two equal keys).
/// Strings are decoded only when they're shown.
///
/// Each object or array with something in it is followed by its contents
/// and then by an entry for its closing bracket, so a value's subtree is a
/// run of the table, and the table read top to bottom is the file formatted.
/// Small arrays of numbers and literals are packed into their opening entry
/// (with no child or closing entries) to cut memory on number-dense files
/// such as GeoJSON.
///
/// Pure Foundation and free of the main actor, so it parses off the main
/// thread and `Scripts/bench-json.sh` can build it on its own.
package nonisolated final class JSONDocument: Sendable {
    package enum Kind: UInt8, Sendable {
        case object, array, string, number, `true`, `false`, null
        /// The closing bracket of an object or array.
        case end
    }

    /// One value, or one closing bracket.
    package struct Node: Sendable {
        /// Where it starts in `bytes`: the low 32 bits (see `offset(of:)`).
        package var start: UInt32
        /// The entry after this one's subtree: one past its closing bracket,
        /// or the next entry for anything with nothing inside.
        package var next: UInt32
        package var parent: UInt32
        /// In an object: how far before `start` the member's key starts (its
        /// opening quote). In an array: the item's index. For a closing
        /// bracket: how many children its object or array has. For the
        /// root: `none`.
        package var key: UInt32
    }

    package static let none = UInt32.max
    /// Maximum number of items in a packed array.
    package static let packedArrayMaxItems = 16
    /// Maximum byte length (from `[` through `]`) of a packed array.
    package static let packedArrayMaxBytes = 128

    /// The file as it arrived (memory-mapped, for a large one).
    package let bytes: Data
    package let nodes: Nodes
    /// The first entry at or past each 4 GB of the file, from the second on.
    package let highStarts: [UInt32]

    fileprivate init(bytes: Data, nodes: Nodes, highStarts: [UInt32]) {
        self.bytes = bytes
        self.nodes = nodes
        self.highStarts = highStarts
    }

    package var root: Int { 0 }

    // MARK: Reading

    /// Where an entry starts in the file.
    @inline(__always) package func offset(of node: Int) -> Int {
        var high = 0
        while high < highStarts.count, Int(highStarts[high]) <= node { high += 1 }
        return high << 32 | Int(nodes[node].start)
    }

    @inline(__always) package func byte(at offset: Int) -> UInt8 {
        bytes.withUnsafeBytes { raw in raw[offset] }
    }

    /// Reads the file's bytes without copying them.
    @inline(__always) package func withBytes<R>(_ body: (UnsafePointer<UInt8>, Int) -> R) -> R {
        bytes.withUnsafeBytes { raw in body(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count) }
    }

    package func kind(_ node: Int) -> Kind {
        switch byte(at: offset(of: node)) {
        case 0x7B: .object
        case 0x5B: .array
        case 0x22: .string
        case 0x74: .true
        case 0x66: .false
        case 0x6E: .null
        case 0x7D, 0x5D: .end
        default: .number
        }
    }

    package func isContainer(_ node: Int) -> Bool {
        let kind = kind(node)
        return kind == .object || kind == .array
    }

    /// An object or array with indexed children (neither empty nor packed).
    @inline(__always) package func hasChildren(_ node: Int) -> Bool { Int(nodes[node].next) > node + 1 }

    /// A small array of numbers and literals stored inline in its opening entry,
    /// told apart from an empty array by its first non-space byte after `[`.
    package func isPacked(_ node: Int) -> Bool {
        guard !hasChildren(node) else { return false }
        let start = offset(of: node)
        return withBytes { p, count in
            guard p[start] == 0x5B else { return false }
            var i = start + 1
            while i < count {
                let c = p[i]
                if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 {
                    i += 1
                } else {
                    return c != 0x5D
                }
            }
            return false
        }
    }

    /// The closing bracket of a non-empty object or array: the entry just
    /// before its `next`.
    @inline(__always) package func isClosing(_ node: Int) -> Bool {
        let parent = nodes[node].parent
        return parent != Self.none && Int(nodes[Int(parent)].next) == node + 1
    }

    /// How many children an object or array has.
    package func count(_ node: Int) -> Int {
        if hasChildren(node), !isClosing(node) {
            return Int(nodes[Int(nodes[node].next) - 1].key)
        }
        let start = offset(of: node)
        return withBytes { p, count in
            guard p[start] == 0x5B else { return 0 }
            var i = start + 1
            while i < count {
                let c = p[i]
                if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { i += 1 } else { break }
            }
            guard i < count, p[i] != 0x5D else { return 0 }
            // Packed arrays hold only numbers and literals, so commas are unambiguous.
            var items = 1
            while i < count, p[i] != 0x5D {
                if p[i] == 0x2C { items += 1 }
                i += 1
            }
            return items
        }
    }

    package func parent(_ node: Int) -> Int? {
        let parent = nodes[node].parent
        return parent == Self.none ? nil : Int(parent)
    }

    /// The indexed children of an object or array, in order (empty for empty
    /// or packed arrays).
    package func children(of node: Int) -> [Int] {
        guard hasChildren(node) else { return [] }
        var result: [Int] = []
        let close = Int(nodes[node].next) - 1
        var child = node + 1
        while child < close {
            result.append(child)
            child = Int(nodes[child].next)
        }
        return result
    }

    /// The item texts of a packed array as sent, for display. Returns `[]`
    /// when `node` isn't a packed array.
    package func packedItems(_ node: Int) -> [String] {
        guard !hasChildren(node) else { return [] }
        let start = offset(of: node)
        return withBytes { p, count in
            guard p[start] == 0x5B else { return [] }
            var i = start + 1
            while i < count {
                let c = p[i]
                if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { i += 1 } else { break }
            }
            guard i < count, p[i] != 0x5D else { return [] }
            var items: [String] = []
            while i < count {
                let itemStart = i
                while i < count {
                    let c = p[i]
                    if c == 0x2C || c == 0x5D || c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { break }
                    i += 1
                }
                items.append(String(decoding: UnsafeBufferPointer(start: p + itemStart, count: i - itemStart), as: UTF8.self))
                while i < count {
                    let c = p[i]
                    if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { i += 1 } else { break }
                }
                guard i < count, p[i] == 0x2C else { break }
                i += 1
                while i < count {
                    let c = p[i]
                    if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { i += 1 } else { break }
                }
            }
            return items
        }
    }

    /// The last child of what holds it (or the root, or a closing bracket):
    /// no comma after it.
    package func isLast(_ node: Int) -> Bool {
        guard let parent = parent(node) else { return true }
        return Int(nodes[node].next) + 1 >= Int(nodes[parent].next)
    }

    /// The item's index, when its parent is an array.
    package func index(_ node: Int) -> Int? {
        guard let parent = parent(node), !isClosing(node), kind(parent) == .array else { return nil }
        return Int(nodes[node].key)
    }

    /// Where a member's key starts (its opening quote), when its parent is an object.
    package func keyOffset(_ node: Int) -> Int? {
        guard let parent = parent(node), !isClosing(node), kind(parent) == .object else { return nil }
        return offset(of: node) - Int(nodes[node].key)
    }

    /// The member's key, decoded, when its parent is an object.
    package func key(_ node: Int) -> String? {
        guard let open = keyOffset(node) else { return nil }
        return withBytes { p, count in
            Self.decodeString(p, from: open + 1, to: Self.endOfString(p, from: open + 1, count: count) - 1)
        }
    }

    /// The key as written, quotes and escapes and all, up to `limit` bytes.
    package func rawKey(_ node: Int, limit: Int = 1024) -> String? {
        guard let open = keyOffset(node) else { return nil }
        return withBytes { p, count in
            let close = min(Self.endOfString(p, from: open + 1, count: count), open + limit)
            return String(decoding: UnsafeBufferPointer(start: p + open, count: close - open), as: UTF8.self)
        }
    }

    /// Just past the end of a value's text (for a closing bracket, of the
    /// bracket).
    package func end(of node: Int) -> Int {
        let start = offset(of: node)
        if hasChildren(node), !isClosing(node) { return offset(of: Int(nodes[node].next) - 1) + 1 }
        return withBytes { p, count in
            switch p[start] {
            case 0x22: return Self.endOfString(p, from: start + 1, count: count)
            case 0x7B, 0x5B:
                // Empty or packed: up to its closing bracket.
                var i = start + 1
                while i < count, p[i] != 0x7D, p[i] != 0x5D { i += 1 }
                return min(i + 1, count)
            case 0x74, 0x6E: return start + 4
            case 0x66: return start + 5
            case 0x7D, 0x5D: return start + 1
            default:
                var i = start + 1
                while i < count {
                    let c = p[i]
                    guard (c >= 0x30 && c <= 0x39) || c == 0x2E || c == 0x2B || c == 0x2D || c | 0x20 == 0x65 else { break }
                    i += 1
                }
                return i
            }
        }
    }

    /// The length of the value's text as it arrived, in bytes.
    package func rawLength(_ node: Int) -> Int { end(of: node) - offset(of: node) }

    /// The value's text exactly as it arrived: a number as sent, a string
    /// with its quotes and escapes, an object or array with its spacing.
    package func raw(_ node: Int) -> String {
        let start = offset(of: node), end = end(of: node)
        return withBytes { p, _ in String(decoding: UnsafeBufferPointer(start: p + start, count: end - start), as: UTF8.self) }
    }

    /// The first `limit` bytes of a value's text, for a row that can only
    /// show the start of a long one.
    package func rawPrefix(_ node: Int, limit: Int) -> (text: String, cut: Bool) {
        let start = offset(of: node)
        return withBytes { p, count in
            // Only as far as the limit: a 2 GB string isn't scanned to show a row.
            let stop = min(count, start + limit)
            var end = stop, cut = true
            if p[start] == 0x22 {
                var i = start + 1
                while i < stop, p[i] != 0x22 { i += p[i] == 0x5C ? 2 : 1 }
                if i < stop { end = i + 1; cut = false }
            } else if !hasChildren(node) {
                let whole = self.end(of: node)
                end = min(whole, stop)
                cut = whole > stop
            }
            // Not in the middle of a character.
            while end > start, end < count, p[end] & 0xC0 == 0x80 { end -= 1 }
            return (String(decoding: UnsafeBufferPointer(start: p + start, count: end - start), as: UTF8.self), cut)
        }
    }

    /// A string's text, decoded.
    package func string(_ node: Int) -> String {
        let start = offset(of: node), end = end(of: node)
        return withBytes { p, _ in Self.decodeString(p, from: start + 1, to: end - 1) }
    }

    /// A string with backslashes in it, which has to be decoded to show.
    package func isEscaped(_ node: Int) -> Bool {
        let start = offset(of: node), end = end(of: node)
        return withBytes { p, _ in memchr(p + start, 0x5C, end - start) != nil }
    }

    /// The line and column (both from 1) of a byte offset.
    package func lineAndColumn(of offset: Int) -> (line: Int, column: Int) {
        Self.lineAndColumn(in: bytes, of: offset)
    }

    package static func lineAndColumn(in bytes: Data, of offset: Int) -> (line: Int, column: Int) {
        bytes.withUnsafeBytes { raw in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return (1, 1) }
            let end = min(offset, raw.count)
            var line = 1, lineStart = 0
            var at = p
            while let found = memchr(at, 0x0A, end - (at - p)) {
                line += 1
                at = UnsafePointer(found.assumingMemoryBound(to: UInt8.self)) + 1
                lineStart = at - p
            }
            // Columns in characters, not bytes.
            var column = 1
            for i in lineStart..<end where p[i] & 0xC0 != 0x80 { column += 1 }
            return (line, column)
        }
    }

    // MARK: Strings

    /// Just past the closing quote of the string whose contents start at `i`.
    /// Only for strings the parser has already accepted.
    package static func endOfString(_ p: UnsafePointer<UInt8>, from start: Int, count: Int) -> Int {
        var i = start
        while i < count {
            let c = p[i]
            if c == 0x22 { return i + 1 }
            i += c == 0x5C ? 2 : 1
        }
        return count
    }

    /// Decodes a string's contents (between its quotes), escapes and all.
    /// A lone surrogate becomes U+FFFD, as in JavaScript's TextDecoder.
    package static func decodeString(_ p: UnsafePointer<UInt8>, from: Int, to: Int) -> String {
        guard to > from else { return "" }
        if memchr(p + from, 0x5C, to - from) == nil {
            return String(decoding: UnsafeBufferPointer(start: p + from, count: to - from), as: UTF8.self)
        }
        var out: [UInt8] = []
        out.reserveCapacity(to - from)
        var i = from
        func hex4(_ at: Int) -> UInt32? {
            guard at + 4 <= to else { return nil }
            var v: UInt32 = 0
            for k in 0..<4 {
                let c = p[at + k]
                let d: UInt32
                switch c {
                case 0x30...0x39: d = UInt32(c - 0x30)
                case 0x41...0x46: d = UInt32(c - 0x41 + 10)
                case 0x61...0x66: d = UInt32(c - 0x61 + 10)
                default: return nil
                }
                v = v << 4 | d
            }
            return v
        }
        func append(_ scalar: UInt32) {
            let s = Unicode.Scalar(scalar) ?? "\u{FFFD}"
            out.append(contentsOf: Array(String(s).utf8))
        }
        while i < to {
            let c = p[i]
            guard c == 0x5C, i + 1 < to else {
                out.append(c)
                i += 1
                continue
            }
            let e = p[i + 1]
            i += 2
            switch e {
            case 0x22: out.append(0x22)
            case 0x5C: out.append(0x5C)
            case 0x2F: out.append(0x2F)
            case 0x62: out.append(0x08)
            case 0x66: out.append(0x0C)
            case 0x6E: out.append(0x0A)
            case 0x72: out.append(0x0D)
            case 0x74: out.append(0x09)
            case 0x75:
                guard let unit = hex4(i) else { append(0xFFFD); continue }
                i += 4
                if (0xD800...0xDBFF).contains(unit), i + 6 <= to, p[i] == 0x5C, p[i + 1] == 0x75,
                   let low = hex4(i + 2), (0xDC00...0xDFFF).contains(low) {
                    i += 6
                    append(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))
                } else {
                    append(unit)
                }
            default:
                out.append(e)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}

/// The index's table: address space for as many entries as the file could
/// hold, of which only what's written takes memory, so it never copies as
/// it grows. What's left over is given back when parsing ends.
package nonisolated final class Nodes: RandomAccessCollection, @unchecked Sendable {
    package typealias Node = JSONDocument.Node
    private let base: UnsafeMutablePointer<Node>
    private var mapped: Int
    package let capacity: Int
    package private(set) var count = 0

    package var startIndex: Int { 0 }
    package var endIndex: Int { count }

    package init?(capacity: Int) {
        let pageSize = Int(getpagesize())
        let bytes = (Swift.max(capacity, 1) * MemoryLayout<Node>.stride + pageSize - 1) / pageSize * pageSize
        let memory = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        guard let memory, memory != MAP_FAILED else { return nil }
        base = memory.bindMemory(to: Node.self, capacity: bytes / MemoryLayout<Node>.stride)
        mapped = bytes
        self.capacity = bytes / MemoryLayout<Node>.stride
    }

    deinit { munmap(base, mapped) }

    @inline(__always) package subscript(i: Int) -> Node {
        get { base[i] }
    }

    /// For the parser, which writes straight into the table.
    package var pointer: UnsafeMutablePointer<Node> { base }

    /// How many entries the parser wrote, and the rest given back.
    package func finish(count: Int) {
        self.count = count
        let pageSize = Int(getpagesize())
        let used = (Swift.max(count, 1) * MemoryLayout<Node>.stride + pageSize - 1) / pageSize * pageSize
        if used < mapped {
            munmap(UnsafeMutableRawPointer(base) + used, mapped - used)
            mapped = used
        }
    }

    /// How much memory the table takes.
    package var bytes: Int { count * MemoryLayout<Node>.stride }
}

/// Why a file isn't JSON, and where.
package nonisolated struct JSONSyntaxError: Error, Equatable, Sendable {
    package var message: String
    /// The byte the parser stopped at.
    package var offset: Int
}

// MARK: - Parsing

extension JSONDocument {
    /// Minimum input size (in bytes) before `parse` splits work across cores.
    /// Small files stay on the sequential fast path to avoid thread overhead.
    package static let parallelThreshold = 8 << 20
    /// Default nominal chunk size for parallel parsing (in bytes).
    /// 512 KB keeps each worker's temporary node buffer small enough to stay
    /// hot in L2/SLC cache while keeping total extra memory under ~50 MB even
    /// on multi-GB files.
    package static let defaultParallelChunkSize = 512 << 10

    /// Indexes a JSON file, or says where it stops being JSON. Strict
    /// (RFC 8259): no comments, no trailing commas, no single quotes. A UTF-8
    /// byte-order mark is skipped, and so is `)]}'` before the JSON (which
    /// some sites send so the file can't be run as a script).
    ///
    /// `progress` hears how far through the file it is, now and then, and
    /// stops it by answering false.
    package static func parse(_ bytes: Data, progress: ((Double) -> Bool)? = nil) -> Result<JSONDocument, JSONSyntaxError> {
        parse(bytes, parallelChunkSize: nil, progress: progress)
    }

    /// Indexes a JSON file, using multiple cores for inputs at or above
    /// `parallelThreshold` (or whenever `parallelChunkSize` is given, for tests).
    package static func parse(
        _ bytes: Data,
        parallelChunkSize: Int?,
        progressCadence: Int = 64 << 20,
        progress: ((Double) -> Bool)? = nil
    ) -> Result<JSONDocument, JSONSyntaxError> {
        let cadence = max(progressCadence, 1)
        let useParallel: Bool
        let chunkSize: Int
        if let override = parallelChunkSize {
            chunkSize = max(override, 1)
            useParallel = bytes.count > chunkSize && bytes.count > 1
        } else {
            chunkSize = defaultParallelChunkSize
            useParallel = bytes.count >= parallelThreshold && ProcessInfo.processInfo.activeProcessorCount > 1
        }
        if useParallel {
            if let parallel = parseParallel(bytes, chunkSize: chunkSize, progressCadence: cadence, progress: progress) {
                return parallel
            }
        }
        return parseSequential(bytes, progressCadence: cadence, progress: progress)
    }

    /// Single-threaded parser. Used directly for small files and as the exact
    /// fallback whenever the parallel parser hits a syntax error or limit.
    package static func parseSequential(
        _ bytes: Data,
        progressCadence: Int = 64 << 20,
        progress: ((Double) -> Bool)? = nil
    ) -> Result<JSONDocument, JSONSyntaxError> {
        // Each entry has a byte of its own (a value's first, a bracket), so a
        // file can't hold more entries than bytes.
        guard let nodes = Nodes(capacity: min(bytes.count + 1, Int(UInt32.max))) else {
            return .failure(JSONSyntaxError(message: "Not enough memory to show this file", offset: 0))
        }
        let cadence = max(progressCadence, 1)
        let result: Result<(Int, [UInt32]), JSONSyntaxError> = bytes.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else {
                return .failure(JSONSyntaxError(message: "Empty file", offset: 0))
            }
            var parser = Parser(
                p: base,
                count: raw.count,
                out: nodes.pointer,
                capacity: nodes.capacity,
                progressCadence: cadence,
                progress: progress
            )
            return parser.run()
        }
        switch result {
        case .success(let (count, highStarts)):
            nodes.finish(count: count)
            return .success(JSONDocument(bytes: bytes, nodes: nodes, highStarts: highStarts))
        case .failure(let error):
            return .failure(error)
        }
    }

    /// One pass over the bytes, without recursion, so no depth of nesting
    /// can run it out of stack.
    fileprivate struct Parser {
        let p: UnsafePointer<UInt8>
        let count: Int
        let out: UnsafeMutablePointer<Node>
        let capacity: Int
        let progressCadence: Int
        let progress: ((Double) -> Bool)?
        var i = 0
        var n = 0
        /// Open objects and arrays, innermost last, and how many children
        /// each has so far.
        var open: [UInt32] = []
        var counts: [UInt32] = []
        var objects: [Bool] = []
        var highStarts: [UInt32] = []
        var nextHigh = 1 << 32
        var nextReport: Int

        init(
            p: UnsafePointer<UInt8>,
            count: Int,
            out: UnsafeMutablePointer<Node>,
            capacity: Int,
            progressCadence: Int = 64 << 20,
            progress: ((Double) -> Bool)?
        ) {
            self.p = p
            self.count = count
            self.out = out
            self.capacity = capacity
            self.progressCadence = max(progressCadence, 1)
            self.nextReport = self.progressCadence
            self.progress = progress
        }

        func fail(_ message: String, at offset: Int? = nil) -> Result<(Int, [UInt32]), JSONSyntaxError> {
            .failure(JSONSyntaxError(message: message, offset: offset ?? i))
        }

        func describe(_ at: Int) -> String { Self.describe(p, count: count, at: at) }

        @inline(never) static func describe(_ p: UnsafePointer<UInt8>, count: Int, at: Int) -> String {
            guard at < count else { return "the end of the file" }
            let c = p[at]
            if c >= 0x21, c < 0x7F { return "“\(Character(Unicode.Scalar(c)))”" }
            switch c {
            case 0x0A: return "a line break"
            case 0x20, 0x09, 0x0D: return "a space"
            default: return "an unexpected character"
            }
        }

        @inline(never) static func syntaxError(_ message: String, at offset: Int) -> JSONSyntaxError {
            JSONSyntaxError(message: message, offset: offset)
        }

        @inline(never) static func syntaxError(_ prefix: String, p: UnsafePointer<UInt8>, count: Int, at offset: Int) -> JSONSyntaxError {
            JSONSyntaxError(message: prefix + describe(p, count: count, at: offset), offset: offset)
        }

        /// Skips a run of whitespace starting at `at` (where `p[at] <= 0x20`).
        /// Out of line so `skipSpace` stays a few instructions at every call
        /// site in `run()`. Uses an 8-byte XOR against `0x2020_2020_2020_2020`
        /// (a single ARM64 logical immediate) to skip indentation runs without
        /// mispredicting on varying indent depths.
        @inline(never) static func skipSpaceSlow(_ p: UnsafePointer<UInt8>, count: Int, from at: Int) -> Int {
            var i = at
            let c0 = p[i]
            guard c0 == 0x20 || c0 == 0x0A || c0 == 0x0D || c0 == 0x09 else { return i }
            i &+= 1
            while i < count {
                while i &+ 8 <= count {
                    let diff = UnsafeRawPointer(p + i).loadUnaligned(as: UInt64.self) ^ 0x2020_2020_2020_2020
                    if diff != 0 {
                        i &+= diff.trailingZeroBitCount >> 3
                        if p[i] > 0x20 { return i }
                        break
                    }
                    i &+= 8
                }
                guard i < count else { return i }
                let c = p[i]
                guard c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 else { return i }
                i &+= 1
            }
            return i
        }

        @inline(__always) mutating func skipSpace() {
            let i = self.i
            let count = self.count
            guard i < count else { return }
            let p = self.p
            let c = p[i]
            // Every valid JSON token starts with a byte > 0x20, so minified
            // JSON exits in a single comparison.
            if c > 0x20 { return }
            // Pretty-printed JSON often has a single space (e.g. after ":").
            if c == 0x20, i &+ 1 < count, p[i &+ 1] > 0x20 {
                self.i = i &+ 1
                return
            }
            self.i = Self.skipSpaceSlow(p, count: count, from: i)
        }


        /// Adds an entry starting at `start`; its number.
        @inline(__always) mutating func add(start: Int, key: UInt32, parent: UInt32) -> Int {
            if start >= nextHigh {
                // Past another 4 GB: entries from here on are that much further.
                while start >= nextHigh {
                    highStarts.append(UInt32(n))
                    nextHigh += 1 << 32
                }
            }
            out[n] = Node(start: UInt32(truncatingIfNeeded: start), next: UInt32(truncatingIfNeeded: n + 1), parent: parent, key: key)
            n += 1
            return n - 1
        }

        /// Rewinds the write position to keep only the opening entry of a
        /// packed array, undoing any 4 GB boundary markers added for its
        /// dropped children.
        @inline(__always) mutating func packArray(at top: UInt32) {
            n = Int(top) + 1
            if !highStarts.isEmpty { rewindHighStarts() }
        }

        @inline(never) private mutating func rewindHighStarts() {
            while let last = highStarts.last, Int(last) >= n {
                highStarts.removeLast()
                nextHigh -= 1 << 32
            }
        }

        mutating func run() -> Result<(Int, [UInt32]), JSONSyntaxError> {
            if count >= 3, p[0] == 0xEF, p[1] == 0xBB, p[2] == 0xBF { i = 3 }
            skipSpace()
            // )]}' and a line break: a guard some sites put before JSON.
            if i + 4 <= count, p[i] == 0x29, p[i + 1] == 0x5D, p[i + 2] == 0x7D, p[i + 3] == 0x27 {
                i += 4
                if i < count, p[i] == 0x2C { i += 1 }
                skipSpace()
            }
            guard i < count else { return fail("Empty file") }
            var key = JSONDocument.none
            // Exclusive byte bound (`openOffset + packedArrayMaxBytes`) for
            // packing the innermost open array, or 0 when it isn't packable.
            // Any outer container holds a container child and is never
            // packable, so one scalar tracks the whole stack.
            var packLimit = 0

            value: while true {
                guard i < count else { return fail("Expected a value, found the end of the file") }
                guard n + 2 < capacity else { return fail("Too many values to show") }
                if i >= nextReport, let progress {
                    nextReport = i + progressCadence
                    if !progress(Double(i) / Double(count)) { return fail("Stopped") }
                }
                let parent = open.last ?? JSONDocument.none
                if !counts.isEmpty { counts[counts.count - 1] += 1 }
                let start = i
                let c = p[i]
                switch c {
                case 0x7B, 0x5B: // { [
                    let index = add(start: start, key: key, parent: parent)
                    i += 1
                    skipSpace()
                    if i < count, p[i] == (c == 0x7B ? 0x7D : 0x5D) {
                        // Empty: one entry, no closing one. Its parent now
                        // holds a container, so it can't be packed.
                        packLimit = 0
                        i += 1
                    } else {
                        open.append(UInt32(index))
                        counts.append(0)
                        objects.append(c == 0x7B)
                        packLimit = c == 0x5B ? start + JSONDocument.packedArrayMaxBytes : 0
                        if c == 0x7B {
                            switch readKey() {
                            case .success(let distance): key = distance
                            case .failure(let error): return .failure(error)
                            }
                        } else {
                            key = 0
                        }
                        continue value
                    }
                case 0x22: // "
                    packLimit = 0
                    if let error = scanString() { return .failure(error) }
                    _ = add(start: start, key: key, parent: parent)
                case 0x2D, 0x30...0x39: // - 0-9
                    if let error = scanNumber() { return .failure(error) }
                    _ = add(start: start, key: key, parent: parent)
                case 0x74, 0x66, 0x6E: // t f n
                    guard let length = Self.literalLength(p, count: count, at: i) else {
                        return fail("Expected a value, found \(describe(i))")
                    }
                    i += length
                    _ = add(start: start, key: key, parent: parent)
                default:
                    // Arrays only reach here after a comma: an empty one closed above.
                    if c == 0x5D, objects.last == false {
                        return fail("Expected a value after the comma, found “]”")
                    }
                    return fail("Expected a value, found \(describe(i))")
                }

                // After a value: a comma, the end of what holds it, or the end of the file.
                while true {
                    skipSpace()
                    guard let top = open.last else {
                        guard i == count else { return fail("Expected the end of the file, found \(describe(i))") }
                        return .success((n, highStarts))
                    }
                    let isObject = objects[objects.count - 1]
                    guard i < count else {
                        return fail("Expected “,” or “\(isObject ? "}" : "]")”, found the end of the file")
                    }
                    let c = p[i]
                    if c == 0x2C { // ,
                        i += 1
                        skipSpace()
                        if isObject {
                            switch readKey() {
                            case .success(let distance): key = distance
                            case .failure(let error): return .failure(error)
                            }
                        } else {
                            key = counts[counts.count - 1]
                        }
                        continue value
                    }
                    guard c == (isObject ? 0x7D : 0x5D) else {
                        return fail("Expected “,” or “\(isObject ? "}" : "]")”, found \(describe(i))")
                    }
                    let children = counts.removeLast()
                    open.removeLast()
                    objects.removeLast()
                    if i < packLimit && children <= JSONDocument.packedArrayMaxItems {
                        packArray(at: top)
                    } else {
                        // The closing bracket's entry holds the count; the
                        // object or array's `next` is one past it.
                        let closing = add(start: i, key: children, parent: top)
                        out[Int(top)].next = UInt32(truncatingIfNeeded: closing + 1)
                    }
                    packLimit = 0
                    i += 1
                }
            }
        }

        /// An object's next key and the colon after it; leaves `i` on the
        /// value, and gives how far before it the key started.
        mutating func readKey() -> Result<UInt32, JSONSyntaxError> {
            guard i < count, p[i] == 0x22 else {
                // An empty object closed before this, so “}” here follows a comma.
                if i < count, p[i] == 0x7D {
                    return .failure(JSONSyntaxError(message: "Expected a key after the comma, found “}”", offset: i))
                }
                return .failure(JSONSyntaxError(message: "Expected a key in quotes, found \(describe(i))", offset: i))
            }
            let start = i
            if let error = scanString() { return .failure(error) }
            skipSpace()
            guard i < count, p[i] == 0x3A else {
                return .failure(JSONSyntaxError(message: "Expected “:” after the key, found \(describe(i))", offset: i))
            }
            i += 1
            skipSpace()
            guard i - start < Int(UInt32.max) else {
                return .failure(JSONSyntaxError(message: "A key too long to show", offset: start))
            }
            return .success(UInt32(i - start))
        }

        /// Continues scanning a string after the inline 8-byte fast path didn't
        /// hit a closing quote (long strings, escapes, or buffer tail).
        /// Returns the byte offset just past the closing quote, or `-1` on
        /// error (re-diagnosed by `diagnoseStringError`). Stays in pure GPR
        /// 8-byte SWAR (zero NEON-to-GPR transfer latency, zero stack frame).
        @inline(never) static func scanStringRest(_ p: UnsafePointer<UInt8>, count: Int, from at: Int) -> Int {
            var i = at
            while true {
                while i &+ 8 <= count {
                    let s8 = specialBytes(UnsafeRawPointer(p + i).loadUnaligned(as: UInt64.self))
                    if s8 != 0 {
                        i &+= s8.trailingZeroBitCount >> 3
                        if p[i] == 0x22 { return i &+ 1 }
                        break
                    }
                    i &+= 8
                }
                guard i < count else { return -1 }
                let c = p[i]
                if c == 0x22 { return i &+ 1 }
                if c == 0x5C {
                    guard i &+ 1 < count else { return -1 }
                    switch p[i &+ 1] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        i &+= 2
                    case 0x75:
                        guard i &+ 6 <= count,
                              hexDigit(p[i &+ 2]), hexDigit(p[i &+ 3]), hexDigit(p[i &+ 4]), hexDigit(p[i &+ 5]) else {
                            return -1
                        }
                        i &+= 6
                    default:
                        return -1
                    }
                    continue
                }
                if c < 0x20 { return -1 }
                i &+= 1
            }
        }

        /// Re-scans a malformed string from its opening quote to produce the
        /// exact `JSONSyntaxError` message and offset. Only ever called on an
        /// invalid file.
        @inline(never) static func diagnoseStringError(_ p: UnsafePointer<UInt8>, count: Int, start: Int) -> JSONSyntaxError {
            var i = start &+ 1
            while i < count {
                let c = p[i]
                if c == 0x22 { return syntaxError("This string never ends", at: start) }
                if c == 0x5C {
                    guard i &+ 1 < count else { return syntaxError("This string never ends", at: start) }
                    switch p[i &+ 1] {
                    case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                        i &+= 2
                    case 0x75:
                        guard i &+ 6 <= count,
                              hexDigit(p[i &+ 2]), hexDigit(p[i &+ 3]), hexDigit(p[i &+ 4]), hexDigit(p[i &+ 5]) else {
                            return syntaxError("“\\u” needs four hex digits", at: i)
                        }
                        i &+= 6
                    default:
                        return syntaxError("A backslash must be followed by one of \\\" \\\\ / b f n r t u", at: i)
                    }
                    continue
                }
                if c < 0x20 {
                    return syntaxError(c == 0x0A ? "This string never ends on its line" : "A control character in a string must be escaped", at: i)
                }
                i &+= 1
            }
            return syntaxError("This string never ends", at: start)
        }

        /// A string, from its opening quote to just past its closing one.
        @inline(__always) mutating func scanString() -> JSONSyntaxError? {
            let p = self.p
            let count = self.count
            let start = self.i
            let first = start &+ 1
            // Fast 8-byte GPR check: keys and short strings (<= 7 bytes without
            // escapes) finish inline without NEON latency or a call.
            var next = first
            if first &+ 8 <= count {
                let s8 = Self.specialBytes(UnsafeRawPointer(p + first).loadUnaligned(as: UInt64.self))
                if s8 != 0 {
                    next = first &+ (s8.trailingZeroBitCount >> 3)
                    if p[next] == 0x22 {
                        self.i = next &+ 1
                        return nil
                    }
                } else {
                    next = first &+ 8
                }
            }
            let end = Self.scanStringRest(p, count: count, from: next)
            if end >= 0 {
                self.i = end
                return nil
            }
            let error = Self.diagnoseStringError(p, count: count, start: start)
            self.i = error.offset
            return error
        }

        /// The top bit of each byte of `x` (little-endian) that is a quote, a
        /// backslash or below 0x20, with the lowest such byte always right.
        @inline(__always) static func specialBytes(_ x: UInt64) -> UInt64 {
            let ones: UInt64 = 0x0101_0101_0101_0101, highs: UInt64 = 0x8080_8080_8080_8080
            let quote = x ^ (ones &* 0x22), slash = x ^ (ones &* 0x5C)
            let zeroQuote = (quote &- ones) & ~quote
            let zeroSlash = (slash &- ones) & ~slash
            let control = (x &- ones &* 0x20) & ~x
            return (zeroQuote | zeroSlash | control) & highs
        }

        /// The length of `true`, `false` or `null` at `i`, if one is there:
        /// four bytes compared at once (for `false`, the four after its `f`).
        @inline(__always) static func literalLength(_ p: UnsafePointer<UInt8>, count: Int, at i: Int) -> Int? {
            let first = p[i]
            let length = first == 0x66 ? 5 : 4
            guard i &+ length <= count else { return nil }
            let rest: UInt32 = UnsafeRawPointer(p + (i &+ length &- 4)).loadUnaligned(as: UInt32.self)
            let expected: UInt32
            switch first {
            case 0x74: expected = 0x6575_7274 // "true"
            case 0x6E: expected = 0x6C6C_756E // "null"
            case 0x66: expected = 0x6573_6C61 // "alse"
            default: return nil
            }
            return rest == UInt32(littleEndian: expected) ? length : nil
        }

        @inline(__always) static func hexDigit(_ c: UInt8) -> Bool {
            (c >= 0x30 && c <= 0x39) || (c | 0x20 >= 0x61 && c | 0x20 <= 0x66)
        }

        @inline(__always) func isHex(_ c: UInt8) -> Bool {
            (c >= 0x30 && c <= 0x39) || (c | 0x20 >= 0x61 && c | 0x20 <= 0x66)
        }

        @inline(__always) func isDigit(_ at: Int) -> Bool {
            at < count && p[at] >= 0x30 && p[at] <= 0x39
        }

        /// Borrow-free SWAR: bit 7 of every byte in `x` (little-endian) is 1
        /// iff that byte is not an ASCII digit (`0`..`9`). Because carries
        /// never cross lanes, every byte's flag is exact — letting `scanNumber`
        /// find both the decimal point and the end of the fraction in parallel
        /// from two 64-bit loads.
        @inline(__always) static func nonDigitBytes(_ x: UInt64) -> UInt64 {
            let m = x & 0x7F7F_7F7F_7F7F_7F7F
            let above9 = m &+ 0x4646_4646_4646_4646
            let atLeast0 = m &+ 0x5050_5050_5050_5050
            return (x | above9 | ~atLeast0) & 0x8080_8080_8080_8080
        }

        /// Scans the exponent (`[eE][+-]?[0-9]+`) starting at `at`, returning
        /// the new offset or `-1` on error. Out of line and returning plain
        /// `Int` so it stays a leaf function with no `Result` ABI overhead.
        @inline(never) static func scanExponent(_ p: UnsafePointer<UInt8>, count: Int, from at: Int) -> Int {
            var i = at &+ 1
            if i < count, p[i] == 0x2B || p[i] == 0x2D { i &+= 1 }
            guard i < count, (p[i] &- 0x30) < 10 else { return -1 }
            i &+= 1
            while i < count, (p[i] &- 0x30) < 10 { i &+= 1 }
            return i
        }

        /// Finishes scanning a long number (> 15 bytes, e.g. 19-digit IDs or
        /// 16-digit coordinates) or a `0.xxx` / `0eX` number. Returns the new
        /// offset or `-1` on error (re-diagnosed by `diagnoseNumberError`).
        @inline(never) static func scanNumberRest(_ p: UnsafePointer<UInt8>, count: Int, from at: Int, inFraction: Bool) -> Int {
            var i = at
            if !inFraction {
                while i &+ 8 <= count {
                    let nd = nonDigitBytes(UnsafeRawPointer(p + i).loadUnaligned(as: UInt64.self))
                    if nd != 0 {
                        i &+= nd.trailingZeroBitCount >> 3
                        break
                    }
                    i &+= 8
                }
                while i < count, (p[i] &- 0x30) < 10 { i &+= 1 }
                if i < count, p[i] == 0x2E {
                    i &+= 1
                    let fracStart = i
                    while i &+ 8 <= count {
                        let nd = nonDigitBytes(UnsafeRawPointer(p + i).loadUnaligned(as: UInt64.self))
                        if nd != 0 {
                            i &+= nd.trailingZeroBitCount >> 3
                            break
                        }
                        i &+= 8
                    }
                    while i < count, (p[i] &- 0x30) < 10 { i &+= 1 }
                    guard i > fracStart else { return -1 }
                }
            } else {
                while i &+ 8 <= count {
                    let nd = nonDigitBytes(UnsafeRawPointer(p + i).loadUnaligned(as: UInt64.self))
                    if nd != 0 {
                        i &+= nd.trailingZeroBitCount >> 3
                        break
                    }
                    i &+= 8
                }
                while i < count, (p[i] &- 0x30) < 10 { i &+= 1 }
            }
            if i < count, p[i] | 0x20 == 0x65 {
                i &+= 1
                if i < count, p[i] == 0x2B || p[i] == 0x2D { i &+= 1 }
                guard i < count, (p[i] &- 0x30) < 10 else { return -1 }
                i &+= 1
                while i < count, (p[i] &- 0x30) < 10 { i &+= 1 }
            }
            return i
        }

        /// Scalar fallback for numbers within the last 15 bytes of the input,
        /// and exact error diagnosis for any malformed number.
        @inline(never) static func scanNumberScalar(_ p: UnsafePointer<UInt8>, count: Int, from start: Int) -> Result<Int, JSONSyntaxError> {
            var i = start
            if i < count, p[i] == 0x2D { i &+= 1 }
            guard i < count, (p[i] &- 0x30) < 10 else {
                return .failure(syntaxError("Expected a digit, found ", p: p, count: count, at: i))
            }
            if p[i] == 0x30 {
                i &+= 1
                if i < count, (p[i] &- 0x30) < 10 {
                    return .failure(syntaxError("A number can't start with 0", at: i &- 1))
                }
            } else {
                i &+= 1
                while i < count, (p[i] &- 0x30) < 10 { i &+= 1 }
            }
            if i < count, p[i] == 0x2E {
                i &+= 1
                guard i < count, (p[i] &- 0x30) < 10 else {
                    return .failure(syntaxError("Expected a digit after the point, found ", p: p, count: count, at: i))
                }
                i &+= 1
                while i < count, (p[i] &- 0x30) < 10 { i &+= 1 }
            }
            if i < count, p[i] | 0x20 == 0x65 {
                i &+= 1
                if i < count, p[i] == 0x2B || p[i] == 0x2D { i &+= 1 }
                guard i < count, (p[i] &- 0x30) < 10 else {
                    return .failure(syntaxError("Expected a digit in the exponent, found ", p: p, count: count, at: i))
                }
                i &+= 1
                while i < count, (p[i] &- 0x30) < 10 { i &+= 1 }
            }
            return .success(i)
        }

        /// -? (0 | [1-9][0-9]*) (.[0-9]+)? ([eE][+-]?[0-9]+)?
        @inline(__always) mutating func scanNumber() -> JSONSyntaxError? {
            let p = self.p
            let count = self.count
            let start = self.i
            var i = start
            if p[i] == 0x2D { i &+= 1 }
            fast: do {
                guard i < count else { break fast }
                if p[i] == 0x30 {
                    i &+= 1
                    if i < count {
                        let next = p[i]
                        if (next &- 0x30) < 10 { break fast }
                        if next == 0x2E || (next | 0x20) == 0x65 {
                            let end = Self.scanNumberRest(p, count: count, from: i, inFraction: false)
                            if end >= 0 { self.i = end; return nil }
                            break fast
                        }
                    }
                    self.i = i
                    return nil
                }
                // Load 16 bytes into two 64-bit GPRs and classify both halves in
                // parallel with borrow-free SWAR. That scans both integer and
                // fractional parts of typical decimals (e.g. GeoJSON coordinates)
                // in one parallel step without waiting for a second dependent load.
                if i &+ 16 <= count {
                    let w0 = UnsafeRawPointer(p + i).loadUnaligned(as: UInt64.self)
                    let w1 = UnsafeRawPointer(p + (i &+ 8)).loadUnaligned(as: UInt64.self)
                    let nd0 = Self.nonDigitBytes(w0)
                    let nd1 = Self.nonDigitBytes(w1)
                    if nd0 != 0 {
                        let k = nd0.trailingZeroBitCount >> 3
                        guard k > 0 else { break fast }
                        let c = UInt8(truncatingIfNeeded: w0 >> (k << 3))
                        if c == 0x2E {
                            let rest0 = nd0 & (nd0 &- 1)
                            if rest0 != 0 {
                                let end = rest0.trailingZeroBitCount >> 3
                                guard end > k &+ 1 else { break fast }
                                let term = UInt8(truncatingIfNeeded: w0 >> (end << 3))
                                if term | 0x20 != 0x65 {
                                    self.i = i &+ end
                                    return nil
                                }
                                let expEnd = Self.scanExponent(p, count: count, from: i &+ end)
                                if expEnd >= 0 { self.i = expEnd; return nil }
                                break fast
                            } else if nd1 != 0 {
                                let f = nd1.trailingZeroBitCount >> 3
                                let end = 8 &+ f
                                guard end > k &+ 1 else { break fast }
                                let term = UInt8(truncatingIfNeeded: w1 >> (f << 3))
                                if term | 0x20 != 0x65 {
                                    self.i = i &+ end
                                    return nil
                                }
                                let expEnd = Self.scanExponent(p, count: count, from: i &+ end)
                                if expEnd >= 0 { self.i = expEnd; return nil }
                                break fast
                            } else {
                                let end = Self.scanNumberRest(p, count: count, from: i &+ 16, inFraction: true)
                                if end >= 0 { self.i = end; return nil }
                                break fast
                            }
                        } else if c | 0x20 != 0x65 {
                            self.i = i &+ k
                            return nil
                        } else {
                            let expEnd = Self.scanExponent(p, count: count, from: i &+ k)
                            if expEnd >= 0 { self.i = expEnd; return nil }
                            break fast
                        }
                    } else if nd1 != 0 {
                        let f = nd1.trailingZeroBitCount >> 3
                        let c = UInt8(truncatingIfNeeded: w1 >> (f << 3))
                        if c != 0x2E, c | 0x20 != 0x65 {
                            self.i = i &+ 8 &+ f
                            return nil
                        }
                        let end = Self.scanNumberRest(p, count: count, from: i &+ 8 &+ f, inFraction: false)
                        if end >= 0 { self.i = end; return nil }
                        break fast
                    } else {
                        let end = Self.scanNumberRest(p, count: count, from: i &+ 16, inFraction: false)
                        if end >= 0 { self.i = end; return nil }
                        break fast
                    }
                }
            }
            switch Self.scanNumberScalar(p, count: count, from: start) {
            case .success(let end): self.i = end; return nil
            case .failure(let error): self.i = error.offset; return error
            }
        }

        // MARK: Parallel chunk parsing

        /// High bit set on `Node.parent` marks a container opened before this
        /// chunk; the low 31 bits index into the chunk's `external` list.
        static let externalParentBit: UInt32 = 0x8000_0000

        @inline(__always) static func externalParentTag(_ index: Int) -> UInt32 {
            externalParentBit | UInt32(truncatingIfNeeded: index)
        }

        /// A container opened in an earlier chunk that this chunk adds
        /// children to or closes.
        struct ExternalContainer {
            var isObject: Bool
            var extraChildren: UInt32
            /// Local node index of this container's closing bracket, or
            /// `JSONDocument.none` if it stays open past the end of the chunk.
            var closedAt: UInt32
        }

        struct ChunkResult {
            enum Status {
                case stopped
                case finished
                case failed
                case overflow
            }
            var status: Status
            var startOffset: Int
            var endOffset: Int
            var nodeCount: Int
            var firstNodeLowStart: UInt32
            var external: [ExternalContainer]
            var open: [UInt32]
            var counts: [UInt32]
            var objects: [Bool]
            var highStarts: [UInt32]
        }

        enum RepairOutcome {
            case stopped(endOffset: Int)
            case finished(endOffset: Int)
            case failed
            case overflow
        }

        /// Skips an optional UTF-8 BOM, whitespace, and `)]}'[,]` guard,
        /// returning the byte offset of the root value (or `count` if empty).
        static func findDocumentStart(p: UnsafePointer<UInt8>, count: Int) -> Int {
            var i = 0
            if count >= 3, p[0] == 0xEF, p[1] == 0xBB, p[2] == 0xBF { i = 3 }
            while i < count {
                let c = p[i]
                guard c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 else { break }
                i += 1
            }
            if i + 4 <= count, p[i] == 0x29, p[i + 1] == 0x5D, p[i + 2] == 0x7D, p[i + 3] == 0x27 {
                i += 4
                if i < count, p[i] == 0x2C { i += 1 }
                while i < count {
                    let c = p[i]
                    guard c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 else { break }
                    i += 1
                }
            }
            return i
        }

        /// Helper to build a `ChunkResult` without capturing `inout self` in a
        /// nested closure inside `runChunk`'s hot loop.
        private func makeChunkResult(
            status: ChunkResult.Status,
            startOffset: Int,
            external: [ExternalContainer]
        ) -> ChunkResult {
            var ext = external
            var localOpen = open
            var localCounts = counts
            var localObjects = objects
            if !localOpen.isEmpty, localOpen[0] >= Self.externalParentBit {
                let extIdx = Int(localOpen[0] & 0x7FFF_FFFF)
                ext[extIdx].extraChildren = localCounts[0]
                localOpen.removeFirst()
                localCounts.removeFirst()
                localObjects.removeFirst()
            }
            return ChunkResult(
                status: status,
                startOffset: startOffset,
                endOffset: i,
                nodeCount: n,
                firstNodeLowStart: n > 0 ? out[0].start : 0,
                external: ext,
                open: localOpen,
                counts: localCounts,
                objects: localObjects,
                highStarts: highStarts
            )
        }

        /// Parses one chunk into `out`. Chunk 0 starts at the root value;
        /// later chunks start at a `,`, `}`, or `]` outside any string and
        /// record containers inherited from earlier chunks in `external`.
        /// While an external container is open, its tagged id sits at `open[0]`
        /// so the hot value/delimiter loops stay identical to `run()`.
        /// Uses the same scanning primitives as `run()`.
        mutating func runChunk(from startOffset: Int, stopAt stopTarget: Int, isFirstChunk: Bool) -> ChunkResult {
            i = startOffset
            nextHigh = ((startOffset >> 32) + 1) << 32
            open.reserveCapacity(32)
            counts.reserveCapacity(32)
            objects.reserveCapacity(32)
            var external: [ExternalContainer] = []
            var key = JSONDocument.none
            // External containers are never packable (earlier chunks never stop
            // inside a packable array), so `packLimit` starts at 0 and only
            // turns positive for a local non-empty `[`.
            var packLimit = 0

            // Chunks after chunk 0 begin on a `,`, `}`, or `]`. Consume any
            // leading external closings and the first `,` before entering the
            // hot value loop so `value:` needs no extra flag check.
            if !isFirstChunk {
                while true {
                    skipSpace()
                    if i >= stopTarget {
                        if i == count { return makeChunkResult(status: .finished, startOffset: startOffset, external: external) }
                        let c = p[i]
                        guard c == 0x2C || c == 0x7D || c == 0x5D else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        return makeChunkResult(status: .stopped, startOffset: startOffset, external: external)
                    }
                    guard i < count else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                    let c = p[i]
                    if c == 0x2C { // ,
                        i += 1
                        skipSpace()
                        guard i < count else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        let extIdx = external.count
                        guard extIdx < Int(Self.externalParentBit) else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        let tag = Self.externalParentTag(extIdx)
                        if p[i] == 0x22 {
                            let keyStart = i
                            if scanString() != nil { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                            skipSpace()
                            if i < count, p[i] == 0x3A {
                                i += 1
                                skipSpace()
                                guard i - keyStart < Int(UInt32.max) else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                                external.append(ExternalContainer(isObject: true, extraChildren: 0, closedAt: JSONDocument.none))
                                open.append(tag)
                                counts.append(0)
                                objects.append(true)
                                key = UInt32(i - keyStart)
                                break
                            }
                            // No `:`, so this string is an array item; emit it
                            // and stay in the delimiter loop below.
                            guard n + 2 < capacity else { return makeChunkResult(status: .overflow, startOffset: startOffset, external: external) }
                            external.append(ExternalContainer(isObject: false, extraChildren: 0, closedAt: JSONDocument.none))
                            open.append(tag)
                            counts.append(1)
                            objects.append(false)
                            _ = add(start: keyStart, key: 0, parent: tag)
                            var resumeAtValue = false
                            while true {
                                skipSpace()
                                if i >= stopTarget {
                                    if i == count { return makeChunkResult(status: .finished, startOffset: startOffset, external: external) }
                                    let dc = p[i]
                                    guard dc == 0x2C || dc == 0x5D else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                                    return makeChunkResult(status: .stopped, startOffset: startOffset, external: external)
                                }
                                guard i < count else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                                let dc = p[i]
                                if dc == 0x2C {
                                    i += 1
                                    skipSpace()
                                    key = counts[counts.count - 1]
                                    resumeAtValue = true
                                    break
                                }
                                guard dc == 0x5D else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                                guard n + 2 < capacity else { return makeChunkResult(status: .overflow, startOffset: startOffset, external: external) }
                                let children = counts.removeLast()
                                _ = open.removeLast()
                                _ = objects.removeLast()
                                let closing = add(start: i, key: children, parent: tag)
                                external[extIdx].extraChildren = children
                                external[extIdx].closedAt = UInt32(truncatingIfNeeded: closing)
                                i += 1
                                break
                            }
                            if resumeAtValue { break }
                            continue
                        }
                        external.append(ExternalContainer(isObject: false, extraChildren: 0, closedAt: JSONDocument.none))
                        open.append(tag)
                        counts.append(0)
                        objects.append(false)
                        key = 0
                        break
                    }
                    guard c == 0x7D || c == 0x5D else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                    guard n + 2 < capacity else { return makeChunkResult(status: .overflow, startOffset: startOffset, external: external) }
                    let extIdx = external.count
                    guard extIdx < Int(Self.externalParentBit) else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                    let closing = add(start: i, key: 0, parent: Self.externalParentTag(extIdx))
                    external.append(ExternalContainer(isObject: c == 0x7D, extraChildren: 0, closedAt: UInt32(truncatingIfNeeded: closing)))
                    i += 1
                }
            }

            value: while true {
                guard i < count else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                guard n + 2 < capacity else { return makeChunkResult(status: .overflow, startOffset: startOffset, external: external) }
                let parent = open.last ?? JSONDocument.none
                if !counts.isEmpty { counts[counts.count - 1] += 1 }
                let start = i
                let c = p[i]
                switch c {
                case 0x7B, 0x5B: // { [
                    let index = add(start: start, key: key, parent: parent)
                    i += 1
                    skipSpace()
                    if i < count, p[i] == (c == 0x7B ? 0x7D : 0x5D) {
                        packLimit = 0
                        i += 1
                    } else {
                        open.append(UInt32(truncatingIfNeeded: index))
                        counts.append(0)
                        objects.append(c == 0x7B)
                        packLimit = c == 0x5B ? start + JSONDocument.packedArrayMaxBytes : 0
                        if c == 0x7B {
                            switch readKey() {
                            case .success(let distance): key = distance
                            case .failure: return makeChunkResult(status: .failed, startOffset: startOffset, external: external)
                            }
                        } else {
                            key = 0
                        }
                        continue value
                    }
                case 0x22: // "
                    packLimit = 0
                    if scanString() != nil { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                    _ = add(start: start, key: key, parent: parent)
                case 0x2D, 0x30...0x39: // - 0-9
                    if scanNumber() != nil { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                    _ = add(start: start, key: key, parent: parent)
                case 0x74, 0x66, 0x6E: // t f n
                    guard let length = Self.literalLength(p, count: count, at: i) else {
                        return makeChunkResult(status: .failed, startOffset: startOffset, external: external)
                    }
                    i += length
                    _ = add(start: start, key: key, parent: parent)
                default:
                    return makeChunkResult(status: .failed, startOffset: startOffset, external: external)
                }

                // After a value: comma, closing bracket, chunk stop, or EOF.
                while true {
                    skipSpace()
                    if i < stopTarget, let top = open.last {
                        let isObject = objects[objects.count - 1]
                        let c = p[i]
                        if c == 0x2C { // ,
                            i += 1
                            skipSpace()
                            if isObject {
                                switch readKey() {
                                case .success(let distance): key = distance
                                case .failure: return makeChunkResult(status: .failed, startOffset: startOffset, external: external)
                                }
                            } else {
                                key = counts[counts.count - 1]
                            }
                            continue value
                        }
                        guard c == (isObject ? 0x7D : 0x5D) else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        let children = counts.removeLast()
                        open.removeLast()
                        objects.removeLast()
                        if i < packLimit && children <= JSONDocument.packedArrayMaxItems {
                            packArray(at: top)
                        } else {
                            guard n + 2 < capacity else { return makeChunkResult(status: .overflow, startOffset: startOffset, external: external) }
                            let closing = add(start: i, key: children, parent: top)
                            if top < Self.externalParentBit {
                                out[Int(top)].next = UInt32(truncatingIfNeeded: closing + 1)
                            } else {
                                let extIdx = Int(top & 0x7FFF_FFFF)
                                external[extIdx].extraChildren = children
                                external[extIdx].closedAt = UInt32(truncatingIfNeeded: closing)
                            }
                        }
                        packLimit = 0
                        i += 1
                        continue
                    }

                    // Cold path: either `i >= stopTarget` or `open` is empty.
                    if isFirstChunk, open.isEmpty {
                        guard i == count else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        return makeChunkResult(status: .finished, startOffset: startOffset, external: external)
                    }
                    if i >= stopTarget {
                        if i == count {
                            // Local containers (beyond any external entry at open[0]) must be closed.
                            let localDepth = (!open.isEmpty && open[0] >= Self.externalParentBit) ? open.count - 1 : open.count
                            guard localDepth == 0 else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                            return makeChunkResult(status: .finished, startOffset: startOffset, external: external)
                        }
                        let c = p[i]
                        // Never stop while the innermost open array could still
                        // be packed: run until it closes or stops being packable
                        // so parallel output stays identical to `run()`.
                        if i < packLimit {
                            if c == 0x2C, counts[counts.count - 1] < JSONDocument.packedArrayMaxItems, i + 2 < packLimit {
                                i += 1
                                skipSpace()
                                key = counts[counts.count - 1]
                                continue value
                            }
                            if c == 0x5D, counts[counts.count - 1] <= JSONDocument.packedArrayMaxItems {
                                let top = open.removeLast()
                                _ = counts.removeLast()
                                _ = objects.removeLast()
                                packArray(at: top)
                                packLimit = 0
                                i += 1
                                continue
                            }
                        }
                        if let isObject = objects.last {
                            guard c == 0x2C || c == (isObject ? 0x7D : 0x5D) else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        } else {
                            guard c == 0x2C || c == 0x7D || c == 0x5D else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        }
                        return makeChunkResult(status: .stopped, startOffset: startOffset, external: external)
                    }
                    // `i < stopTarget` and `open.isEmpty` in a non-first chunk:
                    // first time touching the next enclosing external container.
                    guard i < count else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                    let c = p[i]
                    if c == 0x2C { // ,
                        i += 1
                        skipSpace()
                        guard i < count else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        let extIdx = external.count
                        guard extIdx < Int(Self.externalParentBit) else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                        let tag = Self.externalParentTag(extIdx)
                        if p[i] == 0x22 {
                            let keyStart = i
                            if scanString() != nil { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                            skipSpace()
                            if i < count, p[i] == 0x3A {
                                i += 1
                                skipSpace()
                                guard i - keyStart < Int(UInt32.max) else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                                external.append(ExternalContainer(isObject: true, extraChildren: 0, closedAt: JSONDocument.none))
                                open.append(tag)
                                counts.append(0)
                                objects.append(true)
                                key = UInt32(i - keyStart)
                                continue value
                            }
                            guard n + 2 < capacity else { return makeChunkResult(status: .overflow, startOffset: startOffset, external: external) }
                            external.append(ExternalContainer(isObject: false, extraChildren: 0, closedAt: JSONDocument.none))
                            open.append(tag)
                            counts.append(1)
                            objects.append(false)
                            _ = add(start: keyStart, key: 0, parent: tag)
                            continue
                        }
                        external.append(ExternalContainer(isObject: false, extraChildren: 0, closedAt: JSONDocument.none))
                        open.append(tag)
                        counts.append(0)
                        objects.append(false)
                        key = 0
                        continue value
                    }
                    guard c == 0x7D || c == 0x5D else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                    guard n + 2 < capacity else { return makeChunkResult(status: .overflow, startOffset: startOffset, external: external) }
                    let extIdx = external.count
                    guard extIdx < Int(Self.externalParentBit) else { return makeChunkResult(status: .failed, startOffset: startOffset, external: external) }
                    let closing = add(start: i, key: 0, parent: Self.externalParentTag(extIdx))
                    external.append(ExternalContainer(isObject: c == 0x7D, extraChildren: 0, closedAt: UInt32(truncatingIfNeeded: closing)))
                    i += 1
                }
            }
        }

        /// Continues parsing directly into the final table at the stitched
        /// frontier after an earlier chunk overshot a speculative boundary (for
        /// example when a boundary fell inside a string) or overflowed its
        /// temporary buffer. Defers `next` writes for containers opened before
        /// `repairStartNode` so earlier chunks still being copied never race.
        mutating func runFrontierRepair(
            from startOffset: Int,
            stopAt stopTarget: Int,
            repairStartNode: Int,
            deferredNextPatches: inout [(Int, UInt32)]
        ) -> RepairOutcome {
            i = startOffset
            var key = JSONDocument.none
            var startAtDelimiter = true
            // Containers open at the frontier are never packable because
            // chunks never stop inside a packable array.
            var packLimit = 0

            value: while true {
                if !startAtDelimiter {
                    guard i < count else { return .failed }
                    guard n + 2 < capacity else { return .overflow }
                    let parent = open.last ?? JSONDocument.none
                    if !counts.isEmpty { counts[counts.count - 1] += 1 }
                    let start = i
                    let c = p[i]
                    switch c {
                    case 0x7B, 0x5B: // { [
                        let index = add(start: start, key: key, parent: parent)
                        i += 1
                        skipSpace()
                        if i < count, p[i] == (c == 0x7B ? 0x7D : 0x5D) {
                            packLimit = 0
                            i += 1
                        } else {
                            open.append(UInt32(truncatingIfNeeded: index))
                            counts.append(0)
                            objects.append(c == 0x7B)
                            packLimit = c == 0x5B ? start + JSONDocument.packedArrayMaxBytes : 0
                            if c == 0x7B {
                                switch readKey() {
                                case .success(let distance): key = distance
                                case .failure: return .failed
                                }
                            } else {
                                key = 0
                            }
                            continue value
                        }
                    case 0x22: // "
                        packLimit = 0
                        if scanString() != nil { return .failed }
                        _ = add(start: start, key: key, parent: parent)
                    case 0x2D, 0x30...0x39: // - 0-9
                        if scanNumber() != nil { return .failed }
                        _ = add(start: start, key: key, parent: parent)
                    case 0x74, 0x66, 0x6E: // t f n
                        guard let length = Self.literalLength(p, count: count, at: i) else {
                            return .failed
                        }
                        i += length
                        _ = add(start: start, key: key, parent: parent)
                    default:
                        return .failed
                    }
                }
                startAtDelimiter = false

                while true {
                    skipSpace()
                    guard let top = open.last else {
                        guard i == count else { return .failed }
                        return .finished(endOffset: i)
                    }
                    let isObject = objects[objects.count - 1]
                    if i >= stopTarget {
                        guard i < count else { return .failed }
                        let c = p[i]
                        let keepGoing: Bool
                        if i < packLimit {
                            if c == 0x5D {
                                keepGoing = counts[counts.count - 1] <= JSONDocument.packedArrayMaxItems
                            } else if c == 0x2C {
                                keepGoing = counts[counts.count - 1] < JSONDocument.packedArrayMaxItems && i + 2 < packLimit
                            } else {
                                return .failed
                            }
                        } else {
                            keepGoing = false
                        }
                        if !keepGoing {
                            guard c == 0x2C || c == (isObject ? 0x7D : 0x5D) else { return .failed }
                            return .stopped(endOffset: i)
                        }
                    }
                    guard i < count else { return .failed }
                    let c = p[i]
                    if c == 0x2C { // ,
                        i += 1
                        skipSpace()
                        if isObject {
                            switch readKey() {
                            case .success(let distance): key = distance
                            case .failure: return .failed
                            }
                        } else {
                            key = counts[counts.count - 1]
                        }
                        continue value
                    }
                    guard c == (isObject ? 0x7D : 0x5D) else { return .failed }
                    let children = counts.removeLast()
                    open.removeLast()
                    objects.removeLast()
                    if i < packLimit && children <= JSONDocument.packedArrayMaxItems {
                        packArray(at: top)
                    } else {
                        guard n + 2 < capacity else { return .overflow }
                        let closing = add(start: i, key: children, parent: top)
                        let nextVal = UInt32(truncatingIfNeeded: closing + 1)
                        if Int(top) >= repairStartNode {
                            out[Int(top)].next = nextVal
                        } else {
                            deferredNextPatches.append((Int(top), nextVal))
                        }
                    }
                    packLimit = 0
                    i += 1
                }
            }
        }

        /// Lightweight lookahead from a candidate `,`, `}`, or `]` to filter out
        /// positions that actually sit inside a string before dispatching work.
        /// False positives are still caught when the preceding chunk finishes.
        static func probeChunkBoundary(p: UnsafePointer<UInt8>, count: Int, from pos: Int) -> Bool {
            let byteLimit = min(count, pos + 4096)
            var i = pos
            var objects: [Bool] = []
            var activeExternalIsObject: Bool? = nil
            var steps = 0
            let maxSteps = 6

            @inline(__always) func skipWS() {
                while i < count {
                    let c = p[i]
                    guard c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 else { return }
                    i += 1
                }
            }
            @inline(__always) func isHexByte(_ c: UInt8) -> Bool {
                (c >= 0x30 && c <= 0x39) || (c | 0x20 >= 0x61 && c | 0x20 <= 0x66)
            }
            @inline(__always) func isDigitAt(_ at: Int) -> Bool {
                at < count && p[at] >= 0x30 && p[at] <= 0x39
            }
            enum StringProbe { case closed, reachedLimit, invalid }
            func probeString() -> StringProbe {
                i += 1
                while i < byteLimit {
                    let c = p[i]
                    if c == 0x22 { i += 1; return .closed }
                    if c == 0x5C {
                        guard i + 1 < count else { return .invalid }
                        switch p[i + 1] {
                        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                            i += 2
                        case 0x75:
                            guard i + 6 <= count,
                                  isHexByte(p[i + 2]), isHexByte(p[i + 3]),
                                  isHexByte(p[i + 4]), isHexByte(p[i + 5]) else { return .invalid }
                            i += 6
                        default:
                            return .invalid
                        }
                        continue
                    }
                    if c < 0x20 { return .invalid }
                    i += 1
                }
                return i < count ? .reachedLimit : .invalid
            }
            func probeKey() -> StringProbe {
                guard i < count, p[i] == 0x22 else { return .invalid }
                let s = probeString()
                guard s == .closed else { return s }
                skipWS()
                guard i < count, p[i] == 0x3A else { return .invalid }
                i += 1
                skipWS()
                return .closed
            }

            var startAtDelimiter = true
            value: while true {
                if !startAtDelimiter {
                    guard i < count else { return false }
                    steps += 1
                    let c = p[i]
                    switch c {
                    case 0x7B, 0x5B:
                        i += 1
                        skipWS()
                        if i < count, p[i] == (c == 0x7B ? 0x7D : 0x5D) {
                            i += 1
                        } else {
                            objects.append(c == 0x7B)
                            if c == 0x7B {
                                switch probeKey() {
                                case .closed: break
                                case .reachedLimit: return true
                                case .invalid: return false
                                }
                            }
                            if steps >= maxSteps || i >= byteLimit { return true }
                            continue value
                        }
                    case 0x22:
                        switch probeString() {
                        case .closed: break
                        case .reachedLimit: return true
                        case .invalid: return false
                        }
                    case 0x2D, 0x30...0x39:
                        if p[i] == 0x2D { i += 1 }
                        guard isDigitAt(i) else { return false }
                        if p[i] == 0x30 {
                            i += 1
                            if isDigitAt(i) { return false }
                        } else {
                            while isDigitAt(i) { i += 1 }
                        }
                        if i < count, p[i] == 0x2E {
                            i += 1
                            guard isDigitAt(i) else { return false }
                            while isDigitAt(i) { i += 1 }
                        }
                        if i < count, p[i] | 0x20 == 0x65 {
                            i += 1
                            if i < count, p[i] == 0x2B || p[i] == 0x2D { i += 1 }
                            guard isDigitAt(i) else { return false }
                            while isDigitAt(i) { i += 1 }
                        }
                    case 0x74, 0x66, 0x6E:
                        guard let length = Self.literalLength(p, count: count, at: i) else { return false }
                        i += length
                    default:
                        return false
                    }
                    if steps >= maxSteps || i >= byteLimit { return true }
                }
                startAtDelimiter = false

                while true {
                    skipWS()
                    if i == count { return objects.isEmpty }
                    if steps >= maxSteps || i >= byteLimit {
                        let c = p[i]
                        return c == 0x2C || c == 0x7D || c == 0x5D
                    }
                    let c = p[i]
                    if let isObject = objects.last {
                        if c == 0x2C {
                            i += 1
                            skipWS()
                            if isObject {
                                switch probeKey() {
                                case .closed: break
                                case .reachedLimit: return true
                                case .invalid: return false
                                }
                            }
                            continue value
                        }
                        guard c == (isObject ? 0x7D : 0x5D) else { return false }
                        objects.removeLast()
                        steps += 1
                        i += 1
                    } else if let isObject = activeExternalIsObject {
                        if c == 0x2C {
                            i += 1
                            skipWS()
                            if isObject {
                                switch probeKey() {
                                case .closed: break
                                case .reachedLimit: return true
                                case .invalid: return false
                                }
                            }
                            continue value
                        }
                        guard c == (isObject ? 0x7D : 0x5D) else { return false }
                        activeExternalIsObject = nil
                        steps += 1
                        i += 1
                    } else {
                        if c == 0x2C {
                            i += 1
                            skipWS()
                            guard i < count else { return false }
                            if p[i] == 0x22 {
                                switch probeString() {
                                case .closed: break
                                case .reachedLimit: return true
                                case .invalid: return false
                                }
                                skipWS()
                                if i < count, p[i] == 0x3A {
                                    i += 1
                                    skipWS()
                                    activeExternalIsObject = true
                                    continue value
                                }
                                activeExternalIsObject = false
                                steps += 1
                                continue
                            }
                            activeExternalIsObject = false
                            continue value
                        }
                        guard c == 0x7D || c == 0x5D else { return false }
                        steps += 1
                        i += 1
                    }
                }
            }
        }
    }

    // MARK: Parallel coordination

    /// Splits a large document into chunks, parses them across all cores into a
    /// small pool of reusable temporary buffers, stitches container state in
    /// chunk order, and relocates nodes into the final table in parallel.
    /// Returns `nil` when the caller should fall back to `parseSequential` (for
    /// example on a syntax error, so the error message and offset stay exact).
    private static func parseParallel(
        _ bytes: Data,
        chunkSize: Int,
        progressCadence: Int,
        progress: ((Double) -> Bool)?
    ) -> Result<JSONDocument, JSONSyntaxError>? {
        guard let finalNodes = Nodes(capacity: min(bytes.count + 1, Int(UInt32.max))) else {
            return .failure(JSONSyntaxError(message: "Not enough memory to show this file", offset: 0))
        }
        enum Outcome {
            case success(Int, [UInt32])
            case stopped(Int)
            case fallback
        }
        let outcome: Outcome = bytes.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, raw.count > 0 else {
                return .fallback
            }
            let count = raw.count
            let docStart = Parser.findDocumentStart(p: base, count: count)
            guard docStart < count else { return .fallback }

            let boundaries = findChunkBoundaries(p: base, count: count, docStart: docStart, chunkSize: chunkSize)
            // Fewer than two chunks means no parallelism to gain (for example a
            // single giant string).
            guard boundaries.count >= 3 else { return .fallback }

            let coordinator = ParallelCoordinator(
                p: base,
                count: count,
                boundaries: boundaries,
                chunkSize: chunkSize,
                finalNodes: finalNodes,
                progressCadence: progressCadence,
                progress: progress
            )
            switch coordinator.run() {
            case .success(let nodeCount, let highStarts):
                return .success(nodeCount, highStarts)
            case .stopped(let offset):
                return .stopped(offset)
            case .fallback:
                return .fallback
            }
        }
        switch outcome {
        case .success(let count, let highStarts):
            finalNodes.finish(count: count)
            return .success(JSONDocument(bytes: bytes, nodes: finalNodes, highStarts: highStarts))
        case .stopped(let offset):
            return .failure(JSONSyntaxError(message: "Stopped", offset: offset))
        case .fallback:
            return nil
        }
    }

    /// Searches a single split window for a chunk boundary that passes
    /// `probeChunkBoundary`, or returns `-1`. Prefers a `,` whose previous
    /// non-space byte is `]` or `}` (between containers, so never inside a
    /// packable array) and falls back to any `,`, `}`, or `]` outside an empty
    /// container when none is found in the window.
    private static func findOneBoundary(
        p: UnsafePointer<UInt8>,
        count: Int,
        docStart: Int,
        chunkSize: Int,
        searchLimit: Int,
        splitIndex s: Int
    ) -> Int {
        let target = docStart + (s + 1) * chunkSize
        let limit = min(docStart + (s + 2) * chunkSize, count)
        let scanEnd = min(limit, target + searchLimit)

        var pos = target
        var attempts = 0
        while pos < scanEnd && attempts < 16 {
            if p[pos] == 0x2C {
                var back = pos - 1
                while back >= docStart {
                    let b = p[back]
                    if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                        back -= 1
                    } else {
                        break
                    }
                }
                if back >= docStart, p[back] == 0x5D || p[back] == 0x7D {
                    attempts += 1
                    if Parser.probeChunkBoundary(p: p, count: count, from: pos) {
                        return pos
                    }
                }
            }
            pos += 1
        }

        pos = target
        attempts = 0
        while pos < scanEnd && attempts < 16 {
            let c = p[pos]
            if c == 0x2C || c == 0x7D || c == 0x5D {
                // Skip the closing bracket of an empty `{}` or `[]`, which
                // has no node of its own and is consumed with its opener.
                if c == 0x7D || c == 0x5D {
                    var back = pos - 1
                    while back >= docStart {
                        let b = p[back]
                        if b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09 {
                            back -= 1
                        } else {
                            break
                        }
                    }
                    if back >= docStart, p[back] == (c == 0x7D ? 0x7B : 0x5B) {
                        pos += 1
                        continue
                    }
                }
                attempts += 1
                if Parser.probeChunkBoundary(p: p, count: count, from: pos) {
                    return pos
                }
            }
            pos += 1
        }
        return -1
    }

    /// Picks speculative chunk boundaries `[docStart, B_1, ..., B_{M-1}, count]`
    /// where each interior boundary sits on a `,`, `}`, or `]` that passes a
    /// short syntax probe.
    private static func findChunkBoundaries(
        p: UnsafePointer<UInt8>,
        count: Int,
        docStart: Int,
        chunkSize: Int
    ) -> [Int] {
        let span = count - docStart
        let splits = span / chunkSize
        guard splits >= 2 else { return [docStart, count] }

        let interiorCount = splits - 1
        var candidates = Array(repeating: -1, count: interiorCount)
        let searchLimitPerSplit = min(chunkSize, 64 << 10)

        if interiorCount >= 64 {
            struct UncheckedPtr<T>: @unchecked Sendable { let raw: T }
            let pBox = UncheckedPtr(raw: p)
            candidates.withUnsafeMutableBufferPointer { buf in
                let outBox = UncheckedPtr(raw: buf.baseAddress!)
                DispatchQueue.concurrentPerform(iterations: interiorCount) { s in
                    outBox.raw[s] = findOneBoundary(
                        p: pBox.raw,
                        count: count,
                        docStart: docStart,
                        chunkSize: chunkSize,
                        searchLimit: searchLimitPerSplit,
                        splitIndex: s
                    )
                }
            }
        } else {
            for s in 0..<interiorCount {
                candidates[s] = findOneBoundary(
                    p: p,
                    count: count,
                    docStart: docStart,
                    chunkSize: chunkSize,
                    searchLimit: searchLimitPerSplit,
                    splitIndex: s
                )
            }
        }

        var boundaries: [Int] = []
        boundaries.reserveCapacity(interiorCount + 2)
        boundaries.append(docStart)
        var last = docStart
        for pos in candidates where pos > last && pos < count {
            boundaries.append(pos)
            last = pos
        }
        boundaries.append(count)
        return boundaries
    }

    /// Coordinates worker threads over a sliding window of temporary chunk
    /// buffers so peak extra memory stays proportional to `workers * chunkSize`
    /// rather than the size of the whole index.
    private final class ParallelCoordinator: @unchecked Sendable {
        enum RunOutcome {
            case success(Int, [UInt32])
            case stopped(Int)
            case fallback
        }

        private struct OpenEntry {
            var globalNode: UInt32
            var count: UInt32
            var isObject: Bool
        }

        private struct ExternalPatch {
            var realParent: UInt32
            /// Added to `key` for every node referencing this external parent:
            /// the prior item count for arrays, or 0 for objects.
            var arrayKeyDelta: UInt32
        }

        private struct CopyJob {
            var chunkIndex: Int
            var bufferIndex: Int
            var globalBase: Int
            var nodeCount: Int
            var externalPatches: [ExternalPatch]
            /// For each external object closed in this chunk: `(localClosingNode, priorChildCount)`.
            var objectCloseCountPatches: [(Int, UInt32)]
        }

        private struct RepairJob {
            var startOffset: Int
            var stopTarget: Int
            var targetChunk: Int
            var repairStartNode: Int
            var open: [UInt32]
            var counts: [UInt32]
            var objects: [Bool]
            var nextHigh: Int
        }

        private enum ChunkSlot {
            case pending
            case parsing(bufferIndex: Int)
            case superseded(bufferIndex: Int)
            case parsed(bufferIndex: Int, result: Parser.ChunkResult)
            case failedSpeculative
            case overflowSpeculative
            case copying
            case done
            case skipped
        }

        private enum AbortReason {
            case fallback
            case stopped(Int)
        }

        private let p: UnsafePointer<UInt8>
        private let count: Int
        private let boundaries: [Int]
        private let chunkCount: Int
        private let finalNodes: Nodes
        private let progress: ((Double) -> Bool)?
        private let workerCount: Int
        private let maxConcurrentCopies: Int
        private let tempBuffers: [Nodes]

        private let mutex: UnsafeMutablePointer<pthread_mutex_t>
        private let cond: UnsafeMutablePointer<pthread_cond_t>
        private let progressMutex: UnsafeMutablePointer<pthread_mutex_t>

        private var slots: [ChunkSlot]
        private var freeBuffers: [Int]
        private var readyToCopy: [CopyJob] = []
        private var readyToCopyHead = 0
        private var nextToParse = 0
        private var nextToStitch = 0
        private var activeCopies = 0
        private var waiters = 0

        // Stitched frontier state (valid up to `frontierOffset`, `totalNodes`).
        private var frontierOffset: Int
        private var totalNodes = 0
        private var openStack: [OpenEntry] = []
        private var highStarts: [UInt32] = []
        private var nextHigh = 1 << 32
        private var crossChunkNextPatches: [(Int, UInt32)] = []

        // Direct frontier repair state (at most one active at a time).
        private var pendingRepair: RepairJob? = nil
        private var repairActive = false

        // Monotonic progress tracking.
        private let progressCadence: Int
        private var nextReport: Int
        private var lastReportedOffset = 0
        private var abortReason: AbortReason? = nil

        init(
            p: UnsafePointer<UInt8>,
            count: Int,
            boundaries: [Int],
            chunkSize: Int,
            finalNodes: Nodes,
            progressCadence: Int,
            progress: ((Double) -> Bool)?
        ) {
            self.p = p
            self.count = count
            self.boundaries = boundaries
            self.chunkCount = boundaries.count - 1
            self.finalNodes = finalNodes
            self.progressCadence = max(progressCadence, 1)
            self.nextReport = self.progressCadence
            self.progress = progress
            self.frontierOffset = boundaries[0]

            let cpus = max(1, ProcessInfo.processInfo.activeProcessorCount)
            self.workerCount = min(cpus, chunkCount)
            // Keep concurrent copiers modest so parallel anonymous-mmap faults
            // into a multi-GB `finalNodes` table don't oversaturate VM locks;
            // workers still pitch in whenever buffers run dry or parsing ends.
            self.maxConcurrentCopies = min(self.workerCount, 4)

            // Three buffers per worker absorbs P-core vs E-core speed differences
            // while keeping the active temporary working set compact in cache.
            let poolSize = min(chunkCount, max(workerCount * 3, 2))
            // Virtual reservation per temp buffer: only pages actually written
            // become resident, so this handles dense chunks without wasting RAM.
            let bufferCapacity = min(max(chunkSize * 2, 65536), 16 << 20)
            var buffers: [Nodes] = []
            buffers.reserveCapacity(poolSize)
            for _ in 0..<poolSize {
                if let buf = Nodes(capacity: bufferCapacity) {
                    buffers.append(buf)
                }
            }
            self.tempBuffers = buffers
            self.freeBuffers = Array((0..<buffers.count).reversed())
            self.slots = Array(repeating: .pending, count: chunkCount)

            self.mutex = .allocate(capacity: 1)
            self.cond = .allocate(capacity: 1)
            self.progressMutex = .allocate(capacity: 1)
            pthread_mutex_init(self.mutex, nil)
            pthread_cond_init(self.cond, nil)
            pthread_mutex_init(self.progressMutex, nil)
        }

        deinit {
            pthread_cond_destroy(cond)
            pthread_mutex_destroy(mutex)
            pthread_mutex_destroy(progressMutex)
            cond.deallocate()
            mutex.deallocate()
            progressMutex.deallocate()
        }

        func run() -> RunOutcome {
            guard !tempBuffers.isEmpty else { return .fallback }

            DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
                self.workerLoop()
            }

            if let abort = abortReason {
                switch abort {
                case .fallback: return .fallback
                case .stopped(let offset): return .stopped(offset)
                }
            }
            guard nextToStitch == chunkCount, openStack.isEmpty, frontierOffset == count else {
                return .fallback
            }
            // All disjoint chunk copies have finished, so patching `next` on
            // containers that closed in a later chunk is race-free.
            let finalOut = finalNodes.pointer
            for (parentGlobal, nextValue) in crossChunkNextPatches {
                finalOut[parentGlobal].next = nextValue
            }
            return .success(totalNodes, highStarts)
        }

        private enum WorkItem {
            case copy(CopyJob)
            case repair(RepairJob)
            case parse(chunkIndex: Int, bufferIndex: Int)
            case done
        }

        @inline(__always) private func wakeWaitersLocked() {
            if waiters > 0 {
                pthread_cond_broadcast(cond)
            }
        }

        private func workerLoop() {
            while true {
                let item = nextWorkItem()
                switch item {
                case .done:
                    return
                case .copy(let job):
                    executeCopy(job)
                    finishCopy(job)
                case .repair(let job):
                    executeRepair(job)
                case .parse(let chunkIndex, let bufferIndex):
                    if let job = executeParse(chunkIndex: chunkIndex, bufferIndex: bufferIndex) {
                        executeCopy(job)
                        finishCopy(job)
                    }
                }
            }
        }

        private func nextWorkItem() -> WorkItem {
            pthread_mutex_lock(mutex)
            defer { pthread_mutex_unlock(mutex) }

            while true {
                if abortReason != nil { return .done }

                // Skip over any chunks already invalidated by a frontier repair.
                while nextToParse < chunkCount {
                    if case .pending = slots[nextToParse] { break }
                    nextToParse += 1
                }

                // Prioritize draining stitched chunks so their temporary buffers
                // return to the pool immediately and stay hot in cache, while
                // capping concurrent copiers unless buffers are empty or parsing
                // has already finished.
                if readyToCopyHead < readyToCopy.count,
                   (activeCopies < maxConcurrentCopies || freeBuffers.isEmpty || nextToParse >= chunkCount) {
                    let job = readyToCopy[readyToCopyHead]
                    readyToCopyHead += 1
                    if readyToCopyHead == readyToCopy.count {
                        readyToCopy.removeAll(keepingCapacity: true)
                        readyToCopyHead = 0
                    }
                    slots[job.chunkIndex] = .copying
                    activeCopies += 1
                    return .copy(job)
                }

                if let job = pendingRepair {
                    pendingRepair = nil
                    repairActive = true
                    return .repair(job)
                }

                if nextToParse < chunkCount, let bufferIndex = freeBuffers.popLast() {
                    let chunkIndex = nextToParse
                    nextToParse += 1
                    slots[chunkIndex] = .parsing(bufferIndex: bufferIndex)
                    return .parse(chunkIndex: chunkIndex, bufferIndex: bufferIndex)
                }

                if nextToStitch == chunkCount && readyToCopyHead >= readyToCopy.count && !repairActive && pendingRepair == nil {
                    return .done
                }

                // Waiting for an in-flight chunk at `nextToStitch` or a repair
                // to finish and free buffers / queue copy jobs.
                waiters += 1
                pthread_cond_wait(cond, mutex)
                waiters -= 1
            }
        }

        private func executeParse(chunkIndex: Int, bufferIndex: Int) -> CopyJob? {
            let startOffset = boundaries[chunkIndex]
            let stopTarget = boundaries[chunkIndex + 1]
            let buf = tempBuffers[bufferIndex]
            var parser = Parser(
                p: p,
                count: count,
                out: buf.pointer,
                capacity: buf.capacity,
                progress: nil
            )
            let result = parser.runChunk(
                from: startOffset,
                stopAt: stopTarget,
                isFirstChunk: chunkIndex == 0
            )

            var reportOffset: Int? = nil
            var immediateCopy: CopyJob? = nil
            pthread_mutex_lock(mutex)
            if abortReason != nil {
                freeBuffers.append(bufferIndex)
                wakeWaitersLocked()
                pthread_mutex_unlock(mutex)
                return nil
            }
            if case .superseded = slots[chunkIndex] {
                slots[chunkIndex] = .skipped
                freeBuffers.append(bufferIndex)
                wakeWaitersLocked()
                pthread_mutex_unlock(mutex)
                return nil
            }
            switch result.status {
            case .stopped, .finished:
                slots[chunkIndex] = .parsed(bufferIndex: bufferIndex, result: result)
            case .failed:
                // Don't abort yet: if the preceding chunk overshoots this
                // boundary, this failure was only a false start inside a string.
                slots[chunkIndex] = .failedSpeculative
                freeBuffers.append(bufferIndex)
            case .overflow:
                slots[chunkIndex] = .overflowSpeculative
                freeBuffers.append(bufferIndex)
            }
            reportOffset = advanceStitchingLocked()
            // If a copy job is ready right now (often the chunk we just parsed,
            // still hot in this core's L2 cache), claim it without another lock
            // round-trip.
            if abortReason == nil,
               readyToCopyHead < readyToCopy.count,
               (activeCopies < maxConcurrentCopies || freeBuffers.isEmpty || nextToParse >= chunkCount) {
                let job = readyToCopy[readyToCopyHead]
                readyToCopyHead += 1
                if readyToCopyHead == readyToCopy.count {
                    readyToCopy.removeAll(keepingCapacity: true)
                    readyToCopyHead = 0
                }
                slots[job.chunkIndex] = .copying
                activeCopies += 1
                immediateCopy = job
            }
            wakeWaitersLocked()
            pthread_mutex_unlock(mutex)

            if let offset = reportOffset {
                reportProgress(at: offset)
            }
            return immediateCopy
        }

        private func executeCopy(_ job: CopyJob) {
            let n = job.nodeCount
            guard n > 0 else { return }
            let src = tempBuffers[job.bufferIndex].pointer
            let dst = finalNodes.pointer + job.globalBase
            if job.chunkIndex == 0 {
                memcpy(dst, src, n * MemoryLayout<Node>.stride)
                return
            }
            let base32 = UInt32(truncatingIfNeeded: job.globalBase)
            let extBit = Parser.externalParentBit
            job.externalPatches.withUnsafeBufferPointer { patchesBuf in
                let patches = patchesBuf.baseAddress
                if MemoryLayout<Node>.stride == 16,
                   MemoryLayout<Node>.offset(of: \.start) == 0,
                   MemoryLayout<Node>.offset(of: \.next) == 4,
                   MemoryLayout<Node>.offset(of: \.parent) == 8,
                   MemoryLayout<Node>.offset(of: \.key) == 12 {
                    let src4 = UnsafeRawPointer(src).assumingMemoryBound(to: SIMD4<UInt32>.self)
                    let dst4 = UnsafeMutableRawPointer(dst).assumingMemoryBound(to: SIMD4<UInt32>.self)
                    let delta = SIMD4<UInt32>(0, base32, base32, 0)
                    var j = 0
                    let limit4 = n & ~3
                    while j < limit4 {
                        let v0 = src4[j]
                        let v1 = src4[j + 1]
                        let v2 = src4[j + 2]
                        let v3 = src4[j + 3]
                        if (v0[2] | v1[2] | v2[2] | v3[2]) < extBit {
                            dst4[j] = v0 &+ delta
                            dst4[j + 1] = v1 &+ delta
                            dst4[j + 2] = v2 &+ delta
                            dst4[j + 3] = v3 &+ delta
                        } else {
                            for k in j..<(j + 4) {
                                var node = src[k]
                                node.next &+= base32
                                let parent = node.parent
                                if parent < extBit {
                                    node.parent = parent &+ base32
                                } else {
                                    let patch = patches![Int(parent & 0x7FFF_FFFF)]
                                    node.parent = patch.realParent
                                    node.key &+= patch.arrayKeyDelta
                                }
                                dst[k] = node
                            }
                        }
                        j += 4
                    }
                    while j < n {
                        var node = src[j]
                        node.next &+= base32
                        let parent = node.parent
                        if parent < extBit {
                            node.parent = parent &+ base32
                        } else {
                            let patch = patches![Int(parent & 0x7FFF_FFFF)]
                            node.parent = patch.realParent
                            node.key &+= patch.arrayKeyDelta
                        }
                        dst[j] = node
                        j += 1
                    }
                } else {
                    var j = 0
                    while j < n {
                        var node = src[j]
                        node.next &+= base32
                        let parent = node.parent
                        if parent < extBit {
                            node.parent = parent &+ base32
                        } else {
                            let patch = patches![Int(parent & 0x7FFF_FFFF)]
                            node.parent = patch.realParent
                            node.key &+= patch.arrayKeyDelta
                        }
                        dst[j] = node
                        j += 1
                    }
                }
            }
            // Object children keep their key distances; only an external
            // object's closing entry needs its prior child count added.
            for (localClose, priorCount) in job.objectCloseCountPatches {
                dst[localClose].key &+= priorCount
            }
        }

        private func finishCopy(_ job: CopyJob) {
            pthread_mutex_lock(mutex)
            slots[job.chunkIndex] = .done
            freeBuffers.append(job.bufferIndex)
            activeCopies -= 1
            wakeWaitersLocked()
            pthread_mutex_unlock(mutex)
        }

        private func executeRepair(_ job: RepairJob) {
            var parser = Parser(
                p: p,
                count: count,
                out: finalNodes.pointer,
                capacity: finalNodes.capacity,
                progress: nil
            )
            parser.n = job.repairStartNode
            parser.open = job.open
            parser.counts = job.counts
            parser.objects = job.objects
            parser.nextHigh = job.nextHigh

            var deferredPatches: [(Int, UInt32)] = []
            let outcome = parser.runFrontierRepair(
                from: job.startOffset,
                stopAt: job.stopTarget,
                repairStartNode: job.repairStartNode,
                deferredNextPatches: &deferredPatches
            )

            var reportOffset: Int? = nil
            pthread_mutex_lock(mutex)
            repairActive = false
            if abortReason != nil {
                wakeWaitersLocked()
                pthread_mutex_unlock(mutex)
                return
            }
            switch outcome {
            case .failed, .overflow:
                abortReason = .fallback
            case .finished(let endOffset):
                commitRepairLocked(
                    endOffset: endOffset,
                    parser: parser,
                    deferredPatches: deferredPatches
                )
                if endOffset == count, openStack.isEmpty {
                    invalidateChunksLocked(from: nextToStitch, upTo: chunkCount)
                    nextToStitch = chunkCount
                } else {
                    abortReason = .fallback
                }
            case .stopped(let endOffset):
                commitRepairLocked(
                    endOffset: endOffset,
                    parser: parser,
                    deferredPatches: deferredPatches
                )
                handleFrontierPositionLocked(fromChunk: job.targetChunk)
                if pendingRepair == nil && abortReason == nil {
                    reportOffset = advanceStitchingLocked()
                }
            }
            if reportOffset == nil, progress != nil, abortReason == nil, frontierOffset >= nextReport {
                nextReport = frontierOffset + progressCadence
                reportOffset = frontierOffset
            }
            wakeWaitersLocked()
            pthread_mutex_unlock(mutex)

            if let offset = reportOffset {
                reportProgress(at: offset)
            }
        }

        private func commitRepairLocked(
            endOffset: Int,
            parser: Parser,
            deferredPatches: [(Int, UInt32)]
        ) {
            totalNodes = parser.n
            frontierOffset = endOffset
            highStarts.append(contentsOf: parser.highStarts)
            nextHigh = parser.nextHigh
            crossChunkNextPatches.append(contentsOf: deferredPatches)
            openStack.removeAll(keepingCapacity: true)
            openStack.reserveCapacity(parser.open.count)
            for idx in 0..<parser.open.count {
                openStack.append(OpenEntry(
                    globalNode: parser.open[idx],
                    count: parser.counts[idx],
                    isObject: parser.objects[idx]
                ))
            }
        }

        /// Advances `nextToStitch` over every contiguous parsed chunk ready at
        /// the frontier. Must be called with `mutex` held.
        private func advanceStitchingLocked() -> Int? {
            var reportOffset: Int? = nil
            while nextToStitch < chunkCount && abortReason == nil && pendingRepair == nil && !repairActive {
                let k = nextToStitch
                switch slots[k] {
                case .pending, .parsing:
                    return reportOffset
                case .skipped, .done, .copying, .superseded:
                    nextToStitch += 1
                    continue
                case .failedSpeculative:
                    // The preceding chunk landed right on `boundaries[k]`, so
                    // this chunk failed from a real boundary -> true syntax error.
                    abortReason = .fallback
                    return nil
                case .overflowSpeculative:
                    if k == 0 || openStack.isEmpty {
                        abortReason = .fallback
                        return nil
                    }
                    // Parse this oversized chunk directly into `finalNodes` at
                    // the frontier.
                    slots[k] = .skipped
                    scheduleRepairLocked(stopChunk: k + 1)
                    return reportOffset
                case .parsed(let bufferIndex, let result):
                    guard stitchChunkLocked(chunkIndex: k, bufferIndex: bufferIndex, result: result) else {
                        freeBuffers.append(bufferIndex)
                        slots[k] = .skipped
                        abortReason = .fallback
                        return nil
                    }
                    nextToStitch += 1
                    if progress != nil, frontierOffset >= nextReport {
                        nextReport = frontierOffset + progressCadence
                        reportOffset = frontierOffset
                    }
                    if nextToStitch < chunkCount {
                        if frontierOffset != boundaries[nextToStitch] {
                            handleFrontierPositionLocked(fromChunk: nextToStitch)
                        }
                    } else {
                        if frontierOffset != count || !openStack.isEmpty {
                            abortReason = .fallback
                            return nil
                        }
                    }
                }
            }
            return reportOffset
        }

        /// Matches a chunk's external container operations against `openStack`,
        /// merges `highStarts`, and enqueues its `CopyJob`. Must be called with
        /// `mutex` held.
        private func stitchChunkLocked(
            chunkIndex: Int,
            bufferIndex: Int,
            result: Parser.ChunkResult
        ) -> Bool {
            let globalBase = totalNodes
            let newTotal = globalBase + result.nodeCount
            guard newTotal + 2 < finalNodes.capacity else { return false }

            // Verify and apply external container interactions.
            var extPatches: [ExternalPatch] = []
            var objectCloseCountPatches: [(Int, UInt32)] = []
            if !result.external.isEmpty {
                extPatches.reserveCapacity(result.external.count)
                for ext in result.external {
                    guard let top = openStack.last, top.isObject == ext.isObject else {
                        return false
                    }
                    let priorCount = top.count
                    extPatches.append(ExternalPatch(
                        realParent: top.globalNode,
                        arrayKeyDelta: ext.isObject ? 0 : priorCount
                    ))
                    if ext.closedAt != JSONDocument.none {
                        if ext.isObject {
                            objectCloseCountPatches.append((Int(ext.closedAt), priorCount))
                        }
                        let globalClose = globalBase + Int(ext.closedAt)
                        crossChunkNextPatches.append((Int(top.globalNode), UInt32(truncatingIfNeeded: globalClose + 1)))
                        openStack.removeLast()
                    } else {
                        openStack[openStack.count - 1].count &+= ext.extraChildren
                    }
                }
            }

            // Push containers opened in this chunk and still open at its end.
            if !result.open.isEmpty {
                let base32 = UInt32(truncatingIfNeeded: globalBase)
                for idx in 0..<result.open.count {
                    openStack.append(OpenEntry(
                        globalNode: result.open[idx] &+ base32,
                        count: result.counts[idx],
                        isObject: result.objects[idx]
                    ))
                }
            }

            // Merge 4 GB boundary crossings into global `highStarts`.
            if result.nodeCount > 0 {
                let startPlane = result.startOffset >> 32
                var zeroCrossings = 0
                while zeroCrossings < result.highStarts.count && result.highStarts[zeroCrossings] == 0 {
                    zeroCrossings += 1
                }
                let firstPlane = startPlane + zeroCrossings
                let firstStart = (firstPlane << 32) | Int(result.firstNodeLowStart)
                while firstStart >= nextHigh {
                    highStarts.append(UInt32(truncatingIfNeeded: globalBase))
                    nextHigh += 1 << 32
                }
                for idx in 0..<result.highStarts.count {
                    let threshold = (startPlane + 1 + idx) << 32
                    if threshold >= nextHigh {
                        highStarts.append(UInt32(truncatingIfNeeded: globalBase + Int(result.highStarts[idx])))
                        nextHigh += 1 << 32
                    }
                }
            }

            totalNodes = newTotal
            frontierOffset = result.endOffset

            readyToCopy.append(CopyJob(
                chunkIndex: chunkIndex,
                bufferIndex: bufferIndex,
                globalBase: globalBase,
                nodeCount: result.nodeCount,
                externalPatches: extPatches,
                objectCloseCountPatches: objectCloseCountPatches
            ))
            return true
        }

        /// Reconciles `frontierOffset` with subsequent chunk boundaries after an
        /// overshoot, invalidating bypassed chunks and scheduling a frontier
        /// repair if `frontierOffset` didn't land on a later boundary.
        private func handleFrontierPositionLocked(fromChunk startChunk: Int) {
            var target = startChunk
            while target < chunkCount && boundaries[target] < frontierOffset {
                target += 1
            }
            if target > startChunk {
                invalidateChunksLocked(from: startChunk, upTo: target)
            }
            if frontierOffset == count {
                if openStack.isEmpty {
                    nextToStitch = chunkCount
                } else {
                    abortReason = .fallback
                }
                return
            }
            if target < chunkCount && frontierOffset == boundaries[target] {
                nextToStitch = target
                return
            }
            // `frontierOffset < boundaries[target]` (including `target == chunkCount`,
            // where `boundaries[chunkCount] == count`): bridge directly into `finalNodes`.
            if openStack.isEmpty {
                // Root already closed before EOF.
                abortReason = .fallback
                return
            }
            nextToStitch = target
            scheduleRepairLocked(stopChunk: target)
        }

        private func scheduleRepairLocked(stopChunk: Int) {
            var open: [UInt32] = []
            var counts: [UInt32] = []
            var objects: [Bool] = []
            open.reserveCapacity(openStack.count)
            counts.reserveCapacity(openStack.count)
            objects.reserveCapacity(openStack.count)
            for entry in openStack {
                open.append(entry.globalNode)
                counts.append(entry.count)
                objects.append(entry.isObject)
            }
            pendingRepair = RepairJob(
                startOffset: frontierOffset,
                stopTarget: boundaries[stopChunk],
                targetChunk: stopChunk,
                repairStartNode: totalNodes,
                open: open,
                counts: counts,
                objects: objects,
                nextHigh: nextHigh
            )
        }

        private func invalidateChunksLocked(from start: Int, upTo end: Int) {
            for k in start..<end {
                switch slots[k] {
                case .pending, .failedSpeculative, .overflowSpeculative:
                    slots[k] = .skipped
                case .parsing(let bufferIndex):
                    slots[k] = .superseded(bufferIndex: bufferIndex)
                case .parsed(let bufferIndex, _):
                    slots[k] = .skipped
                    freeBuffers.append(bufferIndex)
                case .superseded, .skipped, .copying, .done:
                    break
                }
            }
            if nextToParse < end { nextToParse = end }
        }

        private func reportProgress(at offset: Int) {
            guard let progress else { return }
            pthread_mutex_lock(progressMutex)
            guard offset > lastReportedOffset else {
                pthread_mutex_unlock(progressMutex)
                return
            }
            lastReportedOffset = offset
            let keepGoing = progress(Double(offset) / Double(count))
            pthread_mutex_unlock(progressMutex)
            if !keepGoing {
                pthread_mutex_lock(mutex)
                if abortReason == nil {
                    abortReason = .stopped(offset)
                    wakeWaitersLocked()
                }
                pthread_mutex_unlock(mutex)
            }
        }
    }
}

// MARK: - Writing, paths and search

extension JSONDocument {
    /// A value as JSON text: formatted, `indent` spaces a level, or minified
    /// when `indent` is nil. Numbers, strings and keys are written exactly as
    /// they arrived. The table read in order is the file formatted, so this
    /// is one pass over the value's entries.
    package func text(of node: Int, indent: Int? = 2) -> String {
        text(of: node, indent: indent, limit: .max)!
    }

    /// The same, its lines after the first `baseDepth` levels in; nil as
    /// soon as it's past `limit` bytes, or `cancelled` says so.
    package func text(of node: Int, indent: Int? = 2, baseDepth: Int = 0, limit: Int,
                      cancelled: () -> Bool = { false }) -> String? {
        var out: [UInt8] = []
        out.reserveCapacity(min(rawLength(node) + rawLength(node) / 2, 1 << 30, limit))
        let last = Int(nodes[node].next)
        let whole = withBytes { p, count -> Bool in
            func put(_ from: Int, _ to: Int) {
                out.append(contentsOf: UnsafeBufferPointer(start: p + from, count: to - from))
            }
            func newline(_ depth: Int) {
                guard let indent else { return }
                out.append(0x0A)
                out.append(contentsOf: repeatElement(0x20, count: (depth + baseDepth) * indent))
            }
            var depth = 0
            for i in node..<last {
                if out.count > limit || (i & 0xFFFF == 0 && cancelled()) { return false }
                let start = offset(of: i)
                if i != node, isClosing(i) {
                    depth -= 1
                    newline(depth)
                    out.append(p[start])
                    continue
                }
                if i != node {
                    let parent = Int(nodes[i].parent)
                    if i != parent + 1 { out.append(0x2C) }
                    newline(depth)
                    if p[offset(of: parent)] == 0x7B {
                        let open = start - Int(nodes[i].key)
                        put(open, Self.endOfString(p, from: open + 1, count: count))
                        out.append(0x3A)
                        if indent != nil { out.append(0x20) }
                    }
                }
                switch p[start] {
                case 0x7B:
                    out.append(0x7B)
                    if hasChildren(i) {
                        depth += 1
                    } else {
                        out.append(0x7D)
                    }
                case 0x5B:
                    out.append(0x5B)
                    if hasChildren(i) {
                        depth += 1
                    } else {
                        // Empty or packed: write packed items inline with normalized spacing.
                        var pos = start + 1
                        while pos < count {
                            let c = p[pos]
                            if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { pos += 1 } else { break }
                        }
                        var first = true
                        while pos < count, p[pos] != 0x5D {
                            if !first {
                                out.append(0x2C)
                                if indent != nil { out.append(0x20) }
                            }
                            first = false
                            let itemStart = pos
                            while pos < count {
                                let c = p[pos]
                                if c == 0x2C || c == 0x5D || c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { break }
                                pos += 1
                            }
                            put(itemStart, pos)
                            while pos < count {
                                let c = p[pos]
                                if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { pos += 1 } else { break }
                            }
                            if pos < count, p[pos] == 0x2C {
                                pos += 1
                                while pos < count {
                                    let c = p[pos]
                                    if c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { pos += 1 } else { break }
                                }
                            }
                        }
                        out.append(0x5D)
                    }
                default:
                    // A long string would go well past the limit before the next check.
                    let end = end(of: i)
                    if out.count + end - start > limit { return false }
                    put(start, end)
                }
            }
            return true
        }
        guard whole, out.count <= limit else { return nil }
        return String(decoding: out, as: UTF8.self)
    }

    package enum PathPart: Equatable, Sendable {
        case key(String)
        case index(Int)
    }

    /// From the root down to the value: keys and indexes.
    package func path(to node: Int) -> [PathPart] {
        var parts: [PathPart] = []
        var n = isClosing(node) ? Int(nodes[node].parent) : node
        while let parent = parent(n) {
            parts.append(kind(parent) == .array ? .index(Int(nodes[n].key)) : .key(key(n) ?? ""))
            n = parent
        }
        return parts.reversed()
    }

    /// `items[3].address["first name"]`, as JavaScript reads it.
    package static func javaScriptPath(_ parts: [PathPart]) -> String {
        var out = ""
        for part in parts {
            switch part {
            case .index(let i): out += "[\(i)]"
            case .key(let k) where isIdentifier(k): out += out.isEmpty ? k : "." + k
            case .key(let k): out += "[\(quoted(k))]"
            }
        }
        return out
    }

    /// `.items[3].address."first name"`, as jq reads it.
    package static func jqPath(_ parts: [PathPart]) -> String {
        guard !parts.isEmpty else { return "." }
        var out = ""
        for part in parts {
            switch part {
            case .index(let i): out += "[\(i)]"
            case .key(let k) where isIdentifier(k) && !k.contains("$"): out += "." + k
            case .key(let k): out += "." + quoted(k)
            }
        }
        return out
    }

    private static func isIdentifier(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, first == "_" || first == "$" || (first.isASCII && first.properties.isAlphabetic) else {
            return false
        }
        return s.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }
    }

    /// A string as a JSON string literal.
    package static func quoted(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// Where a search found something: a key (its text with quotes) or a
    /// value (its text as it arrived), and the bytes that matched.
    package struct Match: Equatable, Sendable {
        package var node: Int
        package var inKey: Bool
        package var range: Range<Int>
    }

    /// The next match for `query` after byte `offset` (or before it, going
    /// backwards), wrapping around the file. Case doesn't matter for
    /// unaccented letters. Only keys and values are searched, each on its
    /// own: not the punctuation and spacing between them.
    package func find(_ query: String, from offset: Int, backwards: Bool = false, cancelled: () -> Bool = { false }) -> Match? {
        var found: Match?
        search(query, from: offset, backwards: backwards, cancelled: cancelled) {
            found = $0
            return false
        }
        return found
    }

    /// Where every match for `query` starts, from the top, up to `limit` of
    /// them: the ones `find` goes through.
    package func matchStarts(_ query: String, limit: Int, cancelled: () -> Bool = { false }) -> [Int] {
        var starts: [Int] = []
        search(query, from: 0, backwards: false, cancelled: cancelled) {
            starts.append($0.range.lowerBound)
            return starts.count < limit
        }
        return starts
    }

    /// Gives `visit` each match in turn, once around the file, for as long
    /// as it says to go on.
    private func search(_ query: String, from offset: Int, backwards: Bool, cancelled: () -> Bool, visit: (Match) -> Bool) {
        let needle = Array(query.utf8).map(Self.fold)
        guard !needle.isEmpty else { return }
        withBytes { p, count in
            let first = needle[0]
            let firstUpper = first >= 0x61 && first <= 0x7A ? first - 0x20 : first
            let rest = needle.count
            func matches(at i: Int) -> Bool {
                guard i + rest <= count else { return false }
                for k in 1..<rest where Self.fold(p[i + k]) != needle[k] { return false }
                return true
            }
            /// The key or value the last match was in, kept so that a long
            /// one isn't read to its end again for each match in it.
            var entry: (node: Int, inKey: Bool, text: Range<Int>)?
            func check(_ i: Int) -> Match? {
                guard matches(at: i) else { return nil }
                if entry?.text.contains(i) != true { entry = self.entry(at: i, p: p, count: count) }
                guard let entry, i + rest <= entry.text.upperBound else { return nil }
                // In a packed array, within one of its numbers: like everywhere
                // else, not its brackets, commas or spacing.
                if p[entry.text.lowerBound] == 0x5B {
                    for k in i..<(i + rest) {
                        let c = p[k]
                        if c == 0x5B || c == 0x5D || c == 0x2C || c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 { return nil }
                    }
                }
                return Match(node: entry.node, inKey: entry.inKey, range: i..<(i + rest))
            }
            /// Where the next byte that could start a match is, before `to`:
            /// the first letter in either case, each remembered until passed,
            /// so a rare one isn't searched for again at every common one.
            var lower = -1, upper = -1
            func nextCandidate(_ i: Int, _ to: Int) -> Int? {
                guard i < to else { return nil }
                func find(_ c: UInt8) -> Int {
                    memchr(p + i, Int32(c), to - i).map { UnsafePointer($0.assumingMemoryBound(to: UInt8.self)) - p } ?? to
                }
                if lower < i { lower = find(first) }
                if firstUpper != first, upper < i { upper = find(firstUpper) }
                let next = firstUpper == first ? lower : min(lower, upper)
                return next < to ? next : nil
            }
            let start = min(max(offset, 0), count)
            if backwards {
                var i = start - 1
                for pass in 0..<2 {
                    let floor = pass == 0 ? 0 : start
                    if pass == 1 { i = count - 1 }
                    while i >= floor {
                        if i & 0xFFFFF == 0, cancelled() { return }
                        if p[i] == first || p[i] == firstUpper, let m = check(i), !visit(m) { return }
                        i -= 1
                    }
                }
            } else {
                for (from, to) in [(start, count), (0, start)] {
                    lower = -1
                    upper = -1
                    var i = from
                    var checked = from
                    while let at = nextCandidate(i, to) {
                        if at - checked > 1 << 24 {
                            if cancelled() { return }
                            checked = at
                        }
                        if let m = check(at), !visit(m) { return }
                        i = at + 1
                    }
                }
            }
        }
    }

    @inline(__always) package static func fold(_ c: UInt8) -> UInt8 {
        c >= 0x41 && c <= 0x5A ? c + 0x20 : c
    }

    /// The key at byte `i`, or else the last value to start by then, which
    /// can end before it.
    private func entry(at i: Int, p: UnsafePointer<UInt8>, count: Int) -> (node: Int, inKey: Bool, text: Range<Int>)? {
        // The first entry starting after i, by halves: entries are in the
        // order they appear, so their starts only grow.
        var lo = 0, hi = nodes.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if offset(of: mid) <= i { lo = mid + 1 } else { hi = mid }
        }
        let after = lo
        // A key comes just before its value.
        if after < nodes.count, let open = keyOffset(after), open <= i {
            return (after, true, open..<Self.endOfString(p, from: open + 1, count: count))
        }
        let before = after - 1
        guard before >= 0, !hasChildren(before), !isClosing(before),
              (!isContainer(before) || isPacked(before)) else { return nil }
        return (before, false, offset(of: before)..<end(of: before))
    }
}

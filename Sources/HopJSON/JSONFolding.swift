import Foundation

/// Which values of a JSON file are open, and so which rows show: a row for
/// each value whose parents are all open, and one for the closing bracket
/// of each open object or array, as in formatted JSON.
///
/// The document's table, read in order, is the file with everything open,
/// so what shows is kept as runs of consecutive entries: everything open is
/// one run whatever the file's size, and each closed object or array that
/// shows splits a run. Which objects and arrays are closed is a bit each,
/// so opening one finds what stays closed inside it 64 entries at a time.
package nonisolated struct JSONFolding: Sendable {
    /// Entries `start ..< end` show, one row each.
    package struct Run: Equatable, Sendable {
        package var start: Int
        package var end: Int
        package var count: Int { end - start }
    }

    package let document: JSONDocument
    package private(set) var runs: [Run]
    /// How many rows come before each run.
    private var rowStarts: [Int]
    package private(set) var rowCount: Int
    /// Objects and arrays with indexed children (empty and packed arrays show
    /// inline and can't open).
    private let containers: Bits
    /// Those that are closed.
    private var closed: Bits
    /// The children of objects and arrays with very many, made the first
    /// time each opens and kept (the document doesn't change). Going from
    /// child to child is a jump to where the last one ends, each likely a
    /// wait on main memory, one after another; the list is made by reading
    /// the table straight through on every core instead, so opening an
    /// array of ten million objects takes milliseconds, not a second.
    private let childLists = ChildLists()
    package static let manyChildrenFrom = 4096

    package init(document: JSONDocument) {
        self.document = document
        // Which entries are objects or arrays with something in them: each
        // core marks its own run of 64-entry words, so none share a word.
        let count = document.nodes.count
        var containers = Bits(count: count)
        document.nodes.withNodes { nodes in
            containers.withWords { words in
                let wordCount = words.count
                let pieces = count >= 1 << 20 ? min(ProcessInfo.processInfo.activeProcessorCount * 4, wordCount) : 1
                let box = Unchecked(words.baseAddress!), table = Unchecked(nodes)
                DispatchQueue.concurrentPerform(iterations: pieces) { piece in
                    let words = box.value, nodes = table.value
                    let fromWord = wordCount * piece / pieces, toWord = wordCount * (piece + 1) / pieces
                    for w in fromWord..<toWord {
                        var word: UInt64 = 0
                        let base = w << 6
                        for bit in 0..<min(64, max(0, count - base)) where Int(nodes[base + bit].next) > base + bit + 1 {
                            word |= 1 << UInt64(bit)
                        }
                        words[w] = word
                    }
                }
            }
        }
        self.containers = containers
        closed = containers
        runs = [Run(start: 0, end: 1)]
        rowStarts = [0]
        rowCount = 1
    }

    /// The children of an object or array with very many of them, in order.
    private func manyChildren(of node: Int) -> [UInt32]? {
        guard document.count(node) >= Self.manyChildrenFrom else { return nil }
        return childLists.list(for: node) {
            document.nodes.withNodes { nodes in
                // Its children are the entries inside it whose parent it is:
                // each core takes a stretch, in order.
                let from = node + 1, to = Int(nodes[node].next) - 1
                let pieces = min(ProcessInfo.processInfo.activeProcessorCount * 4, max(1, (to - from) >> 16))
                var found = Array(repeating: [UInt32](), count: pieces)
                let parent = UInt32(node)
                found.withUnsafeMutableBufferPointer { found in
                    let box = Unchecked(found.baseAddress!), table = Unchecked(nodes)
                    DispatchQueue.concurrentPerform(iterations: pieces) { piece in
                        let nodes = table.value
                        let start = from + (to - from) * piece / pieces, end = from + (to - from) * (piece + 1) / pieces
                        var list: [UInt32] = []
                        for i in start..<end where nodes[i].parent == parent { list.append(UInt32(i)) }
                        box.value[piece] = list
                    }
                }
                return found.flatMap { $0 }
            }
        }
    }

    // MARK: Rows

    package func node(atRow row: Int) -> Int {
        var lo = 0, hi = rowStarts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if rowStarts[mid] <= row { lo = mid + 1 } else { hi = mid }
        }
        return runs[lo - 1].start + (row - rowStarts[lo - 1])
    }

    /// The row showing an entry, if it shows.
    package func row(of node: Int) -> Int? {
        let k = run(containing: node)
        guard k >= 0, node < runs[k].end else { return nil }
        return rowStarts[k] + node - runs[k].start
    }

    /// The last run starting at or before `node`, or -1.
    private func run(containing node: Int) -> Int {
        var lo = 0, hi = runs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if runs[mid].start <= node { lo = mid + 1 } else { hi = mid }
        }
        return lo - 1
    }

    package func isClosingRow(_ row: Int) -> Bool { document.isClosing(node(atRow: row)) }

    /// The value a row stands for: a closing bracket's row stands for what it closes.
    package func value(atRow row: Int) -> Int {
        let node = node(atRow: row)
        return document.isClosing(node) ? Int(document.nodes[node].parent) : node
    }

    /// How deep a row is: the root is 0, and a closing bracket is as deep as
    /// what it closes.
    package func depth(atRow row: Int) -> Int { depth(of: node(atRow: row)) }

    package func depth(of node: Int) -> Int {
        var depth = 0
        var n = document.isClosing(node) ? Int(document.nodes[node].parent) : node
        while let parent = document.parent(n) {
            depth += 1
            n = parent
        }
        return depth
    }

    /// An object or array with indexed children: it can open (empty and
    /// packed arrays show inline).
    package func canOpen(_ node: Int) -> Bool { containers[node] }
    package func isOpen(_ node: Int) -> Bool { containers[node] && !closed[node] }

    /// The row of the closing bracket of an open object or array that shows.
    package func closingRow(of node: Int) -> Int? {
        guard isOpen(node), row(of: node) != nil else { return nil }
        return row(of: Int(document.nodes[node].next) - 1)
    }

    // MARK: Changing what shows

    /// What shows inside an object or array that's open and shows: its
    /// entries, less what's inside those of them that are closed.
    private func runs(inside node: Int) -> [Run] {
        document.nodes.withNodes { nodes in
            var made: [Run] = []
            var at = node + 1
            let end = Int(nodes[node].next)
            // One run per closed child at most: an array of ten million
            // closed objects makes ten million runs, in one allocation.
            made.reserveCapacity(min(document.count(node) + 1, end - at))
            let list = manyChildren(of: node)
            var cursor = 0
            while at < end {
                guard let shut = closed.next(from: at, before: end) else {
                    made.append(Run(start: at, end: end))
                    break
                }
                made.append(Run(start: at, end: shut + 1))
                // A child's end is where the next child starts (the last
                // one's, where its parent's closing bracket is).
                if let list {
                    while cursor < list.count, Int(list[cursor]) < shut { cursor += 1 }
                    if cursor < list.count, Int(list[cursor]) == shut {
                        at = cursor + 1 < list.count ? Int(list[cursor + 1]) : end - 1
                        continue
                    }
                }
                at = Int(nodes[shut].next)
            }
            return made
        }
    }

    /// Puts `made` in place of whatever showed of the entries in `region`.
    /// `made` is in order, its runs apart; only its ends can touch the runs
    /// either side, and those join.
    private mutating func replace(_ region: Range<Int>, with made: [Run]) {
        // The runs that overlap the region: the first ending after it starts…
        var lo = 0, hi = runs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if runs[mid].end <= region.lowerBound { lo = mid + 1 } else { hi = mid }
        }
        let first = lo
        // …through the last starting before it ends.
        var last = first
        while last < runs.count, runs[last].start < region.upperBound { last += 1 }
        var middle = made
        // What of them lies outside the region stays.
        if first < last, runs[first].start < region.lowerBound {
            middle.insert(Run(start: runs[first].start, end: region.lowerBound), at: 0)
        }
        if first < last, runs[last - 1].end > region.upperBound {
            middle.append(Run(start: region.upperBound, end: runs[last - 1].end))
        }
        middle.removeAll { $0.count == 0 }
        // Join the ends to the runs either side where they touch.
        var from = first, to = last
        if from > 0, let head = middle.first, runs[from - 1].end == head.start {
            middle[0].start = runs[from - 1].start
            from -= 1
        } else if from > 0, middle.isEmpty, to < runs.count, runs[from - 1].end == runs[to].start {
            // Nothing between them now: the two either side become one.
            middle = [Run(start: runs[from - 1].start, end: runs[to].end)]
            from -= 1
            to += 1
        }
        if let tail = middle.last, to < runs.count, tail.end == runs[to].start {
            middle[middle.count - 1].end = runs[to].end
            to += 1
        }
        runs.replaceSubrange(from..<to, with: middle)
        recount(from: from)
    }

    private mutating func recount(from k: Int) {
        rowStarts.removeSubrange(min(k, rowStarts.count)...)
        rowStarts.reserveCapacity(runs.count)
        var total = k == 0 ? 0 : rowStarts[k - 1] + runs[k - 1].count
        runs.withUnsafeBufferPointer { runs in
            for i in k..<runs.count {
                rowStarts.append(total)
                total += runs[i].end - runs[i].start
            }
        }
        rowCount = total
    }

    private func inside(_ node: Int) -> Range<Int> { (node + 1)..<Int(document.nodes[node].next) }

    /// Opens a value; with `inside`, everything in it too.
    package mutating func expand(_ node: Int, inside everything: Bool = false) {
        guard canOpen(node) else { return }
        let range = node..<Int(document.nodes[node].next)
        if everything { closed.clear(range) } else { closed.clear(node) }
        guard row(of: node) != nil else { return }
        replace(inside(node), with: everything ? [Run(start: node + 1, end: range.upperBound)] : runs(inside: node))
    }

    /// Closes a value; with `inside`, everything in it too, so it opens
    /// one level at a time again.
    package mutating func collapse(_ node: Int, inside everything: Bool = false) {
        guard canOpen(node), isOpen(node) || everything else { return }
        if everything {
            closed.formUnion(containers, in: node..<Int(document.nodes[node].next))
        } else {
            closed.set(node)
        }
        guard row(of: node) != nil else { return }
        replace(inside(node), with: [])
    }

    package mutating func toggle(_ node: Int, inside: Bool = false) {
        if isOpen(node), !inside {
            collapse(node)
        } else if isOpen(node), inside, allOpen(inside: node) {
            collapse(node, inside: true)
        } else {
            expand(node, inside: inside)
        }
    }

    /// Everything in a value is open.
    package func allOpen(inside node: Int) -> Bool {
        closed.next(from: node, before: Int(document.nodes[node].next)) == nil
    }

    package mutating func expandAll() {
        closed = Bits(count: document.nodes.count)
        runs = [Run(start: 0, end: document.nodes.count)]
        rowStarts = [0]
        rowCount = document.nodes.count
    }

    /// Everything closed but the root, so its keys or items show.
    package mutating func collapseAll() {
        closed = containers
        closed.clear(0)
        rebuild()
    }

    private mutating func rebuild() {
        runs = [Run(start: 0, end: 1)]
        rowStarts = [0]
        rowCount = 1
        if isOpen(0) { replace(inside(0), with: runs(inside: 0)) }
    }

    /// Opens everything holding a value, so it shows.
    package mutating func reveal(_ node: Int) {
        var chain: [Int] = []
        var n = node
        while let parent = document.parent(n) {
            chain.append(parent)
            n = parent
        }
        // The outermost closed one is the one whose rows change.
        guard let outer = chain.last(where: { closed[$0] }) else { return }
        for parent in chain { closed.clear(parent) }
        replace(inside(outer), with: runs(inside: outer))
    }

    /// Opens as much as reads at a glance: all of a small file, else as
    /// many levels as fit in `levelRows` rows (at least the root's).
    /// Looks only as deep as it opens, so a 5 GB file costs no more than a
    /// small one here.
    package mutating func expandToFit(allUpTo allRows: Int = 20_000, levelRows: Int = 2_000) {
        // With everything open, there's a row for each entry.
        if document.nodes.count <= allRows {
            expandAll()
            return
        }
        closed = containers
        var level = containers[0] ? [0] : []
        var rows = 1
        var first = true
        while !level.isEmpty {
            // Opening this level adds its children and closing brackets.
            let added = level.reduce(0) { $0 + document.count($1) + 1 }
            if !first, rows + added > levelRows { break }
            first = false
            rows += added
            for node in level { closed.clear(node) }
            // Full: nothing below can open, and listing ten million items to
            // find that out takes a while.
            if rows >= levelRows { break }
            level = level.flatMap { document.children(of: $0) }.filter { containers[$0] }
        }
        rebuild()
    }
}

/// A bit for each entry of a document.
package nonisolated struct Bits: Sendable {
    private var words: [UInt64]

    package init(count: Int) { words = Array(repeating: 0, count: count / 64 + 1) }

    package subscript(i: Int) -> Bool { words[i >> 6] & (1 << UInt64(i & 63)) != 0 }

    package mutating func set(_ i: Int) { words[i >> 6] |= 1 << UInt64(i & 63) }
    package mutating func clear(_ i: Int) { words[i >> 6] &= ~(1 << UInt64(i & 63)) }

    /// The bits of word `w` that fall in `range`.
    private func mask(_ w: Int, _ range: Range<Int>) -> UInt64 {
        let lo = max(range.lowerBound - w * 64, 0), hi = min(range.upperBound - w * 64, 64)
        guard lo < hi else { return 0 }
        let upper: UInt64 = hi == 64 ? ~0 : (1 << UInt64(hi)) - 1
        return upper & ~((1 << UInt64(lo)) - 1)
    }

    package mutating func clear(_ range: Range<Int>) {
        guard !range.isEmpty else { return }
        for w in (range.lowerBound >> 6)...((range.upperBound - 1) >> 6) { words[w] &= ~mask(w, range) }
    }

    /// Sets the bits in `range` that are set in `other`.
    package mutating func formUnion(_ other: Bits, in range: Range<Int>) {
        guard !range.isEmpty else { return }
        for w in (range.lowerBound >> 6)...((range.upperBound - 1) >> 6) { words[w] |= other.words[w] & mask(w, range) }
    }

    /// The first bit set at `from` or after, before `end`.
    package func next(from: Int, before end: Int) -> Int? {
        guard from < end else { return nil }
        var w = from >> 6
        var word = words[w] & ~((1 << UInt64(from & 63)) - 1)
        let lastWord = (end - 1) >> 6
        while true {
            if word != 0 {
                let i = w << 6 | word.trailingZeroBitCount
                return i < end ? i : nil
            }
            w += 1
            guard w <= lastWord else { return nil }
            word = words[w]
        }
    }
}

nonisolated extension Nodes {
    /// The table as a plain pointer, for loops over all of it.
    package func withNodes<R>(_ body: (UnsafePointer<JSONDocument.Node>) -> R) -> R { body(UnsafePointer(pointer)) }
}


/// Lists made once and shared by every copy of a folding.
nonisolated final class ChildLists: @unchecked Sendable {
    private var lists: [Int: [UInt32]] = [:]
    private let lock = NSLock()

    func list(for node: Int, make: () -> [UInt32]) -> [UInt32] {
        lock.lock()
        defer { lock.unlock() }
        if let list = lists[node] { return list }
        let list = make()
        lists[node] = list
        return list
    }
}

/// A pointer handed to work on other cores, each touching its own part.
struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

extension Bits {
    /// The words themselves, for filling in place.
    mutating func withWords<R>(_ body: (UnsafeMutableBufferPointer<UInt64>) -> R) -> R {
        words.withUnsafeMutableBufferPointer { body($0) }
    }
}

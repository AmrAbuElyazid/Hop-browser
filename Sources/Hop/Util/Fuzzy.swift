import Foundation

nonisolated enum Fuzzy {
    /// The least a match scores when `query` is in `text` as typed, letters together.
    static let substring = 10.0

    /// How well `query` matches `text`: 0 for not at all, higher is better.
    /// A substring beats scattered letters; the start of a word beats the middle.
    static func score(_ query: String, _ text: String) -> Double {
        score(query: bytes(query), text: bytes(text))
    }

    /// Lowercased UTF-8, the form matching works on; worth keeping for text
    /// that's searched again and again (history).
    /// Canonically composed first, so "café" typed either way matches.
    static func bytes(_ text: String) -> [UInt8] { Array(text.lowercased().precomposedStringWithCanonicalMapping.utf8) }

    static func score(query q: [UInt8], text t: [UInt8]) -> Double {
        guard !q.isEmpty, !t.isEmpty, q.count <= t.count else { return 0 }
        // A substring, found with the system's fast search.
        let found: Int? = t.withUnsafeBytes { (haystack: UnsafeRawBufferPointer) -> Int? in
            q.withUnsafeBytes { (needle: UnsafeRawBufferPointer) -> Int? in
                guard let start = haystack.baseAddress,
                      let hit = memmem(start, haystack.count, needle.baseAddress, needle.count) else { return nil }
                return start.distance(to: UnsafeRawPointer(hit))
            }
        }
        if let at = found {
            var score = substring
            if at == 0 {
                score += 6
            } else if !isWordByte(t[at - 1]) {
                score += 3
            }
            return score + Double(q.count) / Double(t.count)
        }
        // Every letter in order, with gaps.
        var index = 0
        var gaps = 0
        var previous = -1
        for byte in q {
            while index < t.count, t[index] != byte { index += 1 }
            guard index < t.count else { return 0 }
            if previous >= 0, index != previous + 1 { gaps += 1 }
            previous = index
            index += 1
        }
        return max(0.5, 5 - Double(gaps) * 0.6)
    }

    /// Letters and digits (and anything beyond ASCII, which is part of a word).
    private static func isWordByte(_ byte: UInt8) -> Bool {
        (byte >= 48 && byte <= 57) || (byte >= 97 && byte <= 122) || (byte >= 65 && byte <= 90) || byte >= 128
    }
}

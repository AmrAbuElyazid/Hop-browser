import Foundation

enum Fuzzy {
    /// How well `query` matches `text`: 0 for not at all, higher is better.
    /// A substring beats scattered letters; the start of a word beats the middle.
    static func score(_ query: String, _ text: String) -> Double {
        let q = query.lowercased()
        let t = text.lowercased()
        guard !q.isEmpty, !t.isEmpty else { return 0 }

        if let range = t.range(of: q) {
            var score = 10.0
            if range.lowerBound == t.startIndex {
                score += 6
            } else {
                let before = t[t.index(before: range.lowerBound)]
                if !before.isLetter && !before.isNumber { score += 3 }
            }
            return score + Double(q.count) / Double(t.count)
        }

        // Every letter in order, with gaps.
        var index = t.startIndex
        var gaps = 0
        var previous: String.Index?
        for character in q {
            guard let found = t[index...].firstIndex(of: character) else { return 0 }
            if let previous, t.index(after: previous) != found { gaps += 1 }
            previous = found
            index = t.index(after: found)
        }
        return max(0.5, 5 - Double(gaps) * 0.6)
    }
}

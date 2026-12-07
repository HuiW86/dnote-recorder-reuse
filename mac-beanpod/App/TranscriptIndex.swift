import Foundation

/// Per-sentence lookups for the transcript pane, computed once per render so each row is O(1).
/// Before #199 every row rescanned all sentences (current sentence, marks, "is current"), which made
/// opening 文字稿 on a long recording O(N²) on the main thread.
nonisolated struct TranscriptIndex {
    /// For each sentence, the start of the first sentence that starts strictly later (∞ for the last).
    let nextStart: [TimeInterval]
    /// Marks falling in each sentence, by sentence index; sentences without marks are absent.
    let marks: [Int: [TimeInterval]]
    private let starts: [TimeInterval]
    private let sorted: Bool

    init(starts: [TimeInterval], marks: [TimeInterval]) {
        self.starts = starts
        let sorted = zip(starts, starts.dropFirst()).allSatisfy { $0 <= $1 }
        self.sorted = sorted
        var next = [TimeInterval](repeating: .infinity, count: starts.count)
        if sorted {
            // Walk back: the next strictly later start is the one after this run of equal starts.
            var later = TimeInterval.infinity
            var i = starts.count - 1
            while i >= 0 {
                var j = i
                while j > 0, starts[j - 1] == starts[i] { j -= 1 }
                for k in j...i { next[k] = later }
                later = starts[j]
                i = j - 1
            }
        } else {
            // Hand-edited or odd data: keep the old semantics (first sentence in list order that starts later).
            for (i, s) in starts.enumerated() { next[i] = starts.first { $0 > s } ?? .infinity }
        }
        self.nextStart = next
        // Marks per sentence by binary search over the marks sorted once: O((N + M) log M), not O(N × M).
        // Each sentence takes [its start, next later start); the first sentence also takes earlier marks.
        var byRow: [Int: [TimeInterval]] = [:]
        if !marks.isEmpty, let first = starts.first {
            let order = marks.indices.sorted { (marks[$0], $0) < (marks[$1], $1) }
            let values = order.map { marks[$0] }
            func lowerBound(_ x: TimeInterval) -> Int {
                var lo = 0, hi = values.count
                while lo < hi { let mid = (lo + hi) / 2; if values[mid] < x { lo = mid + 1 } else { hi = mid } }
                return lo
            }
            for (i, s) in starts.enumerated() {
                let lo = s == first ? 0 : lowerBound(s)
                let hi = lowerBound(next[i])
                guard lo < hi else { continue }
                // Back in the order the marks were stored, as the old per-row filter returned them.
                byRow[i] = order[lo..<hi].sorted().map { marks[$0] }
            }
        }
        self.marks = byRow
    }

    /// The sentence being played at `time`: the last one starting at or before it (with a small lead).
    func current(at time: TimeInterval) -> Int? {
        let t = time + 0.05
        guard sorted else { return starts.lastIndex { $0 <= t } }
        // Binary search for the last start <= t.
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= t { lo = mid + 1 } else { hi = mid }
        }
        return lo == 0 ? nil : lo - 1
    }

    /// Whether `time` falls inside sentence `i` (from its start to the next later start).
    func contains(_ i: Int, time: TimeInterval) -> Bool {
        time >= starts[i] && time < nextStart[i]
    }
}

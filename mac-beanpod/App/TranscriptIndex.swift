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
        var byRow: [Int: [TimeInterval]] = [:]
        if !marks.isEmpty, let first = starts.first {
            for (i, s) in starts.enumerated() {
                let hits = marks.filter { ($0 >= s || s == first) && $0 < next[i] }
                if !hits.isEmpty { byRow[i] = hits }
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

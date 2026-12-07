/// A place in a line that may be a glossary term written wrong. Offsets count Unicode scalars,
/// as the Python twin's string indices do.
public struct RecallCandidate: Codable, Equatable, Hashable, Sendable {
    public enum Reason: String, Codable, Sendable, CaseIterable {
        /// An exact 常听错成.
        case alias
        /// The canonical ASCII word in another case.
        case letterCase
        /// A few letters off the canonical ASCII word.
        case spelling
        /// Han characters that sound like the canonical form.
        case pinyin
    }

    public var start: Int
    public var length: Int
    public var original: String
    public var canonical: String
    public var reason: Reason
    /// Lower is closer: 0 for an alias or a homophone.
    public var cost: Int

    public init(start: Int, length: Int, original: String, canonical: String, reason: Reason, cost: Int) {
        self.start = start
        self.length = length
        self.original = original
        self.canonical = canonical
        self.reason = reason
        self.cost = cost
    }
}

/// Offline candidate recall (ADR-015 items 3, 6 and 7). Finds candidates only and changes no
/// text: the AI adjudication or a person decides each one in context, so an ordinary word that
/// looks like a misheard form (供电 in 供电局) is a candidate too. The rules, which
/// client/glossary_recall.py follows character for character (T-M2-54):
///
/// - alias: an exact 常听错成, case kept; a Latin one must not continue a Latin word.
/// - pinyin: for a canonical form of 2 or more Han characters, each window of the same length
///   whose characters all have readings and that is not a canonical form, costing at most 1
///   (up to 3 characters) or n / 2 (4 or more): per character the cheapest pair of readings, 0
///   same, 1 a usual confusion, 2 one letter apart, 3 otherwise.
/// - letter case and spelling: for a canonical form that is one ASCII word, each ASCII word of
///   the line that is not a canonical form, in another case (cost 1) or, for 4 or more letters,
///   with the same first letter and at most length / 3 letter edits (cost 2 per edit).
///
/// Only terms with the ASR hint on take part. One candidate per place and term: the cheapest,
/// alias before case before spelling before pinyin; sorted by start, length, then term order.
public enum Recall {
    public static func candidates(in line: String, terms: [GlossaryTerm]) -> [RecallCandidate] {
        let text = Array(line.unicodeScalars)
        // As written (`Exact`), like the Python twin: no canonical equivalence (K and U+212A differ).
        let canonicals = Set(terms.map { Exact($0.canonical) })
        let words = asciiWords(text)
        var best: [Key: RecallCandidate] = [:]

        func add(_ index: Int, _ start: Int, _ length: Int, _ term: GlossaryTerm, _ reason: RecallCandidate.Reason,
                 _ cost: Int) {
            let key = Key(start: start, length: length, term: index)
            if let old = best[key], (old.cost, rank(old.reason)) <= (cost, rank(reason)) { return }
            best[key] = RecallCandidate(start: start, length: length, original: string(text[start..<start + length]),
                                        canonical: term.canonical, reason: reason, cost: cost)
        }

        for (index, term) in terms.enumerated() where term.asrHint && !term.canonical.isEmpty {
            let canonical = Array(term.canonical.unicodeScalars)
            var seen = Set<Exact>()
            for alias in term.aliases where !alias.text.isEmpty && !same(alias.text, term.canonical)
                && seen.insert(Exact(alias.text)).inserted {
                let a = Array(alias.text.unicodeScalars)
                for start in occurrences(of: a, in: text) {
                    let end = start + a.count
                    let inside = (isASCIIAlnum(a[0]) && start > 0 && isASCIIAlnum(text[start - 1]))
                        || (isASCIIAlnum(a[a.count - 1]) && end < text.count && isASCIIAlnum(text[end]))
                    if !inside { add(index, start, a.count, term, .alias, 0) }
                }
            }
            let n = canonical.count
            if n >= 2, canonical.allSatisfy({ Pinyin.readings[$0] != nil }), text.count >= n {
                let budget = n >= 4 ? max(1, n / 2) : 1
                for start in 0...(text.count - n) {
                    let window = Array(text[start..<start + n])
                    guard window.allSatisfy({ Pinyin.readings[$0] != nil }),
                          !canonicals.contains(Exact(window[...])) else { continue }
                    var cost = 0
                    for (a, b) in zip(window, canonical) {
                        cost += Pinyin.characterCost(a, b)
                        if cost > budget { break }
                    }
                    if cost <= budget { add(index, start, n, term, .pinyin, cost) }
                }
            }
            if !canonical.isEmpty, canonical.allSatisfy(isASCIIAlnum) {
                let lower = asciiLower(canonical)
                for (start, word) in words where !canonicals.contains(Exact(word[...])) {
                    let wordLower = asciiLower(word)
                    if wordLower == lower {
                        add(index, start, word.count, term, .letterCase, 1)
                    } else if canonical.count >= 4, wordLower[0] == lower[0] {
                        let edits = editDistance(wordLower, lower)
                        if edits <= canonical.count / 3 { add(index, start, word.count, term, .spelling, 2 * edits) }
                    }
                }
            }
        }
        return best.sorted { $0.key < $1.key }.map(\.value)
    }

    private struct Key: Hashable, Comparable {
        var start: Int
        var length: Int
        var term: Int

        static func < (a: Key, b: Key) -> Bool { (a.start, a.length, a.term) < (b.start, b.length, b.term) }
    }

    private static func rank(_ reason: RecallCandidate.Reason) -> Int {
        RecallCandidate.Reason.allCases.firstIndex(of: reason)!
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var s = String.UnicodeScalarView()
        s.append(contentsOf: scalars)
        return String(s)
    }

    private static func isASCIIAlnum(_ s: Unicode.Scalar) -> Bool {
        s.isASCII && (("a"..."z").contains(s) || ("A"..."Z").contains(s) || ("0"..."9").contains(s))
    }

    private static func asciiLower(_ word: [Unicode.Scalar]) -> [Unicode.Scalar] {
        word.map { ("A"..."Z").contains($0) ? Unicode.Scalar($0.value + 32)! : $0 }
    }

    /// Maximal runs of ASCII letters and digits, with their start.
    private static func asciiWords(_ text: [Unicode.Scalar]) -> [(Int, [Unicode.Scalar])] {
        var words: [(Int, [Unicode.Scalar])] = []
        var i = 0
        while i < text.count {
            guard isASCIIAlnum(text[i]) else {
                i += 1
                continue
            }
            let start = i
            while i < text.count, isASCIIAlnum(text[i]) { i += 1 }
            words.append((start, Array(text[start..<i])))
        }
        return words
    }

    /// Every start of `needle` in `text`, overlapping ones included.
    private static func occurrences(of needle: [Unicode.Scalar], in text: [Unicode.Scalar]) -> [Int] {
        guard !needle.isEmpty, needle.count <= text.count else { return [] }
        return (0...(text.count - needle.count)).filter { text[$0..<$0 + needle.count].elementsEqual(needle) }
    }
}

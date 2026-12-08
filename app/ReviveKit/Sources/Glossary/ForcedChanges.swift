import Foundation

/// One stretch force-replacement changed: `canonical` now stands at `start` (Unicode scalars)
/// where `alias` stood in the text before any replacement. Usually one misheard form and its
/// term; when a later form matched across an earlier replacement, the two are one change, and
/// `alias` is the whole original stretch, so putting it back restores the text exactly.
/// `sources` are the misheard forms (as in the glossary) whose replacements made it, for
/// counting a rejection of each when it is undone.
public struct ForcedChange: Equatable, Sendable {
    public var start: Int
    public var alias: String
    public var canonical: String
    public var sources: [String]

    public init(start: Int, alias: String, canonical: String, sources: [String]? = nil) {
        self.start = start
        self.alias = alias
        self.canonical = canonical
        self.sources = sources ?? [alias]
    }

    public static func == (a: ForcedChange, b: ForcedChange) -> Bool {
        a.start == b.start && same(a.alias, b.alias) && same(a.canonical, b.canonical)
            && a.sources.count == b.sources.count && zip(a.sources, b.sources).allSatisfy { same($0, $1) }
    }
}

extension Glossary {
    /// `applyForced(to:)` and where it changed the text, so each change can be recorded as an
    /// automatic change and undone (prd.md §5.16; undoing counts against each source alias,
    /// `recordRejection`). The text is always exactly what `applyForced` returns: every step
    /// replaces the very matches Foundation finds (canonically equivalent forms included, as
    /// `replacingOccurrences` matches them), so the text and the record come from one match.
    /// Changes that touch one another are one change with the original stretch they replaced.
    /// Should a step's result ever differ from Foundation's own replacement, nothing is listed
    /// rather than something wrong.
    public func applyForcedTracked(to text: String) -> (text: String, changes: [ForcedChange]) {
        // Stretches of the current text that differ from the original: where, and what was there.
        struct Span {
            var start: Int
            var length: Int
            var original: [Unicode.Scalar]
            var sources: [String]
        }
        var current = text
        var spans: [Span] = []
        var tracked = true
        for (alias, canonical) in forcedAliases {
            let next = current.replacingOccurrences(of: alias.text, with: canonical)
            defer { current = next }
            guard tracked else { continue }
            let scalars = Array(current.unicodeScalars)
            let replacement = Array(canonical.unicodeScalars)
            // The matches `replacingOccurrences` makes, in scalar offsets.
            var hits: [Range<Int>] = []
            var search = current.startIndex..<current.endIndex
            while let found = current.range(of: alias.text, options: [], range: search), !found.isEmpty {
                let lo = current.unicodeScalars.distance(from: current.unicodeScalars.startIndex, to: found.lowerBound)
                let hi = current.unicodeScalars.distance(from: current.unicodeScalars.startIndex, to: found.upperBound)
                hits.append(lo..<hi)
                search = found.upperBound..<current.endIndex
            }
            var literal = String.UnicodeScalarView()
            var cursor = 0
            for hit in hits {
                literal.append(contentsOf: scalars[cursor..<hit.lowerBound])
                literal.append(contentsOf: replacement)
                cursor = hit.upperBound
            }
            literal.append(contentsOf: scalars[cursor...])
            guard same(String(literal), next) else {
                tracked = false
                spans = []
                continue
            }
            guard !hits.isEmpty else { continue }
            // Hits and earlier spans, grouped where they overlap; each group becomes one span.
            var items = hits.map { (lo: $0.lowerBound, hi: $0.upperBound, span: Int?.none) }
            items += spans.indices.map { (lo: spans[$0].start, hi: spans[$0].start + spans[$0].length, span: Optional($0)) }
            items.sort { $0.lo < $1.lo }
            var groups: [(lo: Int, hi: Int, delta: Int, spans: [Int])] = []
            for item in items {
                let delta = item.span == nil ? replacement.count - (item.hi - item.lo) : 0
                if let last = groups.last, item.lo < last.hi {
                    groups[groups.count - 1].hi = max(last.hi, item.hi)
                    groups[groups.count - 1].delta += delta
                    if let s = item.span { groups[groups.count - 1].spans.append(s) }
                } else {
                    groups.append((item.lo, item.hi, delta, item.span.map { [$0] } ?? []))
                }
            }
            var newSpans: [Span] = []
            var shift = 0
            for group in groups {
                let hitInGroup = hits.contains { $0.lowerBound >= group.lo && $0.upperBound <= group.hi }
                var original: [Unicode.Scalar] = []
                var sources: [String] = []
                var at = group.lo
                for s in group.spans.sorted(by: { spans[$0].start < spans[$1].start }) {
                    original += scalars[at..<spans[s].start]
                    original += spans[s].original
                    sources += spans[s].sources
                    at = spans[s].start + spans[s].length
                }
                original += scalars[at..<group.hi]
                if hitInGroup && !sources.contains(where: { same($0, alias.text) }) { sources.append(alias.text) }
                newSpans.append(Span(start: group.lo + shift, length: group.hi - group.lo + group.delta,
                                     original: original, sources: sources))
                shift += group.delta
            }
            spans = newSpans
        }
        let final = Array(current.unicodeScalars)
        let changes = spans.compactMap { span -> ForcedChange? in
            let now = final[span.start..<span.start + span.length]
            guard !now.elementsEqual(span.original) else { return nil }
            var alias = String.UnicodeScalarView(), canonical = String.UnicodeScalarView()
            alias.append(contentsOf: span.original)
            canonical.append(contentsOf: now)
            return ForcedChange(start: span.start, alias: String(alias), canonical: String(canonical),
                                sources: span.sources)
        }
        return (current, changes)
    }
}

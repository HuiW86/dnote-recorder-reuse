import Foundation

/// One stretch force-replacement changed: `canonical` now stands at `start` (Unicode scalars)
/// where `alias` stood in the text before any replacement. Usually one misheard form and its
/// term; when a later form matched across an earlier replacement, the two are one change, and
/// `alias` is the whole original stretch, so putting it back restores the text exactly.
public struct ForcedChange: Equatable, Sendable {
    public var start: Int
    public var alias: String
    public var canonical: String

    public init(start: Int, alias: String, canonical: String) {
        self.start = start
        self.alias = alias
        self.canonical = canonical
    }

    public static func == (a: ForcedChange, b: ForcedChange) -> Bool {
        a.start == b.start && same(a.alias, b.alias) && same(a.canonical, b.canonical)
    }
}

extension Glossary {
    /// `applyForced(to:)` and where it changed the text, so each change can be recorded as an
    /// automatic change and undone (prd.md §5.16; undoing counts against the alias,
    /// `recordRejection`). The text is always exactly what `applyForced` returns. Changes that
    /// touch one another are one change with the original stretch they replaced. If Foundation's
    /// replacement ever differs from a literal one on this text (canonically equivalent forms),
    /// no change is listed at all rather than a wrong one.
    public func applyForcedTracked(to text: String) -> (text: String, changes: [ForcedChange]) {
        // Stretches of the current text that differ from the original: where, and what was there.
        struct Span {
            var start: Int
            var length: Int
            var original: [Unicode.Scalar]
        }
        var current = text
        var spans: [Span] = []
        var tracked = true
        for (alias, canonical) in forcedAliases {
            let next = current.replacingOccurrences(of: alias.text, with: canonical)
            defer { current = next }
            guard tracked else { continue }
            let scalars = Array(current.unicodeScalars)
            let needle = Array(alias.text.unicodeScalars)
            let replacement = Array(canonical.unicodeScalars)
            var hits: [Int] = []
            var i = 0
            while i + needle.count <= scalars.count {
                if scalars[i..<i + needle.count].elementsEqual(needle) {
                    hits.append(i)
                    i += needle.count
                } else {
                    i += 1
                }
            }
            var literal = String.UnicodeScalarView()
            var cursor = 0
            for hit in hits {
                literal.append(contentsOf: scalars[cursor..<hit])
                literal.append(contentsOf: replacement)
                cursor = hit + needle.count
            }
            literal.append(contentsOf: scalars[cursor...])
            guard same(String(literal), next) else {
                tracked = false
                spans = []
                continue
            }
            guard !hits.isEmpty else { continue }
            let delta = replacement.count - needle.count
            // Hits and earlier spans, grouped where they overlap; each group becomes one span.
            var items = hits.map { (lo: $0, hi: $0 + needle.count, span: Int?.none) }
            items += spans.indices.map { (lo: spans[$0].start, hi: spans[$0].start + spans[$0].length, span: Optional($0)) }
            items.sort { $0.lo < $1.lo }
            var groups: [(lo: Int, hi: Int, hits: Int, spans: [Int])] = []
            for item in items {
                if let last = groups.last, item.lo < last.hi {
                    groups[groups.count - 1].hi = max(last.hi, item.hi)
                    if let s = item.span { groups[groups.count - 1].spans.append(s) } else { groups[groups.count - 1].hits += 1 }
                } else {
                    groups.append((item.lo, item.hi, item.span == nil ? 1 : 0, item.span.map { [$0] } ?? []))
                }
            }
            var newSpans: [Span] = []
            var hitsBefore = 0
            for group in groups {
                var original: [Unicode.Scalar] = []
                var at = group.lo
                for s in group.spans.sorted(by: { spans[$0].start < spans[$1].start }) {
                    original += scalars[at..<spans[s].start]
                    original += spans[s].original
                    at = spans[s].start + spans[s].length
                }
                original += scalars[at..<group.hi]
                newSpans.append(Span(start: group.lo + hitsBefore * delta,
                                     length: group.hi - group.lo + group.hits * delta, original: original))
                hitsBefore += group.hits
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
            return ForcedChange(start: span.start, alias: String(alias), canonical: String(canonical))
        }
        return (current, changes)
    }
}

import Foundation

/// One force-replacement in a text: `canonical` now stands at `start` (Unicode scalars) where
/// the misheard form `alias` was.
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
    /// `recordRejection`). The text is always exactly what `applyForced` returns. A change that
    /// a later alias rewrote again is not listed (putting back its alias would not give back the
    /// text before), and if Foundation's replacement ever differs from a literal one on this
    /// text (canonically equivalent forms), no change is listed for it at all.
    public func applyForcedTracked(to text: String) -> (text: String, changes: [ForcedChange]) {
        var current = text
        var changes: [ForcedChange] = []
        var tracked = true
        for (alias, canonical) in forcedAliases {
            let next = current.replacingOccurrences(of: alias.text, with: canonical)
            guard tracked else {
                current = next
                continue
            }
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
                changes = []
                current = next
                continue
            }
            if !hits.isEmpty {
                let delta = replacement.count - needle.count
                // Earlier changes move past the new hits. A hit that cuts into an earlier change
                // drops both: putting back either alias would not give back the text before.
                var cut = Set<Int>()
                changes = changes.compactMap { change in
                    let range = change.start..<change.start + change.canonical.unicodeScalars.count
                    var shift = 0
                    var keep = true
                    for hit in hits {
                        if (hit..<hit + needle.count).overlaps(range) {
                            cut.insert(hit)
                            keep = false
                        }
                        if hit < range.lowerBound { shift += delta }
                    }
                    guard keep else { return nil }
                    var moved = change
                    moved.start += shift
                    return moved
                }
                for (n, hit) in hits.enumerated() where !cut.contains(hit) {
                    changes.append(ForcedChange(start: hit + n * delta, alias: alias.text, canonical: canonical))
                }
            }
            current = next
        }
        return (current, changes.sorted { $0.start < $1.start })
    }
}

// Equality and hashing of the public value types compare text as written (Unicode scalars, see
// `Exact`), not by Swift's canonical equivalence, so two glossaries that would replace text
// differently are never equal (prd.md §5.15 「按原样」). The synthesized versions would use
// `String.==`; these list every stored property instead.

func same(_ a: String?, _ b: String?) -> Bool {
    switch (a, b) {
    case let (a?, b?): same(a, b)
    case (nil, nil): true
    default: false
    }
}

func same(_ a: [String], _ b: [String]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { same($0, $1) }
}

extension Hasher {
    mutating func combineExact(_ text: String) {
        combine(Exact(text))
    }
}

extension GlossaryAlias {
    public static func == (a: Self, b: Self) -> Bool {
        same(a.text, b.text) && a.source == b.source && a.forceReplace == b.forceReplace && a.position == b.position
            && a.rejectedCount == b.rejectedCount && a.createdAt == b.createdAt
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combineExact(text)
        hasher.combine(source)
        hasher.combine(forceReplace)
        hasher.combine(position)
        hasher.combine(rejectedCount)
        hasher.combine(createdAt)
    }
}

extension GlossaryTerm {
    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && same(a.canonical, b.canonical) && a.kind == b.kind && same(a.note, b.note)
            && a.source == b.source && same(a.pack, b.pack) && a.asrHint == b.asrHint
            && a.confirmedCount == b.confirmedCount && a.createdAt == b.createdAt && a.updatedAt == b.updatedAt
            && a.aliases == b.aliases
    }
}

extension GlossaryPack {
    public static func == (a: Self, b: Self) -> Bool {
        same(a.name, b.name) && a.entries == b.entries
    }
}

extension GlossaryPack.Entry {
    public static func == (a: Self, b: Self) -> Bool {
        same(a.term, b.term) && a.kind == b.kind && same(a.misheardAs, b.misheardAs) && same(a.note, b.note)
    }
}

extension PackImport.Conflict {
    public static func == (a: Self, b: Self) -> Bool {
        same(a.alias, b.alias) && same(a.local, b.local) && same(a.pack, b.pack)
    }
}

extension RecallCandidate {
    public static func == (a: Self, b: Self) -> Bool {
        a.start == b.start && a.length == b.length && same(a.original, b.original) && same(a.canonical, b.canonical)
            && a.reason == b.reason && a.cost == b.cost
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(start)
        hasher.combine(length)
        hasher.combineExact(original)
        hasher.combineExact(canonical)
        hasher.combine(reason)
        hasher.combine(cost)
    }
}

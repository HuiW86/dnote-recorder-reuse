import Foundation

// The term and name glossary of X23 (ADR-015, prd.md §5.15). Foundation only and offline: the
// iPhone app, ReviveMac and mac-beanpod share it, and it may not import 闻笺's other modules
// (scripts/check-m1-rules.sh). Storage lives elsewhere (Library for the iPhone and ReviveMac,
// mac-beanpod's own JSON library); this module holds the rules.

/// A person's name or form of address, or any other term (product, organisation, jargon).
public enum TermKind: String, Codable, Sendable, CaseIterable {
    case person, term
}

/// Where a term or a misheard form came from (prd.md §5.15).
public enum EntrySource: String, Codable, Sendable, CaseIterable {
    /// Learned when the user corrected a sentence.
    case learned
    /// Added by hand in settings.
    case manual
    /// From a glossary pack (§5.17).
    case imported
    /// Migrated from the old 纠错词库 (`correction`, mac-beanpod's `vocabulary`).
    case legacy
}

/// A form the recogniser often writes instead of a term (常听错成).
public struct GlossaryAlias: Codable, Equatable, Hashable, Sendable {
    /// As written: case, width and length are kept.
    public var text: String
    public var source: EntrySource
    /// 「强制替换」: replaced by the term's canonical form before a transcript is stored.
    public var forceReplace: Bool
    /// Order of force-replacement, smallest first. Only meaningful while `forceReplace` is on.
    public var position: Int
    /// How often an automatic change of this alias was undone; at 2 `forceReplace` goes off.
    public var rejectedCount: Int
    public var createdAt: Date

    public init(text: String, source: EntrySource, forceReplace: Bool = false, position: Int = 0,
                rejectedCount: Int = 0, createdAt: Date) {
        self.text = text
        self.source = source
        self.forceReplace = forceReplace
        self.position = position
        self.rejectedCount = rejectedCount
        self.createdAt = createdAt
    }
}

public struct GlossaryTerm: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// The right form, as written. Unique in a glossary.
    public var canonical: String
    public var kind: TermKind
    /// One line that tells similar terms apart for the AI adjudication.
    public var note: String?
    public var source: EntrySource
    /// The pack it was imported from.
    public var pack: String?
    /// 「ASR 热词提示」: given to the recogniser as a hint and used by offline recall.
    public var asrHint: Bool
    public var confirmedCount: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var aliases: [GlossaryAlias]

    public init(id: UUID = UUID(), canonical: String, kind: TermKind, note: String? = nil, source: EntrySource,
                pack: String? = nil, asrHint: Bool = true, confirmedCount: Int = 0, createdAt: Date,
                updatedAt: Date? = nil, aliases: [GlossaryAlias] = []) {
        self.id = id
        self.canonical = canonical
        self.kind = kind
        self.note = note
        self.source = source
        self.pack = pack
        self.asrHint = asrHint
        self.confirmedCount = confirmedCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.aliases = aliases
    }
}

/// The rejections after which an alias stops being force-replaced (prd.md §5.15).
public let rejectionsToStopForcing = 2

/// A whole glossary and the rules of prd.md §5.15: one term per canonical form, one term per
/// misheard form, force-replacement in `position` order. Every change goes through these
/// methods, so storage only has to save `terms`.
public struct Glossary: Equatable, Sendable {
    public internal(set) var terms: [GlossaryTerm]

    /// Fails when two terms share a canonical form or an alias belongs to two terms.
    public init(terms: [GlossaryTerm]) throws {
        var canonicals = Set<String>(), aliases = Set<String>()
        for term in terms {
            guard !term.canonical.isEmpty else { throw GlossaryError.emptyText }
            guard canonicals.insert(term.canonical).inserted else { throw GlossaryError.duplicateTerm(term.canonical) }
            for alias in term.aliases {
                guard !alias.text.isEmpty else { throw GlossaryError.emptyText }
                guard aliases.insert(alias.text).inserted else { throw GlossaryError.duplicateAlias(alias.text) }
            }
        }
        self.terms = terms
    }

    public init() {
        terms = []
    }

    public func term(canonical: String) -> GlossaryTerm? {
        terms.first { $0.canonical == canonical }
    }

    /// The term the misheard form `text` belongs to.
    public func owner(ofAlias text: String) -> GlossaryTerm? {
        terms.first { $0.aliases.contains { $0.text == text } }
    }

    /// Terms whose canonical form differs from `canonical` only in case or width: the app asks
    /// whether to merge them (prd.md §5.15); they are never merged on their own.
    public func similar(to canonical: String) -> [GlossaryTerm] {
        let key = Self.looseKey(canonical)
        return terms.filter { $0.canonical != canonical && Self.looseKey($0.canonical) == key }
    }

    /// Case and width folded: NFKC turns full-width letters and digits into half-width ones.
    static func looseKey(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased()
    }

    // MARK: force-replacement

    /// The force-replaced aliases in the order they are applied.
    public var forcedAliases: [(alias: GlossaryAlias, canonical: String)] {
        var list: [(alias: GlossaryAlias, canonical: String, order: Int)] = []
        for term in terms {
            for alias in term.aliases where alias.forceReplace {
                list.append((alias, term.canonical, list.count))
            }
        }
        return list.sorted { ($0.alias.position, $0.order) < ($1.alias.position, $1.order) }
            .map { ($0.alias, $0.canonical) }
    }

    /// `text` with every force-replaced alias replaced by its canonical form, one after another
    /// in `position` order, as the old 纠错词库 did (`Correction.apply`, `Pipeline.applyVocabulary`).
    public func applyForced(to text: String) -> String {
        forcedAliases.reduce(text) { $0.replacingOccurrences(of: $1.alias.text, with: $1.canonical) }
    }

    /// The position a new force-replaced alias `text` takes: before the first one that is
    /// shorter, so longer forms are replaced first (prd.md §5.15).
    func insertionPosition(for text: String) -> Int {
        let forced = forcedAliases
        return forced.first { $0.alias.text.count < text.count }?.alias.position
            ?? (forced.map(\.alias.position).max().map { $0 + 1 } ?? 0)
    }

    /// Makes room at `position`: every force-replaced alias at or after it moves one down.
    private mutating func shiftForced(from position: Int) {
        for t in terms.indices {
            for a in terms[t].aliases.indices where terms[t].aliases[a].forceReplace
                && terms[t].aliases[a].position >= position {
                terms[t].aliases[a].position += 1
            }
        }
    }

    // MARK: changes

    /// Adds a term by hand (settings). A force-replaced alias takes its place by length.
    @discardableResult
    public mutating func addTerm(canonical: String, kind: TermKind, note: String? = nil, source: EntrySource = .manual,
                                 pack: String? = nil, aliases: [(text: String, forceReplace: Bool)] = [], now: Date,
                                 id: UUID = UUID()) throws -> GlossaryTerm {
        guard !canonical.isEmpty else { throw GlossaryError.emptyText }
        guard term(canonical: canonical) == nil else { throw GlossaryError.duplicateTerm(canonical) }
        terms.append(GlossaryTerm(id: id, canonical: canonical, kind: kind, note: note, source: source, pack: pack,
                                  createdAt: now))
        for alias in aliases {
            try addAlias(alias.text, to: canonical, source: source, forceReplace: alias.forceReplace, now: now)
        }
        return term(canonical: canonical)!
    }

    /// Adds `text` as a misheard form of the term `canonical`. Fails if it already belongs to a
    /// term; use `learn` or `retarget` to move one.
    public mutating func addAlias(_ text: String, to canonical: String, source: EntrySource, forceReplace: Bool,
                                  now: Date) throws {
        guard !text.isEmpty else { throw GlossaryError.emptyText }
        guard text != canonical else { throw GlossaryError.aliasIsCanonical(text) }
        guard owner(ofAlias: text) == nil else { throw GlossaryError.duplicateAlias(text) }
        guard let t = terms.firstIndex(where: { $0.canonical == canonical }) else {
            throw GlossaryError.noSuchTerm(canonical)
        }
        var position = 0
        if forceReplace {
            position = insertionPosition(for: text)
            shiftForced(from: position)
        }
        terms[t].aliases.append(GlossaryAlias(text: text, source: source, forceReplace: forceReplace,
                                              position: position, createdAt: now))
        terms[t].updatedAt = now
    }

    /// What the user taught by correcting one sentence (`Correction.between` found `wrong` →
    /// `right`): `wrong` becomes a learned alias of `right`, never force-replaced, only a hint
    /// and a candidate. A term for `right` is created if there is none. If `wrong` belonged to
    /// another term it moves, and its force-replacement goes off whatever it was (prd.md §5.15).
    public mutating func learn(wrong: String, right: String, now: Date, id: UUID = UUID()) throws {
        guard !wrong.isEmpty, !right.isEmpty else { throw GlossaryError.emptyText }
        guard wrong != right else { return }
        if term(canonical: right) == nil {
            try addTerm(canonical: right, kind: .term, source: .learned, now: now, id: id)
        }
        if let old = owner(ofAlias: wrong) {
            if old.canonical == right { return }
            removeAlias(wrong, now: now)
        }
        try addAlias(wrong, to: right, source: .learned, forceReplace: false, now: now)
    }

    /// The user pointed an alias at another term in settings: it moves with its switches and
    /// source as they are (prd.md §5.15). The target term must exist.
    public mutating func retarget(alias text: String, to canonical: String, now: Date) throws {
        guard let old = owner(ofAlias: text) else { throw GlossaryError.noSuchAlias(text) }
        guard old.canonical != canonical else { return }
        guard text != canonical else { throw GlossaryError.aliasIsCanonical(text) }
        guard let to = terms.firstIndex(where: { $0.canonical == canonical }) else {
            throw GlossaryError.noSuchTerm(canonical)
        }
        let from = terms.firstIndex { $0.id == old.id }!
        let a = terms[from].aliases.firstIndex { $0.text == text }!
        let alias = terms[from].aliases.remove(at: a)
        terms[from].updatedAt = now
        terms[to].aliases.append(alias)
        terms[to].updatedAt = now
    }

    public mutating func removeAlias(_ text: String, now: Date) {
        for t in terms.indices {
            if let a = terms[t].aliases.firstIndex(where: { $0.text == text }) {
                terms[t].aliases.remove(at: a)
                terms[t].updatedAt = now
            }
        }
    }

    public mutating func removeTerm(canonical: String) {
        terms.removeAll { $0.canonical == canonical }
    }

    /// Turns force-replacement of an alias on (taking its place by length) or off.
    public mutating func setForceReplace(_ on: Bool, alias text: String, now: Date) throws {
        guard let owner = owner(ofAlias: text) else { throw GlossaryError.noSuchAlias(text) }
        let t = terms.firstIndex { $0.id == owner.id }!
        let a = terms[t].aliases.firstIndex { $0.text == text }!
        guard terms[t].aliases[a].forceReplace != on else { return }
        if on {
            let position = insertionPosition(for: text)
            shiftForced(from: position)
            terms[t].aliases[a].position = position
        }
        terms[t].aliases[a].forceReplace = on
        terms[t].updatedAt = now
    }

    /// An automatic change of this alias was undone. The second time, force-replacement goes off.
    public mutating func recordRejection(alias text: String, now: Date) throws {
        guard let owner = owner(ofAlias: text) else { throw GlossaryError.noSuchAlias(text) }
        let t = terms.firstIndex { $0.id == owner.id }!
        let a = terms[t].aliases.firstIndex { $0.text == text }!
        terms[t].aliases[a].rejectedCount += 1
        if terms[t].aliases[a].rejectedCount >= rejectionsToStopForcing {
            terms[t].aliases[a].forceReplace = false
        }
        terms[t].updatedAt = now
    }

    /// The user confirmed this term's spelling at one place (a review item or 「原词无误」).
    public mutating func recordConfirmation(canonical: String, now: Date) throws {
        guard let t = terms.firstIndex(where: { $0.canonical == canonical }) else {
            throw GlossaryError.noSuchTerm(canonical)
        }
        terms[t].confirmedCount += 1
        terms[t].updatedAt = now
    }

    public mutating func update(canonical: String, kind: TermKind? = nil, note: String?? = nil, asrHint: Bool? = nil,
                                now: Date) throws {
        guard let t = terms.firstIndex(where: { $0.canonical == canonical }) else {
            throw GlossaryError.noSuchTerm(canonical)
        }
        if let kind { terms[t].kind = kind }
        if let note { terms[t].note = note }
        if let asrHint { terms[t].asrHint = asrHint }
        terms[t].updatedAt = now
    }

    // MARK: migration from the old 纠错词库

    /// The iPhone's `correction` rows (prd.md §5.15): each `wrong` becomes a legacy alias of the
    /// term `right`, force-replaced, in the order `Correction.apply` uses — `wrong` longest
    /// first, ties in the order given. Give the rows in the order `Correction.apply` receives
    /// them, and `applyForced` returns exactly what `Correction.apply` did.
    public static func migrating(corrections rows: [(wrong: String, right: String, createdAt: Date)],
                                 now: Date, makeID: () -> UUID = UUID.init) throws -> Glossary {
        // The same sort as Correction.apply, on the same input, so ties keep the same order.
        let ordered = rows.sorted { $0.wrong.count > $1.wrong.count }
        return try migrating(ordered, now: now, makeID: makeID)
    }

    /// mac-beanpod's `vocabulary`, replaced one after another in list order
    /// (`Pipeline.applyVocabulary`): positions follow the list.
    public static func migrating(vocabulary rows: [(wrong: String, right: String)], now: Date,
                                 makeID: () -> UUID = UUID.init) throws -> Glossary {
        try migrating(rows.map { ($0.wrong, $0.right, now) }, now: now, makeID: makeID)
    }

    private static func migrating(_ ordered: [(wrong: String, right: String, createdAt: Date)], now: Date,
                                  makeID: () -> UUID) throws -> Glossary {
        var glossary = Glossary()
        var index: [String: Int] = [:]
        for (position, row) in ordered.enumerated() {
            guard !row.wrong.isEmpty, !row.right.isEmpty else { throw GlossaryError.emptyText }
            guard glossary.owner(ofAlias: row.wrong) == nil else { throw GlossaryError.duplicateAlias(row.wrong) }
            let t: Int
            if let i = index[row.right] {
                t = i
            } else {
                t = glossary.terms.count
                index[row.right] = t
                glossary.terms.append(GlossaryTerm(id: makeID(), canonical: row.right, kind: .term, source: .legacy,
                                                   createdAt: row.createdAt, updatedAt: now))
            }
            glossary.terms[t].aliases.append(GlossaryAlias(text: row.wrong, source: .legacy, forceReplace: true,
                                                           position: position, createdAt: row.createdAt))
        }
        return glossary
    }
}

public enum GlossaryError: Error, Equatable, Sendable {
    case emptyText
    case duplicateTerm(String)
    case duplicateAlias(String)
    case aliasIsCanonical(String)
    case noSuchTerm(String)
    case noSuchAlias(String)
}

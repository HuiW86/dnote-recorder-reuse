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

    /// 已确认词条 (ADR-015 item 8, prd.md §5.15): a term whose spelling someone chose on purpose.
    /// Either the user confirmed it at least once (`confirmedCount > 0`), or the user put it in:
    /// added by hand or imported from a pack. A term from an automatic step is not confirmed until
    /// the user confirms it: `learned` (`Correction.between` guessed where the change was) and
    /// `legacy` (the old 纠错词库 learned its rows the same way). A legacy alias still replaces
    /// what it replaced before (`forceReplace`); only new AI changes to such a term wait for a
    /// person. Only a confirmed term may be written into a transcript by the AI adjudication
    /// without a person looking (`TermCorrector`).
    public var isConfirmed: Bool {
        if confirmedCount > 0 { return true }
        switch source {
        case .manual, .imported: return true
        case .learned, .legacy: return false
        }
    }
}

/// The rejections after which an alias stops being force-replaced (prd.md §5.15).
public let rejectionsToStopForcing = 2

/// Text compared as written (prd.md §5.15 「按原样」): the same Unicode scalars, not Swift's
/// canonical equivalence, so a composed é and e + U+0301 are different forms, as they were as
/// rows of the old `correction` table, and as client/glossary_recall.py compares them.
struct Exact: Hashable {
    let scalars: [UInt32]

    init(_ text: String) {
        scalars = text.unicodeScalars.map(\.value)
    }

    init(_ scalars: ArraySlice<Unicode.Scalar>) {
        self.scalars = scalars.map(\.value)
    }
}

func same(_ a: String, _ b: String) -> Bool {
    a.unicodeScalars.elementsEqual(b.unicodeScalars)
}

/// A whole glossary and the rules of prd.md §5.15: one term per id, per canonical form and per
/// misheard form, force-replacement in `position` order with no two at the same position. Every
/// change goes through these methods, so storage only has to save `terms`. A method that throws
/// leaves the glossary as it was.
public struct Glossary: Equatable, Sendable {
    public internal(set) var terms: [GlossaryTerm]

    /// Checks what the methods keep: unique ids, canonical forms and misheard forms (as written),
    /// nothing empty, and distinct positions among force-replaced forms.
    public init(terms: [GlossaryTerm]) throws {
        var ids = Set<UUID>(), canonicals = Set<Exact>(), aliases = Set<Exact>(), positions = Set<Int>()
        for term in terms {
            guard !term.canonical.isEmpty else { throw GlossaryError.emptyText }
            guard ids.insert(term.id).inserted else { throw GlossaryError.duplicateID(term.id) }
            guard canonicals.insert(Exact(term.canonical)).inserted else {
                throw GlossaryError.duplicateTerm(term.canonical)
            }
            for alias in term.aliases {
                guard !alias.text.isEmpty else { throw GlossaryError.emptyText }
                guard aliases.insert(Exact(alias.text)).inserted else { throw GlossaryError.duplicateAlias(alias.text) }
                if alias.forceReplace, !positions.insert(alias.position).inserted {
                    throw GlossaryError.duplicatePosition(alias.position)
                }
            }
        }
        self.terms = terms
    }

    public init() {
        terms = []
    }

    public func term(canonical: String) -> GlossaryTerm? {
        termIndex(canonical).map { terms[$0] }
    }

    /// The term the misheard form `text` belongs to.
    public func owner(ofAlias text: String) -> GlossaryTerm? {
        aliasIndex(text).map { terms[$0.term] }
    }

    func termIndex(_ canonical: String) -> Int? {
        terms.firstIndex { same($0.canonical, canonical) }
    }

    func aliasIndex(_ text: String) -> (term: Int, alias: Int)? {
        for t in terms.indices {
            if let a = terms[t].aliases.firstIndex(where: { same($0.text, text) }) { return (t, a) }
        }
        return nil
    }

    /// Terms whose canonical form differs from `canonical` only in case or width: the app asks
    /// whether to merge them (prd.md §5.15); they are never merged on their own.
    public func similar(to canonical: String) -> [GlossaryTerm] {
        let key = Self.looseKey(canonical)
        return terms.filter { !same($0.canonical, canonical) && Self.looseKey($0.canonical) == key }
    }

    /// Case and width folded: NFKC turns full-width letters and digits into half-width ones.
    static func looseKey(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.lowercased()
    }

    // MARK: force-replacement

    /// The force-replaced aliases in the order they are applied.
    public var forcedAliases: [(alias: GlossaryAlias, canonical: String)] {
        forcedIndices.map { (terms[$0.term].aliases[$0.alias], terms[$0.term].canonical) }
    }

    /// Positions are distinct (`init(terms:)` and every method keep them so); ties are not
    /// possible, so the order never depends on the order terms were loaded in.
    private var forcedIndices: [(term: Int, alias: Int)] {
        var list: [(term: Int, alias: Int)] = []
        for t in terms.indices {
            for a in terms[t].aliases.indices where terms[t].aliases[a].forceReplace { list.append((t, a)) }
        }
        return list.sorted { terms[$0.term].aliases[$0.alias].position < terms[$1.term].aliases[$1.alias].position }
    }

    /// `text` with every force-replaced alias replaced by its canonical form, one after another
    /// in `position` order, as the old 纠错词库 did (`Correction.apply`, `Pipeline.applyVocabulary`).
    public func applyForced(to text: String) -> String {
        forcedAliases.reduce(text) { $0.replacingOccurrences(of: $1.alias.text, with: $1.canonical) }
    }

    /// Makes `text` a force-replaced alias at its place by length: before the first one that is
    /// shorter, so longer forms are replaced first (prd.md §5.15). Positions are renumbered
    /// 0, 1, 2… on the way, so they never run out.
    private mutating func placeForced(term t: Int, alias a: Int) {
        let text = terms[t].aliases[a].text
        terms[t].aliases[a].forceReplace = false
        var order = forcedIndices
        let at = order.firstIndex { terms[$0.term].aliases[$0.alias].text.count < text.count } ?? order.count
        order.insert((t, a), at: at)
        for (position, i) in order.enumerated() {
            terms[i.term].aliases[i.alias].position = position
        }
        terms[t].aliases[a].forceReplace = true
    }

    // MARK: changes

    /// Adds a term by hand (settings). A force-replaced alias takes its place by length.
    @discardableResult
    public mutating func addTerm(canonical: String, kind: TermKind, note: String? = nil, source: EntrySource = .manual,
                                 pack: String? = nil, aliases: [(text: String, forceReplace: Bool)] = [], now: Date,
                                 id: UUID = UUID()) throws -> GlossaryTerm {
        var copy = self
        try copy.insertTerm(canonical: canonical, kind: kind, note: note, source: source, pack: pack, now: now, id: id)
        for alias in aliases {
            try copy.addAlias(alias.text, to: canonical, source: source, forceReplace: alias.forceReplace, now: now)
        }
        self = copy
        return term(canonical: canonical)!
    }

    private mutating func insertTerm(canonical: String, kind: TermKind, note: String?, source: EntrySource,
                                     pack: String?, now: Date, id: UUID) throws {
        guard !canonical.isEmpty else { throw GlossaryError.emptyText }
        guard termIndex(canonical) == nil else { throw GlossaryError.duplicateTerm(canonical) }
        guard !terms.contains(where: { $0.id == id }) else { throw GlossaryError.duplicateID(id) }
        terms.append(GlossaryTerm(id: id, canonical: canonical, kind: kind, note: note, source: source, pack: pack,
                                  createdAt: now))
    }

    /// Adds `text` as a misheard form of the term `canonical`. Fails if it already belongs to a
    /// term; use `learn` or `retarget` to move one.
    public mutating func addAlias(_ text: String, to canonical: String, source: EntrySource, forceReplace: Bool,
                                  now: Date) throws {
        guard !text.isEmpty else { throw GlossaryError.emptyText }
        guard !same(text, canonical) else { throw GlossaryError.aliasIsCanonical(text) }
        guard aliasIndex(text) == nil else { throw GlossaryError.duplicateAlias(text) }
        guard let t = termIndex(canonical) else { throw GlossaryError.noSuchTerm(canonical) }
        terms[t].aliases.append(GlossaryAlias(text: text, source: source, createdAt: now))
        if forceReplace { placeForced(term: t, alias: terms[t].aliases.count - 1) }
        terms[t].updatedAt = now
    }

    /// What the user taught by correcting one sentence (`Correction.between` found `wrong` →
    /// `right`): `wrong` becomes a learned alias of `right`, never force-replaced, only a hint
    /// and a candidate. A term for `right` is created if there is none. If `wrong` belonged to
    /// another term it moves, and its force-replacement goes off whatever it was (prd.md §5.15).
    /// If it already belongs to `right`, nothing changes: re-teaching a mapping that exists does
    /// not take an old form's switch or source away (ADR-015 item 4).
    public mutating func learn(wrong: String, right: String, now: Date, id: UUID = UUID()) throws {
        guard !wrong.isEmpty, !right.isEmpty else { throw GlossaryError.emptyText }
        guard !same(wrong, right) else { return }
        if let old = aliasIndex(wrong), same(terms[old.term].canonical, right) { return }
        var copy = self
        if copy.termIndex(right) == nil {
            try copy.insertTerm(canonical: right, kind: .term, note: nil, source: .learned, pack: nil, now: now, id: id)
        }
        copy.removeAlias(wrong, now: now)
        try copy.addAlias(wrong, to: right, source: .learned, forceReplace: false, now: now)
        self = copy
    }

    /// The user pointed an alias at another term in settings: it moves with its switches and
    /// source as they are (prd.md §5.15). The target term must exist.
    public mutating func retarget(alias text: String, to canonical: String, now: Date) throws {
        guard let from = aliasIndex(text) else { throw GlossaryError.noSuchAlias(text) }
        guard !same(terms[from.term].canonical, canonical) else { return }
        guard !same(text, canonical) else { throw GlossaryError.aliasIsCanonical(text) }
        guard let to = termIndex(canonical) else { throw GlossaryError.noSuchTerm(canonical) }
        let alias = terms[from.term].aliases.remove(at: from.alias)
        terms[from.term].updatedAt = now
        terms[to].aliases.append(alias)
        terms[to].updatedAt = now
    }

    public mutating func removeAlias(_ text: String, now: Date) {
        guard let i = aliasIndex(text) else { return }
        terms[i.term].aliases.remove(at: i.alias)
        terms[i.term].updatedAt = now
    }

    public mutating func removeTerm(canonical: String) {
        terms.removeAll { same($0.canonical, canonical) }
    }

    /// Turns force-replacement of an alias on (taking its place by length) or off.
    public mutating func setForceReplace(_ on: Bool, alias text: String, now: Date) throws {
        guard let i = aliasIndex(text) else { throw GlossaryError.noSuchAlias(text) }
        guard terms[i.term].aliases[i.alias].forceReplace != on else { return }
        if on {
            placeForced(term: i.term, alias: i.alias)
        } else {
            terms[i.term].aliases[i.alias].forceReplace = false
        }
        terms[i.term].updatedAt = now
    }

    /// An automatic change of this alias was undone. The second time, force-replacement goes off.
    public mutating func recordRejection(alias text: String, now: Date) throws {
        guard let i = aliasIndex(text) else { throw GlossaryError.noSuchAlias(text) }
        terms[i.term].aliases[i.alias].rejectedCount.addSaturating(1)
        if terms[i.term].aliases[i.alias].rejectedCount >= rejectionsToStopForcing {
            terms[i.term].aliases[i.alias].forceReplace = false
        }
        terms[i.term].updatedAt = now
    }

    /// The user confirmed this term's spelling at one place (a review item or 「原词无误」).
    public mutating func recordConfirmation(canonical: String, now: Date) throws {
        guard let t = termIndex(canonical) else { throw GlossaryError.noSuchTerm(canonical) }
        terms[t].confirmedCount.addSaturating(1)
        terms[t].updatedAt = now
    }

    public mutating func update(canonical: String, kind: TermKind? = nil, note: String?? = nil, asrHint: Bool? = nil,
                                now: Date) throws {
        guard let t = termIndex(canonical) else { throw GlossaryError.noSuchTerm(canonical) }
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
        var index: [Exact: Int] = [:], seen = Set<Exact>()
        for (position, row) in ordered.enumerated() {
            guard !row.wrong.isEmpty, !row.right.isEmpty else { throw GlossaryError.emptyText }
            guard seen.insert(Exact(row.wrong)).inserted else { throw GlossaryError.duplicateAlias(row.wrong) }
            let t: Int
            if let i = index[Exact(row.right)] {
                t = i
            } else {
                t = glossary.terms.count
                index[Exact(row.right)] = t
                glossary.terms.append(GlossaryTerm(id: makeID(), canonical: row.right, kind: .term, source: .legacy,
                                                   createdAt: row.createdAt, updatedAt: now))
            }
            glossary.terms[t].aliases.append(GlossaryAlias(text: row.wrong, source: .legacy, forceReplace: true,
                                                           position: position, createdAt: row.createdAt))
        }
        return try Glossary(terms: glossary.terms)
    }
}

public enum GlossaryError: Error, Equatable, Sendable {
    case emptyText
    case duplicateTerm(String)
    case duplicateAlias(String)
    case aliasIsCanonical(String)
    case noSuchTerm(String)
    case noSuchAlias(String)
    case duplicateID(UUID)
    case duplicatePosition(Int)
}

extension Int {
    /// Counts stop at `Int.max` instead of trapping.
    mutating func addSaturating(_ n: Int) {
        let (sum, overflow) = addingReportingOverflow(n)
        self = overflow ? .max : sum
    }
}

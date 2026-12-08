import Foundation
import Glossary
import GRDB

// 待核对的项 (X23, prd.md §5.16) in the library database: table `review_flag` (migration v20).
// The rules live in the Glossary module (`ReviewEngine`); here each change reads the stored
// transcript, summary and items, applies those rules and writes everything back in one
// transaction, so an item is never accepted against text that changed under it.

/// A row of `review_flag`. `location`, `basis` and `candidates` are JSON text.
struct ReviewFlagRow: Codable, FetchableRecord, PersistableRecord {
    var id: UUID
    var recordingId: UUID
    var target: String
    var location: String
    var basis: String
    var text: String
    var audioMs: Int?
    var kind: String
    var candidates: String
    var status: String
    var original: String?
    var sources: String
    var createdAt: Date

    static let databaseTableName = "review_flag"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    init(_ flag: ReviewFlag) throws {
        id = flag.id
        recordingId = flag.recordingId
        target = flag.target.rawValue
        location = try ReviewFlagStore.json(flag.location)
        basis = try ReviewFlagStore.json(flag.basis)
        text = flag.text
        audioMs = flag.audioMs
        kind = flag.kind.rawValue
        candidates = try ReviewFlagStore.json(flag.candidates)
        status = flag.status.rawValue
        original = flag.original
        sources = try ReviewFlagStore.json(flag.sources)
        createdAt = flag.createdAt
    }

    func flag() throws -> ReviewFlag {
        guard let target = ReviewTarget(rawValue: target), let kind = ReviewKind(rawValue: kind),
              let status = ReviewStatus(rawValue: status) else {
            throw ReviewStorageError(description: "unknown review target \(target), kind \(kind) or status \(status)")
        }
        let decoder = JSONDecoder()
        return ReviewFlag(id: id, recordingId: recordingId, target: target,
                          location: try decoder.decode(ReviewLocation.self, from: Data(location.utf8)),
                          basis: try decoder.decode(ReviewBasis.self, from: Data(basis.utf8)), text: text,
                          audioMs: audioMs, kind: kind,
                          candidates: try decoder.decode([String].self, from: Data(candidates.utf8)),
                          status: status, original: original,
                          sources: try decoder.decode([String].self, from: Data(sources.utf8)), createdAt: createdAt)
    }
}

/// A stored review item the Glossary module does not know (a newer build wrote it).
public struct ReviewStorageError: Error, Equatable, CustomStringConvertible {
    public let description: String
}

/// What a review action did.
public struct ReviewOutcome: Equatable, Sendable {
    public enum Result: Equatable, Sendable {
        /// Done as asked.
        case done
        /// The text at the item's place changed since it was made: the item is void and nothing
        /// was changed (prd.md §5.16).
        case stale
        /// No such item, or not in a state for this (already decided, not an automatic change).
        case unavailable
    }

    public var result: Result
    /// Places written: the item's own and each other place that still held the text.
    public var changedPlaces: Int
    /// Other places that were ticked but no longer held the text, so were left alone.
    public var skippedPlaces: Int
    /// The glossary changed (a spelling written back, a confirmation, a rejection counted).
    public var glossaryChanged: Bool

    public init(_ result: Result, changedPlaces: Int = 0, skippedPlaces: Int = 0, glossaryChanged: Bool = false) {
        self.result = result
        self.changedPlaces = changedPlaces
        self.skippedPlaces = skippedPlaces
        self.glossaryChanged = glossaryChanged
    }
}

enum ReviewFlagStore {
    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// The recording's items in the order they were made.
    static func flags(_ db: Database, recordingId: UUID) throws -> [ReviewFlag] {
        try ReviewFlagRow.filter(Column("recording_id") == recordingId).order(sql: "rowid").fetchAll(db)
            .map { try $0.flag() }
    }

    static func save(_ db: Database, _ flag: ReviewFlag) throws {
        try ReviewFlagRow(flag).save(db)
    }

    /// The stored transcript and summary as the review rules see them.
    static func document(_ db: Database, recordingId: UUID) throws -> ReviewDocument {
        let transcript = try Transcript.fetchOne(db, key: recordingId)
        let summary = try Summary.fetchOne(db, key: recordingId)
        return ReviewDocument(generation: transcript?.generation, lines: transcript?.segments.map(\.text) ?? [],
                              lineStartsMs: transcript?.segments.map(\.startMs) ?? [], summaryId: summary?.id,
                              fields: summary?.reviewFields ?? [])
    }

    /// Writes the lines and fields of `document` that differ from what is stored. A transcript
    /// line changed by a person counts as the user's work, as `editTranscriptLine` does (#153).
    static func write(_ db: Database, recordingId: UUID, _ document: ReviewDocument, byUser: Bool, now: Date) throws {
        if var transcript = try Transcript.fetchOne(db, key: recordingId),
           transcript.segments.count == document.lines.count {
            var changed = false
            for (i, line) in document.lines.enumerated() where !same(transcript.segments[i].text, line) {
                transcript.segments[i].text = line
                changed = true
            }
            if changed {
                if byUser && !transcript.isPolished { transcript.editedAt = now }
                try transcript.update(db)
            }
        }
        if var summary = try Summary.fetchOne(db, key: recordingId) {
            var changed = false
            let stored = summary.reviewFields
            for field in document.fields {
                guard let old = stored.first(where: { $0.path == field.path }), !same(old.text, field.text),
                      let updated = summary.settingField(field.path, to: field.text) else { continue }
                summary = updated
                changed = true
            }
            if changed { try summary.update(db) }
        }
    }

    /// Moves the recording's other items past `edits` (made to `before`, now in `document`).
    /// Only an item that was valid in `before` moves: one already out of date is never given the
    /// new version's basis. An open item that does not move becomes stale; others keep their old
    /// place (their own check then fails).
    static func rebaseOthers(_ db: Database, recordingId: UUID, except handled: Set<UUID>,
                             edits: [ReviewUnit: [ReviewEngine.Edit]], before: ReviewDocument,
                             document: ReviewDocument) throws {
        for var flag in try flags(db, recordingId: recordingId) where !handled.contains(flag.id) {
            guard flag.status != .stale, flag.status != .dismissed, let unit = flag.location.unit,
                  edits[unit] != nil else { continue }
            if ReviewEngine.isValid(flag.pointer, in: before),
               let moved = ReviewEngine.rebase(flag.pointer, edits: edits, in: document) {
                flag.location = moved.location
                flag.basis = moved.basis
                try save(db, flag)
            } else if flag.status == .open {
                flag.status = .stale
                try save(db, flag)
            }
        }
    }

    /// Open items, and automatic changes that could be undone, whose text is no longer at their
    /// place become stale (prd.md §5.16): neither can change anything any more. Returns every
    /// item after that.
    static func refresh(_ db: Database, recordingId: UUID) throws -> [ReviewFlag] {
        let document = try document(db, recordingId: recordingId)
        var all = try flags(db, recordingId: recordingId)
        for i in all.indices where (all[i].status == .open || all[i].isUndoable)
            && !ReviewEngine.isValid(all[i].pointer, in: document) {
            all[i].status = .stale
            try save(db, all[i])
        }
        return all
    }

    /// Stores the new items that still point at their text, except where an open item of this
    /// very version, or a kept item (「原词无误」, not asked again), is already at the same place,
    /// or another new one is. An open item of an earlier version does not count: it is about to
    /// be stale and must not hide the new one. Returns those stored.
    @discardableResult
    static func insert(_ db: Database, _ new: [ReviewFlag], recordingId: UUID) throws -> [ReviewFlag] {
        let document = try document(db, recordingId: recordingId)
        var existing = try flags(db, recordingId: recordingId).filter {
            $0.status == .kept || ($0.status == .open && ReviewEngine.isValid($0.pointer, in: document))
        }
        var stored: [ReviewFlag] = []
        for flag in new where ReviewEngine.isValid(flag.pointer, in: document) {
            guard !existing.contains(where: { $0.pointer.isSamePlace(as: flag.pointer) }) else { continue }
            try save(db, flag)
            existing.append(flag)
            stored.append(flag)
        }
        return stored
    }

    /// `unverified_name` items for the stored summary, in the caller's transaction.
    @discardableResult
    static func flagUnverifiedNames(_ db: Database, recordingId: UUID, now: Date) throws -> [ReviewFlag] {
        let document = try document(db, recordingId: recordingId)
        guard document.summaryId != nil else { return [] }
        let new = ReviewEngine.unverifiedNames(in: document, glossary: try Glossary.fetch(db),
                                               recordingId: recordingId, now: now)
        return try insert(db, new, recordingId: recordingId)
    }

    /// Records changes to the stored transcript: `applied` were written in (offsets in the
    /// stored lines; accepted, undoable), `suggestions` were not (open).
    static func recordChanges(_ db: Database, recordingId: UUID, applied: [ReviewChange],
                              suggestions: [ReviewChange], now: Date) throws {
        let document = try document(db, recordingId: recordingId)
        let new = applied.compactMap {
            ReviewEngine.transcriptFlag($0, applied: true, recordingId: recordingId, in: document, now: now)
        } + suggestions.compactMap {
            ReviewEngine.transcriptFlag($0, applied: false, recordingId: recordingId, in: document, now: now)
        }
        try insert(db, new, recordingId: recordingId)
    }

    /// Items for review: transcript items by line and place, then summary items in the order of
    /// the summary's fields; stale ones last.
    static func ordered(_ flags: [ReviewFlag], in document: ReviewDocument) -> [ReviewFlag] {
        let fieldOrder = Dictionary(document.fields.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { a, _ in a })
        func key(_ flag: ReviewFlag) -> (Int, Int, Int, Int) {
            let stale = flag.status == .stale ? 1 : 0
            switch flag.location.unit {
            case .line(let line)?: return (stale, 0, line, flag.location.start ?? 0)
            case .field(let path)?: return (stale, 1, fieldOrder[path] ?? Int.max, flag.location.start ?? 0)
            case nil: return (stale, 2, 0, 0)
            }
        }
        return flags.enumerated().sorted { a, b in
            let ka = key(a.element), kb = key(b.element)
            return ka != kb ? ka < kb : a.offset < b.offset
        }.map(\.element)
    }
}

extension RecordingLibrary {
    // MARK: reading

    /// The recording's transcript and summary as review items see them.
    public func reviewDocument(recordingId: UUID) throws -> ReviewDocument {
        try database.writer.read { try ReviewFlagStore.document($0, recordingId: recordingId) }
    }

    /// Every item of the recording, open items whose text changed marked stale first, in
    /// reading order (`ReviewFlagStore.ordered`).
    public func reviewFlags(recordingId: UUID) throws -> [ReviewFlag] {
        try database.writer.write { db in
            let all = try ReviewFlagStore.refresh(db, recordingId: recordingId)
            return ReviewFlagStore.ordered(all, in: try ReviewFlagStore.document(db, recordingId: recordingId))
        }
    }

    /// The items waiting for a person (the review list, 外发软关卡).
    public func openReviewFlags(recordingId: UUID) throws -> [ReviewFlag] {
        try reviewFlags(recordingId: recordingId).filter { $0.status == .open }
    }

    /// True when sharing, exporting or copying should show the review list first (ADR-015 item 2).
    public func hasOpenReviewFlags(recordingId: UUID) throws -> Bool {
        try !openReviewFlags(recordingId: recordingId).isEmpty
    }

    /// The other places in the recording with the item's text, ticked by default where another
    /// open item points (prd.md §5.16). Empty for an item that is gone or stale.
    public func reviewPlaces(flagId: UUID) throws -> [ReviewPlace] {
        try database.writer.read { db in
            guard let flag = try ReviewFlagRow.fetchOne(db, key: flagId)?.flag() else { return [] }
            let document = try ReviewFlagStore.document(db, recordingId: flag.recordingId)
            guard ReviewEngine.isValid(flag.pointer, in: document) else { return [] }
            return ReviewEngine.places(for: flag, flags: try ReviewFlagStore.flags(db, recordingId: flag.recordingId),
                                       in: document)
        }
    }

    // MARK: making items

    /// The AI adjudication's result (`TermCorrector`), stored only while the transcript is still
    /// `expected`. Offsets of `applied` and `suggestions` are in `expected`'s lines. `applied`
    /// are written in and recorded as accepted, undoable items, except at a place someone kept
    /// (「原词无误」), which is left alone; `suggestions` become open items. The generation stays:
    /// items of other lines keep pointing at their text. Returns the stored transcript; nil when
    /// it changed meanwhile, and then nothing is stored.
    @discardableResult
    public func saveTermCheck(recordingId: UUID, ifStill expected: Transcript, applied: [ReviewChange],
                              suggestions: [ReviewChange], now: Date = Date()) throws -> Transcript? {
        try database.writer.write { db in
            guard var transcript = try Transcript.fetchOne(db, key: recordingId), transcript == expected else {
                return nil
            }
            let before = try ReviewFlagStore.document(db, recordingId: recordingId)
            let kept = try ReviewFlagStore.flags(db, recordingId: recordingId).filter { $0.status == .kept }
            let wanted = applied.filter { change in
                let location = ReviewLocation.line(change.line, start: change.start,
                                                   length: change.original.unicodeScalars.count)
                guard let pointer = ReviewEngine.pointer(at: location, text: change.original, in: before) else {
                    return false
                }
                return !kept.contains { $0.pointer.isSamePlace(as: pointer) }
            }
            let result = ReviewEngine.applying(wanted, to: before.lines)
            if !result.used.isEmpty {
                for (i, line) in result.lines.enumerated() where !same(transcript.segments[i].text, line) {
                    transcript.segments[i].text = line
                }
                try transcript.update(db)
                var edits: [ReviewUnit: [ReviewEngine.Edit]] = [:]
                for change in result.used {
                    edits[.line(change.line), default: []].append(
                        ReviewEngine.Edit(start: change.start, oldLength: change.original.unicodeScalars.count,
                                          newLength: change.suggested.unicodeScalars.count))
                }
                try ReviewFlagStore.rebaseOthers(db, recordingId: recordingId, except: [], edits: edits, before: before,
                                                 document: try ReviewFlagStore.document(db, recordingId: recordingId))
            }
            try ReviewFlagStore.recordChanges(db, recordingId: recordingId, applied: result.placed,
                                              suggestions: ReviewEngine.shifted(suggestions, past: result.used),
                                              now: now)
            return transcript
        }
    }

    /// `unverified_name` items for the stored summary's `people` that are not in the glossary
    /// (T-M2-57). Returns the items stored; a name already open or kept is not flagged again.
    @discardableResult
    public func flagUnverifiedNames(recordingId: UUID, now: Date = Date()) throws -> [ReviewFlag] {
        try database.writer.write { db in try ReviewFlagStore.flagUnverifiedNames(db, recordingId: recordingId, now: now) }
    }

    // MARK: deciding

    /// Writes `spelling` at the item's place only, and at each of `others` (from `reviewPlaces`)
    /// that still holds the text; other open items at those places are accepted with it. The
    /// summary is not made again. With `writeBack` (the default), the spelling goes into the
    /// glossary (prd.md §5.16): the item's text becomes a learned misheard form of it
    /// (`Glossary.learn`, never force-replaced), a new term for a name is a `person`, and the
    /// term counts one confirmation. A stale item changes nothing and is marked stale.
    @discardableResult
    public func acceptReview(flagId: UUID, spelling: String, alsoAt others: [ReviewPointer] = [],
                             writeBack: Bool = true, now: Date = Date()) throws -> ReviewOutcome {
        try database.writer.write { db in
            guard var flag = try ReviewFlagRow.fetchOne(db, key: flagId)?.flag(), flag.status == .open,
                  !spelling.isEmpty else { return ReviewOutcome(.unavailable) }
            let document = try ReviewFlagStore.document(db, recordingId: flag.recordingId)
            guard let result = ReviewEngine.apply(spelling, at: flag.pointer, alsoAt: others, in: document) else {
                flag.status = .stale
                try ReviewFlagStore.save(db, flag)
                return ReviewOutcome(.stale)
            }
            try ReviewFlagStore.write(db, recordingId: flag.recordingId, result.document, byUser: true, now: now)
            flag.status = .accepted
            try ReviewFlagStore.save(db, flag)
            var handled: Set<UUID> = [flag.id]
            for var other in try ReviewFlagStore.flags(db, recordingId: flag.recordingId)
            where other.status == .open && !handled.contains(other.id)
                && result.changed.dropFirst().contains(where: {
                    $0.basis == other.basis && $0.isSamePlace(as: other.pointer)
                }) {
                other.status = .accepted
                try ReviewFlagStore.save(db, other)
                handled.insert(other.id)
            }
            try ReviewFlagStore.rebaseOthers(db, recordingId: flag.recordingId, except: handled, edits: result.edits,
                                             before: document, document: result.document)
            var learned = false
            if writeBack {
                learned = try Glossary.change(db) { glossary -> Bool in
                    let before = glossary
                    let isNew = glossary.term(canonical: spelling) == nil
                    if !same(flag.text, spelling) {
                        try glossary.learn(wrong: flag.text, right: spelling, now: now)
                    } else if isNew {
                        try glossary.addTerm(canonical: spelling, kind: .term, source: .learned, now: now)
                    }
                    if isNew && flag.kind == .unverifiedName {
                        try glossary.update(canonical: spelling, kind: .person, now: now)
                    }
                    try glossary.recordConfirmation(canonical: spelling, now: now)
                    return glossary != before
                }
            }
            return ReviewOutcome(.done, changedPlaces: result.changed.count, skippedPlaces: result.skipped.count,
                                 glossaryChanged: learned)
        }
    }

    /// 「原词无误」: the item becomes `kept` and the same place is not flagged again. With
    /// `writeBack`, a term with this exact text counts one confirmation, and a name not in the
    /// glossary is added as a `person` term.
    @discardableResult
    public func keepReview(flagId: UUID, writeBack: Bool = true, now: Date = Date()) throws -> ReviewOutcome {
        try database.writer.write { db in
            guard var flag = try ReviewFlagRow.fetchOne(db, key: flagId)?.flag(), flag.status == .open else {
                return ReviewOutcome(.unavailable)
            }
            let document = try ReviewFlagStore.document(db, recordingId: flag.recordingId)
            guard ReviewEngine.isValid(flag.pointer, in: document) else {
                flag.status = .stale
                try ReviewFlagStore.save(db, flag)
                return ReviewOutcome(.stale)
            }
            flag.status = .kept
            try ReviewFlagStore.save(db, flag)
            var learned = false
            if writeBack {
                learned = try Glossary.change(db) { glossary -> Bool in
                    if glossary.term(canonical: flag.text) == nil {
                        guard flag.kind == .unverifiedName else { return false }
                        try glossary.addTerm(canonical: flag.text, kind: .person, source: .learned, now: now)
                    }
                    try glossary.recordConfirmation(canonical: flag.text, now: now)
                    return true
                }
            }
            return ReviewOutcome(.done, glossaryChanged: learned)
        }
    }

    /// 「这次不管」: the item is closed without a change.
    @discardableResult
    public func dismissReview(flagId: UUID) throws -> ReviewOutcome {
        try database.writer.write { db in
            guard var flag = try ReviewFlagRow.fetchOne(db, key: flagId)?.flag(), flag.status == .open else {
                return ReviewOutcome(.unavailable)
            }
            flag.status = .dismissed
            try ReviewFlagStore.save(db, flag)
            return ReviewOutcome(.done)
        }
    }

    /// Puts back what an automatic change replaced, at that place only, while its text is still
    /// there; the item becomes `kept` (the place is right as it was). Each misheard form it
    /// replaced counts one rejection; at 2 it is no longer force-replaced (prd.md §5.15).
    @discardableResult
    public func undoAutomaticChange(flagId: UUID, now: Date = Date()) throws -> ReviewOutcome {
        try database.writer.write { db in
            guard var flag = try ReviewFlagRow.fetchOne(db, key: flagId)?.flag(), flag.isUndoable,
                  let original = flag.original, !original.isEmpty else { return ReviewOutcome(.unavailable) }
            let document = try ReviewFlagStore.document(db, recordingId: flag.recordingId)
            guard let result = ReviewEngine.apply(original, at: flag.pointer, in: document),
                  let unit = flag.location.unit, let basis = result.document.basis(for: unit) else {
                flag.status = .stale
                try ReviewFlagStore.save(db, flag)
                return ReviewOutcome(.stale)
            }
            try ReviewFlagStore.write(db, recordingId: flag.recordingId, result.document, byUser: true, now: now)
            flag.status = .kept
            flag.text = original
            if flag.location.start != nil { flag.location.length = original.unicodeScalars.count }
            flag.basis = basis
            try ReviewFlagStore.save(db, flag)
            try ReviewFlagStore.rebaseOthers(db, recordingId: flag.recordingId, except: [flag.id], edits: result.edits,
                                             before: document, document: result.document)
            // Each misheard form whose force-replacement made it counts one rejection (both, when
            // two replacements ran into each other); an AI change counts the form it replaced, if
            // that is a misheard form in the glossary.
            let counted = try Glossary.change(db) { glossary -> Bool in
                var forms: [String] = []
                for form in flag.sources.isEmpty ? [original] : flag.sources
                where !forms.contains(where: { same($0, form) }) {
                    forms.append(form)
                }
                var any = false
                for form in forms where glossary.owner(ofAlias: form) != nil {
                    try glossary.recordRejection(alias: form, now: now)
                    any = true
                }
                return any
            }
            return ReviewOutcome(.done, changedPlaces: 1, glossaryChanged: counted)
        }
    }
}

/// Text compared as written (Unicode scalars), as the Glossary module compares it.
private func same(_ a: String, _ b: String) -> Bool {
    a.unicodeScalars.elementsEqual(b.unicodeScalars)
}

extension Summary {
    /// The fields review items can point at, in reading order, with their paths (prd.md §5.16
    /// `location.field`): `title`, `summary`, `sections[i].heading`, `sections[i].items[j]` and
    /// the same under `.subsections[k]`, `todos[i]`, `people[i]`, `outline[i].title`,
    /// `outline[i].points[j]`, `quotes[i]`. Tags are labels, renamed through tag rules instead.
    public var reviewFields: [ReviewField] {
        var fields = [ReviewField(path: "title", text: title), ReviewField(path: "summary", text: summary)]
        func walk(_ section: SummarySection, _ path: String) {
            fields.append(ReviewField(path: "\(path).heading", text: section.heading))
            for (j, item) in section.items.enumerated() { fields.append(ReviewField(path: "\(path).items[\(j)]", text: item)) }
            for (k, child) in section.subsections.enumerated() { walk(child, "\(path).subsections[\(k)]") }
        }
        for (i, section) in sections.enumerated() { walk(section, "sections[\(i)]") }
        for (i, todo) in todos.enumerated() { fields.append(ReviewField(path: "todos[\(i)]", text: todo.text)) }
        for (i, name) in people.enumerated() { fields.append(ReviewField(path: "people[\(i)]", text: name)) }
        for (i, item) in outline.enumerated() {
            fields.append(ReviewField(path: "outline[\(i)].title", text: item.title))
            for (j, point) in item.points.enumerated() {
                fields.append(ReviewField(path: "outline[\(i)].points[\(j)]", text: point))
            }
        }
        for (i, quote) in quotes.enumerated() { fields.append(ReviewField(path: "quotes[\(i)]", text: quote)) }
        return fields
    }

    /// This summary with the field at `path` (one of `reviewFields`) set to `text`; nil for a
    /// path it does not have. The id stays: it is the same summary, corrected.
    public func settingField(_ path: String, to text: String) -> Summary? {
        let parts = Self.pathParts(path)
        guard let first = parts.first else { return nil }
        var s = self
        let rest = Array(parts.dropFirst())
        switch (first.name, first.index, rest.count) {
        case ("title", nil, 0): s.title = text
        case ("summary", nil, 0): s.summary = text
        case let ("todos", i?, 0) where s.todos.indices.contains(i): s.todos[i].text = text
        case let ("people", i?, 0) where s.people.indices.contains(i): s.people[i] = text
        case let ("quotes", i?, 0) where s.quotes.indices.contains(i): s.quotes[i] = text
        case let ("outline", i?, 1) where s.outline.indices.contains(i):
            switch (rest[0].name, rest[0].index) {
            case ("title", nil): s.outline[i].title = text
            case let ("points", j?) where s.outline[i].points.indices.contains(j): s.outline[i].points[j] = text
            default: return nil
            }
        case let ("sections", i?, _) where s.sections.indices.contains(i):
            guard let section = Self.setting(s.sections[i], rest[...], to: text) else { return nil }
            s.sections[i] = section
        default:
            return nil
        }
        return s
    }

    private static func setting(_ section: SummarySection, _ parts: ArraySlice<(name: String, index: Int?)>,
                                to text: String) -> SummarySection? {
        guard let first = parts.first else { return nil }
        var section = section
        switch (first.name, first.index, parts.count) {
        case ("heading", nil, 1): section.heading = text
        case let ("items", j?, 1) where section.items.indices.contains(j): section.items[j] = text
        case let ("subsections", k?, _) where section.subsections.indices.contains(k):
            guard let child = setting(section.subsections[k], parts.dropFirst(), to: text) else { return nil }
            section.subsections[k] = child
        default:
            return nil
        }
        return section
    }

    /// `sections[1].items[0]` → [("sections", 1), ("items", 0)].
    private static func pathParts(_ path: String) -> [(name: String, index: Int?)] {
        path.split(separator: ".", omittingEmptySubsequences: false).map { part in
            guard part.hasSuffix("]"), let open = part.firstIndex(of: "[") else { return (String(part), nil) }
            let digits = part[part.index(after: open)..<part.index(before: part.endIndex)]
            guard let index = Int(digits), index >= 0 else { return (String(part), nil) }
            return (String(part[..<open]), index)
        }
    }
}

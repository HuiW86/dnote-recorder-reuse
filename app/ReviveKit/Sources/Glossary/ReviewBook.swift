import Foundation

// 待核对的项 kept in memory (X23 PR E3, prd.md §5.16): one recording's items and the decisions on
// them, for an app that stores a recording as one value rather than in `Library`'s `review_flag`
// table (mac-beanpod keeps them in library.json). The rules are the ones `Library`'s
// ReviewFlagStorage applies in its transactions, step for step, over `ReviewEngine`:
//
// - Before anything changes, the item's basis and text are checked; one mismatch and the item is
//   stale and nothing changes.
// - A chosen spelling is written at the item's place and at the ticked places only; other items
//   in the changed lines move past the edit, or become stale when it touched them.
// - New items are not stored where an open item of the same version, or a kept item, already is.
//
// Changes to the glossary (writing a spelling back, counting a rejection) are separate static
// functions, so the caller decides how a glossary that cannot be saved is reported.

public struct ReviewBook: Equatable, Sendable {
    /// Every item of the recording, in the order they were made.
    public var flags: [ReviewFlag]

    public init(flags: [ReviewFlag] = []) {
        self.flags = flags
    }

    /// What a decision did.
    public struct Outcome: Equatable, Sendable {
        public enum Status: Equatable, Sendable {
            /// Done as asked.
            case done
            /// The text at the item's place changed since it was made: the item is now stale and
            /// nothing was changed.
            case stale
            /// No such item, or not in a state for this (already decided, not an automatic change).
            case unavailable
        }

        public var status: Status
        /// The content after the change; nil when nothing in it changed.
        public var document: ReviewDocument?
        /// Places written: the item's own and each other place that still held the text.
        public var changedPlaces: Int
        /// Other places that were ticked but no longer held the text, so were left alone.
        public var skippedPlaces: Int

        public init(_ status: Status, document: ReviewDocument? = nil, changedPlaces: Int = 0, skippedPlaces: Int = 0) {
            self.status = status
            self.document = document
            self.changedPlaces = changedPlaces
            self.skippedPlaces = skippedPlaces
        }
    }

    public func flag(id: UUID) -> ReviewFlag? {
        flags.first { $0.id == id }
    }

    // MARK: reading

    /// Open items, and automatic changes that could be undone, whose text is no longer at their
    /// place become stale: neither can change anything any more. True when any did.
    @discardableResult
    public mutating func refresh(in document: ReviewDocument) -> Bool {
        var changed = false
        for i in flags.indices where (flags[i].status == .open || flags[i].isUndoable)
            && !ReviewEngine.isValid(flags[i].pointer, in: document) {
            flags[i].status = .stale
            changed = true
        }
        return changed
    }

    /// `refresh` without changing the book: every item as it stands against `document`, in
    /// reading order (transcript by line and place, then summary fields in order; stale last).
    public func current(in document: ReviewDocument) -> [ReviewFlag] {
        var copy = self
        copy.refresh(in: document)
        return Self.ordered(copy.flags, in: document)
    }

    /// The items waiting for a person (the review list, 外发软关卡), in reading order.
    public func open(in document: ReviewDocument) -> [ReviewFlag] {
        current(in: document).filter { $0.status == .open }
    }

    /// Automatic changes that can still be undone, in reading order.
    public func undoable(in document: ReviewDocument) -> [ReviewFlag] {
        current(in: document).filter(\.isUndoable)
    }

    /// The other places with the item's text, ticked by default where another open item points.
    /// Empty for an item that is gone or no longer valid.
    public func places(for flagId: UUID, in document: ReviewDocument) -> [ReviewPlace] {
        guard let flag = flag(id: flagId), ReviewEngine.isValid(flag.pointer, in: document) else { return [] }
        return ReviewEngine.places(for: flag, flags: flags, in: document)
    }

    public static func ordered(_ flags: [ReviewFlag], in document: ReviewDocument) -> [ReviewFlag] {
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

    // MARK: making items

    /// Stores the new items that still point at their text, except where an open item of this
    /// very version, or a kept item (「原词无误」, not asked again), is already at the same place,
    /// or another new one is. Returns those stored.
    @discardableResult
    public mutating func insert(_ new: [ReviewFlag], in document: ReviewDocument) -> [ReviewFlag] {
        var existing = flags.filter {
            $0.status == .kept || ($0.status == .open && ReviewEngine.isValid($0.pointer, in: document))
        }
        var stored: [ReviewFlag] = []
        for flag in new where ReviewEngine.isValid(flag.pointer, in: document) {
            guard !existing.contains(where: { $0.pointer.isSamePlace(as: flag.pointer) }) else { continue }
            flags.append(flag)
            existing.append(flag)
            stored.append(flag)
        }
        return stored
    }

    /// Records changes already in `document`'s lines: `applied` were written in (offsets in those
    /// lines; accepted, undoable), `suggestions` were not (open).
    @discardableResult
    public mutating func record(applied: [ReviewChange], suggestions: [ReviewChange], recordingId: UUID,
                                in document: ReviewDocument, now: Date) -> [ReviewFlag] {
        let new = applied.compactMap {
            ReviewEngine.transcriptFlag($0, applied: true, recordingId: recordingId, in: document, now: now)
        } + suggestions.compactMap {
            ReviewEngine.transcriptFlag($0, applied: false, recordingId: recordingId, in: document, now: now)
        }
        return insert(new, in: document)
    }

    /// The AI adjudication's result over `document`'s lines (offsets in those lines, as
    /// `ReviewEngine.inOriginalOffsets` gives them). `applied` are written in and recorded as
    /// accepted, undoable items, except at a place someone kept, which is left alone;
    /// `suggestions` become open items. The generation stays. Returns the content afterwards.
    public mutating func saveTermCheck(applied: [ReviewChange], suggestions: [ReviewChange], recordingId: UUID,
                                       in before: ReviewDocument, now: Date) -> ReviewDocument {
        let kept = flags.filter { $0.status == .kept }
        let wanted = applied.filter { change in
            let location = ReviewLocation.line(change.line, start: change.start,
                                               length: change.original.unicodeScalars.count)
            guard let pointer = ReviewEngine.pointer(at: location, text: change.original, in: before) else {
                return false
            }
            return !kept.contains { $0.pointer.isSamePlace(as: pointer) }
        }
        let result = ReviewEngine.applying(wanted, to: before.lines)
        var after = before
        after.lines = result.lines
        if !result.used.isEmpty {
            var edits: [ReviewUnit: [ReviewEngine.Edit]] = [:]
            for change in result.used {
                edits[.line(change.line), default: []].append(
                    ReviewEngine.Edit(start: change.start, oldLength: change.original.unicodeScalars.count,
                                      newLength: change.suggested.unicodeScalars.count))
            }
            rebaseOthers(except: [], edits: edits, before: before, after: after)
        }
        record(applied: result.placed, suggestions: ReviewEngine.shifted(suggestions, past: result.used),
               recordingId: recordingId, in: after, now: now)
        return after
    }

    /// `unverified_name` items for the summary's `people` that are not in `glossary`. Returns
    /// those stored; a name already open or kept at the same place is not flagged again.
    @discardableResult
    public mutating func flagUnverifiedNames(in document: ReviewDocument, glossary: Glossary, recordingId: UUID,
                                             now: Date) -> [ReviewFlag] {
        guard document.summaryId != nil else { return [] }
        return insert(ReviewEngine.unverifiedNames(in: document, glossary: glossary, recordingId: recordingId, now: now),
                      in: document)
    }

    /// Drops items that can never matter again: those made against a transcript generation
    /// before `generation` or a summary other than `summaryId`, unless kept (a kept place is not
    /// flagged again while its text is the same).
    public mutating func prune(generation: Int?, summaryId: UUID?) {
        flags.removeAll { flag in
            guard flag.status != .kept else { return false }
            switch flag.target {
            case .transcript: return flag.basis.generation != generation
            case .summary: return flag.basis.summaryId != summaryId
            }
        }
    }

    // MARK: deciding

    /// Writes `spelling` at the item's place, and at each of `others` (from `places`) that still
    /// holds the text; other open items at those places are accepted with it. A stale item
    /// changes nothing and is marked stale. The glossary is written back separately
    /// (`writeBack(accepting:spelling:into:now:)`).
    public mutating func accept(_ flagId: UUID, spelling: String, alsoAt others: [ReviewPointer] = [],
                                in document: ReviewDocument) -> Outcome {
        guard let index = flags.firstIndex(where: { $0.id == flagId }), flags[index].status == .open,
              !spelling.isEmpty else { return Outcome(.unavailable) }
        guard let result = ReviewEngine.apply(spelling, at: flags[index].pointer, alsoAt: others, in: document) else {
            flags[index].status = .stale
            return Outcome(.stale)
        }
        flags[index].status = .accepted
        var handled: Set<UUID> = [flagId]
        for i in flags.indices where flags[i].status == .open && !handled.contains(flags[i].id)
            && result.changed.dropFirst().contains(where: { $0.basis == flags[i].basis && $0.isSamePlace(as: flags[i].pointer) }) {
            flags[i].status = .accepted
            handled.insert(flags[i].id)
        }
        rebaseOthers(except: handled, edits: result.edits, before: document, after: result.document)
        return Outcome(.done, document: result.document, changedPlaces: result.changed.count,
                       skippedPlaces: result.skipped.count)
    }

    /// 「原词无误」: the item becomes `kept` and the same place is not flagged again.
    public mutating func keep(_ flagId: UUID, in document: ReviewDocument) -> Outcome {
        guard let index = flags.firstIndex(where: { $0.id == flagId }), flags[index].status == .open else {
            return Outcome(.unavailable)
        }
        guard ReviewEngine.isValid(flags[index].pointer, in: document) else {
            flags[index].status = .stale
            return Outcome(.stale)
        }
        flags[index].status = .kept
        return Outcome(.done)
    }

    /// 「这次不管」: the item is closed without a change.
    public mutating func dismiss(_ flagId: UUID) -> Outcome {
        guard let index = flags.firstIndex(where: { $0.id == flagId }), flags[index].status == .open else {
            return Outcome(.unavailable)
        }
        flags[index].status = .dismissed
        return Outcome(.done)
    }

    /// Puts back what an automatic change replaced, at that place only, while its text is still
    /// there; the item becomes `kept`. Rejections are counted separately
    /// (`countRejections(of:in:now:)`, with the item as it was before this call).
    public mutating func undo(_ flagId: UUID, in document: ReviewDocument) -> Outcome {
        guard let index = flags.firstIndex(where: { $0.id == flagId }), flags[index].isUndoable,
              let original = flags[index].original, !original.isEmpty else { return Outcome(.unavailable) }
        guard let result = ReviewEngine.apply(original, at: flags[index].pointer, in: document),
              let unit = flags[index].location.unit, let basis = result.document.basis(for: unit) else {
            flags[index].status = .stale
            return Outcome(.stale)
        }
        flags[index].status = .kept
        flags[index].text = original
        if flags[index].location.start != nil { flags[index].location.length = original.unicodeScalars.count }
        flags[index].basis = basis
        rebaseOthers(except: [flagId], edits: result.edits, before: document, after: result.document)
        return Outcome(.done, document: result.document, changedPlaces: 1)
    }

    /// Moves other items past `edits` (made to `before`, now in `after`). Only an item that was
    /// valid in `before` moves; an open item that does not move becomes stale; others keep their
    /// old place (their own check then fails).
    mutating func rebaseOthers(except handled: Set<UUID>, edits: [ReviewUnit: [ReviewEngine.Edit]],
                               before: ReviewDocument, after: ReviewDocument) {
        for i in flags.indices where !handled.contains(flags[i].id) {
            guard flags[i].status != .stale, flags[i].status != .dismissed, let unit = flags[i].location.unit,
                  edits[unit] != nil else { continue }
            if ReviewEngine.isValid(flags[i].pointer, in: before),
               let moved = ReviewEngine.rebase(flags[i].pointer, edits: edits, in: after) {
                flags[i].location = moved.location
                flags[i].basis = moved.basis
            } else if flags[i].status == .open {
                flags[i].status = .stale
            }
        }
    }

    // MARK: the glossary

    /// Writing an accepted spelling back (prd.md §5.16): the item's text becomes a learned
    /// misheard form of it (`Glossary.learn`, never force-replaced), a new term for a name is a
    /// `person`, and the term counts one confirmation.
    public static func writeBack(accepting flag: ReviewFlag, spelling: String, into glossary: inout Glossary,
                                 now: Date) throws {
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
    }

    /// 「原词无误」 written back: a term with this exact text counts one confirmation, and a name not
    /// in the glossary is added as a `person` term. Other text not in the glossary changes nothing.
    public static func writeBack(keeping flag: ReviewFlag, into glossary: inout Glossary, now: Date) throws {
        if glossary.term(canonical: flag.text) == nil {
            guard flag.kind == .unverifiedName else { return }
            try glossary.addTerm(canonical: flag.text, kind: .person, source: .learned, now: now)
        }
        try glossary.recordConfirmation(canonical: flag.text, now: now)
    }

    /// An automatic change was undone: each misheard form that made it counts one rejection (at 2
    /// it is no longer force-replaced, prd.md §5.15). `flag` is the item as it was before `undo`.
    /// An AI change counts the form it replaced, if that is a misheard form in the glossary.
    public static func countRejections(of flag: ReviewFlag, in glossary: inout Glossary, now: Date) throws {
        var forms: [String] = []
        for form in undoForms(of: flag) where !forms.contains(where: { same($0, form) }) {
            forms.append(form)
        }
        for form in forms where glossary.owner(ofAlias: form) != nil {
            try glossary.recordRejection(alias: form, now: now)
        }
    }

    /// The misheard forms an automatic change counts a rejection for when undone.
    public static func undoForms(of flag: ReviewFlag) -> [String] {
        flag.sources.isEmpty ? (flag.original.map { [$0] } ?? []) : flag.sources
    }

    /// True when the force-replacement of one of `forms` was on in `before` and is off in `after`
    /// (the second rejection): the undo message then says it will not be replaced again.
    public static func stoppedForcing(forms: [String], before: Glossary, after: Glossary) -> Bool {
        forms.contains { form in
            let was = before.owner(ofAlias: form)?.aliases.first { same($0.text, form) }?.forceReplace ?? false
            let now = after.owner(ofAlias: form)?.aliases.first { same($0.text, form) }?.forceReplace ?? false
            return was && !now
        }
    }
}

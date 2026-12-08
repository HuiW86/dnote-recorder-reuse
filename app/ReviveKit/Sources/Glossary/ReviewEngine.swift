import Foundation

// The rules of 核对 (prd.md §5.16, test-spec.md T-M2-57, T-M2-58), with no storage:
//
// - Before anything changes, an item's `basis` and `text` are checked: the transcript's
//   generation (or the summary's id), the hash of the whole line (or field), and the text at
//   the place. One mismatch and the item is stale; not a character changes. So after the text
//   was split again, the same place holding the same characters by chance is still not touched.
// - A chosen spelling replaces only the place the item points at. Other places with the same
//   text, in the transcript and the summary, are listed with context for the user to tick.
// - All offsets count Unicode scalars, and text is compared as written (`same`).

public enum ReviewEngine {
    /// Scalars of context on each side of a place in `places`.
    public static let contextScalars = 12

    /// SHA-256 of the UTF-8 bytes of `text`, lowercase hex: `basis.lineHash` and `fieldHash`.
    public static func hash(_ text: String) -> String {
        SHA256.hex(text)
    }

    // MARK: making items

    /// A pointer to `text` at `location` of `document` as it is now; nil when that is not what
    /// is there.
    public static func pointer(at location: ReviewLocation, text: String, in document: ReviewDocument)
        -> ReviewPointer? {
        guard let unit = location.unit, let basis = document.basis(for: unit) else { return nil }
        let pointer = ReviewPointer(target: unit.target, location: location, basis: basis, text: text)
        return isValid(pointer, in: document) ? pointer : nil
    }

    /// An item for a change to one transcript line of `document`: open with the change's
    /// candidates when it is a suggestion (`change.original` is at `start`), or accepted with
    /// `original` kept for undo when it was made (`change.suggested` is at `start`). Nil when the
    /// text at that place is not what the change says.
    public static func transcriptFlag(_ change: ReviewChange, applied: Bool, recordingId: UUID,
                                      in document: ReviewDocument, now: Date, id: UUID = UUID()) -> ReviewFlag? {
        let text = applied ? change.suggested : change.original
        let location = ReviewLocation.line(change.line, start: change.start, length: text.unicodeScalars.count)
        guard !text.isEmpty, let pointer = pointer(at: location, text: text, in: document) else { return nil }
        return ReviewFlag(id: id, recordingId: recordingId, target: .transcript, location: location,
                          basis: pointer.basis, text: text, audioMs: document.lineStartsMs[change.line],
                          kind: .suggestion, candidates: applied ? [change.suggested] : change.candidates,
                          status: applied ? .accepted : .open, original: applied ? change.original : nil,
                          sources: applied ? change.sources : [], createdAt: now)
    }

    /// `unverified_name` items for the summary's `people` (fields `people[i]`) that are not a
    /// term of `glossary` (canonical form as written). Candidates: the term a name is a known
    /// misheard form of, then person terms recall finds for the whole name. `audioMs` is the
    /// start of the first transcript line with the name, nil when none has it.
    public static func unverifiedNames(in document: ReviewDocument, glossary: Glossary, recordingId: UUID,
                                       now: Date, makeID: () -> UUID = UUID.init) -> [ReviewFlag] {
        var flags: [ReviewFlag] = []
        let persons = glossary.terms.filter { $0.kind == .person }
        var seen = Set<Exact>()
        for field in document.fields where field.path.hasPrefix("people[") {
            let name = field.text
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  glossary.term(canonical: name) == nil, seen.insert(Exact(name)).inserted,
                  let pointer = pointer(at: .wholeField(field.path), text: name, in: document) else { continue }
            var candidates: [String] = []
            func offer(_ canonical: String) {
                if !same(canonical, name), !candidates.contains(where: { same($0, canonical) }) {
                    candidates.append(canonical)
                }
            }
            if let owner = glossary.owner(ofAlias: name) { offer(owner.canonical) }
            let length = name.unicodeScalars.count
            for candidate in Recall.candidates(in: name, terms: persons) where candidate.start == 0
                && candidate.length == length {
                offer(candidate.canonical)
            }
            let line = document.lines.firstIndex { $0.unicodeScalars.firstRange(of: name.unicodeScalars) != nil }
            flags.append(ReviewFlag(id: makeID(), recordingId: recordingId, target: .summary,
                                    location: pointer.location, basis: pointer.basis, text: name,
                                    audioMs: line.map { document.lineStartsMs[$0] }, kind: .unverifiedName,
                                    candidates: candidates, createdAt: now))
        }
        return flags
    }

    // MARK: checking

    /// The item still points at its text: same generation or summary, same hash of the whole
    /// line or field, and `text` (as written) at the place. A whole-field item needs the field
    /// to be exactly `text`.
    public static func isValid(_ pointer: ReviewPointer, in document: ReviewDocument) -> Bool {
        guard let unit = pointer.location.unit, unit.target == pointer.target,
              let current = document.basis(for: unit), current == pointer.basis,
              let unitText = document.text(of: unit) else { return false }
        let scalars = Array(unitText.unicodeScalars)
        let location = pointer.location
        switch (location.start, location.length) {
        case let (start?, length?):
            guard start >= 0, length > 0, length == pointer.text.unicodeScalars.count,
                  start <= scalars.count - length else { return false }
            return scalars[start..<start + length].elementsEqual(pointer.text.unicodeScalars)
        case (nil, nil):
            return unit.target == .summary && !pointer.text.isEmpty && same(unitText, pointer.text)
        default:
            return false
        }
    }

    // MARK: changing

    /// What `apply` did: the content after it, the places changed and those skipped because they
    /// no longer held their text or overlapped one before them.
    public struct Result: Equatable, Sendable {
        public var document: ReviewDocument
        public var changed: [ReviewPointer]
        public var skipped: [ReviewPointer]
        /// Each changed unit's edits, in the unit's old offsets, for `rebase`.
        public var edits: [ReviewUnit: [Edit]]
    }

    /// One replacement in a unit, in its old offsets.
    public struct Edit: Equatable, Sendable {
        public var start: Int
        public var oldLength: Int
        public var newLength: Int

        public init(start: Int, oldLength: Int, newLength: Int) {
            self.start = start
            self.oldLength = oldLength
            self.newLength = newLength
        }
    }

    /// Writes `replacement` at `primary`, and at each of `others` that has the same text, still
    /// holds it and does not overlap a place before it. Nil when `primary` is not valid: then nothing changes
    /// anywhere (the item is stale). Every place is checked against `document` as given, so the
    /// order of `others` does not move any of them.
    public static func apply(_ replacement: String, at primary: ReviewPointer, alsoAt others: [ReviewPointer] = [],
                             in document: ReviewDocument) -> Result? {
        guard isValid(primary, in: document) else { return nil }
        var chosen = [primary]
        var skipped: [ReviewPointer] = []
        for other in others {
            let clash = chosen.contains {
                $0.location.unit == other.location.unit && $0.range.overlaps(other.range)
            }
            // Only places holding the item's own text: a valid pointer to another word is not
            // one of its places and must not be overwritten with this spelling.
            if !clash && same(other.text, primary.text) && isValid(other, in: document) { chosen.append(other) } else { skipped.append(other) }
        }
        var result = document
        var edits: [ReviewUnit: [Edit]] = [:]
        let units = Dictionary(grouping: chosen) { $0.location.unit! }
        for (unit, pointers) in units {
            var scalars = Array(document.text(of: unit)!.unicodeScalars)
            // From the end, so earlier offsets stay right.
            for pointer in pointers.sorted(by: { $0.range.lowerBound > $1.range.lowerBound }) {
                scalars.replaceSubrange(pointer.range, with: replacement.unicodeScalars)
            }
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars)
            result.setText(String(view), of: unit)
            edits[unit] = pointers.map {
                Edit(start: $0.range.lowerBound, oldLength: $0.range.count, newLength: replacement.unicodeScalars.count)
            }.sorted { $0.start < $1.start }
        }
        return Result(document: result, changed: chosen, skipped: skipped, edits: edits)
    }

    /// `pointer` (valid in the content before `edits`) moved to `document`, the content after
    /// them: shifted past the edits before it in its unit, with the unit's new hash. Nil when an
    /// edit touches it, or for a whole field that was edited. Untouched units keep their pointer.
    public static func rebase(_ pointer: ReviewPointer, edits: [ReviewUnit: [Edit]],
                              in document: ReviewDocument) -> ReviewPointer? {
        guard let unit = pointer.location.unit else { return nil }
        guard let unitEdits = edits[unit], !unitEdits.isEmpty else { return pointer }
        guard pointer.location.start != nil else { return nil }
        let range = pointer.range
        var shift = 0
        for edit in unitEdits {
            let editRange = edit.start..<edit.start + edit.oldLength
            if editRange.overlaps(range) { return nil }
            if edit.start < range.lowerBound { shift += edit.newLength - edit.oldLength }
        }
        var moved = pointer
        moved.location.start = range.lowerBound + shift
        guard let basis = document.basis(for: unit) else { return nil }
        moved.basis = basis
        return isValid(moved, in: document) ? moved : nil
    }

    // MARK: other places

    /// Every other place in `document` holding `flag.text` (as written), transcript first then
    /// summary fields, each with context. A place where an open item of `flags` with the same
    /// text points is ticked by default (`ReviewPlace.flagId`); the rest are not. The item's own
    /// place, and places overlapping it, are left out.
    public static func places(for flag: ReviewFlag, flags: [ReviewFlag], in document: ReviewDocument) -> [ReviewPlace] {
        let needle = Array(flag.text.unicodeScalars)
        guard !needle.isEmpty else { return [] }
        var units: [ReviewUnit] = document.lines.indices.map { .line($0) }
        units += document.fields.map { .field($0.path) }
        let own = flag.pointer
        var places: [ReviewPlace] = []
        for unit in units {
            guard let text = document.text(of: unit), let basis = document.basis(for: unit) else { continue }
            let scalars = Array(text.unicodeScalars)
            var i = 0
            while i + needle.count <= scalars.count {
                guard scalars[i..<i + needle.count].elementsEqual(needle) else {
                    i += 1
                    continue
                }
                let location: ReviewLocation = switch unit {
                case .line(let line): .line(line, start: i, length: needle.count)
                case .field(let path): .field(path, start: i, length: needle.count)
                }
                let pointer = ReviewPointer(target: unit.target, location: location, basis: basis, text: flag.text)
                let isOwn = own.location.unit == unit && own.range.overlaps(pointer.range)
                if !isOwn {
                    let match = flags.first {
                        $0.id != flag.id && $0.status == .open && $0.basis == basis
                            && $0.pointer.isSamePlace(as: pointer)
                    }
                    let before = scalars[max(0, i - contextScalars)..<i]
                    let after = scalars[(i + needle.count)..<min(scalars.count, i + needle.count + contextScalars)]
                    places.append(ReviewPlace(pointer: pointer, before: string(before), after: string(after),
                                              flagId: match?.id))
                }
                i += needle.count
            }
        }
        return places
    }

    // MARK: automatic changes

    /// `changes` given in the offsets the AI adjudication returns (`TermCorrection`: the lines
    /// after the automatic changes) moved to the lines before them. `applied` were written in,
    /// `suggestions` were not; both must come from one adjudication, so none overlap.
    public static func inOriginalOffsets(applied: [ReviewChange], suggestions: [ReviewChange])
        -> (applied: [ReviewChange], suggestions: [ReviewChange]) {
        func shift(_ change: ReviewChange) -> Int {
            applied.filter { $0.line == change.line && $0.start < change.start }
                .reduce(0) { $0 + $1.suggested.unicodeScalars.count - $1.original.unicodeScalars.count }
        }
        let a = applied.map { change in
            var moved = change
            moved.start -= shift(change)
            return moved
        }
        let s = suggestions.map { change in
            var moved = change
            moved.start -= shift(change)
            return moved
        }
        return (a, s)
    }

    /// Writes `changes` (offsets in `lines` as given) and returns the lines with them, each
    /// change written at its new offset (`placed`) and at its offset as given (`used`). A change
    /// whose `original` is not at its place, or that overlaps one before it, is left out.
    public static func applying(_ changes: [ReviewChange], to lines: [String])
        -> (lines: [String], placed: [ReviewChange], used: [ReviewChange]) {
        var out = lines
        var placed: [ReviewChange] = []
        var used: [ReviewChange] = []
        for (index, line) in lines.enumerated() {
            let scalars = Array(line.unicodeScalars)
            var kept: [ReviewChange] = []
            for change in changes.filter({ $0.line == index }).sorted(by: { $0.start < $1.start }) {
                let length = change.original.unicodeScalars.count
                guard length > 0, change.start >= 0, change.start <= scalars.count - length,
                      scalars[change.start..<change.start + length].elementsEqual(change.original.unicodeScalars),
                      kept.last.map({ $0.start + $0.original.unicodeScalars.count <= change.start }) ?? true
                else { continue }
                kept.append(change)
            }
            guard !kept.isEmpty else { continue }
            used += kept
            var result = String.UnicodeScalarView()
            var cursor = 0
            for change in kept {
                result.append(contentsOf: scalars[cursor..<change.start])
                var moved = change
                moved.start = result.count
                result.append(contentsOf: change.suggested.unicodeScalars)
                placed.append(moved)
                cursor = change.start + change.original.unicodeScalars.count
            }
            result.append(contentsOf: scalars[cursor...])
            out[index] = String(result)
        }
        return (out, placed, used)
    }

    /// `changes` (offsets in the lines before `applied` was written, which must not touch them)
    /// moved past the applied changes before them in the same line.
    public static func shifted(_ changes: [ReviewChange], past applied: [ReviewChange]) -> [ReviewChange] {
        changes.map { change in
            var moved = change
            moved.start += applied.filter { $0.line == change.line && $0.start < change.start }
                .reduce(0) { $0 + $1.suggested.unicodeScalars.count - $1.original.unicodeScalars.count }
            return moved
        }
    }

    // MARK: 听原声

    /// The stretch 「听原声」 plays (T-M2-57): `paddingMs` before and after `centerMs`, cut to
    /// `0...durationMs`. A centre past the end plays the last stretch; an unknown duration (0)
    /// leaves the end open.
    public static func snippetRange(centerMs: Int, paddingMs: Int = 3_000, durationMs: Int) -> ClosedRange<Int> {
        let padding = max(0, paddingMs)
        let end = durationMs > 0 ? durationMs : Int.max
        let center = min(max(0, centerMs), end)
        let lower = max(0, center - padding)
        let upper = center > end - padding ? end : center + padding
        return lower...max(lower, upper)
    }

    private static func string(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }
}

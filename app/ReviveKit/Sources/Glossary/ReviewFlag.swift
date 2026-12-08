import Foundation

// 待核对的项 (X23, prd.md §5.16, ADR-015 item 2): one place in a recording's transcript or
// summary that a person should look at. The model and its rules live here, Foundation only, so
// the iPhone app, ReviveMac and mac-beanpod share them; storage lives elsewhere (`Library`'s
// `review_flag` table on the iPhone and ReviveMac).

public enum ReviewTarget: String, Codable, Sendable, CaseIterable {
    case transcript, summary
}

public enum ReviewKind: String, Codable, Sendable, CaseIterable {
    /// A spelling was suggested (by the glossary or the AI) but not written in.
    case suggestion
    /// A name in the summary's `people` (or the transcript) that is not in the glossary.
    case unverifiedName = "unverified_name"
    /// A stretch the recogniser was not sure of.
    case lowConfidence = "low_confidence"
}

public enum ReviewStatus: String, Codable, Sendable, CaseIterable {
    /// Waiting for a person; blocks sharing with the review list first (外发软关卡).
    case open
    /// A spelling was written in: chosen by a person, or an automatic change (then `original`
    /// keeps what was there, for undo).
    case accepted
    /// 「原词无误」: the text is right as it is; the same place is not flagged again.
    case kept
    /// 「这次不管」.
    case dismissed
    /// The text at that place changed since; the item is void and never changes anything.
    case stale
}

/// Where an item points, as stored in `review_flag.location` (prd.md §5.16): a transcript line
/// and the place in it (`{"line": 12, "start": 5, "length": 2}`), a summary field and the place
/// in it (`{"field": "sections[1].items[0]", "start": 3, "length": 2}`), or a whole summary
/// field (`{"field": "people[2]"}`). Offsets count Unicode scalars, like Python's indices and
/// `RecallCandidate`.
public struct ReviewLocation: Codable, Equatable, Hashable, Sendable {
    public var line: Int?
    public var field: String?
    public var start: Int?
    public var length: Int?

    public init(line: Int? = nil, field: String? = nil, start: Int? = nil, length: Int? = nil) {
        self.line = line
        self.field = field
        self.start = start
        self.length = length
    }

    public static func line(_ line: Int, start: Int, length: Int) -> ReviewLocation {
        ReviewLocation(line: line, start: start, length: length)
    }

    public static func field(_ path: String, start: Int, length: Int) -> ReviewLocation {
        ReviewLocation(field: path, start: start, length: length)
    }

    /// The whole field, such as one entry of the summary's `people`.
    public static func wholeField(_ path: String) -> ReviewLocation {
        ReviewLocation(field: path)
    }

    /// The line or field it is in; nil for a location that names neither or both.
    public var unit: ReviewUnit? {
        switch (line, field) {
        case let (line?, nil): .line(line)
        case let (nil, field?): .field(field)
        default: nil
        }
    }
}

/// A transcript line or a summary field: what one item's text is in.
public enum ReviewUnit: Hashable, Sendable {
    case line(Int)
    case field(String)

    public var target: ReviewTarget {
        switch self {
        case .line: .transcript
        case .field: .summary
        }
    }
}

/// Which version of the content an item was made against (prd.md §5.16 `basis`). Transcript:
/// the transcript's `generation` and the SHA-256 of that whole line. Summary: the summary's id
/// and the SHA-256 of that whole field. Hashes are lowercase hex of the UTF-8 bytes.
public struct ReviewBasis: Codable, Equatable, Hashable, Sendable {
    public var generation: Int?
    public var lineHash: String?
    public var summaryId: UUID?
    public var fieldHash: String?

    public init(generation: Int? = nil, lineHash: String? = nil, summaryId: UUID? = nil, fieldHash: String? = nil) {
        self.generation = generation
        self.lineHash = lineHash
        self.summaryId = summaryId
        self.fieldHash = fieldHash
    }

    /// The hash of the line or field, whichever this basis has.
    var unitHash: String? { lineHash ?? fieldHash }
}

/// `text` at `location` of the content version `basis` names. Checked in full before anything
/// is changed there (`ReviewEngine.isValid`).
public struct ReviewPointer: Equatable, Hashable, Sendable {
    public var target: ReviewTarget
    public var location: ReviewLocation
    public var basis: ReviewBasis
    public var text: String

    public init(target: ReviewTarget, location: ReviewLocation, basis: ReviewBasis, text: String) {
        self.target = target
        self.location = location
        self.basis = basis
        self.text = text
    }

    /// The scalars it covers in its line or field: `start..<start + length`, or the whole field.
    var range: Range<Int> {
        let start = location.start ?? 0
        return start..<start + (location.length ?? text.unicodeScalars.count)
    }

    /// The same place of the same content version, with the same text (as written). A place
    /// someone kept (「原词无误」) is not flagged again while this holds.
    public func isSamePlace(as other: ReviewPointer) -> Bool {
        target == other.target && location.unit == other.location.unit && range == other.range
            && same(text, other.text) && basis.unitHash == other.basis.unitHash
    }
}

/// A row of `review_flag` (prd.md §5.16).
public struct ReviewFlag: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var recordingId: UUID
    public var target: ReviewTarget
    public var location: ReviewLocation
    public var basis: ReviewBasis
    /// The text at `location` when the item was made (for an automatic change: what it wrote).
    public var text: String
    /// 「听原声」 centre: the transcript line's start; nil when the text was not found in the
    /// transcript (then there is no 「听原声」).
    public var audioMs: Int?
    public var kind: ReviewKind
    /// Spellings to offer, from the glossary or the AI.
    public var candidates: [String]
    public var status: ReviewStatus
    /// What an automatic change replaced, for undo; nil otherwise.
    public var original: String?
    /// The misheard forms whose force-replacement made an automatic change (more than one when
    /// replacements ran into each other); each counts a rejection when it is undone. Empty for
    /// other items.
    public var sources: [String]
    public var createdAt: Date

    public init(id: UUID = UUID(), recordingId: UUID, target: ReviewTarget, location: ReviewLocation,
                basis: ReviewBasis, text: String, audioMs: Int? = nil, kind: ReviewKind, candidates: [String] = [],
                status: ReviewStatus = .open, original: String? = nil, sources: [String] = [], createdAt: Date) {
        self.id = id
        self.recordingId = recordingId
        self.target = target
        self.location = location
        self.basis = basis
        self.text = text
        self.audioMs = audioMs
        self.kind = kind
        self.candidates = candidates
        self.status = status
        self.original = original
        self.sources = sources
        self.createdAt = createdAt
    }

    public var pointer: ReviewPointer {
        ReviewPointer(target: target, location: location, basis: basis, text: text)
    }

    /// An automatic change that can be put back (`original` is what was there).
    public var isUndoable: Bool { status == .accepted && original != nil }
}

/// A change to one transcript line: `original` at `start` (Unicode scalars) becomes `suggested`.
/// Used for automatic changes (force-replacement, the AI adjudication) and for suggestions.
public struct ReviewChange: Equatable, Sendable {
    public var line: Int
    public var start: Int
    public var original: String
    public var suggested: String
    /// Spellings to offer when this is left for a person; `[suggested]` when not given.
    public var candidates: [String]
    /// For a force-replacement, the misheard forms that made it (`ForcedChange.sources`).
    public var sources: [String]

    public init(line: Int, start: Int, original: String, suggested: String, candidates: [String]? = nil,
                sources: [String] = []) {
        self.line = line
        self.start = start
        self.original = original
        self.suggested = suggested
        self.candidates = candidates ?? [suggested]
        self.sources = sources
    }

    public static func == (a: ReviewChange, b: ReviewChange) -> Bool {
        func list(_ x: [String], _ y: [String]) -> Bool { x.count == y.count && zip(x, y).allSatisfy { same($0, $1) } }
        return a.line == b.line && a.start == b.start && same(a.original, b.original) && same(a.suggested, b.suggested)
            && list(a.candidates, b.candidates) && list(a.sources, b.sources)
    }
}

/// One summary field as a review sees it: its path (`sections[1].items[0]`) and its text.
public struct ReviewField: Equatable, Sendable {
    public var path: String
    public var text: String

    public init(path: String, text: String) {
        self.path = path
        self.text = text
    }
}

/// What a recording's items are checked against: the transcript (nil `generation` when there is
/// none) and the summary (nil `summaryId` when there is none), fields in reading order.
public struct ReviewDocument: Equatable, Sendable {
    public var generation: Int?
    public var lines: [String]
    /// Each line's start in the audio; same count as `lines`.
    public var lineStartsMs: [Int]
    public var summaryId: UUID?
    public var fields: [ReviewField]

    public init(generation: Int? = nil, lines: [String] = [], lineStartsMs: [Int]? = nil, summaryId: UUID? = nil,
                fields: [ReviewField] = []) {
        self.generation = generation
        self.lines = lines
        self.lineStartsMs = lineStartsMs ?? Array(repeating: 0, count: lines.count)
        self.summaryId = summaryId
        self.fields = fields
    }

    public func text(of unit: ReviewUnit) -> String? {
        switch unit {
        case .line(let i): lines.indices.contains(i) ? lines[i] : nil
        case .field(let path): fields.first { $0.path == path }?.text
        }
    }

    /// The basis an item made now for `unit` gets; nil when the unit is not there.
    public func basis(for unit: ReviewUnit) -> ReviewBasis? {
        guard let text = text(of: unit) else { return nil }
        switch unit {
        case .line:
            guard let generation else { return nil }
            return ReviewBasis(generation: generation, lineHash: ReviewEngine.hash(text))
        case .field:
            guard let summaryId else { return nil }
            return ReviewBasis(summaryId: summaryId, fieldHash: ReviewEngine.hash(text))
        }
    }

    mutating func setText(_ text: String, of unit: ReviewUnit) {
        switch unit {
        case .line(let i): lines[i] = text
        case .field(let path):
            if let i = fields.firstIndex(where: { $0.path == path }) { fields[i].text = text }
        }
    }
}

/// Another place in the same recording with the same text as an item (prd.md §5.16), with a
/// little text on each side. `flagId` is the open item at this very place, if any; such places
/// are ticked by default, the rest are not.
public struct ReviewPlace: Equatable, Sendable {
    public var pointer: ReviewPointer
    public var before: String
    public var after: String
    public var flagId: UUID?
    public var isSelectedByDefault: Bool { flagId != nil }

    public init(pointer: ReviewPointer, before: String, after: String, flagId: UUID? = nil) {
        self.pointer = pointer
        self.before = before
        self.after = after
        self.flagId = flagId
    }
}

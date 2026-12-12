import Foundation

/// A typed view of one kind of exchange record.
///
/// Records about a thing the user edits a piece at a time (a recording's title, star, folder) merge
/// field by field. Generated documents (a transcript, a summary, chapters) are written whole under
/// one field, so two summaries generated at once on two devices never mix into one.
public protocol ExchangeContent: Codable, Equatable, Sendable {
    static var recordType: RecordType { get }
    /// Property names written as separate fields. Empty for a document written whole.
    static var fieldKeys: [String] { get }
}

extension ExchangeContent {
    static var isWhole: Bool { fieldKeys.isEmpty }
}

/// The single field a whole document lives in.
let documentField = "doc"

extension ExchangeRecord {
    /// Writes `content` with one stamp; only changed fields get it. A property that became nil is
    /// written as null, so clearing a star or leaving a folder reaches the other devices.
    @discardableResult
    public mutating func write<T: ExchangeContent>(_ content: T, stamp: Stamp) throws -> Bool {
        guard type == T.recordType else { throw ExchangeError.wrongType(expected: T.recordType, found: type) }
        let object = try ExchangeCoding.object(content)
        if T.isWhole { return write([documentField: .object(object)], stamp: stamp) }
        var values = object
        for key in T.fieldKeys where values[key] == nil { values[key] = .null }
        return write(values, stamp: stamp)
    }

    /// The content, or nil while a required field has not arrived (a record half-written by an
    /// interrupted sync stays out of the library until it is whole).
    public func read<T: ExchangeContent>(_ type: T.Type) throws -> T? {
        guard self.type == T.recordType else { throw ExchangeError.wrongType(expected: T.recordType, found: self.type) }
        if T.isWhole {
            guard case .object(let object)? = fields[documentField]?.value else { return nil }
            return try? ExchangeCoding.value(T.self, from: object)
        }
        return try? ExchangeCoding.value(T.self, from: values.filter { $0.value != .null })
    }

    public static func make<T: ExchangeContent>(_ name: RecordName, _ content: T, stamp: Stamp) throws -> ExchangeRecord {
        var record = ExchangeRecord(name: name)
        try record.write(content, stamp: stamp)
        return record
    }
}

// MARK: - Recording

/// A recording's metadata (record `rec-<uuid>`). The audio itself is an `Audio` record named
/// by its sha256, shared by every recording that holds the same bytes.
public struct ExchangeRecording: ExchangeContent {
    public static let recordType = RecordType.recording
    public static var fieldKeys: [String] { CodingKeys.allCases.map(\.rawValue) }

    /// Where it came from: `card`, `phone`, `mac`, `import`, `realtime`, `text`, or a source a
    /// newer version adds; shown as-is by older versions.
    public var source: String
    public var startedAt: Date
    public var durationMs: Int
    public var title: String
    /// Who set the title (`user`, `ai`, `imported`); nil for the default date title.
    public var titleSource: String?
    public var starredAt: Date?
    public var folderID: UUID?
    /// In 「最近删除」 since then; each device purges after its own 7 days.
    public var trashedAt: Date?
    /// `ContentKey` as text; nil for a text-only recording with no stable key.
    public var contentKey: String?
    /// The `Audio` record's sha256; nil for a text-only recording.
    public var audioSHA256: String?
    /// Offsets of the highlights marked while recording or listening (features.md X7).
    public var markOffsetsMs: [Int]
    public var createdAt: Date

    public init(source: String, startedAt: Date, durationMs: Int, title: String, titleSource: String? = nil,
                starredAt: Date? = nil, folderID: UUID? = nil, trashedAt: Date? = nil, contentKey: ContentKey?,
                audioSHA256: String?, markOffsetsMs: [Int] = [], createdAt: Date) {
        self.source = source
        self.startedAt = startedAt
        self.durationMs = durationMs
        self.title = title
        self.titleSource = titleSource
        self.starredAt = starredAt
        self.folderID = folderID
        self.trashedAt = trashedAt
        self.contentKey = contentKey?.description
        self.audioSHA256 = audioSHA256
        self.markOffsetsMs = markOffsetsMs
        self.createdAt = createdAt
    }

    public var parsedContentKey: ContentKey? { contentKey.flatMap { try? ContentKey(parsing: $0) } }

    public enum CodingKeys: String, CodingKey, CaseIterable {
        case source, startedAt, durationMs, title, titleSource, starredAt, folderID, trashedAt, contentKey,
             audioSHA256, markOffsetsMs, createdAt
    }
}

/// The stored audio of one or more recordings (record `audio-<sha256>`). The bytes travel as a
/// CloudKit asset beside this record; this is what a device needs before it downloads them.
public struct ExchangeAudio: ExchangeContent {
    public static let recordType = RecordType.audio
    public static let fieldKeys: [String] = []

    /// File extension of the stored format: `ogg` (Opus, from the card) or `m4a` (AAC).
    public var format: String
    public var size: Int
    public var durationMs: Int

    public init(format: String, size: Int, durationMs: Int) {
        self.format = format
        self.size = size
        self.durationMs = durationMs
    }
}

// MARK: - Documents

public struct ExchangeSegment: Codable, Equatable, Sendable {
    public var startMs: Int
    public var text: String
    public var speaker: Int?

    public init(startMs: Int, text: String, speaker: Int? = nil) {
        self.startMs = startMs
        self.text = text
        self.speaker = speaker
    }
}

/// The current transcript of a recording (record `tx-<recording uuid>`).
public struct ExchangeTranscript: ExchangeContent {
    public static let recordType = RecordType.transcript
    public static let fieldKeys: [String] = []

    public var segments: [ExchangeSegment]
    /// The text before polishing, when it was polished.
    public var originalSegments: [ExchangeSegment]?
    /// Names given to speaker 0, 1, …; empty strings for unnamed ones.
    public var speakerNames: [String]
    public var engine: String
    public var language: String
    public var createdAt: Date
    public var editedAt: Date?

    public init(segments: [ExchangeSegment], originalSegments: [ExchangeSegment]? = nil, speakerNames: [String] = [],
                engine: String, language: String, createdAt: Date, editedAt: Date? = nil) {
        self.segments = segments
        self.originalSegments = originalSegments
        self.speakerNames = speakerNames
        self.engine = engine
        self.language = language
        self.createdAt = createdAt
        self.editedAt = editedAt
    }
}

public struct ExchangeSection: Codable, Equatable, Sendable {
    public var heading: String
    public var items: [String]
    public var subsections: [ExchangeSection]

    public init(heading: String, items: [String], subsections: [ExchangeSection] = []) {
        self.heading = heading
        self.items = items
        self.subsections = subsections
    }
}

public struct ExchangeTodo: Codable, Equatable, Sendable {
    public var text: String
    public var done: Bool

    public init(text: String, done: Bool = false) {
        self.text = text
        self.done = done
    }
}

public struct ExchangeOutlineItem: Codable, Equatable, Sendable {
    public var title: String
    public var points: [String]

    public init(title: String, points: [String]) {
        self.title = title
        self.points = points
    }
}

/// The latest summary of a recording (record `sum-<recording uuid>`), in the columns the iPhone,
/// the Mac and the backend share (`prd.md` §8 `summaries.content`).
public struct ExchangeSummary: ExchangeContent {
    public static let recordType = RecordType.summary
    public static let fieldKeys: [String] = []

    public var scene: String
    public var title: String
    public var summary: String
    public var sections: [ExchangeSection]
    public var todos: [ExchangeTodo]
    public var tags: [String]
    public var people: [String]
    public var outline: [ExchangeOutlineItem]
    public var quotes: [String]
    public var model: String
    public var createdAt: Date

    public init(scene: String, title: String, summary: String, sections: [ExchangeSection] = [],
                todos: [ExchangeTodo] = [], tags: [String] = [], people: [String] = [],
                outline: [ExchangeOutlineItem] = [], quotes: [String] = [], model: String, createdAt: Date) {
        self.scene = scene
        self.title = title
        self.summary = summary
        self.sections = sections
        self.todos = todos
        self.tags = tags
        self.people = people
        self.outline = outline
        self.quotes = quotes
        self.model = model
        self.createdAt = createdAt
    }
}

public struct ExchangeChapter: Codable, Equatable, Sendable {
    public var segmentIndex: Int
    public var startMs: Int
    public var title: String
    public var summary: String

    public init(segmentIndex: Int, startMs: Int, title: String, summary: String) {
        self.segmentIndex = segmentIndex
        self.startMs = startMs
        self.title = title
        self.summary = summary
    }
}

/// Chapters of a recording (record `ch-<recording uuid>`, features.md X27).
public struct ExchangeChapters: ExchangeContent {
    public static let recordType = RecordType.chapters
    public static let fieldKeys: [String] = []

    public var chapters: [ExchangeChapter]
    /// Which text they were made from, as a digest of the transcript's lines: each device numbers
    /// its own transcript versions, so a version number would mean nothing on the other one.
    public var transcriptDigest: String
    public var model: String
    public var createdAt: Date

    public init(chapters: [ExchangeChapter], transcriptDigest: String, model: String, createdAt: Date) {
        self.chapters = chapters
        self.transcriptDigest = transcriptDigest
        self.model = model
        self.createdAt = createdAt
    }
}

// MARK: - Notes, folders, tombstones

/// A note taken while recording or listening (record `note-<uuid>`, features.md I1).
public struct ExchangeNote: ExchangeContent {
    public static let recordType = RecordType.note
    public static var fieldKeys: [String] { CodingKeys.allCases.map(\.rawValue) }

    public var recordingID: UUID
    public var offsetMs: Int
    public var text: String
    /// sha256 of the photo, which travels as an asset beside the record.
    public var photoSHA256: String?
    public var createdAt: Date
    public var trashedAt: Date?

    public init(recordingID: UUID, offsetMs: Int, text: String, photoSHA256: String? = nil,
                createdAt: Date, trashedAt: Date? = nil) {
        self.recordingID = recordingID
        self.offsetMs = offsetMs
        self.text = text
        self.photoSHA256 = photoSHA256
        self.createdAt = createdAt
        self.trashedAt = trashedAt
    }

    public enum CodingKeys: String, CodingKey, CaseIterable {
        case recordingID, offsetMs, text, photoSHA256, createdAt, trashedAt
    }
}

public struct ExchangeFolder: ExchangeContent {
    public static let recordType = RecordType.folder
    public static var fieldKeys: [String] { CodingKeys.allCases.map(\.rawValue) }

    public var name: String
    public var createdAt: Date

    public init(name: String, createdAt: Date) {
        self.name = name
        self.createdAt = createdAt
    }

    public enum CodingKeys: String, CodingKey, CaseIterable { case name, createdAt }
}

/// A record deleted for good (record `tomb-<name>`). Kept 30 days so a device that was offline
/// learns of it; a device that receives one removes its own copy and never touches a card.
public struct ExchangeTombstone: ExchangeContent {
    public static let recordType = RecordType.tombstone
    public static let fieldKeys: [String] = []
    public static let retention: TimeInterval = 30 * 24 * 3600

    public var deletedAt: Date
    /// When a duplicate recording was folded into another: the recording it now lives on as.
    public var mergedInto: UUID?

    public init(deletedAt: Date, mergedInto: UUID? = nil) {
        self.deletedAt = deletedAt
        self.mergedInto = mergedInto
    }

    public func isExpired(now: Date) -> Bool { now.timeIntervalSince(deletedAt) > Self.retention }
}

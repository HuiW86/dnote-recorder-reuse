import Foundation

/// The kinds of exchange record (ADR-017 decision 2).
public enum RecordType: String, Codable, CaseIterable, Sendable {
    case recording = "Recording"
    case audio = "Audio"
    case transcript = "Transcript"
    case summary = "Summary"
    case chapters = "Chapters"
    case note = "Note"
    case folder = "Folder"
    case tombstone = "Tombstone"

    var prefix: String {
        switch self {
        case .recording: "rec"
        case .audio: "audio"
        case .transcript: "tx"
        case .summary: "sum"
        case .chapters: "ch"
        case .note: "note"
        case .folder: "folder"
        case .tombstone: "tomb"
        }
    }
}

/// The name of an exchange record, the same on every device: `rec-<uuid>`, `audio-<sha256>`,
/// `tomb-<name of the deleted record>`. A recording's transcript, summary and chapters are named
/// after the recording, so each device finds them without a lookup.
public struct RecordName: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let type: RecordType
    /// A lowercased UUID, a sha256 in lowercase hex, or for a tombstone the deleted record's name.
    public let key: String

    public var description: String { "\(type.prefix)-\(key)" }

    public static func < (a: RecordName, b: RecordName) -> Bool { a.description < b.description }

    public static func recording(_ id: UUID) -> RecordName { .init(type: .recording, key: id.uuidString.lowercased()) }
    public static func transcript(_ recording: UUID) -> RecordName { .init(type: .transcript, key: recording.uuidString.lowercased()) }
    public static func summary(_ recording: UUID) -> RecordName { .init(type: .summary, key: recording.uuidString.lowercased()) }
    public static func chapters(_ recording: UUID) -> RecordName { .init(type: .chapters, key: recording.uuidString.lowercased()) }
    public static func note(_ id: UUID) -> RecordName { .init(type: .note, key: id.uuidString.lowercased()) }
    public static func folder(_ id: UUID) -> RecordName { .init(type: .folder, key: id.uuidString.lowercased()) }

    public static func audio(sha256: String) throws -> RecordName {
        guard ContentKey.isSHA256(sha256) else { throw ExchangeError.badRecordName("audio-\(sha256)") }
        return .init(type: .audio, key: sha256)
    }

    public static func tombstone(for name: RecordName) -> RecordName {
        .init(type: .tombstone, key: name.description)
    }

    private init(type: RecordType, key: String) {
        self.type = type
        self.key = key
    }

    /// Parses a name read from iCloud; rejects anything this version would not write.
    public init(parsing text: String) throws {
        guard let type = RecordType.allCases.first(where: { text.hasPrefix($0.prefix + "-") }) else {
            throw ExchangeError.badRecordName(text)
        }
        let key = String(text.dropFirst(type.prefix.count + 1))
        switch type {
        case .audio:
            guard ContentKey.isSHA256(key) else { throw ExchangeError.badRecordName(text) }
        case .tombstone:
            let target = try RecordName(parsing: key)
            guard target.type != .tombstone else { throw ExchangeError.badRecordName(text) }
        default:
            guard let id = UUID(uuidString: key), id.uuidString.lowercased() == key else {
                throw ExchangeError.badRecordName(text)
            }
        }
        self.init(type: type, key: key)
    }

    /// The recording a transcript, summary or chapters record belongs to, or the recording itself.
    public var recordingID: UUID? {
        switch type {
        case .recording, .transcript, .summary, .chapters: UUID(uuidString: key)
        default: nil
        }
    }

    /// For a tombstone: the record it deletes.
    public var target: RecordName? {
        type == .tombstone ? try? RecordName(parsing: key) : nil
    }
}

/// Tells whether two recordings with different library ids hold the same recording
/// (ADR-017 decision 3): one copied from the card on the phone and again on the Mac, or one file
/// imported on both.
public enum ContentKey: Hashable, Sendable, CustomStringConvertible {
    /// A file on a D·NOTE card: SHA-256 of the card's serial number (never the number itself,
    /// CLAUDE.md rule 4) and the file's name on the card.
    case card(snSHA256: String, fileName: String)
    /// Anything else: the sha256 of the stored audio.
    case audio(sha256: String)

    public init(cardSNSHA256 hash: String, fileName: String) throws {
        let hash = hash.lowercased()
        guard Self.isSHA256(hash), !fileName.isEmpty, !fileName.contains(":") else {
            throw ExchangeError.badContentKey("card:\(fileName)")
        }
        self = .card(snSHA256: hash, fileName: fileName)
    }

    public init(audioSHA256 hash: String) throws {
        let hash = hash.lowercased()
        guard Self.isSHA256(hash) else { throw ExchangeError.badContentKey("sha256:\(hash)") }
        self = .audio(sha256: hash)
    }

    public init(parsing text: String) throws {
        let parts = text.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        switch (parts.first, parts.count) {
        case ("card", 3): try self.init(cardSNSHA256: parts[1], fileName: parts[2])
        case ("sha256", 2): try self.init(audioSHA256: parts[1])
        default: throw ExchangeError.badContentKey(text)
        }
        guard description == text else { throw ExchangeError.badContentKey(text) }
    }

    public var description: String {
        switch self {
        case .card(let hash, let name): "card:\(hash):\(name)"
        case .audio(let hash): "sha256:\(hash)"
        }
    }

    static func isSHA256(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

import Foundation
import GRDB

// 声纹认人 (features.md X38, ADR-018, prd.md §5.21). A voiceprint is biometric data: it stays in
// this database on this device. Nothing here exports, shares or syncs it, and no other module
// may read these tables for that.

/// A person whose voice the user chose to keep, listed in 「说话人管理」.
public struct Voiceprint: Codable, Equatable, Sendable, Identifiable, FetchableRecord, PersistableRecord {
    public var id: UUID
    public var name: String
    /// The user's own voice, 「我」. At most one.
    public var isMe: Bool
    /// When the user ticked 「对方已同意保存声纹」; nil for 「我」 (ADR-018 decision 1).
    public var consentedAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), name: String, isMe: Bool, consentedAt: Date?, createdAt: Date, updatedAt: Date) {
        self.id = id
        self.name = name
        self.isMe = isMe
        self.consentedAt = consentedAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public static let databaseTableName = "voiceprint"
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    public static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    /// Longest name kept.
    public static let nameLimit = 40
}

/// Which microphone a sample was heard through: the same voice sounds different on the card
/// and on a phone, so a person may need one sample of each (ADR-018 decision 3).
public enum VoiceSource: String, Codable, Sendable, CaseIterable {
    case card
    case phone
    /// A Mac's microphone or system audio.
    case mac
    /// Imported audio or a podcast: unknown microphone.
    case other
}

/// One embedding of a person's voice, and where it came from so it can be worked out again from
/// the recording when the model changes (ADR-018 decision 3). No audio is kept here.
public struct VoiceprintSample: Codable, Equatable, Sendable, Identifiable, FetchableRecord, PersistableRecord {
    public var id: UUID
    public var voiceprintId: UUID
    /// The embedding model; samples of another model are never compared with this one's.
    public var model: String
    public var source: String
    /// Float32 little-endian (`embedding`).
    public var vector: Data
    /// nil for 朗读录入 (the reading is not kept) or once the recording is deleted for good.
    public var recordingId: UUID?
    /// JSON `[[startMs, endMs], ...]` of the speech used, in the recording.
    public var spans: String
    public var speechMs: Int
    public var createdAt: Date

    public init(id: UUID = UUID(), voiceprintId: UUID, model: String, source: VoiceSource, embedding: [Float],
                recordingId: UUID?, spans: [ClosedRange<Int>], speechMs: Int, createdAt: Date) {
        self.id = id
        self.voiceprintId = voiceprintId
        self.model = model
        self.source = source.rawValue
        self.vector = Self.encode(embedding)
        self.recordingId = recordingId
        self.spans = Self.encode(spans)
        self.speechMs = speechMs
        self.createdAt = createdAt
    }

    public static let databaseTableName = "voiceprint_sample"
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    public static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    /// Samples kept per person and model; a new one replaces the oldest of the same source, or
    /// else the oldest (ADR-018 decision 4).
    public static let limit = 5

    public var embedding: [Float] {
        let count = vector.count / 4
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var bits: UInt32 = 0
            for b in 0..<4 { bits |= UInt32(vector[vector.startIndex + i * 4 + b]) << (8 * b) }
            out[i] = Float(bitPattern: bits)
        }
        return out
    }

    public var voiceSource: VoiceSource { VoiceSource(rawValue: source) ?? .other }

    public var spanRanges: [ClosedRange<Int>] {
        guard let pairs = try? JSONDecoder().decode([[Int]].self, from: Data(spans.utf8)) else { return [] }
        return pairs.compactMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]...$0[1] : nil }
    }

    static func encode(_ embedding: [Float]) -> Data {
        var data = Data(capacity: embedding.count * 4)
        for value in embedding {
            let bits = value.bitPattern
            for b in 0..<4 { data.append(UInt8((bits >> (8 * b)) & 0xFF)) }
        }
        return data
    }

    static func encode(_ spans: [ClosedRange<Int>]) -> String {
        let pairs = spans.map { [$0.lowerBound, $0.upperBound] }
        let data = (try? JSONEncoder().encode(pairs)) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// How a recording's numbered speaker got its name (ADR-018 decision 4).
public enum SpeakerMatch: String, Codable, Sendable {
    /// Matched a voiceprint with high confidence: shown with 「自动认出」, one tap undoes it.
    case auto
    /// Matched with medium confidence: shown as 「可能是 X？」 until the user says yes or no.
    case suggested
    /// The user said yes to a suggestion, or chose the person by hand.
    case confirmed
    /// A name typed by the user, tied to no voiceprint (also what is left when one is deleted).
    case named
}

/// Who 「发言人 N」 of one recording is. Rows are replaced whenever the speakers are worked out
/// again, since the numbers change with them.
public struct RecordingSpeaker: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public var recordingId: UUID
    /// The transcript's speaker number (`TranscriptSegment.speaker`).
    public var speaker: Int
    /// What to show instead of 「发言人 N」; for `suggested` this is the person suggested, not
    /// yet shown as the name.
    public var name: String?
    public var voiceprintId: UUID?
    public var match: String
    /// Cosine similarity of the match, for `auto` and `suggested`.
    public var similarity: Double?

    public init(recordingId: UUID, speaker: Int, name: String?, voiceprintId: UUID?, match: SpeakerMatch,
                similarity: Double? = nil) {
        self.recordingId = recordingId
        self.speaker = speaker
        self.name = name
        self.voiceprintId = voiceprintId
        self.match = match.rawValue
        self.similarity = similarity
    }

    public static let databaseTableName = "recording_speaker"
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    public static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    public var matchKind: SpeakerMatch { SpeakerMatch(rawValue: match) ?? .named }

    /// The name to show for this speaker now; nil keeps 「发言人 N」 (a suggestion is not a name yet).
    public var shownName: String? { matchKind == .suggested ? nil : name }
}

public enum VoiceprintError: Error, Equatable, Sendable {
    case emptyName
    /// Someone else's voice needs 「对方已同意保存声纹」 ticked first (ADR-018 decision 1).
    case consentRequired
    /// There is already a 「我」.
    case meExists
    case notFound
    /// The speaker's name changed after the rename was offered; nothing was saved.
    case changedMeanwhile
    /// 合并发言人: the two speakers are already different people (two voiceprints, or two names
    /// the user gave), so they are not merged.
    case differentPeople
}

/// 合并发言人 (X30): what merging one speaker of a recording into another will do, worked out
/// before the user confirms, and the state it was worked out from. `mergeSpeakers` writes only
/// while the recording is still in exactly that state.
public struct SpeakerMergePlan: Equatable, Sendable {
    public let recordingId: UUID
    /// The speaker that goes away.
    public let source: Int
    /// The speaker its lines join.
    public let target: Int
    /// Lines that change from `source` to `target`.
    public let movedLines: Int
    /// Who `target` is after the merge; nil for 「发言人 N」 (N = target + 1).
    public let result: RecordingSpeaker?
    // The state the plan was made from.
    let generation: Int
    let speakers: [Int?]
    let sourceRow: RecordingSpeaker?
    let targetRow: RecordingSpeaker?

    /// The name shown for `target` after the merge.
    public var resultName: String { result?.shownName ?? "发言人 \(target + 1)" }

    /// Strongest first: what the user gave beats a voice guess.
    private static func rank(_ row: RecordingSpeaker?) -> Int {
        guard let row else { return 0 }
        switch row.matchKind {
        case .confirmed: return 4
        case .named: return row.name?.isEmpty == false ? 3 : 0
        case .auto: return 2
        case .suggested: return 1
        }
    }

    /// Who the merged speaker is, or `differentPeople`: two voiceprints (confirmed or recognised)
    /// that differ, or two names the user gave that differ, are two people.
    static func merged(_ source: RecordingSpeaker?, into target: RecordingSpeaker?, as number: Int)
        throws -> RecordingSpeaker? {
        func bound(_ row: RecordingSpeaker?) -> UUID? {
            guard let row, row.matchKind == .auto || row.matchKind == .confirmed else { return nil }
            return row.voiceprintId
        }
        func given(_ row: RecordingSpeaker?) -> String? {
            guard let row, row.matchKind == .confirmed || row.matchKind == .named,
                  let name = row.name, !name.isEmpty else { return nil }
            return name
        }
        if let a = bound(source), let b = bound(target), a != b { throw VoiceprintError.differentPeople }
        if let a = given(source), let b = given(target), a != b { throw VoiceprintError.differentPeople }
        guard var kept = rank(source) > rank(target) ? source : target ?? source, rank(kept) > 0 else { return nil }
        kept.speaker = number
        return kept
    }
}

/// One speaker of one recording.
public struct SpeakerRef: Hashable, Sendable {
    public var recordingId: UUID
    public var speaker: Int

    public init(recordingId: UUID, speaker: Int) {
        self.recordingId = recordingId
        self.speaker = speaker
    }
}

/// Which other recordings 「其他录音里同一个人也改」 may reach (X30, `speakerRenameScope`).
public enum SpeakerRenameScope: Equatable, Sendable {
    /// No identity the user confirmed: a bare 「发言人 N」, an unconfirmed voice match, or a typed
    /// name no other recording uses. Same numbers in other recordings are other people.
    case thisRecordingOnly
    /// A person from 「说话人管理」 the user chose or confirmed here: renaming the person renames
    /// every recording tied to them (`confirmedRecordings` confirmed by the user, `autoRecordings`
    /// recognised automatically and still marked so).
    case person(id: UUID, name: String, confirmedRecordings: Int, autoRecordings: Int)
    /// A name the user typed, also typed for these speakers of other recordings; the user ticks
    /// which ones are the same person.
    case sameTypedName(name: String, candidates: [SpeakerRef])
}

extension RecordingLibrary {
    // MARK: 说话人管理

    /// Everyone with a voiceprint: 「我」 first, then by name.
    public func voiceprints() throws -> [Voiceprint] {
        try database.writer.read { db in
            try Voiceprint.order(Column("is_me").desc, Column("name"), Column("created_at")).fetchAll(db)
        }
    }

    /// Adds a person. Someone other than 「我」 needs `consented` (the user ticked that they agreed).
    @discardableResult
    public func addVoiceprint(name: String, isMe: Bool, consented: Bool, now: Date = Date()) throws -> Voiceprint {
        let name = try Self.cleanName(name)
        guard isMe || consented else { throw VoiceprintError.consentRequired }
        return try database.writer.write { db in
            if isMe, try Voiceprint.filter(Column("is_me") == true).fetchCount(db) > 0 { throw VoiceprintError.meExists }
            let person = Voiceprint(name: name, isMe: isMe, consentedAt: isMe ? nil : now, createdAt: now, updatedAt: now)
            try person.insert(db)
            return person
        }
    }

    /// Renames a person, and the speakers named after them in every recording (X30 「全库替换」).
    public func renameVoiceprint(id: UUID, to name: String, now: Date = Date()) throws {
        let name = try Self.cleanName(name)
        try database.writer.write { db in
            guard var person = try Voiceprint.fetchOne(db, key: id) else { throw VoiceprintError.notFound }
            person.name = name
            person.updatedAt = now
            try person.update(db)
            try db.execute(sql: "UPDATE recording_speaker SET name = ? WHERE voiceprint_id = ?", arguments: [name, id])
        }
    }

    /// Deletes a person's voiceprint and every sample of it. Names already on transcripts stay
    /// (as typed names); suggestions of this person go (ADR-018 decision 7).
    public func deleteVoiceprint(id: UUID) throws {
        try database.writer.write { db in try Self.deleteVoiceprints(db, ids: [id]) }
    }

    /// 「删除全部声纹」.
    public func deleteAllVoiceprints() throws {
        try database.writer.write { db in
            try Self.deleteVoiceprints(db, ids: try Voiceprint.fetchAll(db).map(\.id))
        }
    }

    private static func deleteVoiceprints(_ db: Database, ids: [UUID]) throws {
        for id in ids {
            try db.execute(sql: "DELETE FROM recording_speaker WHERE voiceprint_id = ? AND match = ?",
                           arguments: [id, SpeakerMatch.suggested.rawValue])
            try db.execute(sql: "UPDATE recording_speaker SET voiceprint_id = NULL, match = ?, similarity = NULL WHERE voiceprint_id = ?",
                           arguments: [SpeakerMatch.named.rawValue, id])
            try db.execute(sql: "DELETE FROM voiceprint_sample WHERE voiceprint_id = ?", arguments: [id])
            _ = try Voiceprint.deleteOne(db, key: id)
        }
    }

    private static func cleanName(_ name: String) throws -> String {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Voiceprint.nameLimit))
        guard !trimmed.isEmpty else { throw VoiceprintError.emptyName }
        return trimmed
    }

    // MARK: Samples

    /// Keeps one more sample of a person's voice, dropping the oldest of the same source and
    /// model (or else the oldest of that model) beyond `VoiceprintSample.limit`.
    @discardableResult
    public func addVoiceprintSample(_ sample: VoiceprintSample) throws -> VoiceprintSample {
        try database.writer.write { db in
            guard try Voiceprint.fetchOne(db, key: sample.voiceprintId) != nil else { throw VoiceprintError.notFound }
            try sample.insert(db)
            var kept = try VoiceprintSample
                .filter(Column("voiceprint_id") == sample.voiceprintId && Column("model") == sample.model)
                .order(Column("created_at"))
                .fetchAll(db)
            while kept.count > VoiceprintSample.limit {
                let index = kept.firstIndex { $0.source == sample.source && $0.id != sample.id }
                    ?? kept.firstIndex { $0.id != sample.id }!
                try kept[index].delete(db)
                kept.remove(at: index)
            }
            try db.execute(sql: "UPDATE voiceprint SET updated_at = ? WHERE id = ?",
                           arguments: [sample.createdAt, sample.voiceprintId])
            return sample
        }
    }

    /// Every sample of one embedding model, oldest first.
    public func voiceprintSamples(model: String) throws -> [VoiceprintSample] {
        try database.writer.read { db in
            try VoiceprintSample.filter(Column("model") == model).order(Column("created_at")).fetchAll(db)
        }
    }

    // MARK: Speakers of a recording

    /// Who the numbered speakers of a recording are, by number.
    public func recordingSpeakers(recordingId: UUID) throws -> [RecordingSpeaker] {
        try database.writer.read { db in
            try RecordingSpeaker.filter(Column("recording_id") == recordingId).order(Column("speaker")).fetchAll(db)
        }
    }

    /// Replaces all of a recording's speaker rows: after the speakers were worked out again the
    /// numbers mean other voices, so old names cannot be kept.
    public func replaceRecordingSpeakers(recordingId: UUID, with speakers: [RecordingSpeaker]) throws {
        try database.writer.write { db in
            try RecordingSpeaker.filter(Column("recording_id") == recordingId).deleteAll(db)
            for var speaker in speakers {
                speaker.recordingId = recordingId
                try speaker.insert(db)
            }
        }
    }

    /// Names one speaker of a recording: by hand (`voiceprintId` nil, `.named`), or as a person
    /// with a voiceprint (`.confirmed`). An empty name goes back to 「发言人 N」.
    public func nameSpeaker(recordingId: UUID, speaker: Int, name: String, voiceprintId: UUID? = nil) throws {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Voiceprint.nameLimit))
        try database.writer.write { db in
            try RecordingSpeaker.filter(Column("recording_id") == recordingId && Column("speaker") == speaker).deleteAll(db)
            guard !trimmed.isEmpty || voiceprintId != nil else { return }
            var shown = trimmed
            if let voiceprintId {
                guard let person = try Voiceprint.fetchOne(db, key: voiceprintId) else { throw VoiceprintError.notFound }
                shown = person.name
            }
            try RecordingSpeaker(recordingId: recordingId, speaker: speaker, name: shown, voiceprintId: voiceprintId,
                                 match: voiceprintId == nil ? .named : .confirmed).insert(db)
        }
    }

    // MARK: 改名时「其他录音里同一个人也改」(X30)

    private static func speakerRow(_ db: Database, recordingId: UUID, speaker: Int) throws -> RecordingSpeaker? {
        try RecordingSpeaker.filter(Column("recording_id") == recordingId && Column("speaker") == speaker).fetchOne(db)
    }

    /// What 「其他录音里同一个人也改」 may offer for one speaker. Who counts as the same person is
    /// never worked out from the speaker number or a voice guess: only a person the user confirmed,
    /// or a name the user typed.
    public func speakerRenameScope(recordingId: UUID, speaker: Int) throws -> SpeakerRenameScope {
        try database.writer.read { db in
            guard let row = try Self.speakerRow(db, recordingId: recordingId, speaker: speaker)
            else { return .thisRecordingOnly }
            switch row.matchKind {
            case .confirmed:
                guard let id = row.voiceprintId, let person = try Voiceprint.fetchOne(db, key: id) else {
                    return .thisRecordingOnly
                }
                func otherRecordings(_ kind: SpeakerMatch) throws -> Int {
                    try Int.fetchOne(db, sql: """
                        SELECT COUNT(DISTINCT rs.recording_id) FROM recording_speaker rs
                        JOIN recording r ON r.id = rs.recording_id
                        WHERE rs.voiceprint_id = ? AND rs.recording_id != ? AND rs.match = ? AND r.trashed_at IS NULL
                        """, arguments: [id, recordingId, kind.rawValue]) ?? 0
                }
                return try .person(id: id, name: person.name, confirmedRecordings: otherRecordings(.confirmed),
                                   autoRecordings: otherRecordings(.auto))
            case .named:
                guard let name = row.name, !name.isEmpty else { return .thisRecordingOnly }
                let rows = try Row.fetchAll(db, sql: """
                    SELECT rs.recording_id, rs.speaker FROM recording_speaker rs
                    JOIN recording r ON r.id = rs.recording_id
                    WHERE rs.match = ? AND rs.voiceprint_id IS NULL AND rs.name = ? AND rs.recording_id != ?
                      AND r.trashed_at IS NULL
                    ORDER BY r.started_at DESC, rs.speaker
                    """, arguments: [SpeakerMatch.named.rawValue, name, recordingId])
                let candidates = rows.map { found -> SpeakerRef in
                    let other: UUID = found["recording_id"]
                    let number: Int = found["speaker"]
                    return SpeakerRef(recordingId: other, speaker: number)
                }
                return candidates.isEmpty ? .thisRecordingOnly : .sameTypedName(name: name, candidates: candidates)
            case .auto, .suggested:
                // A voice match the user has not confirmed is a guess.
                return .thisRecordingOnly
            }
        }
    }

    /// Renames one speaker and, in the same write, the speakers the user ticked in other
    /// recordings (`alsoIn`, from `.sameTypedName`). Each ticked speaker is renamed only if it
    /// still carries the typed name `expectedName` and no voiceprint, so a list gone stale
    /// changes nothing it did not show. Returns how many other recordings changed.
    /// With `.person`, rename the person instead (`renameVoiceprint`).
    @discardableResult
    public func renameSpeaker(recordingId: UUID, speaker: Int, to name: String, expectedName: String,
                              alsoIn others: [SpeakerRef]) throws -> Int {
        let newName = try Self.cleanName(name)
        return try database.writer.write { db in
            guard let row = try Self.speakerRow(db, recordingId: recordingId, speaker: speaker),
                  row.matchKind == .named, row.voiceprintId == nil, row.name == expectedName
            else { throw VoiceprintError.changedMeanwhile }
            try db.execute(sql: "UPDATE recording_speaker SET name = ? WHERE recording_id = ? AND speaker = ?",
                           arguments: [newName, recordingId, speaker])
            var changed = Set<UUID>()
            for other in others where other.recordingId != recordingId {
                try db.execute(sql: """
                    UPDATE recording_speaker SET name = ? WHERE recording_id = ? AND speaker = ?
                      AND match = ? AND voiceprint_id IS NULL AND name = ?
                    """, arguments: [newName, other.recordingId, other.speaker, SpeakerMatch.named.rawValue, expectedName])
                if db.changesCount > 0 { changed.insert(other.recordingId) }
            }
            return changed.count
        }
    }

    // MARK: 合并发言人 (X30)

    /// What merging `source` into `target` in this recording would do. Throws `differentPeople`
    /// when they are two people already, `changedMeanwhile` when either speaker is not on the
    /// transcript. Writes nothing.
    public func speakerMergePlan(recordingId: UUID, from source: Int, into target: Int) throws -> SpeakerMergePlan {
        try database.writer.read { db in try Self.mergePlan(db, recordingId: recordingId, from: source, into: target) }
    }

    private static func mergePlan(_ db: Database, recordingId: UUID, from source: Int, into target: Int) throws
        -> SpeakerMergePlan {
        guard source != target, let transcript = try Transcript.fetchOne(db, key: recordingId) else {
            throw VoiceprintError.changedMeanwhile
        }
        let speakers = transcript.segments.map(\.speaker)
        let moved = speakers.filter { $0 == source }.count
        guard moved > 0, speakers.contains(target) else { throw VoiceprintError.changedMeanwhile }
        let sourceRow = try speakerRow(db, recordingId: recordingId, speaker: source)
        let targetRow = try speakerRow(db, recordingId: recordingId, speaker: target)
        return SpeakerMergePlan(recordingId: recordingId, source: source, target: target, movedLines: moved,
                                result: try SpeakerMergePlan.merged(sourceRow, into: targetRow, as: target),
                                generation: transcript.generation, speakers: speakers,
                                sourceRow: sourceRow, targetRow: targetRow)
    }

    /// Merges the speakers as `plan` says, in one write: the lines of `source` (also those kept
    /// for 恢复原文) become `target`'s; text, times and `generation` stay; `target` is named as
    /// planned and `source`'s name row goes. Voiceprints, their samples and other recordings are
    /// not touched. Throws `changedMeanwhile`, writing nothing, when the transcript's lines or
    /// speakers or either speaker's name changed since the plan was made.
    public func mergeSpeakers(_ plan: SpeakerMergePlan) throws {
        try database.writer.write { db in
            guard try Self.mergePlan(db, recordingId: plan.recordingId, from: plan.source, into: plan.target) == plan,
                  var transcript = try Transcript.fetchOne(db, key: plan.recordingId)
            else { throw VoiceprintError.changedMeanwhile }
            for i in transcript.segments.indices where transcript.segments[i].speaker == plan.source {
                transcript.segments[i].speaker = plan.target
            }
            if var original = transcript.originalSegments {
                for i in original.indices where original[i].speaker == plan.source { original[i].speaker = plan.target }
                transcript.originalSegments = original
            }
            try transcript.update(db)
            try RecordingSpeaker.filter(Column("recording_id") == plan.recordingId
                && [plan.source, plan.target].contains(Column("speaker"))).deleteAll(db)
            try plan.result?.insert(db)
        }
    }

    /// 「是 X」 on a suggestion, or keeping an automatic match: it becomes `.confirmed`.
    public func confirmSpeaker(recordingId: UUID, speaker: Int) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE recording_speaker SET match = ? WHERE recording_id = ? AND speaker = ? AND voiceprint_id IS NOT NULL",
                           arguments: [SpeakerMatch.confirmed.rawValue, recordingId, speaker])
        }
    }

    /// 「不是」 on a suggestion, or undoing 「自动认出」: back to 「发言人 N」.
    public func rejectSpeakerMatch(recordingId: UUID, speaker: Int) throws {
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM recording_speaker WHERE recording_id = ? AND speaker = ? AND match IN (?, ?)",
                           arguments: [recordingId, speaker, SpeakerMatch.auto.rawValue, SpeakerMatch.suggested.rawValue])
        }
    }
}

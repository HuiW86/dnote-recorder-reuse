import Foundation
import GRDB

/// A note taken while recording or listening (features.md I1): a line of text, a photo, or a
/// photo with a caption, at a position of the recording. Notes made while a card or the phone
/// is still recording are keyed by that recording's source, as marks are, because the
/// recording reaches the library only later (`NoteSource`).
public struct RecordingNote: Codable, Equatable, Sendable, Identifiable, FetchableRecord, PersistableRecord {
    public var id: UUID
    public var sourceKey: String
    public var offsetMs: Int
    public var text: String
    /// File name in the library's `notes/` folder; nil for a text note.
    public var photoFile: String?
    public var createdAt: Date
    /// Deleted by the user: kept, hidden, for 「撤销」 and until 最近删除 is emptied (30 days).
    public var trashedAt: Date?

    public init(id: UUID = UUID(), sourceKey: String, offsetMs: Int, text: String, photoFile: String? = nil,
                createdAt: Date, trashedAt: Date? = nil) {
        self.id = id
        self.sourceKey = sourceKey
        self.offsetMs = offsetMs
        self.text = text
        self.photoFile = photoFile
        self.createdAt = createdAt
        self.trashedAt = trashedAt
    }

    public static let databaseTableName = "recording_note"
    public static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    public static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase

    /// Longest text kept.
    public static let textLimit = 500
}

/// Which recording a note belongs to, before and after the recording is in the library.
public enum NoteSource {
    /// A card recording, by the card file it will be synced from.
    public static func card(deviceId: UUID, fileName: String) -> String { "card:\(deviceId.uuidString):\(fileName)" }

    /// A phone recording, by when it started (in ms; the stored recording keeps that time).
    public static func phone(startedAt: Date) -> String {
        "phone:\(Int64((startedAt.timeIntervalSince1970 * 1000).rounded()))"
    }

    /// A recording already in the library.
    public static func recording(_ id: UUID) -> String { "rec:\(id.uuidString)" }

    /// Every key a stored recording's notes can have.
    public static func keys(for recording: Recording) -> [String] {
        var keys = [Self.recording(recording.id)]
        if let deviceId = recording.deviceId, let name = recording.cardFileName {
            keys.append(card(deviceId: deviceId, fileName: name))
        }
        if recording.source == .phone { keys.append(phone(startedAt: recording.startedAt)) }
        return keys
    }
}

extension AudioStore {
    /// Photos of notes (features.md I1).
    public var notesDir: URL { root.appendingPathComponent("notes", isDirectory: true) }
}

extension RecordingLibrary {
    /// Adds a note; a photo is written to `notes/` first. Text is trimmed and cut to
    /// `RecordingNote.textLimit`; a note with neither text nor photo is not added (nil).
    @discardableResult
    public func addNote(sourceKey: String, offsetMs: Int, text: String, photo: Data? = nil,
                        now: Date = Date()) throws -> RecordingNote? {
        let trimmed = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(RecordingNote.textLimit))
        guard !trimmed.isEmpty || photo != nil else { return nil }
        let id = UUID()
        var file: String?
        if let photo {
            try FileManager.default.createDirectory(at: store.notesDir, withIntermediateDirectories: true)
            let name = "\(id.uuidString).jpg"
            try photo.write(to: store.notesDir.appendingPathComponent(name), options: .atomic)
            file = name
        }
        let note = RecordingNote(id: id, sourceKey: sourceKey, offsetMs: max(0, offsetMs), text: trimmed,
                                 photoFile: file, createdAt: now)
        do {
            try database.writer.write { db in try note.insert(db) }
        } catch {
            if let file { try? FileManager.default.removeItem(at: store.notesDir.appendingPathComponent(file)) }
            throw error
        }
        return note
    }

    /// Notes of a stored recording within its length, oldest position first; deleted ones left out.
    public func notes(for recording: Recording) throws -> [RecordingNote] {
        try notes(keys: NoteSource.keys(for: recording)).filter { $0.offsetMs <= recording.durationMs }
    }

    /// Notes made under a key, such as the recording running now.
    public func notes(sourceKey: String) throws -> [RecordingNote] {
        try notes(keys: [sourceKey])
    }

    private func notes(keys: [String]) throws -> [RecordingNote] {
        try database.writer.read { db in
            try RecordingNote
                .filter(keys.contains(Column("source_key")) && Column("trashed_at") == nil)
                .order(Column("offset_ms"), Column("created_at"))
                .fetchAll(db)
        }
    }

    /// Gives the notes made under one key another, such as a phone recording's once it is stored.
    public func moveNotes(from oldKey: String, to newKey: String) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE recording_note SET source_key = ? WHERE source_key = ?",
                           arguments: [newKey, oldKey])
        }
    }

    /// Where a note's photo is; nil for a text note.
    public func photoURL(of note: RecordingNote) -> URL? {
        note.photoFile.map { store.notesDir.appendingPathComponent($0) }
    }

    /// Deleting a note hides it; `restoreNote` undoes that, and `purgeTrash` removes it for good
    /// after the same 30 days as a recording (features.md I1).
    public func trashNote(id: UUID, now: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE recording_note SET trashed_at = ? WHERE id = ?", arguments: [now, id])
        }
    }

    public func restoreNote(id: UUID) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE recording_note SET trashed_at = NULL WHERE id = ?", arguments: [id])
        }
    }

    /// Removes notes for good, with their photos.
    func deleteNotes(_ notes: [RecordingNote]) throws {
        guard !notes.isEmpty else { return }
        try database.writer.write { db in
            for note in notes { try note.delete(db) }
        }
        for note in notes {
            if let url = photoURL(of: note) { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Notes deleted at or before `cutoff`, removed with their photos. Returns how many.
    @discardableResult
    func purgeTrashedNotes(trashedBefore cutoff: Date) throws -> Int {
        let expired = try database.writer.read { db in
            try RecordingNote.filter(Column("trashed_at") != nil && Column("trashed_at") <= cutoff).fetchAll(db)
        }
        try deleteNotes(expired)
        return expired.count
    }

    /// Every note of a recording being deleted for good, trashed or not.
    func allNotes(for recording: Recording) throws -> [RecordingNote] {
        let keys = NoteSource.keys(for: recording)
        return try database.writer.read { db in
            try RecordingNote.filter(keys.contains(Column("source_key"))).fetchAll(db)
        }
    }
}

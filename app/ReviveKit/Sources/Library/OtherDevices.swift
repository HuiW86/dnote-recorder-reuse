import CryptoKit
import Foundation
import GRDB

// Writes for what another of the user's devices did (features.md X31, ADR-017). The library knows
// nothing about how it arrived: these are plain writes that skip the side effects of the user's own
// actions (a new summary id, glossary flags, tag rules), since the device that made the change has
// already applied them. Nothing here reaches a card (CLAUDE.md rules 2 and 3).

extension Recording {
    /// Stored on another device, its audio not downloaded here yet: known by its sha256, no file.
    /// A text-only recording has neither.
    public var isAudioPending: Bool { audioPath.isEmpty && !audioSha256.isEmpty }
}

extension RecordingLibrary {
    /// Adds a recording another device stored, without its audio (`isAudioPending` when it has
    /// some). Does nothing when the id is already in the library.
    public func insertFromOtherDevice(_ recording: Recording, marksMs: [Int]) throws {
        var recording = recording
        recording.audioPath = ""
        try database.writer.write { db in
            guard try Recording.fetchOne(db, key: recording.id) == nil else { return }
            try recording.insert(db)
            try Self.replacePhoneMarks(db, recordingId: recording.id, offsetsMs: marksMs, now: recording.createdAt)
        }
    }

    /// The downloaded audio of a pending recording: checked against its sha256, then moved into
    /// `audio/`. False, and the file is left where it was, when it does not match or the
    /// recording is gone or already has audio.
    @discardableResult
    public func attachAudio(recordingId: UUID, file: URL) throws -> Bool {
        guard let recording = try self.recording(id: recordingId), recording.isAudioPending,
              try Self.sha256(of: file) == recording.audioSha256 else { return false }
        let path = try store.importAudio(from: file, id: recordingId)
        let attached = try database.writer.write { db -> Bool in
            try db.execute(sql: "UPDATE recording SET audio_path = ? WHERE id = ? AND audio_path = ''",
                           arguments: [path, recordingId])
            return db.changesCount == 1
        }
        if !attached { store.removeAudio(path) }
        return attached
    }

    /// Title, star, folder and 最近删除 as another device left them. `updated_at` moves only when
    /// something changed.
    public func applyFromOtherDevice(recordingId: UUID, title: String, titleSource: Recording.TitleSource?,
                                     starredAt: Date?, folderId: UUID?, trashedAt: Date?, now: Date = Date()) throws {
        try database.writer.write { db in
            guard var r = try Recording.fetchOne(db, key: recordingId) else { return }
            let before = r
            r.title = title
            r.titleSource = titleSource
            r.starredAt = starredAt
            r.folderId = folderId
            r.trashedAt = trashedAt
            guard r != before else { return }
            r.updatedAt = now
            try r.update(db)
        }
    }

    /// The marks another device made, as the recording's own (phone) marks. Offsets a card mark
    /// here already has are left out, so a card recording's marks do not show twice.
    public func replaceMarksFromOtherDevice(recordingId: UUID, offsetsMs: [Int], now: Date = Date()) throws {
        try database.writer.write { db in
            guard let r = try Recording.fetchOne(db, key: recordingId) else { return }
            var cardOffsets: Set<Int> = []
            if let deviceId = r.deviceId, let name = r.cardFileName {
                cardOffsets = Set(try Int.fetchAll(db, sql: """
                    SELECT offset_ms FROM recording_mark WHERE device_id = ? AND card_file_name = ?
                    """, arguments: [deviceId, name]))
            }
            try Self.replacePhoneMarks(db, recordingId: recordingId,
                                       offsetsMs: offsetsMs.filter { !cardOffsets.contains($0) }, now: now)
        }
    }

    private static func replacePhoneMarks(_ db: Database, recordingId: UUID, offsetsMs: [Int], now: Date) throws {
        let wanted = Set(offsetsMs.map { max(0, $0) })
        let existing = try PhoneMark.filter(Column("recording_id") == recordingId).fetchAll(db)
        for mark in existing where !wanted.contains(mark.offsetMs) { try mark.delete(db) }
        let have = Set(existing.map(\.offsetMs))
        for offset in wanted.subtracting(have).sorted() {
            var mark = PhoneMark(recordingId: recordingId, offsetMs: offset, createdAt: now)
            try mark.insert(db)
        }
    }

    /// The transcript another device has. A new text becomes the next `generation` here, so
    /// review items and chapters made against the old text count as stale; the same lines keep
    /// the generation. Returns the transcript as stored.
    @discardableResult
    public func replaceTranscriptFromOtherDevice(_ transcript: Transcript) throws -> Transcript? {
        try database.writer.write { db in
            guard try Recording.exists(db, key: transcript.recordingId) else { return nil }
            var transcript = transcript
            let previous = try Transcript.fetchOne(db, key: transcript.recordingId)
            if let previous, previous.segments == transcript.segments,
               previous.originalSegments == transcript.originalSegments {
                transcript.generation = previous.generation
            } else {
                transcript.generation = (previous?.generation ?? 0) + 1
            }
            try transcript.save(db)
            // Speaker names are not synced: the ones given here must not land on other voices.
            try Self.dropSpeakerNamesIfRegrouped(db, from: previous, to: transcript)
            return try Transcript.fetchOne(db, key: transcript.recordingId)
        }
    }

    /// The summary another device made. Its id here is new only when the content changed, so a
    /// todo ticked over there does not void review items made here against the same summary.
    public func replaceSummaryFromOtherDevice(_ summary: Summary) throws {
        try database.writer.write { db in
            guard try Recording.exists(db, key: summary.recordingId) else { return }
            var summary = summary
            if let previous = try Summary.fetchOne(db, key: summary.recordingId) {
                var same = previous
                same.todos = summary.todos
                same.createdAt = summary.createdAt
                same.model = summary.model
                same.id = summary.id
                summary.id = same == summary ? previous.id : UUID()
            } else {
                summary.id = UUID()
            }
            try summary.save(db)
        }
    }

    /// Chapters another device made, tied to this device's version of the transcript.
    public func replaceChapterListFromOtherDevice(_ list: ChapterList) throws {
        try database.writer.write { db in
            guard try Recording.exists(db, key: list.recordingId) else { return }
            try list.save(db)
        }
    }

    public func upsertFolderFromOtherDevice(_ folder: Folder) throws {
        try database.writer.write { db in try folder.save(db) }
    }

    /// A note another device made, under the recording's own key. A photo comes later through
    /// `attachNotePhoto`.
    public func upsertNoteFromOtherDevice(_ note: RecordingNote) throws {
        try database.writer.write { db in
            if let existing = try RecordingNote.fetchOne(db, key: note.id) {
                var note = note
                note.photoFile = existing.photoFile
                try note.update(db)
            } else {
                try note.insert(db)
            }
        }
    }

    /// Removes one note and its photo for good (it was deleted for good on another device).
    public func deleteNoteFromOtherDevice(id: UUID) throws {
        guard let note = try database.writer.read({ try RecordingNote.fetchOne($0, key: id) }) else { return }
        try deleteNotes([note])
    }

    // MARK: For the sync to read the whole library at once

    /// Everything iCloud sync compares, read in one transaction.
    public func snapshotForSync() throws -> LibrarySnapshot {
        try database.writer.read { db in
            LibrarySnapshot(
                recordings: try Recording.fetchAll(db),
                devices: try Device.fetchAll(db),
                transcripts: try Transcript.fetchAll(db),
                summaries: try Summary.fetchAll(db),
                chapterLists: try ChapterList.fetchAll(db),
                folders: try Folder.fetchAll(db),
                notes: try RecordingNote.fetchAll(db),
                phoneMarks: try PhoneMark.fetchAll(db),
                cardMarks: try RecordingMark.fetchAll(db))
        }
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The library's rows that iCloud sync maps to exchange records (features.md X31).
public struct LibrarySnapshot: Sendable {
    public var recordings: [Recording]
    public var devices: [Device]
    public var transcripts: [Transcript]
    public var summaries: [Summary]
    public var chapterLists: [ChapterList]
    public var folders: [Folder]
    public var notes: [RecordingNote]
    public var phoneMarks: [PhoneMark]
    public var cardMarks: [RecordingMark]
}

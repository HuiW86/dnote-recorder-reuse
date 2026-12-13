import CryptoKit
import Foundation
import Glossary
import GRDB

/// Database and audio files together; the only way SyncEngine and the UI touch the library.
public final class RecordingLibrary: Sendable {
    public let database: AppDatabase
    public let store: AudioStore

    public init(database: AppDatabase, store: AudioStore) {
        self.database = database
        self.store = store
    }

    // MARK: Startup recovery (prd.md §4.3)

    /// How old an audio file without a recording must be before launch recovery removes it.
    public static let orphanGrace: TimeInterval = 10 * 60

    /// After a launch, possibly following a crash: `downloading` goes back to `discovered`,
    /// temporary files are dropped, and audio files with no Recording row older than
    /// `orphanGrace` are removed.
    /// `removesOrphans` false (the Mac): leave audio without a row alone. Another process (`revive`,
    /// including versions that do not mark imports as new) may be storing one, and there is no
    /// lock shared with it yet (#167); an orphan only costs disk space.
    public func recoverAfterLaunch(now: Date = Date(), removesOrphans: Bool = true) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE sync_item SET state = ? WHERE state = ?",
                           arguments: [SyncState.discovered.rawValue, SyncState.downloading.rawValue])
        }
        // A file younger than this may belong to an import still running in another process (the
        // `revive` command or its MCP server writing the Mac library, #166): it is left for the
        // next launch. A crash's leftovers are simply removed one launch later.
        let cutoff = now.addingTimeInterval(-Self.orphanGrace)
        store.clearTemporary(stagedBefore: cutoff)
        let known = Set(try database.writer.read { try Recording.fetchAll($0) }.map(\.id))
        for file in store.storedAudioFiles() where removesOrphans && !known.contains(file.id)
            && store.modified(audioPath: file.path) < cutoff {
            store.removeAudio(file.path)
        }
        store.removeDecoded(except: known)
    }

    /// Items that failed with `lastError` (SyncEngine passes `decryptFailed`) in another app
    /// build, or before builds were recorded, go back to `discovered`, so the next pass downloads
    /// them once more: a newer build may fix the cause (#59). Nothing is sent to the card.
    /// Returns how many items were reset.
    @discardableResult
    public func retryFailures(_ lastError: String, notFailedIn currentBuild: String) throws -> Int {
        try database.writer.write { db in
            try db.execute(sql: """
                UPDATE sync_item SET state = ?, last_error = NULL, failed_build = NULL
                WHERE state = ? AND last_error = ? AND (failed_build IS NULL OR failed_build <> ?)
                """, arguments: [SyncState.discovered.rawValue, SyncState.failed.rawValue,
                                 lastError, currentBuild])
            return db.changesCount
        }
    }

    // MARK: Devices

    /// Inserts or updates the device with this serial.
    @discardableResult
    public func upsertDevice(sn: String, update: (inout Device) -> Void) throws -> Device {
        try database.writer.write { db in
            var device = try Device.filter(Column("sn") == sn).fetchOne(db)
                ?? Device(sn: sn, name: "", firmware: "")
            update(&device)
            try device.save(db)
            return device
        }
    }

    /// Records that a sync pass finished on the card. Returns the stored row, nil for an
    /// unknown id.
    @discardableResult
    public func markSynced(deviceId: UUID, at date: Date) throws -> Device? {
        try database.writer.write { db in
            guard var device = try Device.fetchOne(db, key: deviceId) else { return nil }
            device.lastSyncedAt = date
            try device.update(db)
            return device
        }
    }

    // MARK: Sync items

    public func syncItems(deviceId: UUID) throws -> [SyncItem] {
        try database.writer.read { db in
            try SyncItem.filter(Column("device_id") == deviceId).order(Column("card_file_name")).fetchAll(db)
        }
    }

    /// The item for this card file, inserted as `discovered` if new.
    public func syncItem(deviceId: UUID, name: String, size: Int) throws -> SyncItem {
        try database.writer.write { db in
            if let item = try SyncItem
                .filter(Column("device_id") == deviceId && Column("card_file_name") == name
                        && Column("card_file_size") == size)
                .fetchOne(db) {
                return item
            }
            var item = SyncItem(deviceId: deviceId, cardFileName: name, cardFileSize: size)
            try item.insert(db)
            return item
        }
    }

    public func update(_ item: SyncItem) throws {
        try database.writer.write { db in try item.update(db) }
    }

    /// Inserts the Recording and moves the item to `stored` (or `deletePending`) in one
    /// transaction (prd.md §4.2 step 4).
    public func commitStored(_ recording: Recording, item: SyncItem, deleteAfterSync: Bool) throws -> SyncItem {
        try database.writer.write { db in
            // "不要这条" was asked for this file before it arrived (features.md X10): it is stored
            // like any other, then goes straight to 最近删除 and its card copy is queued for delete.
            let discard = try Self.discardRequested(db, deviceId: item.deviceId, cardFileName: item.cardFileName)
            var recording = recording
            if discard { recording.trashedAt = recording.createdAt }
            try recording.insert(db)
            var item = item
            item.state = deleteAfterSync || discard ? .deletePending : .stored
            item.recordingId = recording.id
            item.lastError = nil
            item.failedBuild = nil
            try item.update(db)
            return item
        }
    }

    /// Whether the phone still holds this item's recording: the row and its audio file. A card
    /// file may be deleted only then (CLAUDE.md rule 2); a recording deleted in the app leaves
    /// the item `stored` with no recording, and the card copy is then the only one.
    public func hasLocalCopy(_ item: SyncItem) throws -> Bool {
        // Older builds could store a header-only OGG with zero duration.
        guard let id = item.recordingId, let recording = try recording(id: id),
              recording.durationMs > 0, recording.hasAudio else { return false }
        let info = try? store.url(forAudioPath: recording.audioPath).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return info?.isRegularFile == true && (info?.fileSize ?? 0) > 0
    }

    // MARK: Recordings

    public func recordings() throws -> [Recording] {
        try database.writer.read { try Recording.order(Column("started_at")).fetchAll($0) }
    }

    public func recording(id: UUID) throws -> Recording? {
        try database.writer.read { try Recording.fetchOne($0, key: id) }
    }

    /// Recordings newest first, now and after every change (the home list, product-spec.md P05).
    /// The first value arrives immediately; keep the returned observation to keep observing.
    @MainActor
    public func observeRecordings(onError: @escaping @MainActor (Error) -> Void,
                                  onChange: @escaping @MainActor ([Recording]) -> Void) -> LibraryObservation {
        let observation = ValueObservation.tracking { db in
            try Recording.filter(Column("trashed_at") == nil).order(Column("started_at").desc).fetchAll(db)
        }
        return LibraryObservation(observation.start(in: database.writer, scheduling: .immediate,
                                                    onError: onError, onChange: onChange))
    }

    /// The home list and what its rows and filters need, now and after every change to
    /// recordings, marks, transcripts or summaries (#157). Keep the returned observation to keep
    /// observing.
    @MainActor
    public func observeRecordingList(onError: @escaping @MainActor (Error) -> Void,
                                     onChange: @escaping @MainActor (RecordingList) -> Void) -> LibraryObservation {
        let observation = ValueObservation.tracking { db in try Self.recordingList(db) }
        return LibraryObservation(observation.start(in: database.writer, scheduling: .immediate,
                                                    onError: onError, onChange: onChange))
    }

    public func recordingList() throws -> RecordingList {
        try database.writer.read { try Self.recordingList($0) }
    }

    private static func recordingList(_ db: Database) throws -> RecordingList {
        let recordings = try Recording.filter(Column("trashed_at") == nil).order(Column("started_at").desc).fetchAll(db)
        // A card recording counts its card file's marks, any other its phone marks, as
        // playbackMarks(for:) does.
        let rows = try Row.fetchAll(db, sql: """
            SELECT recording.id AS id, COUNT(*) AS n FROM recording
            JOIN recording_mark ON recording_mark.device_id = recording.device_id
             AND recording_mark.card_file_name = recording.card_file_name
             AND recording_mark.offset_ms <= recording.duration_ms
            WHERE recording.trashed_at IS NULL
            GROUP BY recording.id
            UNION ALL
            SELECT recording.id AS id, COUNT(*) AS n FROM recording
            JOIN phone_mark ON phone_mark.recording_id = recording.id
             AND phone_mark.offset_ms <= recording.duration_ms
            WHERE recording.trashed_at IS NULL
             AND (recording.device_id IS NULL OR recording.card_file_name IS NULL)
            GROUP BY recording.id
            """)
        var markCounts: [UUID: Int] = [:]
        for row in rows {
            let id: UUID = row["id"]
            markCounts[id, default: 0] += row["n"] as Int
        }
        let transcribed = Set(try UUID.fetchAll(db, sql: "SELECT recording_id FROM transcript"))
        // Only the todos are decoded, not the whole summary: this runs on every library change.
        var withOpenTodos: Set<UUID> = []
        let todoRows = try Row.fetchCursor(db, sql: """
            SELECT summary.recording_id AS id, summary.todos AS todos FROM summary
            JOIN recording ON recording.id = summary.recording_id
            WHERE recording.trashed_at IS NULL
            """)
        while let row = try todoRows.next() {
            let todos = try Summary.decodeTodos(row["todos"])
            if todos.contains(where: { !$0.done }) { withOpenTodos.insert(row["id"]) }
        }
        return RecordingList(recordings: recordings, markCounts: markCounts, transcribed: transcribed,
                             withOpenTodos: withOpenTodos)
    }

    // MARK: Rename and trash (features.md X6, D1b)

    /// Sets the title; an empty one puts the default back. Returns the stored recording, nil when
    /// it is not in the library.
    @discardableResult
    public func renameRecording(id: UUID, to title: String, now: Date = Date()) throws -> Recording? {
        try database.writer.write { db in
            guard var recording = try Recording.fetchOne(db, key: id) else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            recording.title = trimmed.isEmpty
                ? Recording.defaultTitle(for: recording.startedAt) : String(trimmed.prefix(80))
            recording.titleSource = trimmed.isEmpty ? nil : .user
            recording.updatedAt = now
            try recording.update(db)
            return recording
        }
    }

    /// Sets a title from the user's AI service (features.md G1). A title the user typed is kept
    /// unless `replacingUserTitle` (the user asked for a new one). An empty title changes
    /// nothing. Returns the stored recording, nil when it is not in the library.
    @discardableResult
    public func applyAITitle(id: UUID, _ title: String, replacingUserTitle: Bool = false,
                             now: Date = Date()) throws -> Recording? {
        try database.writer.write { db in
            guard var recording = try Recording.fetchOne(db, key: id) else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, replacingUserTitle || !recording.hasCustomTitle else { return recording }
            recording.title = String(trimmed.prefix(80))
            recording.titleSource = .ai
            recording.updatedAt = now
            try recording.update(db)
            return recording
        }
    }

    /// Puts back a title exactly as it was, source included: "撤销" after an AI title replaced it.
    /// Returns the stored recording, nil when it is not in the library.
    @discardableResult
    public func restoreTitle(id: UUID, _ title: String, source: Recording.TitleSource?,
                             now: Date = Date()) throws -> Recording? {
        try database.writer.write { db in
            guard var recording = try Recording.fetchOne(db, key: id) else { return nil }
            recording.title = title
            recording.titleSource = source
            recording.updatedAt = now
            try recording.update(db)
            return recording
        }
    }

    /// Moves a recording to 最近删除: the row and the audio stay, so it can be restored as it
    /// was. Like a delete, nothing is sent to the card and the SyncItem stays `stored`.
    public func trashRecording(id: UUID, now: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE recording SET trashed_at = ?, updated_at = ? WHERE id = ? AND trashed_at IS NULL",
                           arguments: [now, now, id])
        }
        store.removeDecoded(id)
    }

    /// Restoring also calls off a "不要这条" request for it (features.md X10): the user wants the
    /// recording after all, so its card copy is not deleted for that reason. A card delete queued
    /// by "同步后删除" is queued again by the next pass.
    public func restoreRecording(id: UUID, now: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE recording SET trashed_at = NULL, updated_at = ? WHERE id = ?",
                           arguments: [now, id])
            guard let recording = try Recording.fetchOne(db, key: id), let deviceId = recording.deviceId,
                  let name = recording.cardFileName else { return }
            try db.execute(sql: "DELETE FROM discard_request WHERE device_id = ? AND card_file_name = ?",
                           arguments: [deviceId, name])
            try db.execute(sql: "UPDATE sync_item SET state = ? WHERE recording_id = ? AND state = ?",
                           arguments: [SyncState.stored.rawValue, id, SyncState.deletePending.rawValue])
        }
    }

    /// Whether the card still holds this recording's file, as far as the library knows. False
    /// once it was deleted from the card or is queued to be: deleting the phone copy then
    /// loses the recording for good, and 最近删除 says so.
    public func cardCopyRemains(recordingId: UUID) throws -> Bool {
        try database.writer.read { db in
            try SyncItem.filter(Column("recording_id") == recordingId && Column("state") == SyncState.stored.rawValue)
                .fetchCount(db) > 0
        }
    }

    /// Recordings in 最近删除, the most recently deleted first.
    public func trashedRecordings() throws -> [Recording] {
        try database.writer.read { db in
            try Recording.filter(Column("trashed_at") != nil).order(Column("trashed_at").desc).fetchAll(db)
        }
    }

    /// 最近删除, now and after every change. Keep the returned observation to keep observing.
    @MainActor
    public func observeTrash(onError: @escaping @MainActor (Error) -> Void,
                             onChange: @escaping @MainActor ([Recording]) -> Void) -> LibraryObservation {
        let observation = ValueObservation.tracking { db in
            try Recording.filter(Column("trashed_at") != nil).order(Column("trashed_at").desc).fetchAll(db)
        }
        return LibraryObservation(observation.start(in: database.writer, scheduling: .immediate,
                                                    onError: onError, onChange: onChange))
    }

    // MARK: Star (features.md X21)

    /// Stars or unstars a recording. Starring one already starred keeps its first time. Returns
    /// the stored recording, nil when it is not in the library.
    @discardableResult
    public func setStarred(id: UUID, _ starred: Bool, now: Date = Date()) throws -> Recording? {
        try database.writer.write { db in
            guard var recording = try Recording.fetchOne(db, key: id) else { return nil }
            guard recording.isStarred != starred else { return recording }
            recording.starredAt = starred ? now : nil
            recording.updatedAt = now
            try recording.update(db)
            return recording
        }
    }

    // MARK: Discard after recording (features.md X10)

    /// "不要这条" for a card file. Nothing is deleted here: a file not synced yet is still stored
    /// first (CLAUDE.md rule 2) and `commitStored` then trashes it; one already stored is moved to
    /// 最近删除 now and its SyncItem is queued for the card delete.
    public func requestDiscard(deviceId: UUID, cardFileName: String, now: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "INSERT OR REPLACE INTO discard_request (device_id, card_file_name, created_at) VALUES (?, ?, ?)",
                           arguments: [deviceId, cardFileName, now])
            let stored = try Recording
                .filter(Column("device_id") == deviceId && Column("card_file_name") == cardFileName
                        && Column("trashed_at") == nil)
                .fetchAll(db)
            for recording in stored {
                try db.execute(sql: "UPDATE recording SET trashed_at = ?, updated_at = ? WHERE id = ?",
                               arguments: [now, now, recording.id])
                try db.execute(sql: "UPDATE sync_item SET state = ? WHERE recording_id = ? AND state = ?",
                               arguments: [SyncState.deletePending.rawValue, recording.id, SyncState.stored.rawValue])
            }
        }
    }

    /// "撤销" of `requestDiscard`: the recording comes back from 最近删除 and a card delete that has
    /// not been sent yet is called off. A card file already deleted stays deleted; the phone
    /// copy is the one that remains. Returns false when there was no request.
    @discardableResult
    public func cancelDiscard(deviceId: UUID, cardFileName: String, now: Date = Date()) throws -> Bool {
        try database.writer.write { db in
            guard try Self.discardRequested(db, deviceId: deviceId, cardFileName: cardFileName) else { return false }
            try db.execute(sql: "DELETE FROM discard_request WHERE device_id = ? AND card_file_name = ?",
                           arguments: [deviceId, cardFileName])
            let trashed = try Recording
                .filter(Column("device_id") == deviceId && Column("card_file_name") == cardFileName
                        && Column("trashed_at") != nil)
                .fetchAll(db)
            for recording in trashed {
                try db.execute(sql: "UPDATE recording SET trashed_at = NULL, updated_at = ? WHERE id = ?",
                               arguments: [now, recording.id])
                try db.execute(sql: "UPDATE sync_item SET state = ? WHERE recording_id = ? AND state = ?",
                               arguments: [SyncState.stored.rawValue, recording.id, SyncState.deletePending.rawValue])
            }
            return true
        }
    }

    public func discardRequested(deviceId: UUID, cardFileName: String) throws -> Bool {
        try database.writer.read { try Self.discardRequested($0, deviceId: deviceId, cardFileName: cardFileName) }
    }

    /// The card file is gone from the card: the request has done its job.
    public func finishDiscard(deviceId: UUID, cardFileName: String) throws {
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM discard_request WHERE device_id = ? AND card_file_name = ?",
                           arguments: [deviceId, cardFileName])
        }
    }

    private static func discardRequested(_ db: Database, deviceId: UUID, cardFileName: String) throws -> Bool {
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM discard_request WHERE device_id = ? AND card_file_name = ?",
                         arguments: [deviceId, cardFileName]) ?? 0 > 0
    }

    // MARK: Text files (features.md E2)

    /// Stores an imported text file as a recording with no audio: its text becomes the
    /// transcript (`TextImport.segments`), so search, summaries, rewrites and exports all work.
    /// A given `title` (the file's name) is `.imported`: the first summary's title replaces it.
    /// Nil when the text has nothing in it.
    @discardableResult
    public func addTextRecording(text: String, title: String?, startedAt: Date, now: Date = Date()) throws -> Recording? {
        let segments = TextImport.segments(from: text)
        guard !segments.isEmpty else { return nil }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var recording = Recording(id: UUID(), deviceId: nil, source: .import, cardFileName: nil, cardFileSize: nil,
                                  startedAt: startedAt, durationMs: 0, audioPath: "", audioSha256: "",
                                  title: trimmed.isEmpty ? Recording.defaultTitle(for: startedAt) : String(trimmed.prefix(80)),
                                  createdAt: now, updatedAt: now)
        recording.titleSource = trimmed.isEmpty ? nil : .imported
        let transcript = Transcript(recordingId: recording.id, engine: TextImport.engine, language: "und",
                                    segments: segments, createdAt: now)
        try database.writer.write { db in
            try recording.insert(db)
            try transcript.insert(db)
        }
        return recording
    }

    // MARK: Phone recordings (features.md X18)

    /// Stores a recording made with the phone's microphone: the file moves into `audio/` and a
    /// row is added. Nothing here involves a card or the sync engine.
    @discardableResult
    /// `marksMs`: the points marked while recording (features.md X7), stored with it.
    public func addPhoneRecording(file: URL, startedAt: Date, durationMs: Int, marksMs: [Int] = [],
                                  now: Date = Date()) throws -> Recording {
        try addLocalRecording(file: file, source: .phone, startedAt: startedAt, durationMs: durationMs, title: nil,
                              marksMs: marksMs, now: now)
    }

    /// Stores an audio file that did not come from a card: a phone recording (X18) or an
    /// imported file (E2). `title` nil gives the default date title; a given one is `.imported`,
    /// so the first summary's title replaces it. The file is moved.
    @discardableResult
    public func addLocalRecording(file: URL, source: Recording.Source, startedAt: Date, durationMs: Int,
                                  title: String?, marksMs: [Int] = [], now: Date = Date()) throws -> Recording {
        let id = UUID()
        let sha = try Self.audioDigest(of: file)
        let path = try store.importAudio(from: file, id: id)
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var recording = Recording(id: id, deviceId: nil, source: source, cardFileName: nil, cardFileSize: nil,
                                  startedAt: startedAt, durationMs: durationMs, audioPath: path, audioSha256: sha,
                                  title: trimmed.isEmpty ? Recording.defaultTitle(for: startedAt) : String(trimmed.prefix(80)),
                                  createdAt: now, updatedAt: now)
        recording.titleSource = trimmed.isEmpty ? nil : .imported
        do {
            try database.writer.write { db in
                try recording.insert(db)
                // In the same transaction: a recording is never stored without its marks.
                for offset in Set(marksMs.map { max(0, $0) }).sorted() {
                    var mark = PhoneMark(recordingId: id, offsetMs: offset, createdAt: now)
                    try mark.insert(db)
                }
            }
        } catch {
            store.removeAudio(path)
            throw error
        }
        return recording
    }

    /// Imported audio can be hours long. Hash the prepared file before moving it into the library.
    private static func audioDigest(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Folders (features.md D1c)

    /// Folders by name.
    public func folders() throws -> [Folder] {
        try database.writer.read { try Folder.order(Column("name")).fetchAll($0) }
    }

    /// A new folder; the name is trimmed and capped at 40 characters. Nil for an empty name.
    @discardableResult
    public func createFolder(named name: String, now: Date = Date()) throws -> Folder? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folder = Folder(name: String(trimmed.prefix(40)), createdAt: now)
        try database.writer.write { db in try folder.insert(db) }
        return folder
    }

    /// Renames a folder; an empty name changes nothing.
    public func renameFolder(id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try database.writer.write { db in
            try db.execute(sql: "UPDATE folder SET name = ? WHERE id = ?", arguments: [String(trimmed.prefix(40)), id])
        }
    }

    /// Deletes the folder only: its recordings stay, outside any folder.
    public func deleteFolder(id: UUID) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE recording SET folder_id = NULL WHERE folder_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM folder WHERE id = ?", arguments: [id])
        }
    }

    /// Puts a recording in a folder, or takes it out with nil.
    public func moveRecording(id: UUID, toFolder folderId: UUID?, now: Date = Date()) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE recording SET folder_id = ?, updated_at = ? WHERE id = ?",
                           arguments: [folderId, now, id])
        }
    }

    // MARK: Filters (design-spec.md §3 筛选项)

    /// Recordings that have at least one mark.
    public func recordingIdsWithMarks() throws -> Set<UUID> {
        try database.writer.read { db in
            Set(try UUID.fetchAll(db, sql: """
                SELECT DISTINCT recording.id FROM recording
                JOIN recording_mark ON recording_mark.device_id = recording.device_id
                 AND recording_mark.card_file_name = recording.card_file_name
                 AND recording_mark.offset_ms <= recording.duration_ms
                UNION
                SELECT recording.id FROM recording
                JOIN phone_mark ON phone_mark.recording_id = recording.id
                 AND phone_mark.offset_ms <= recording.duration_ms
                """))
        }
    }

    /// Recordings that have a transcript.
    public func recordingIdsWithTranscript() throws -> Set<UUID> {
        try database.writer.read { db in Set(try UUID.fetchAll(db, sql: "SELECT recording_id FROM transcript")) }
    }

    /// Recordings whose summary has a todo not yet ticked (the 有待办 filter, #89).
    public func recordingIdsWithOpenTodos() throws -> Set<UUID> {
        Set(try openTodos().map(\.recording.id))
    }

    // MARK: Overview and knowledge (#89)

    /// Todos not yet ticked, across recordings not in 最近删除: the newest recording first, and
    /// in the summary's order within one recording.
    public func openTodos() throws -> [OpenTodo] {
        try database.writer.read { try Self.openTodos($0) }
    }

    /// Recordings not in 最近删除 that have a summary, the most recently summarized first.
    public func recentSummaries(limit: Int = 20) throws -> [SummarizedRecording] {
        try database.writer.read { Array(try Self.summarizedRecordings($0, newestSummaryFirst: true).prefix(limit)) }
    }

    /// What 总览 and 知识库 show, now and after every change to recordings, transcripts or
    /// summaries. Keep the returned observation to keep observing.
    @MainActor
    public func observeDigest(summaryLimit: Int = 20, onError: @escaping @MainActor (Error) -> Void,
                              onChange: @escaping @MainActor (LibraryDigest) -> Void) -> LibraryObservation {
        let observation = ValueObservation.tracking { db in try Self.digest(db, summaryLimit: summaryLimit) }
        return LibraryObservation(observation.start(in: database.writer, scheduling: .immediate,
                                                    onError: onError, onChange: onChange))
    }

    public func digest(summaryLimit: Int = 20) throws -> LibraryDigest {
        try database.writer.read { try Self.digest($0, summaryLimit: summaryLimit) }
    }

    private static func digest(_ db: Database, summaryLimit: Int) throws -> LibraryDigest {
        let untranscribed = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM recording LEFT JOIN transcript ON transcript.recording_id = recording.id
            WHERE recording.trashed_at IS NULL AND transcript.recording_id IS NULL
            """) ?? 0
        let summarized = try summarizedRecordings(db, newestSummaryFirst: true)
        return LibraryDigest(openTodos: try openTodos(db),
                             recentSummaries: Array(summarized.prefix(summaryLimit)),
                             untranscribedCount: untranscribed,
                             tags: tagCounts(summarized.map(\.summary)))
    }

    /// Each tag with the number of summaries carrying it, most used first, then by name.
    static func tagCounts(_ summaries: [Summary]) -> [TagCount] {
        var counts: [String: Int] = [:]
        for summary in summaries {
            for tag in Set(summary.tags) where !tag.isEmpty { counts[tag, default: 0] += 1 }
        }
        return counts.map { TagCount(name: $0.key, count: $0.value) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
    }

    private static func openTodos(_ db: Database) throws -> [OpenTodo] {
        try summarizedRecordings(db, newestSummaryFirst: false).flatMap { item in
            item.summary.todos.enumerated().compactMap { index, todo in
                todo.done ? nil : OpenTodo(recording: item.recording, index: index, text: todo.text)
            }
        }
    }

    /// Recordings not in 最近删除 with their summaries: by summary time, or by recording time.
    private static func summarizedRecordings(_ db: Database, newestSummaryFirst: Bool) throws -> [SummarizedRecording] {
        let order = newestSummaryFirst ? "summary.created_at DESC" : "recording.started_at DESC"
        let ids = try UUID.fetchAll(db, sql: """
            SELECT recording.id FROM recording JOIN summary ON summary.recording_id = recording.id
            WHERE recording.trashed_at IS NULL ORDER BY \(order)
            """)
        return try ids.compactMap { id in
            guard let recording = try Recording.fetchOne(db, key: id),
                  let summary = try Summary.fetchOne(db, key: id) else { return nil }
            return SummarizedRecording(recording: recording, summary: summary)
        }
    }

    // MARK: Search (features.md D2)

    /// Recordings not in 最近删除 whose title, transcript or summary contains every word of
    /// `query` (split at spaces), newest first. Case-insensitive for Latin letters. Local only.
    public func searchRecordings(_ query: String) throws -> [Recording] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }
        return try database.writer.read { db in
            var sql = """
                SELECT recording.* FROM recording
                LEFT JOIN transcript ON transcript.recording_id = recording.id
                LEFT JOIN summary ON summary.recording_id = recording.id
                WHERE recording.trashed_at IS NULL
                """
            var arguments: [String] = []
            for word in words {
                // Escape LIKE wildcards so a "%" or "_" in the query is matched as typed.
                let pattern = "%" + word.replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
                sql += """
                     AND (recording.title LIKE ? ESCAPE '\\' OR transcript.segments LIKE ? ESCAPE '\\'
                          OR summary.title LIKE ? ESCAPE '\\' OR summary.summary LIKE ? ESCAPE '\\'
                          OR summary.sections LIKE ? ESCAPE '\\' OR summary.todos LIKE ? ESCAPE '\\'
                          OR summary.tags LIKE ? ESCAPE '\\' OR summary.people LIKE ? ESCAPE '\\'
                          OR summary.outline LIKE ? ESCAPE '\\' OR summary.quotes LIKE ? ESCAPE '\\')
                    """
                arguments += Array(repeating: pattern, count: 10)
            }
            sql += " ORDER BY recording.started_at DESC"
            return try Recording.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
        }
    }

    // MARK: Transcripts (features.md X9)

    /// Stores the transcript of a recording, replacing an earlier one, as the next `generation`
    /// (1 when there was none). `automatic` are force-replacements made in it (offsets in the
    /// stored lines), each recorded as an accepted review item that can be undone (prd.md §5.16).
    /// Returns the transcript as stored.
    @discardableResult
    public func saveTranscript(_ transcript: Transcript, automatic: [ReviewChange] = [],
                               now: Date = Date()) throws -> Transcript {
        try database.writer.write { db in
            try Self.storeTranscript(db, transcript, automatic: automatic, now: now)
        }
    }

    private static func storeTranscript(_ db: Database, _ transcript: Transcript, automatic: [ReviewChange],
                                        now: Date) throws -> Transcript {
        var transcript = transcript
        let previous = try Transcript.fetchOne(db, key: transcript.recordingId)
        transcript.generation = (previous?.generation ?? 0) + 1
        try transcript.save(db)
        try dropSpeakerNamesIfRegrouped(db, from: previous, to: transcript)
        if !automatic.isEmpty {
            try ReviewFlagStore.recordChanges(db, recordingId: transcript.recordingId, applied: automatic,
                                              suggestions: [], now: now)
        }
        // As read back: the database keeps dates to the millisecond, so a later `ifStill:` check
        // against this value compares equal only to what was actually stored.
        return try Transcript.fetchOne(db, key: transcript.recordingId) ?? transcript
    }

    /// A new transcript may number its speakers afresh (a cloud engine's labels, or none until
    /// they are told apart again): names given to the old numbers would then land on other
    /// voices, so they go. Kept when every line has the same start and speaker as before (the
    /// same text stored again, or only the words changed): the numbers still mean the same voices.
    static func dropSpeakerNamesIfRegrouped(_ db: Database, from previous: Transcript?, to new: Transcript) throws {
        guard let previous else { return }
        let before = previous.segments.map { [$0.startMs, $0.speaker] as [Int?] }
        let after = new.segments.map { [$0.startMs, $0.speaker] as [Int?] }
        guard before != after else { return }
        try RecordingSpeaker.filter(Column("recording_id") == new.recordingId).deleteAll(db)
    }

    /// A transcription done again (#153): stored only if the transcript is still the one it was
    /// started on (`expected`; nil, there was none), checked in the same transaction. A line
    /// fixed or polished meanwhile, or another transcript stored meanwhile, wins: false, and
    /// nothing changes.
    /// Stored as the next `generation`, with `automatic` recorded as by `saveTranscript(_:automatic:)`.
    public func saveTranscript(_ transcript: Transcript, ifStill expected: Transcript?,
                               automatic: [ReviewChange] = [], now: Date = Date()) throws -> Bool {
        try storeTranscript(transcript, ifStill: expected, automatic: automatic, now: now) != nil
    }

    /// `saveTranscript(_:ifStill:)` returning the transcript as stored; nil when it was not.
    public func storeTranscript(_ transcript: Transcript, ifStill expected: Transcript?,
                                automatic: [ReviewChange] = [], now: Date = Date()) throws -> Transcript? {
        try database.writer.write { db in
            guard try Transcript.fetchOne(db, key: transcript.recordingId) == expected else { return nil }
            return try Self.storeTranscript(db, transcript, automatic: automatic, now: now)
        }
    }

    /// Replaces the text of one transcript line (the user fixed a misheard word). A short word
    /// swap is learned into the glossary (X23). Returns the stored transcript, nil when there is no
    /// transcript or no line at `index`.
    @discardableResult
    public func editTranscriptLine(recordingId: UUID, index: Int, to text: String,
                                   now: Date = Date()) throws -> Transcript? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return try database.writer.write { db in
            guard var transcript = try Transcript.fetchOne(db, key: recordingId),
                  transcript.segments.indices.contains(index), !trimmed.isEmpty else { return nil }
            let original = transcript.segments[index].text
            guard original != trimmed else { return transcript }
            transcript.segments[index].text = trimmed
            // A fix to polished text goes with the polish (恢复原文 drops both); only a fix to the
            // lines as transcribed marks them as the user's (#153).
            if !transcript.isPolished { transcript.editedAt = now }
            try transcript.update(db)
            // Learned forms are hints and candidates only, never force-replaced (prd.md §5.15).
            if let pair = Correction.between(original, trimmed) {
                try Glossary.change(db) { try $0.learn(wrong: pair.wrong, right: pair.right, now: now) }
            }
            return transcript
        }
    }

    /// 逐句润色 (#75): puts the polished text on each line, keeping its time. The lines as they
    /// were before the first polish are kept, so `restoreOriginalTranscript` can bring them back;
    /// polishing again keeps that first original. `texts` has one entry per line; an empty entry
    /// keeps the line's text. Nil when there is no transcript or the count does not match.
    @discardableResult
    public func savePolishedTranscript(recordingId: UUID, texts: [String]) throws -> Transcript? {
        try database.writer.write { db in
            guard var transcript = try Transcript.fetchOne(db, key: recordingId),
                  texts.count == transcript.segments.count else { return nil }
            if transcript.originalSegments == nil { transcript.originalSegments = transcript.segments }
            for (i, text) in texts.enumerated() {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { transcript.segments[i].text = trimmed }
            }
            transcript.generation += 1
            try transcript.update(db)
            return transcript
        }
    }

    /// Goes back to the lines as transcribed, dropping the polished text (and edits made to
    /// it). Returns the transcript unchanged when it was never polished; nil when there is none.
    @discardableResult
    public func restoreOriginalTranscript(recordingId: UUID) throws -> Transcript? {
        try database.writer.write { db in
            guard var transcript = try Transcript.fetchOne(db, key: recordingId) else { return nil }
            guard let original = transcript.originalSegments else { return transcript }
            transcript.segments = original
            transcript.originalSegments = nil
            transcript.generation += 1
            try transcript.update(db)
            return transcript
        }
    }

    /// Puts who said each line on the transcript (features.md X30, ADR-016): `speakers` has one
    /// entry per line, nil for a line nobody was heard on. Every earlier label is replaced. The
    /// text does not change, so `generation` stays and review items stay valid; the lines kept
    /// for 恢复原文 get the same labels. Nil, writing nothing, when there is no transcript, the
    /// counts differ, or the transcript is no longer version `generation` (it was transcribed
    /// again, polished or restored while the speakers were worked out).
    @discardableResult
    public func saveSpeakers(recordingId: UUID, generation: Int, speakers: [Int?]) throws -> Transcript? {
        try database.writer.write { db in
            guard var transcript = try Transcript.fetchOne(db, key: recordingId),
                  transcript.generation == generation,
                  speakers.count == transcript.segments.count else { return nil }
            for i in transcript.segments.indices { transcript.segments[i].speaker = speakers[i] }
            if var original = transcript.originalSegments, original.count == speakers.count {
                for i in original.indices { original[i].speaker = speakers[i] }
                transcript.originalSegments = original
            }
            try transcript.update(db)
            return transcript
        }
    }

    /// Segments with the glossary's force-replaced forms applied (prd.md §5.15), for a
    /// transcript about to be stored. Migrated 纠错词库 rows are force-replaced, so they still
    /// change the text exactly as they did; learned forms are not.
    public func corrected(_ segments: [TranscriptSegment]) -> [TranscriptSegment] {
        guard let glossary = try? glossary(), !glossary.forcedAliases.isEmpty else { return segments }
        return segments.map { TranscriptSegment(startMs: $0.startMs, text: glossary.applyForced(to: $0.text), speaker: $0.speaker) }
    }

    /// `corrected(_:)` and each replacement it made, for `saveTranscript(_:automatic:)`: recorded
    /// as an automatic change that can be undone (prd.md §5.16).
    public func correctedTracked(_ segments: [TranscriptSegment])
        -> (segments: [TranscriptSegment], automatic: [ReviewChange]) {
        guard let glossary = try? glossary(), !glossary.forcedAliases.isEmpty else { return (segments, []) }
        var out: [TranscriptSegment] = []
        var automatic: [ReviewChange] = []
        for (line, segment) in segments.enumerated() {
            let result = glossary.applyForcedTracked(to: segment.text)
            out.append(TranscriptSegment(startMs: segment.startMs, text: result.text, speaker: segment.speaker))
            automatic += result.changes.map {
                ReviewChange(line: line, start: $0.start, original: $0.alias, suggested: $0.canonical,
                             sources: $0.sources)
            }
        }
        return (out, automatic)
    }

    public func transcript(recordingId: UUID) throws -> Transcript? {
        try database.writer.read { try Transcript.fetchOne($0, key: recordingId) }
    }

    // MARK: Recordings on our backend (product-spec.md §7.3b)

    public func serverRecordingLink(recordingId: UUID, accountId: UUID) throws -> ServerRecordingLink? {
        try database.writer.read { db in
            try ServerRecordingLink.filter(Column("account_id") == accountId && Column("recording_id") == recordingId)
                .fetchOne(db)
        }
    }

    /// Keeps the server's id, replacing the one this account had for the recording.
    public func saveServerRecordingLink(_ remote: ServerRecordingLink) throws {
        try database.writer.write { db in try remote.save(db) }
    }

    /// Forgets one recording's server id (the server no longer has it), or every one of an
    /// account (the account was deleted) when `recordingId` is nil.
    public func forgetServerRecordingLinks(accountId: UUID, recordingId: UUID? = nil) throws {
        try database.writer.write { db in
            var rows = ServerRecordingLink.filter(Column("account_id") == accountId)
            if let recordingId { rows = rows.filter(Column("recording_id") == recordingId) }
            _ = try rows.deleteAll(db)
        }
    }

    // MARK: Word lists (features.md X20 单词分级)

    /// Stores the words of a recording, replacing an earlier list.
    public func saveWordList(_ list: WordList) throws {
        try database.writer.write { db in try list.save(db) }
    }

    public func wordList(recordingId: UUID) throws -> WordList? {
        try database.writer.read { try WordList.fetchOne($0, key: recordingId) }
    }

    // MARK: Chapters (features.md X27 章节速览)

    /// Stores the chapters of a recording, replacing earlier ones.
    public func saveChapterList(_ list: ChapterList) throws {
        try database.writer.write { db in try list.save(db) }
    }

    public func chapterList(recordingId: UUID) throws -> ChapterList? {
        try database.writer.read { try ChapterList.fetchOne($0, key: recordingId) }
    }

    // MARK: Summaries (features.md G1)

    /// Stores the summary of a recording, replacing an earlier one.
    /// Returns the summary as stored: its tags have the user's tag rules applied (D1c), and it
    /// has an id no earlier summary had (prd.md §5.16: review items of the summary it replaces
    /// are void), so a page must show this, not the draft it passed in.
    /// With `flaggingNames`, names in its `people` that the glossary lacks become
    /// `unverified_name` items in the same transaction (T-M2-57): the summary is never stored
    /// without them.
    @discardableResult
    public func saveSummary(_ summary: Summary, flaggingNames: Bool = false, now: Date = Date()) throws -> Summary {
        try database.writer.write { db in try Self.storeSummary(db, summary, flaggingNames: flaggingNames, now: now) }
    }

    private static func storeSummary(_ db: Database, _ summary: Summary, flaggingNames: Bool = false,
                                     now: Date = Date()) throws -> Summary {
        var summary = summary
        summary.tags = TagRule.apply(try TagRule.fetchAll(db), to: summary.tags)
        // Always a new id, even for a draft that carries an earlier summary's: review items made
        // against any earlier summary must never match this one.
        summary.id = UUID()
        try summary.save(db)
        if flaggingNames { try ReviewFlagStore.flagUnverifiedNames(db, recordingId: summary.recordingId, now: now) }
        return try Summary.fetchOne(db, key: summary.recordingId) ?? summary
    }

    /// A summary made again (#153): stored only if the stored summary is still the one it was
    /// asked for over (`expected`, read from the database; nil, there was none), checked in the
    /// same transaction. A tick made meanwhile, or another summary stored meanwhile (even with the
    /// same todos), wins: nil, and nothing changes.
    public func saveSummary(_ summary: Summary, ifStill expected: Summary?, flaggingNames: Bool = false,
                            now: Date = Date()) throws -> Summary? {
        try database.writer.write { db in
            guard try Summary.fetchOne(db, key: summary.recordingId) == expected else { return nil }
            return try Self.storeSummary(db, summary, flaggingNames: flaggingNames, now: now)
        }
    }

    // MARK: Tags (features.md D1c 标签)

    /// Tags of recordings not in 最近删除, most used first (the same list as `LibraryDigest.tags`).
    public func tagCounts() throws -> [TagCount] {
        try database.writer.read { db in
            Self.tagCounts(try Self.summarizedRecordings(db, newestSummaryFirst: true).map(\.summary))
        }
    }

    /// Recordings not in 最近删除 whose summary carries `tag`, newest first.
    public func recordings(taggedWith tag: String) throws -> [Recording] {
        try database.writer.read { db in
            try Self.summarizedRecordings(db, newestSummaryFirst: false)
                .filter { $0.summary.tags.contains(tag) }
                .map(\.recording)
        }
    }

    /// Renames `old` to `new` in every summary; when a summary already has `new` the two merge.
    /// Summaries saved later get the same treatment. Returns how many summaries changed; 0
    /// for an empty or unchanged name.
    @discardableResult
    public func renameTag(_ old: String, to new: String, now: Date = Date()) throws -> Int {
        let name = new.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespacesAndNewlines))
        guard !name.isEmpty, name != old else { return 0 }
        return try database.writer.write { db in
            // The user now wants `name` itself: an older rule sending it elsewhere goes.
            _ = try TagRule.deleteOne(db, key: name)
            try db.execute(sql: "UPDATE tag_rule SET replacement = ? WHERE replacement = ?", arguments: [name, old])
            try TagRule(tag: old, replacement: name, createdAt: now).save(db)
            return try Self.rewriteTags(db) { TagRule.apply([TagRule(tag: old, replacement: name)], to: $0) }
        }
    }

    /// Removes `tag` from every summary, and from summaries saved later. Returns how many changed.
    @discardableResult
    public func deleteTag(_ tag: String, now: Date = Date()) throws -> Int {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE tag_rule SET replacement = NULL WHERE replacement = ?", arguments: [tag])
            try TagRule(tag: tag, replacement: nil, createdAt: now).save(db)
            return try Self.rewriteTags(db) { $0.filter { $0 != tag } }
        }
    }

    public func tagRules() throws -> [TagRule] {
        try database.writer.read { try TagRule.order(Column("created_at").desc).fetchAll($0) }
    }

    /// Applies `change` to the tags of every summary; saves and counts those that changed.
    private static func rewriteTags(_ db: Database, _ change: ([String]) -> [String]) throws -> Int {
        var changed = 0
        for var summary in try Summary.fetchAll(db) {
            let tags = change(summary.tags)
            guard tags != summary.tags else { continue }
            summary.tags = tags
            try summary.update(db)
            changed += 1
        }
        return changed
    }

    public func summary(recordingId: UUID) throws -> Summary? {
        try database.writer.read { try Summary.fetchOne($0, key: recordingId) }
    }

    /// Ticks or unticks the todo at `index`, only while that todo still reads `text`: a summary
    /// made again since the caller read it has other todos at those places, and a tick meant for
    /// one must never land on another. Returns the stored summary; nil when there is no summary,
    /// no todo at that index, or a different one there now.
    @discardableResult
    public func setTodoDone(recordingId: UUID, index: Int, text: String, done: Bool) throws -> Summary? {
        try database.writer.write { db in
            guard var stored = try Summary.fetchOne(db, key: recordingId),
                  stored.todos.indices.contains(index), stored.todos[index].text == text else { return nil }
            stored.todos[index].done = done
            try stored.update(db)
            return stored
        }
    }

    // MARK: Marks (features.md X7)

    /// Adds a mark at `offsetMs` of a card file. A second mark within 2 s of an existing one is
    /// dropped (a double tap); returns whether a mark was added.
    @discardableResult
    public func addMark(deviceId: UUID, cardFileName: String, offsetMs: Int, now: Date = Date()) throws -> Bool {
        try database.writer.write { db in
            let near = try RecordingMark
                .filter(Column("device_id") == deviceId && Column("card_file_name") == cardFileName
                        && Column("offset_ms") > offsetMs - 2000 && Column("offset_ms") < offsetMs + 2000)
                .fetchCount(db)
            guard near == 0 else { return false }
            var mark = RecordingMark(deviceId: deviceId, cardFileName: cardFileName, offsetMs: max(0, offsetMs),
                                     createdAt: now)
            try mark.insert(db)
            return true
        }
    }

    /// Marks of a card file, in playback order.
    public func marks(deviceId: UUID, cardFileName: String) throws -> [RecordingMark] {
        try database.writer.read { db in
            try RecordingMark
                .filter(Column("device_id") == deviceId && Column("card_file_name") == cardFileName)
                .order(Column("offset_ms"))
                .fetchAll(db)
        }
    }

    /// Marks of a recording that came from a card, within its length; empty for any other source.
    public func marks(for recording: Recording) throws -> [RecordingMark] {
        guard let deviceId = recording.deviceId, let name = recording.cardFileName else { return [] }
        return try marks(deviceId: deviceId, cardFileName: name).filter { $0.offsetMs <= recording.durationMs }
    }

    /// Every mark of a recording within its length, in playback order: a card recording's by its
    /// card file, a phone recording's by the recording (X18).
    public func playbackMarks(for recording: Recording) throws -> [PlaybackMark] {
        if recording.deviceId != nil, recording.cardFileName != nil {
            return try marks(for: recording).compactMap { mark in
                mark.id.map { PlaybackMark(id: "card-\($0)", offsetMs: mark.offsetMs) }
            }
        }
        return try database.writer.read { db in
            try PhoneMark
                .filter(Column("recording_id") == recording.id && Column("offset_ms") <= recording.durationMs)
                .order(Column("offset_ms"))
                .fetchAll(db)
        }.compactMap { mark in mark.id.map { PlaybackMark(id: "phone-\($0)", offsetMs: mark.offsetMs) } }
    }

    public func deleteMark(id: Int64) throws {
        try database.writer.write { db in
            try db.execute(sql: "DELETE FROM recording_mark WHERE id = ?", arguments: [id])
        }
    }

    /// Deletes for good what was moved to 最近删除 at or before `cutoff`. Returns how many.
    @discardableResult
    public func purgeTrash(trashedBefore cutoff: Date) throws -> Int {
        let expired = try trashedRecordings().filter { ($0.trashedAt ?? .distantFuture) <= cutoff }
        for recording in expired { try deleteRecording(id: recording.id) }
        // Notes deleted on their own follow the same 30 days (features.md I1).
        try purgeTrashedNotes(trashedBefore: cutoff)
        return expired.count
    }

    /// When the newest card recording was stored; nil when none was.
    public func lastStoredAt() throws -> Date? {
        try database.writer.read { db in
            try Date.fetchOne(db, sql: "SELECT MAX(created_at) FROM recording WHERE source = ?",
                              arguments: [Recording.Source.card.rawValue])
        }
    }

    // MARK: Devices for the UI

    /// Devices paired from this phone, oldest first. A row without `pairedAt` was only seen
    /// by a sync and does not count as paired (product-spec.md §5.1 `noDevice`).
    public func pairedDevices() throws -> [Device] {
        try database.writer.read { db in
            try Device.filter(Column("paired_at") != nil).order(Column("paired_at")).fetchAll(db)
        }
    }

    public func device(id: UUID) throws -> Device? {
        try database.writer.read { try Device.fetchOne($0, key: id) }
    }

    /// Unpairing keeps the row and its recordings; without `pairedAt` the card no longer counts as
    /// paired (product-spec.md P07 「解绑此卡」).
    public func markUnpaired(id: UUID) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE device SET paired_at = NULL WHERE id = ?", arguments: [id])
        }
    }

    /// Local display name only; nothing is written to the card (`0x86` is M4).
    public func renameDevice(id: UUID, to name: String) throws {
        try database.writer.write { db in
            try db.execute(sql: "UPDATE device SET name = ? WHERE id = ?", arguments: [name, id])
        }
    }

    /// Deletes a recording for good: the row, its audio and any decoded copy. The UI goes through
    /// `trashRecording` first (features.md D1b). The SyncItem stays `stored`, so the file is not
    /// synced again, and nothing is sent to the card (prd.md §4.3, T-M1-32).
    public func deleteRecording(id: UUID) throws {
        // Its notes and their photos go too (features.md I1).
        if let stored = try database.writer.read({ try Recording.fetchOne($0, key: id) }) {
            try deleteNotes(allNotes(for: stored))
        }
        guard let recording = try database.writer.write({ db -> Recording? in
            guard let r = try Recording.fetchOne(db, key: id) else { return nil }
            try r.delete(db)
            // Its marks go too, unless another recording has the same card file name (the
            // card's clock was reset: T-M1-25).
            if let deviceId = r.deviceId, let name = r.cardFileName,
               try Recording.filter(Column("device_id") == deviceId && Column("card_file_name") == name).fetchCount(db) == 0 {
                try db.execute(sql: "DELETE FROM recording_mark WHERE device_id = ? AND card_file_name = ?",
                               arguments: [deviceId, name])
            }
            return r
        }) else { return }
        // Row first: a crash before the file is removed leaves an orphan that recovery deletes.
        store.removeAudio(recording.audioPath)
        store.removeDecoded(id)
    }
}

/// Failed sync items: `retryable` can be retried, `undecryptable` only by another app build
/// (#59). `autoRetrying` is the part of `retryable` that still has automatic retries left; the
/// rest wait for the user.
public struct FailureCounts: Equatable, Sendable {
    public var retryable: Int
    public var undecryptable: Int
    public var autoRetrying: Int

    public init(retryable: Int, undecryptable: Int, autoRetrying: Int = 0) {
        self.retryable = retryable
        self.undecryptable = undecryptable
        self.autoRetrying = autoRetrying
    }
}

/// Keeps a library observation alive; observing stops when this is released or cancelled.
public final class LibraryObservation: @unchecked Sendable {
    private let cancellable: AnyDatabaseCancellable

    init(_ cancellable: AnyDatabaseCancellable) {
        self.cancellable = cancellable
    }

    public func cancel() { cancellable.cancel() }
}

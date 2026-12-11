import CryptoKit
import Foundation
import Glossary
import GRDB
import Testing
@testable import Library

struct AppDatabaseTests {
    @Test func capacityPrefersPositiveImportantUsage() {
        func unexpectedFallback() -> Int? {
            Issue.record("ordinary capacity should only be queried as a fallback")
            return 99
        }
        #expect(AudioStore.availableCapacity(important: 5, ordinary: unexpectedFallback()) == 5)
    }

    @Test func capacityUsesAvailableBytesWhenImportantUsageCannotBeRead() {
        #expect(AudioStore.availableCapacity(important: nil, ordinary: 20) == 20)
        #expect(AudioStore.availableCapacity(important: 0, ordinary: 20) == 20)
        #expect(AudioStore.availableCapacity(important: nil, ordinary: nil) == 0)
        #expect(AudioStore.availableCapacity(important: 0, ordinary: 0) == 0)
    }

    @Test func inMemoryDatabaseOpensAndMigrates() throws {
        let db = try AppDatabase.inMemory()
        let foreignKeys = try db.writer.read { try Bool.fetchOne($0, sql: "PRAGMA foreign_keys") }
        #expect(foreignKeys == true)
        let applied = try db.writer.read { try AppDatabase.migrator.appliedIdentifiers($0) }
        #expect(applied == Set(AppDatabase.migrator.migrations))
    }

    /// prd.md §5.3: upgrade from a v1 library (the 0.1.0 (1) build) keeps its rows; a
    /// `decryptFailed` row from then has no build, so any build retries it once (#59).
    @Test func v1LibraryUpgradesToV2() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v1")
        let deviceId = UUID()
        try queue.write { db in
            try db.execute(sql: "INSERT INTO device (id, sn, name, firmware) VALUES (?, 'S', 'card', '1.50')",
                           arguments: [deviceId])
            try db.execute(sql: """
                INSERT INTO sync_item (device_id, card_file_name, card_file_size, state, attempts, last_error)
                VALUES (?, 'bad.opus', 10, 'failed', 0, 'decryptFailed')
                """, arguments: [deviceId])
        }
        let db = try AppDatabase(queue)
        let item = try #require(try db.writer.read { try SyncItem.fetchOne($0) })
        #expect(item.state == .failed && item.lastError == "decryptFailed" && item.failedBuild == nil)

        let lib = RecordingLibrary(database: db, store: try AudioStore(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("lib-\(UUID().uuidString)")))
        defer { try? FileManager.default.removeItem(at: lib.store.root) }
        #expect(try lib.retryFailures("decryptFailed", notFailedIn: "2") == 1)
        let reset = try #require(try lib.syncItems(deviceId: deviceId).first)
        #expect(reset.state == .discovered && reset.lastError == nil)
        #expect(try lib.retryFailures("decryptFailed", notFailedIn: "2") == 0)
    }

    /// A library from before summaries (v5) gains the summary table and keeps its recordings.
    @Test func v5LibraryUpgradesToV6() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v5")
        let recordingId = UUID()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO recording (id, source, started_at, duration_ms, audio_path, audio_sha256, title,
                                       created_at, updated_at)
                VALUES (?, 'import', ?, 1000, 'audio/x.ogg', 'x', 't', ?, ?)
                """, arguments: [recordingId, Date(), Date(), Date()])
        }
        #expect(try queue.read { try $0.tableExists("summary") } == false)
        let db = try AppDatabase(queue)
        #expect(try db.writer.read { try $0.tableExists("summary") })
        #expect(try db.writer.read { try Recording.fetchOne($0, key: recordingId) }?.id == recordingId)
    }

    /// X21: a library from before stars (v6) gains the column; its recordings start unstarred
    /// and keep their summaries.
    @Test func v6LibraryUpgradesToV7() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v6")
        let recordingId = UUID()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO recording (id, source, started_at, duration_ms, audio_path, audio_sha256, title,
                                       created_at, updated_at)
                VALUES (?, 'import', ?, 1000, 'audio/x.ogg', 'x', 't', ?, ?)
                """, arguments: [recordingId, Date(), Date(), Date()])
            try db.execute(sql: """
                INSERT INTO summary (recording_id, scene, title, summary, sections, todos, tags, people, model,
                                     created_at)
                VALUES (?, 'meeting', 'T', 'S', '[]', '[{"text":"a","done":false}]', '[]', '[]', 'm', ?)
                """, arguments: [recordingId, Date()])
        }
        #expect(try queue.read { try $0.columns(in: "recording") }.contains { $0.name == "starred_at" } == false)
        let db = try AppDatabase(queue)
        let recording = try #require(try db.writer.read { try Recording.fetchOne($0, key: recordingId) })
        #expect(!recording.isStarred)
        #expect(try db.writer.read { try Summary.fetchOne($0, key: recordingId) }?.todos.map(\.text) == ["a"])
    }

    @Test func onDiskDatabaseIsCreatedInGivenDirectory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try AppDatabase.onDisk(directory: dir)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("library.sqlite").path))
    }
}

struct RecordingLibraryTests {
    private func makeLibrary() throws -> (RecordingLibrary, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lib-\(UUID().uuidString)")
        return (RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root)), root)
    }

    private func recording(_ id: UUID, device: UUID, path: String) -> Recording {
        Recording(id: id, deviceId: device, source: .card, cardFileName: "a.opus", cardFileSize: 10,
                  startedAt: Date(), durationMs: 20, audioPath: path, audioSha256: "x", title: "t",
                  createdAt: Date(), updatedAt: Date())
    }

    /// prd.md §5 (#85): a library from the first TestFlight build (v1) upgrades through every
    /// later migration with its rows intact, and gains every new table.
    @Test func v1LibraryUpgradesToTheLatest() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v1")
        let deviceId = UUID()
        let recordingId = UUID()
        try queue.write { db in
            try db.execute(sql: "INSERT INTO device (id, sn, name, firmware) VALUES (?, 'S', 'card', '1.50')",
                           arguments: [deviceId])
            try db.execute(sql: """
                INSERT INTO recording (id, device_id, source, card_file_name, card_file_size, started_at,
                                       duration_ms, audio_path, audio_sha256, title, created_at, updated_at)
                VALUES (?, ?, 'card', 'a.opus', 10, ?, 20, 'audio/x.ogg', 'h', '2026-11-07 14:02', ?, ?)
                """, arguments: [recordingId, deviceId, Date(), Date(), Date()])
            try db.execute(sql: """
                INSERT INTO sync_item (device_id, card_file_name, card_file_size, state, attempts, recording_id)
                VALUES (?, 'a.opus', 10, 'stored', 0, ?)
                """, arguments: [deviceId, recordingId])
        }
        let db = try AppDatabase(queue)
        let applied = try db.writer.read { try AppDatabase.migrator.appliedIdentifiers($0) }
        #expect(applied == Set(AppDatabase.migrator.migrations))
        for table in ["recording_mark", "discard_request", "transcript", "summary", "folder", "remote_recording"] {
            #expect(try db.writer.read { try $0.tableExists(table) }, "table \(table)")
        }
        let recording = try #require(try db.writer.read { try Recording.fetchOne($0, key: recordingId) })
        #expect(recording.title == "2026-11-07 14:02" && recording.trashedAt == nil && !recording.hasCustomTitle)
        #expect(!recording.isStarred)
        #expect(try db.writer.read { try SyncItem.fetchOne($0) }?.state == .stored)
    }

    @Test func v1CreatesTables() throws {
        let db = try AppDatabase.inMemory()
        for table in ["device", "recording", "sync_item"] {
            #expect(try db.writer.read { try $0.tableExists(table) })
        }
    }

    @Test func syncItemKeyIsDeviceNameAndSize() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        let a = try lib.syncItem(deviceId: device.id, name: "x.opus", size: 10)
        let again = try lib.syncItem(deviceId: device.id, name: "x.opus", size: 10)
        let other = try lib.syncItem(deviceId: device.id, name: "x.opus", size: 11)
        #expect(a.id == again.id && a.id != other.id)
        #expect(try lib.upsertDevice(sn: "S") { _ in }.id == device.id)
    }

    @Test func commitAndDeleteKeepSyncItem() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        let stored = try lib.commitStored(recording(id, device: device.id, path: path), item: item, deleteAfterSync: false)
        #expect(stored.state == .stored && stored.recordingId == id)
        try Data("pcm".utf8).write(to: lib.store.decodedURL(for: id))

        try lib.deleteRecording(id: id)
        #expect(!FileManager.default.fileExists(atPath: lib.store.decodedURL(for: id).path))
        #expect(try lib.recordings().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: lib.store.url(forAudioPath: path).path))
        let after = try #require(try lib.syncItems(deviceId: device.id).first)
        #expect(after.state == .stored && after.recordingId == nil)
    }

    /// D1b: trash keeps the row and the audio, restore undoes it, purge removes only what expired.
    @Test func trashRestoreAndPurge() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        _ = try lib.commitStored(recording(id, device: device.id, path: path), item: item, deleteAfterSync: false)
        let audio = lib.store.url(forAudioPath: path).path
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        try lib.trashRecording(id: id, now: t0)
        #expect(try lib.trashedRecordings().map(\.id) == [id])
        #expect(try lib.recording(id: id)?.trashedAt != nil)
        #expect(FileManager.default.fileExists(atPath: audio))
        // Still a local copy, and startup recovery must not take the audio for an orphan.
        try lib.recoverAfterLaunch()
        #expect(FileManager.default.fileExists(atPath: audio))
        #expect(try lib.hasLocalCopy(try #require(try lib.syncItems(deviceId: device.id).first)))

        try lib.restoreRecording(id: id)
        #expect(try lib.trashedRecordings().isEmpty)
        #expect(try lib.recording(id: id)?.trashedAt == nil)

        try lib.trashRecording(id: id, now: t0)
        #expect(try lib.purgeTrash(trashedBefore: t0.addingTimeInterval(-1)) == 0)
        #expect(try lib.recording(id: id) != nil)
        #expect(try lib.purgeTrash(trashedBefore: t0) == 1)
        #expect(try lib.recording(id: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: audio))
        // Purged like a delete: the card file is not synced again.
        let after = try #require(try lib.syncItems(deviceId: device.id).first)
        #expect(after.state == .stored && after.recordingId == nil)
    }

    /// X7: marks are keyed by the card file, so they exist before the recording does.
    @Test func marksFollowTheCardFile() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try lib.database.writer.read { try $0.tableExists("recording_mark") })
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }

        #expect(try lib.addMark(deviceId: device.id, cardFileName: "a.opus", offsetMs: 9_000))
        #expect(try lib.addMark(deviceId: device.id, cardFileName: "a.opus", offsetMs: 3_000))
        #expect(try !lib.addMark(deviceId: device.id, cardFileName: "a.opus", offsetMs: 4_500))  // double tap
        #expect(try lib.addMark(deviceId: device.id, cardFileName: "a.opus", offsetMs: 60_000))
        #expect(try lib.addMark(deviceId: device.id, cardFileName: "b.opus", offsetMs: 1_000))
        #expect(try lib.marks(deviceId: device.id, cardFileName: "a.opus").map(\.offsetMs) == [3_000, 9_000, 60_000])

        // The recording arrives later; marks past its end are left out.
        let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: device.id, path: path)
        r.durationMs = 10_000
        _ = try lib.commitStored(r, item: item, deleteAfterSync: false)
        let marks = try lib.marks(for: r)
        #expect(marks.map(\.offsetMs) == [3_000, 9_000])
        try lib.deleteMark(id: try #require(marks.first?.id))
        #expect(try lib.marks(for: r).map(\.offsetMs) == [9_000])
        var imported = r
        imported.deviceId = nil
        #expect(try lib.marks(for: imported).isEmpty)
    }

    /// #157: the home list snapshot counts marks as playbackMarks(for:) does and carries the
    /// filter sets, for recordings not in 最近删除 only.
    @Test func recordingListCarriesCountsAndFilterSets() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        #expect(try lib.addMark(deviceId: device.id, cardFileName: "a.opus", offsetMs: 3_000))
        #expect(try lib.addMark(deviceId: device.id, cardFileName: "a.opus", offsetMs: 9_000))
        #expect(try lib.addMark(deviceId: device.id, cardFileName: "a.opus", offsetMs: 60_000))  // past the end
        let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        let cardId = UUID()
        var card = recording(cardId, device: device.id, path: try lib.store.storeAudio(Data("OggS".utf8), id: cardId))
        card.durationMs = 10_000
        _ = try lib.commitStored(card, item: item, deleteAfterSync: false)

        func phone(marks: [Int]) throws -> Recording {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString).m4a")
            try Data("m4a".utf8).write(to: file)
            return try lib.addPhoneRecording(file: file, startedAt: Date(), durationMs: 10_000, marksMs: marks)
        }
        let marked = try phone(marks: [1_000, 99_000])
        let plain = try phone(marks: [])
        let gone = try phone(marks: [2_000])
        try lib.saveTranscript(Transcript(recordingId: plain.id, engine: "t", language: "zh-CN", segments: [],
                                          createdAt: Date()))
        func summarize(_ id: UUID, _ todos: [SummaryTodo]) throws {
            try lib.saveSummary(Summary(recordingId: id, scene: "meeting", title: "T", summary: "S", sections: [],
                                        todos: todos, tags: [], people: [], model: "m", createdAt: Date()))
        }
        try summarize(marked.id, [SummaryTodo(text: "a", done: true), SummaryTodo(text: "b")])
        try summarize(plain.id, [SummaryTodo(text: "c", done: true)])
        try summarize(gone.id, [SummaryTodo(text: "d")])
        try lib.trashRecording(id: gone.id)

        let list = try lib.recordingList()
        #expect(Set(list.recordings.map(\.id)) == [cardId, marked.id, plain.id])
        #expect(list.markCounts == [cardId: 2, marked.id: 1])
        for recording in list.recordings {
            #expect(list.markCounts[recording.id, default: 0] == (try lib.playbackMarks(for: recording)).count)
        }
        #expect(list.transcribed == [plain.id])
        #expect(list.withOpenTodos == [marked.id])
        #expect(list.withOpenTodos == (try lib.recordingIdsWithOpenTodos()))
    }

    /// X10 and D1b: restoring a discarded recording calls the discard off, and the library
    /// knows when the card copy is gone (最近删除 then warns it is the last copy).
    @Test func restoreCancelsDiscardAndCardCopyIsTracked() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        _ = try lib.commitStored(recording(id, device: device.id, path: path), item: item, deleteAfterSync: false)
        #expect(try lib.cardCopyRemains(recordingId: id))

        try lib.requestDiscard(deviceId: device.id, cardFileName: "a.opus")
        #expect(try !lib.cardCopyRemains(recordingId: id))  // queued for the card delete
        try lib.restoreRecording(id: id)
        #expect(try !lib.discardRequested(deviceId: device.id, cardFileName: "a.opus"))
        #expect(try lib.syncItems(deviceId: device.id).first?.state == .stored)
        #expect(try lib.cardCopyRemains(recordingId: id))

        var gone = try #require(try lib.syncItems(deviceId: device.id).first)
        gone.state = .deletedOnCard
        try lib.update(gone)
        #expect(try !lib.cardCopyRemains(recordingId: id))
    }

    /// X7: deleting a recording for good removes its marks, unless another recording has the
    /// same card file name.
    @Test func marksGoWithTheirRecording() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        func store(size: Int) throws -> UUID {
            let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: size)
            let id = UUID()
            let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
            _ = try lib.commitStored(recording(id, device: device.id, path: path), item: item, deleteAfterSync: false)
            return id
        }
        let first = try store(size: 10)
        let second = try store(size: 11)  // same name after a card clock reset
        try lib.addMark(deviceId: device.id, cardFileName: "a.opus", offsetMs: 0)
        try lib.deleteRecording(id: first)
        #expect(try lib.marks(deviceId: device.id, cardFileName: "a.opus").count == 1)
        try lib.deleteRecording(id: second)
        #expect(try lib.marks(deviceId: device.id, cardFileName: "a.opus").isEmpty)
    }

    /// D2: search finds words in the title, the transcript and the summary; every word must
    /// match; trashed recordings and LIKE wildcards in the query are not matched.
    @Test func searchCoversTitleTranscriptAndSummary() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        func store(_ name: String, title: String) throws -> UUID {
            let item = try lib.syncItem(deviceId: device.id, name: name, size: 10)
            let id = UUID()
            let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
            var r = recording(id, device: device.id, path: path)
            r.cardFileName = name
            r.title = title
            _ = try lib.commitStored(r, item: item, deleteAfterSync: false)
            return id
        }
        let a = try store("a.opus", title: "周会")
        let b = try store("b.opus", title: "2026-11-07 14:02")
        let c = try store("c.opus", title: "100% 完成")
        try lib.saveTranscript(Transcript(recordingId: b, engine: "t", language: "zh-CN",
                                          segments: [TranscriptSegment(startMs: 0, text: "汇款率排查")], createdAt: Date()))
        try lib.saveSummary(Summary(recordingId: a, scene: "meeting", title: "定发布日", summary: "周三发布",
                                    sections: [], todos: [SummaryTodo(text: "通知 Alice")], tags: [], people: [],
                                    model: "m", createdAt: Date()))

        #expect(try lib.searchRecordings("周会").map(\.id) == [a])
        #expect(try lib.searchRecordings("汇款").map(\.id) == [b])
        #expect(try lib.searchRecordings("alice").map(\.id) == [a])  // case-insensitive
        #expect(try lib.searchRecordings("周会 发布").map(\.id) == [a])
        #expect(try lib.searchRecordings("周会 汇款").isEmpty)  // every word must match
        #expect(try lib.searchRecordings("%").map(\.id) == [c])  // a literal percent sign
        #expect(try lib.searchRecordings("   ").isEmpty)
        try lib.trashRecording(id: a)
        #expect(try lib.searchRecordings("周会").isEmpty)
    }

    /// D1c: folders hold recordings; deleting a folder keeps its recordings; a library from
    /// before folders (v7) gains the table and keeps its recordings outside any folder.
    @Test func foldersHoldRecordings() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        _ = try lib.commitStored(recording(id, device: device.id, path: path), item: item, deleteAfterSync: false)

        #expect(try lib.createFolder(named: "   ") == nil)
        let work = try #require(try lib.createFolder(named: " 客户 "))
        let home = try #require(try lib.createFolder(named: "家里"))
        #expect(try lib.folders().map(\.name) == ["客户", "家里"].sorted())
        try lib.moveRecording(id: id, toFolder: work.id)
        #expect(try lib.recording(id: id)?.folderId == work.id)
        try lib.renameFolder(id: work.id, to: "客户 A")
        #expect(try lib.folders().contains { $0.name == "客户 A" })
        try lib.renameFolder(id: work.id, to: "  ")
        #expect(try lib.folders().contains { $0.name == "客户 A" })  // an empty name changes nothing
        try lib.deleteFolder(id: work.id)
        #expect(try lib.recording(id: id)?.folderId == nil)  // the recording stays
        #expect(try lib.folders().map(\.id) == [home.id])
        try lib.moveRecording(id: id, toFolder: home.id)
        try lib.moveRecording(id: id, toFolder: nil)
        #expect(try lib.recording(id: id)?.folderId == nil)
    }

    @Test func v7LibraryUpgradesToV8() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v7")
        let recordingId = UUID()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO recording (id, source, started_at, duration_ms, audio_path, audio_sha256, title,
                                       created_at, updated_at, starred_at)
                VALUES (?, 'import', ?, 1000, 'audio/x.ogg', 'x', 't', ?, ?, ?)
                """, arguments: [recordingId, Date(), Date(), Date(), Date()])
        }
        #expect(try queue.read { try $0.tableExists("folder") } == false)
        let db = try AppDatabase(queue)
        #expect(try db.writer.read { try $0.tableExists("folder") })
        let recording = try #require(try db.writer.read { try Recording.fetchOne($0, key: recordingId) })
        #expect(recording.folderId == nil && recording.isStarred)
    }

    /// G1 and X6: an AI title replaces the default and an earlier AI title, never one the user
    /// typed unless asked; renaming marks the title as the user's; clearing it goes back to the
    /// date title. Rows renamed before v9 still count as the user's by their shape.
    @Test func aiTitlesNeverReplaceTheUsersTitle() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        r.title = Recording.defaultTitle(for: r.startedAt)
        try lib.database.writer.write { db in try r.insert(db) }

        #expect(try lib.applyAITitle(id: id, "  ")?.titleSource == nil)  // empty: no change
        let ai = try #require(try lib.applyAITitle(id: id, " 定发布日 "))
        #expect(ai.title == "定发布日" && ai.hasAITitle && !ai.hasCustomTitle)
        #expect(try lib.applyAITitle(id: id, "周四发测试")?.title == "周四发测试")
        let mine = try #require(try lib.renameRecording(id: id, to: "我的标题"))
        #expect(mine.titleSource == .user && mine.hasCustomTitle)
        #expect(try lib.applyAITitle(id: id, "别的")?.title == "我的标题")
        #expect(try lib.applyAITitle(id: id, "换一个", replacingUserTitle: true)?.title == "换一个")
        // 撤销 after 让 AI 重新起标题: the user's title comes back as the user's.
        let undone = try #require(try lib.restoreTitle(id: id, "我的标题", source: .user))
        #expect(undone.title == "我的标题" && undone.titleSource == .user)
        #expect(try lib.applyAITitle(id: id, "别的")?.title == "我的标题")
        let cleared = try #require(try lib.renameRecording(id: id, to: ""))
        #expect(cleared.titleSource == nil && !cleared.hasCustomTitle && !cleared.hasAITitle)

        // A row renamed before v9: no source, but not a date title.
        try lib.database.writer.write { db in
            try db.execute(sql: "UPDATE recording SET title = '旧名字', title_source = NULL WHERE id = ?", arguments: [id])
        }
        #expect(try lib.recording(id: id)?.hasCustomTitle == true)
        #expect(try lib.applyAITitle(id: id, "别的")?.title == "旧名字")
    }

    /// G1: summaries from before v10 get an empty outline and no quotes, and keep the rest.
    @Test func v9LibraryUpgradesToV10() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v9")
        let recordingId = UUID()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO recording (id, source, started_at, duration_ms, audio_path, audio_sha256, title,
                                       created_at, updated_at)
                VALUES (?, 'import', ?, 1000, 'audio/x.ogg', 'x', 't', ?, ?)
                """, arguments: [recordingId, Date(), Date(), Date()])
            try db.execute(sql: """
                INSERT INTO summary (recording_id, scene, title, summary, sections, todos, tags, people, model,
                                     created_at)
                VALUES (?, 'meeting', 'T', 'S', '[]', '[{"text":"a","done":false}]', '[]', '[]', 'm', ?)
                """, arguments: [recordingId, Date()])
        }
        let db = try AppDatabase(queue)
        let summary = try #require(try db.writer.read { try Summary.fetchOne($0, key: recordingId) })
        #expect(summary.outline.isEmpty && summary.quotes.isEmpty)
        #expect(summary.mindMapTopics == [OutlineItem(title: "摘要", points: ["S"])])
        #expect(summary.todos.map(\.text) == ["a"] && summary.summary == "S")
    }

    /// 纠错词库 (#75): a short word swap is what a correction is; a rewrite, an insertion or a
    /// deletion is not.
    @Test func correctionsAreShortWordSwaps() {
        #expect(Correction.between("汇款率还在排查", "回款率还在排查")! == ("汇款", "回款"))
        #expect(Correction.between("请张经理确认", "请章经理确认")! == ("张经", "章经"))
        #expect(Correction.between("找老王", "找老汪")! == ("老王", "老汪"))  // no next character: widen left
        #expect(Correction.between("王", "汪") == nil)  // too short to be safe
        #expect(Correction.between("好的", "好的。") == nil)  // insertion only
        #expect(Correction.between("好的。", "好的") == nil)  // deletion only
        #expect(Correction.between("今天的会先开到这里吧大家", "明天上午我们再接着讨论预算问题") == nil)  // a rewrite
        #expect(Correction.between("一样", "一样") == nil)
        let applied = Correction.apply([Correction(wrong: "汇款", right: "回款"),
                                        Correction(wrong: "汇款率", right: "回款比例")],
                                       to: "汇款率和汇款")
        #expect(applied == "回款比例和回款")  // the longer word wins
    }

    @Test func editingALineLearnsTheCorrection() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        try lib.saveTranscript(Transcript(recordingId: id, engine: "t", language: "zh-CN",
                                          segments: [TranscriptSegment(startMs: 0, text: "汇款率还在排查"),
                                                     TranscriptSegment(startMs: 900, text: "好的")],
                                          createdAt: Date()))
        #expect(try lib.transcript(recordingId: id)?.hasUserWork == false)  // as transcribed
        #expect(try lib.editTranscriptLine(recordingId: id, index: 5, to: "x") == nil)
        #expect(try lib.editTranscriptLine(recordingId: id, index: 0, to: "  ") == nil)
        #expect(try lib.transcript(recordingId: id)?.editedAt == nil)  // nothing changed
        let edited = try #require(try lib.editTranscriptLine(recordingId: id, index: 0, to: " 回款率还在排查 "))
        #expect(edited.segments.map(\.text) == ["回款率还在排查", "好的"])
        // #153: a hand fix is the user's work; transcribing again would replace it.
        #expect(edited.editedAt != nil && edited.hasUserWork)
        #expect(try lib.transcript(recordingId: id)?.hasUserWork == true)
        #expect(edited.segments[0].startMs == 0)
        // Learned into the glossary (X23, prd.md §5.15): a hint, not force-replaced.
        let learned = try lib.glossary()
        #expect(learned.terms.map(\.canonical) == ["回款"])
        #expect(learned.terms[0].source == .learned && learned.terms[0].kind == .term)
        #expect(learned.terms[0].aliases.map(\.text) == ["汇款"])
        #expect(learned.terms[0].aliases[0].source == .learned && !learned.terms[0].aliases[0].forceReplace)
        try lib.editTranscriptLine(recordingId: id, index: 1, to: "好的。")  // not a swap: nothing learned
        #expect(try lib.glossary() == learned)

        let fresh = [TranscriptSegment(startMs: 5, text: "汇款要加快")]
        #expect(lib.corrected(fresh) == fresh)
        try lib.updateGlossary { try $0.setForceReplace(true, alias: "汇款", now: Date()) }
        #expect(lib.corrected(fresh) == [TranscriptSegment(startMs: 5, text: "回款要加快")])
    }

    /// X30 (ADR-016): speakers go on the lines without changing the text or the version, and
    /// onto the lines kept for 恢复原文; a stale version or a wrong count writes nothing.
    @Test func speakersGoOnTheLinesOfTheSameVersion() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        let raw = [TranscriptSegment(startMs: 0, text: "我们下周三上线"), TranscriptSegment(startMs: 1_800, text: "好")]
        try lib.saveTranscript(Transcript(recordingId: id, engine: "t", language: "zh-CN", segments: raw,
                                          createdAt: Date()))
        let polished = try #require(try lib.savePolishedTranscript(recordingId: id, texts: ["我们下周三上线。", "好。"]))

        #expect(try lib.saveSpeakers(recordingId: id, generation: polished.generation, speakers: [0]) == nil)
        #expect(try lib.saveSpeakers(recordingId: id, generation: polished.generation - 1, speakers: [0, 1]) == nil)
        #expect(try lib.saveSpeakers(recordingId: UUID(), generation: 1, speakers: []) == nil)
        #expect(try lib.transcript(recordingId: id) == polished)  // nothing written

        let labelled = try #require(try lib.saveSpeakers(recordingId: id, generation: polished.generation,
                                                         speakers: [0, nil]))
        #expect(labelled.segments.map(\.speaker) == [0, nil])
        #expect(labelled.segments.map(\.text) == ["我们下周三上线。", "好。"])
        #expect(labelled.generation == polished.generation)
        #expect(labelled.originalSegments?.map(\.speaker) == [0, nil])
        #expect(try lib.transcript(recordingId: id) == labelled)
        let restored = try #require(try lib.restoreOriginalTranscript(recordingId: id))
        #expect(restored.segments.map(\.speaker) == [0, nil])
    }

    /// 逐句润色 (#75): polished text replaces each line's and keeps its time; the first
    /// original is kept across a second polish and comes back on restore.
    @Test func polishingKeepsTimesAndTheOriginal() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        let raw = [TranscriptSegment(startMs: 0, text: "嗯那个我们下周三上线吧"),
                   TranscriptSegment(startMs: 1_800, text: "嗯。")]
        try lib.saveTranscript(Transcript(recordingId: id, engine: "t", language: "zh-CN", segments: raw,
                                          createdAt: Date()))
        #expect(try lib.transcript(recordingId: id)?.isPolished == false)
        #expect(try lib.savePolishedTranscript(recordingId: id, texts: ["只有一句"]) == nil)
        #expect(try lib.savePolishedTranscript(recordingId: UUID(), texts: []) == nil)

        let polished = try #require(try lib.savePolishedTranscript(recordingId: id, texts: [" 我们下周三上线。 ", ""]))
        #expect(polished.segments == [TranscriptSegment(startMs: 0, text: "我们下周三上线。"),
                                      TranscriptSegment(startMs: 1_800, text: "嗯。")])
        #expect(polished.originalSegments == raw && polished.isPolished)
        #expect(try lib.transcript(recordingId: id) == polished)

        let again = try #require(try lib.savePolishedTranscript(recordingId: id, texts: ["下周三上线。", "好。"]))
        #expect(again.originalSegments == raw)

        let restored = try #require(try lib.restoreOriginalTranscript(recordingId: id))
        #expect(restored.segments == raw && !restored.isPolished)
        #expect(try lib.transcript(recordingId: id) == restored)
        #expect(try lib.restoreOriginalTranscript(recordingId: id) == restored)
        #expect(try lib.restoreOriginalTranscript(recordingId: UUID()) == nil)
    }

    /// P08 上次同步: a finished pass stamps the card; an unknown id changes nothing.
    @Test func markSyncedStampsTheCard() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "SN-TEST") { $0.name = "卡" }
        #expect(device.lastSyncedAt == nil)
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let stamped = try #require(try lib.markSynced(deviceId: device.id, at: when))
        #expect(stamped.lastSyncedAt == when && stamped.name == "卡")
        #expect(try lib.markSynced(deviceId: UUID(), at: when) == nil)
    }

    /// D1c 标签: counts skip 最近删除; rename merges into a tag a summary already has; delete
    /// drops it; both apply to summaries saved later, and later edits chain.
    @Test func tagsRenameMergeAndDeleteAcrossSummaries() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        func add(_ tags: [String], at seconds: TimeInterval) throws -> UUID {
            let id = UUID()
            let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
            var r = recording(id, device: UUID(), path: path)
            r.deviceId = nil
            r.startedAt = Date(timeIntervalSince1970: seconds)
            try lib.database.writer.write { db in try r.insert(db) }
            try lib.saveSummary(Summary(recordingId: id, scene: "meeting", title: "t", summary: "s", sections: [],
                                        todos: [], tags: tags, people: [], model: "m", createdAt: Date()))
            return id
        }
        let a = try add(["发布", "排期"], at: 1_000)
        let b = try add(["上线", "发布"], at: 2_000)
        let trashed = try add(["发布", "旧事"], at: 3_000)
        try lib.trashRecording(id: trashed)

        #expect(try lib.tagCounts() == [TagCount(name: "发布", count: 2), TagCount(name: "上线", count: 1),
                                        TagCount(name: "排期", count: 1)])
        #expect(try lib.digest().tags == lib.tagCounts())
        #expect(try lib.recordings(taggedWith: "发布").map(\.id) == [b, a])

        // 上线 → 发布 merges: b keeps one 发布.
        #expect(try lib.renameTag("上线", to: " #发布 ") >= 1)
        #expect(try lib.summary(recordingId: b)?.tags == ["发布"])
        #expect(try lib.renameTag("发布", to: "  ") == 0)
        #expect(try lib.renameTag("发布", to: "发布") == 0)

        // 排期 → 计划, then 计划 → 日程: a later 排期 from the AI becomes 日程.
        try lib.renameTag("排期", to: "计划")
        try lib.renameTag("计划", to: "日程")
        #expect(try lib.summary(recordingId: a)?.tags == ["发布", "日程"])
        try lib.deleteTag("发布")
        #expect(try lib.summary(recordingId: a)?.tags == ["日程"])
        #expect(try lib.summary(recordingId: trashed)?.tags == ["旧事"])

        let later = try add(["上线", "排期", "计划", "发布", "新话题"], at: 4_000)
        #expect(try lib.summary(recordingId: later)?.tags == ["日程", "新话题"])
        #expect(Set(try lib.tagRules().map(\.tag)) == ["上线", "排期", "计划", "发布"])

        // Renaming back to an old name drops the rule that sent it away.
        try lib.renameTag("日程", to: "计划")
        #expect(try lib.summary(recordingId: later)?.tags == ["计划", "新话题"])
        let again = try add(["计划"], at: 5_000)
        #expect(try lib.summary(recordingId: again)?.tags == ["计划"])
    }

    /// X20 单词分级: a word list is stored, replaced and removed with its recording.
    @Test func wordListFollowsTheRecording() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        #expect(try lib.wordList(recordingId: id) == nil)
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let list = WordList(recordingId: id, words: [StudyWord(word: "mitigate", level: .c1, meaning: "缓解",
                                                               segmentIndex: 3)],
                            model: "m", createdAt: created)
        try lib.saveWordList(list)
        #expect(try lib.wordList(recordingId: id) == list)
        let again = WordList(recordingId: id, words: [], model: "m2", createdAt: created)
        try lib.saveWordList(again)
        #expect(try lib.wordList(recordingId: id) == again)
        try lib.database.writer.write { db in _ = try Recording.deleteOne(db, key: id) }
        #expect(try lib.wordList(recordingId: id) == nil)
    }

    /// X27 章节速览: chapters are stored, replaced, tied to a transcript version and removed with
    /// their recording.
    @Test func chapterListFollowsTheRecording() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        #expect(try lib.chapterList(recordingId: id) == nil)
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let list = ChapterList(recordingId: id,
                               chapters: [RecordingChapter(segmentIndex: 0, startMs: 0, title: "开场", summary: "议题"),
                                          RecordingChapter(segmentIndex: 4, startMs: 61_000, title: "排期", summary: "")],
                               transcriptGeneration: 2, model: "m", createdAt: created)
        try lib.saveChapterList(list)
        #expect(try lib.chapterList(recordingId: id) == list)
        let transcript = Transcript(recordingId: id, engine: "e", language: "zh-CN", segments: [], createdAt: created,
                                    generation: 2)
        #expect(list.isCurrent(for: transcript))
        var newer = transcript
        newer.generation = 3
        #expect(!list.isCurrent(for: newer))
        let again = ChapterList(recordingId: id, chapters: [], transcriptGeneration: 3, model: "m2", createdAt: created)
        try lib.saveChapterList(again)
        #expect(try lib.chapterList(recordingId: id) == again)
        try lib.database.writer.write { db in _ = try Recording.deleteOne(db, key: id) }
        #expect(try lib.chapterList(recordingId: id) == nil)
    }

    /// #153: a transcript from before edits were recorded may hold the user's fixes, so it counts
    /// as edited and transcribing it again asks first.
    @Test func v17LibraryUpgradesToV18() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v17")
        let recordingId = UUID()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO recording (id, source, started_at, duration_ms, audio_path, audio_sha256, title,
                                       created_at, updated_at)
                VALUES (?, 'import', ?, 1000, 'audio/x.ogg', 'x', 't', ?, ?)
                """, arguments: [recordingId, Date(), Date(), Date()])
            try db.execute(sql: """
                INSERT INTO transcript (recording_id, engine, language, segments, created_at)
                VALUES (?, 'on-device', 'zh-CN', '[{"startMs":0,"text":"你好"}]', ?)
                """, arguments: [recordingId, Date()])
        }
        let db = try AppDatabase(queue)
        let transcript = try #require(try db.writer.read { try Transcript.fetchOne($0, key: recordingId) })
        #expect(transcript.editedAt != nil && transcript.hasUserWork)
    }

    /// #153: a summary made again is stored only if the todos are as they were when it was asked
    /// for; a tick made meanwhile wins.
    @Test func summaryMadeAgainYieldsToATickMadeMeanwhile() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        func summary(_ todos: [SummaryTodo], text: String = "S") -> Summary {
            Summary(recordingId: id, scene: "meeting", title: "T", summary: text, sections: [], todos: todos,
                    tags: [], people: [], model: "m", createdAt: Date())
        }
        // The first summary: there was none when it was asked for.
        #expect(try lib.saveSummary(summary([SummaryTodo(text: "a")]), ifStill: nil) != nil)
        let asked = try lib.summary(recordingId: id)
        try lib.setTodoDone(recordingId: id, index: 0, text: "a", done: true)  // ticked while it was made
        #expect(try lib.saveSummary(summary([SummaryTodo(text: "b")]), ifStill: asked) == nil)
        #expect(try lib.summary(recordingId: id)?.todos == [SummaryTodo(text: "a", done: true)])
        // Asked for over what is stored now: stored.
        #expect(try lib.saveSummary(summary([SummaryTodo(text: "b")]), ifStill: try lib.summary(recordingId: id))?
            .todos.map(\.text) == ["b"])
        // Another summary stored meanwhile with the same todos but other text still wins.
        let before = try lib.summary(recordingId: id)
        try lib.saveSummary(summary([SummaryTodo(text: "b")], text: "录完自动整理的新正文"))
        #expect(try lib.saveSummary(summary([SummaryTodo(text: "b")]), ifStill: before) == nil)
        #expect(try lib.summary(recordingId: id)?.summary == "录完自动整理的新正文")
        // There is a summary now, so one asked for when there was none does not replace it.
        #expect(try lib.saveSummary(summary([SummaryTodo(text: "c")]), ifStill: nil) == nil)
    }

    /// #153: 恢复原文 after a polish drops the polish and the fixes made to it, so transcribing
    /// again no longer has the user's work to protect (unless the lines were fixed before).
    @Test func restoringTheOriginalLeavesNoEditBehind() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        try lib.saveTranscript(Transcript(recordingId: id, engine: "t", language: "zh-CN",
                                          segments: [TranscriptSegment(startMs: 0, text: "原文")], createdAt: Date()))
        _ = try lib.savePolishedTranscript(recordingId: id, texts: ["润色后的句子"])
        try lib.editTranscriptLine(recordingId: id, index: 0, to: "在润色稿上再改一句")
        #expect(try lib.transcript(recordingId: id)?.hasUserWork == true)  // polished
        _ = try lib.restoreOriginalTranscript(recordingId: id)
        let restored = try #require(try lib.transcript(recordingId: id))
        #expect(restored.segments.first?.text == "原文" && !restored.hasUserWork)
    }

    /// #153: a transcription done again is stored only over the transcript it started on; a line
    /// fixed meanwhile wins.
    @Test func transcriptionDoneAgainYieldsToAFixMadeMeanwhile() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        func transcript(_ text: String) -> Transcript {
            Transcript(recordingId: id, engine: "t", language: "zh-CN", segments: [TranscriptSegment(startMs: 0, text: text)],
                       createdAt: Date())
        }
        #expect(try lib.saveTranscript(transcript("第一遍"), ifStill: nil))
        let startedOn = try lib.transcript(recordingId: id)
        try lib.editTranscriptLine(recordingId: id, index: 0, to: "我补上的一整句话")  // fixed while it ran
        #expect(try !lib.saveTranscript(transcript("第二遍"), ifStill: startedOn))
        #expect(try lib.transcript(recordingId: id)?.segments.first?.text == "我补上的一整句话")
        // Started on the stored text: stored.
        #expect(try lib.saveTranscript(transcript("第二遍"), ifStill: try lib.transcript(recordingId: id)))
        #expect(try lib.transcript(recordingId: id)?.segments.first?.text == "第二遍")
    }

    @Test func v15LibraryUpgradesToV16() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v15")
        #expect(try queue.read { try $0.tableExists("phone_mark") } == false)
        let db = try AppDatabase(queue)
        #expect(try db.writer.read { try $0.tableExists("phone_mark") })
    }

    @Test func v14LibraryUpgradesToV15() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v14")
        #expect(try queue.read { try $0.tableExists("word_list") } == false)
        let db = try AppDatabase(queue)
        #expect(try db.writer.read { try $0.tableExists("word_list") })
    }

    @Test func v13LibraryUpgradesToV14() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v13")
        #expect(try queue.read { try $0.tableExists("tag_rule") } == false)
        let db = try AppDatabase(queue)
        #expect(try db.writer.read { try $0.tableExists("tag_rule") })
    }

    @Test func v12LibraryUpgradesToV13() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v12")
        let id = UUID()
        try queue.write { db in
            try db.execute(sql: "INSERT INTO device (id, sn, name, firmware) VALUES (?, 'SN-OLD', '卡', 'v1.50')",
                           arguments: [id])
        }
        let db = try AppDatabase(queue)
        let device = try #require(try db.writer.read { try Device.fetchOne($0, key: id) })
        #expect(device.lastSyncedAt == nil && device.name == "卡")
    }

    @Test func v11LibraryUpgradesToV12() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v11")
        let recordingId = UUID()
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO recording (id, source, started_at, duration_ms, audio_path, audio_sha256, title,
                                       created_at, updated_at)
                VALUES (?, 'import', ?, 1000, 'audio/x.ogg', 'x', 't', ?, ?)
                """, arguments: [recordingId, Date(), Date(), Date()])
            try db.execute(sql: """
                INSERT INTO transcript (recording_id, engine, language, segments, created_at)
                VALUES (?, 'on-device', 'zh-CN', '[{"startMs":0,"text":"你好"}]', ?)
                """, arguments: [recordingId, Date()])
        }
        let db = try AppDatabase(queue)
        let transcript = try #require(try db.writer.read { try Transcript.fetchOne($0, key: recordingId) })
        #expect(transcript.segments == [TranscriptSegment(startMs: 0, text: "你好")])
        #expect(transcript.originalSegments == nil && !transcript.isPolished)
    }

    @Test func v10LibraryUpgradesToV11() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v10")
        #expect(try queue.read { try $0.tableExists("correction") } == false)
        let db = try AppDatabase(queue)
        #expect(try db.writer.read { try $0.tableExists("correction") })
    }

    @Test func v8LibraryUpgradesToV9() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v8")
        let renamed = UUID(), plain = UUID()
        try queue.write { db in
            for (id, title) in [(renamed, "周会"), (plain, "2026-11-07 14:02")] {
                try db.execute(sql: """
                    INSERT INTO recording (id, source, started_at, duration_ms, audio_path, audio_sha256, title,
                                           created_at, updated_at)
                    VALUES (?, 'import', ?, 1000, 'audio/x.ogg', 'x', ?, ?, ?)
                    """, arguments: [id, Date(), title, Date(), Date()])
            }
        }
        let db = try AppDatabase(queue)
        let a = try #require(try db.writer.read { try Recording.fetchOne($0, key: renamed) })
        let b = try #require(try db.writer.read { try Recording.fetchOne($0, key: plain) })
        #expect(a.titleSource == nil && a.hasCustomTitle)
        #expect(b.titleSource == nil && !b.hasCustomTitle)
    }

    /// X21: starring is kept across trash and restore, a second star keeps the first time, and
    /// an unknown id changes nothing.
    @Test func starRecording() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: UUID(), path: path)
        r.deviceId = nil
        try lib.database.writer.write { db in try r.insert(db) }
        let first = Date(timeIntervalSince1970: 1_000)
        #expect(try lib.setStarred(id: id, true, now: first)?.starredAt == first)
        #expect(try lib.setStarred(id: id, true, now: first.addingTimeInterval(60))?.starredAt == first)
        try lib.trashRecording(id: id)
        try lib.restoreRecording(id: id)
        #expect(try lib.recording(id: id)?.isStarred == true)
        #expect(try lib.setStarred(id: id, false)?.isStarred == false)
        #expect(try lib.setStarred(id: UUID(), true) == nil)
    }

    /// #89 总览 and 知识库: open todos across recordings (newest recording first, summary order
    /// within one), recent summaries by summary time, and nothing from 最近删除.
    @Test func openTodosAndRecentSummaries() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        func add(startedAt: TimeInterval) throws -> UUID {
            let id = UUID()
            let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
            var r = recording(id, device: UUID(), path: path)
            r.deviceId = nil
            r.startedAt = Date(timeIntervalSince1970: startedAt)
            try lib.database.writer.write { db in try r.insert(db) }
            return id
        }
        func summarize(_ id: UUID, at: TimeInterval, todos: [SummaryTodo]) throws {
            try lib.saveSummary(Summary(recordingId: id, scene: "meeting", title: "T", summary: "S", sections: [],
                                        todos: todos, tags: [], people: [], model: "m",
                                        createdAt: Date(timeIntervalSince1970: at)))
        }
        let old = try add(startedAt: 100)
        let new = try add(startedAt: 200)
        let none = try add(startedAt: 300)
        let gone = try add(startedAt: 400)
        try summarize(old, at: 900, todos: [SummaryTodo(text: "a"), SummaryTodo(text: "b", done: true),
                                            SummaryTodo(text: "c")])
        try summarize(new, at: 800, todos: [SummaryTodo(text: "d")])
        try summarize(gone, at: 950, todos: [SummaryTodo(text: "e")])
        try lib.trashRecording(id: gone)

        let todos = try lib.openTodos()
        #expect(todos.map(\.text) == ["d", "a", "c"])
        #expect(todos.map(\.index) == [0, 0, 2])
        #expect(Set(todos.map(\.id)).count == 3)
        // A regenerated summary with another todo at the same index is a different row (#157).
        try summarize(new, at: 1_000, todos: [SummaryTodo(text: "d2")])
        let regenerated = try #require(try lib.openTodos().first { $0.recording.id == new })
        #expect(regenerated.index == 0 && regenerated.id != todos[0].id)
        try summarize(new, at: 800, todos: [SummaryTodo(text: "d")])
        #expect(try lib.recordingIdsWithOpenTodos() == [old, new])
        #expect(try lib.recentSummaries().map(\.recording.id) == [old, new])
        #expect(try lib.recentSummaries(limit: 1).map(\.recording.id) == [old])

        let digest = try lib.digest()
        #expect(digest.openTodos == todos && digest.recentSummaries.count == 2)
        #expect(digest.untranscribedCount == 3)  // old, new, none; not the trashed one
        try lib.saveTranscript(Transcript(recordingId: none, engine: "t", language: "zh-CN", segments: [],
                                          createdAt: Date()))
        #expect(try lib.digest().untranscribedCount == 2)

        try lib.setTodoDone(recordingId: new, index: 0, text: "d", done: true)
        #expect(try lib.recordingIdsWithOpenTodos() == [old])
        #expect(!(try lib.recentSummaries().map(\.recording.id).contains(none)))
    }

    /// Check persisted digests against a single-pass reference, including an exact block and a distinct tail.
    @Test(arguments: [0, 1 << 20, (1 << 20) + 7])
    func importedFileKeepsItsSHA256(byteCount: Int) throws {
        let (library, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("prepared.m4a")
        var bytes = Data(repeating: 0x31, count: byteCount)
        if !bytes.isEmpty { bytes[byteCount - 1] = 0x7a }
        try bytes.write(to: source)
        let expected = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        let stored = try library.addLocalRecording(file: source, source: .import, startedAt: Date(),
                                                   durationMs: 1, title: nil)
        #expect(try library.recording(id: stored.id)?.audioSha256 == expected)
        #expect(try Data(contentsOf: library.store.url(forAudioPath: stored.audioPath)) == bytes)
    }

    /// X18: a phone recording keeps its M4A, gets a default title, and an orphaned M4A (crash
    /// between the move and the insert) is removed at launch like an orphaned OGG.
    @Test func phoneRecordingsAreStoredAsM4A() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString).m4a")
        try Data("m4a".utf8).write(to: file)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let stored = try lib.addPhoneRecording(file: file, startedAt: start, durationMs: 3_000)
        #expect(stored.source == .phone && stored.deviceId == nil && stored.cardFileName == nil)
        #expect(stored.audioPath.hasSuffix(".m4a") && !stored.hasCustomTitle)
        #expect(!FileManager.default.fileExists(atPath: file.path))  // moved, not copied
        let audio = lib.store.url(forAudioPath: stored.audioPath)
        #expect(FileManager.default.fileExists(atPath: audio.path))

        let orphan = lib.store.url(forAudioPath: "audio/\(UUID().uuidString).m4a")
        try Data("x".utf8).write(to: orphan)
        try lib.recoverAfterLaunch(now: Date().addingTimeInterval(RecordingLibrary.orphanGrace + 60))
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(FileManager.default.fileExists(atPath: audio.path))
    }

    /// X7 for X18: marks taken while recording with the phone are stored with the recording, in
    /// playback order, once each and within its length; they count for the 有重点 filter and go
    /// with the recording.
    @Test func phoneMarksStayWithTheRecording() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString).m4a")
        try Data("m4a".utf8).write(to: file)
        let stored = try lib.addPhoneRecording(file: file, startedAt: Date(), durationMs: 10_000,
                                               marksMs: [3_000, 1_000, 1_000, 99_000])
        #expect(try lib.playbackMarks(for: stored).map(\.offsetMs) == [1_000, 3_000])
        #expect(Set(try lib.playbackMarks(for: stored).map(\.id)).count == 2)
        #expect(try lib.marks(for: stored).isEmpty)  // not a card file
        #expect(try lib.recordingIdsWithMarks() == [stored.id])

        let plain = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString).m4a")
        try Data("m4a".utf8).write(to: plain)
        let unmarked = try lib.addPhoneRecording(file: plain, startedAt: Date(), durationMs: 10_000)
        #expect(try lib.playbackMarks(for: unmarked).isEmpty)
        #expect(try lib.recordingIdsWithMarks() == [stored.id])

        try lib.deleteRecording(id: stored.id)
        #expect(try lib.database.writer.read { try PhoneMark.fetchCount($0) } == 0)
        #expect(try lib.recordingIdsWithMarks().isEmpty)
    }

    /// X6: rename trims, caps the length and falls back to the default title.
    @Test func renameRecording() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        var r = recording(id, device: device.id, path: path)
        r.title = Recording.defaultTitle(for: r.startedAt)
        _ = try lib.commitStored(r, item: item, deleteAfterSync: false)
        #expect(!r.hasCustomTitle)

        #expect(try lib.renameRecording(id: id, to: "  周会  ")?.title == "周会")
        #expect(try #require(try lib.recording(id: id)).hasCustomTitle)
        #expect(try lib.renameRecording(id: id, to: String(repeating: "长", count: 200))?.title.count == 80)
        let reset = try #require(try lib.renameRecording(id: id, to: "   "))
        #expect(reset.title == Recording.defaultTitle(for: r.startedAt) && !reset.hasCustomTitle)
        #expect(try lib.renameRecording(id: UUID(), to: "x") == nil)
    }

    /// G1: a summary round-trips its JSON columns, is replaced on save, keeps todo ticks, and
    /// goes away with its recording.
    @Test func summaryIsStoredAndFollowsTheRecording() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try lib.database.writer.read { try $0.tableExists("summary") })
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        let item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        _ = try lib.commitStored(recording(id, device: device.id, path: path), item: item, deleteAfterSync: false)
        #expect(try lib.summary(recordingId: id) == nil)

        let created = Date(timeIntervalSince1970: 1_800_000_000)
        var first = Summary(
            recordingId: id, scene: "meeting", title: "周会排期", summary: "下周三上线。",
            sections: [SummarySection(heading: "结论与决定", items: ["下周三上线", "老王负责测试"])],
            todos: [SummaryTodo(text: "老王周二前测完"), SummaryTodo(text: "小李发通知", done: true)],
            tags: ["排期", "上线"], people: ["老王", "小李"],
            outline: [OutlineItem(title: "排期", points: ["周三上线", "周二测完"]), OutlineItem(title: "分工", points: [])],
            quotes: ["那就下周三。"], model: "deepseek-chat", createdAt: created)
        first.id = try lib.saveSummary(first).id
        #expect(try lib.summary(recordingId: id) == first)
        #expect(try lib.summary(recordingId: id)?.mindMapTopics == first.outline)
        var legacy = first
        legacy.outline = []
        #expect(legacy.mindMapTopics == [OutlineItem(title: "结论与决定", points: ["下周三上线", "老王负责测试"])])
        // G1: outline and quotes are searched like the rest of the summary.
        #expect(try lib.searchRecordings("分工").map(\.id) == [id])
        #expect(try lib.searchRecordings("那就下周三").map(\.id) == [id])

        // A tick names the todo it means: another one at that place now is left alone.
        #expect(try lib.setTodoDone(recordingId: id, index: 0, text: "小李发通知", done: true) == nil)
        #expect(try lib.summary(recordingId: id)?.todos.map(\.done) == [false, true])
        let ticked = try #require(try lib.setTodoDone(recordingId: id, index: 0, text: "老王周二前测完", done: true))
        #expect(ticked.todos.map(\.done) == [true, true])
        #expect(try lib.summary(recordingId: id)?.todos.map(\.done) == [true, true])
        #expect(try lib.setTodoDone(recordingId: id, index: 5, text: "老王周二前测完", done: true) == nil)
        #expect(try lib.setTodoDone(recordingId: UUID(), index: 0, text: "老王周二前测完", done: true) == nil)

        var second = first
        second.title = "重新生成"
        second.todos = []
        // Made again: a new id (prd.md §5.16), so review items of the first one are void.
        let stored = try lib.saveSummary(second)
        #expect(stored.id != first.id)
        second.id = stored.id
        #expect(stored == second)
        #expect(try lib.summary(recordingId: id) == second)

        try lib.deleteRecording(id: id)
        #expect(try lib.summary(recordingId: id) == nil)
    }

    /// product-spec.md §7.3b: a recording's server id is kept per 闻笺 account, replaced when
    /// the audio goes up later, forgotten one by one or for a whole account, and goes away with
    /// the recording.
    @Test func serverIdsAreKeptPerAccount() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        let ids = [UUID(), UUID()]
        for (n, id) in ids.enumerated() {
            let item = try lib.syncItem(deviceId: device.id, name: "\(n).opus", size: 10)
            let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
            _ = try lib.commitStored(recording(id, device: device.id, path: path), item: item, deleteAfterSync: false)
        }
        let (me, other) = (UUID(), UUID())
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let textOnly = ServerRecordingLink(accountId: me, recordingId: ids[0], serverId: UUID(), hasAudio: false,
                                       createdAt: created)
        try lib.saveServerRecordingLink(textOnly)
        try lib.saveServerRecordingLink(ServerRecordingLink(accountId: other, recordingId: ids[0], serverId: UUID(),
                                                    hasAudio: true, createdAt: created))
        try lib.saveServerRecordingLink(ServerRecordingLink(accountId: me, recordingId: ids[1], serverId: UUID(),
                                                    hasAudio: true, createdAt: created))
        #expect(try lib.serverRecordingLink(recordingId: ids[0], accountId: me) == textOnly)
        #expect(try lib.serverRecordingLink(recordingId: ids[0], accountId: other)?.hasAudio == true)
        #expect(try lib.serverRecordingLink(recordingId: ids[0], accountId: UUID()) == nil)

        // The audio went up later: one row per account and recording, now with audio, and the
        // text-only recording kept beside it (#150).
        let withAudio = ServerRecordingLink(accountId: me, recordingId: ids[0], serverId: UUID(), hasAudio: true,
                                        createdAt: created, textServerId: textOnly.serverId)
        try lib.saveServerRecordingLink(withAudio)
        #expect(try lib.serverRecordingLink(recordingId: ids[0], accountId: me) == withAudio)
        #expect(try lib.database.writer.read { try ServerRecordingLink.fetchCount($0) } == 3)

        try lib.forgetServerRecordingLinks(accountId: me, recordingId: ids[1])
        #expect(try lib.serverRecordingLink(recordingId: ids[1], accountId: me) == nil)
        #expect(try lib.serverRecordingLink(recordingId: ids[0], accountId: me) == withAudio)
        try lib.forgetServerRecordingLinks(accountId: me)
        #expect(try lib.serverRecordingLink(recordingId: ids[0], accountId: me) == nil)
        #expect(try lib.serverRecordingLink(recordingId: ids[0], accountId: other) != nil)

        try lib.deleteRecording(id: ids[0])
        #expect(try lib.database.writer.read { try ServerRecordingLink.fetchCount($0) } == 0)
    }

    /// #166: a file moved in by an import keeps its source's date; the store marks it new, so a
    /// launch while another process imports it does not take it for an old orphan.
    @Test func importedAudioIsNewToLaunchRecovery() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("old-\(UUID().uuidString).m4a")
        try Data("m4a".utf8).write(to: source)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)],
                                              ofItemAtPath: source.path)
        let path = try lib.store.importAudio(from: source, id: UUID())  // moved in, row not stored yet
        try lib.recoverAfterLaunch()
        #expect(FileManager.default.fileExists(atPath: lib.store.url(forAudioPath: path).path))
    }

    /// #166: the Mac never removes audio without a row at launch, however old it is.
    @Test func macRecoveryKeepsOrphans() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let orphan = try lib.store.storeAudio(Data("OggS".utf8), id: UUID())
        try lib.recoverAfterLaunch(now: Date().addingTimeInterval(RecordingLibrary.orphanGrace + 60),
                                   removesOrphans: false)
        #expect(FileManager.default.fileExists(atPath: lib.store.url(forAudioPath: orphan).path))
    }

    @Test func recoveryResetsDownloadsAndRemovesOrphans() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let device = try lib.upsertDevice(sn: "S") { $0.name = "card"; $0.firmware = "1.50" }
        var item = try lib.syncItem(deviceId: device.id, name: "a.opus", size: 10)
        item.state = .downloading
        try lib.update(item)
        let writer = try lib.store.openPart(item.id!)
        try writer.append(Data([1, 2, 3]))
        writer.close()
        let kept = UUID()
        let keptPath = try lib.store.storeAudio(Data("keep".utf8), id: kept)
        let item2 = try lib.syncItem(deviceId: device.id, name: "b.opus", size: 4)
        _ = try lib.commitStored(recording(kept, device: device.id, path: keptPath), item: item2, deleteAfterSync: false)
        let orphan = try lib.store.storeAudio(Data("orphan".utf8), id: UUID())
        // Decoded copies: one kept, one for a deleted recording, one unfinished decode.
        let keptDecoded = lib.store.decodedURL(for: kept)
        let orphanDecoded = lib.store.decodedURL(for: UUID())
        let unfinished = keptDecoded.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).part")
        for url in [keptDecoded, orphanDecoded, unfinished] { try Data("pcm".utf8).write(to: url) }

        // A fresh orphan may be an import still running in another process (#166): left alone.
        try lib.recoverAfterLaunch()
        #expect(FileManager.default.fileExists(atPath: lib.store.url(forAudioPath: orphan).path))
        // A launch past the grace period removes it.
        try lib.recoverAfterLaunch(now: Date().addingTimeInterval(RecordingLibrary.orphanGrace + 60))
        #expect(FileManager.default.fileExists(atPath: keptDecoded.path))
        #expect(!FileManager.default.fileExists(atPath: orphanDecoded.path))
        #expect(!FileManager.default.fileExists(atPath: unfinished.path))
        #expect(try lib.syncItems(deviceId: device.id).first { $0.cardFileName == "a.opus" }?.state == .discovered)
        #expect(lib.store.partLength(item.id!) == 0)
        #expect(!FileManager.default.fileExists(atPath: lib.store.url(forAudioPath: orphan).path))
        #expect(FileManager.default.fileExists(atPath: lib.store.url(forAudioPath: keptPath).path))
    }
}

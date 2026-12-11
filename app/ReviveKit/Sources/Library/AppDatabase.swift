// Local database (prd.md §5, ADR-007). Tables are added as versioned migrations;
// existing migrations are never edited, only appended.

import Foundation
import Glossary
import GRDB

public final class AppDatabase: Sendable {
    public let writer: any DatabaseWriter

    public init(_ writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    static var migrator: DatabaseMigrator {
        // Never enable eraseDatabaseOnSchemaChange, not even in DEBUG: debug builds are
        // used with real cards, and wiping the library after delete-after-sync would
        // lose recordings whose only other copy is already gone (CLAUDE.md rule 2).
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "device") { t in
                t.primaryKey("id", .blob)
                t.column("peripheral_id", .text)
                t.column("sn", .text).notNull().unique()
                t.column("name", .text).notNull()
                t.column("firmware", .text).notNull()
                t.column("paired_at", .datetime)
                t.column("last_seen_at", .datetime)
                t.column("battery", .integer)
                t.column("free_mb", .integer)
                t.column("total_mb", .integer)
                t.column("remote_id", .text)
            }
            try db.create(table: "recording") { t in
                t.primaryKey("id", .blob)
                t.column("device_id", .blob).references("device", onDelete: .setNull)
                t.column("source", .text).notNull()
                t.column("card_file_name", .text)
                t.column("card_file_size", .integer)
                t.column("started_at", .datetime).notNull()
                t.column("duration_ms", .integer).notNull()
                t.column("audio_path", .text).notNull()
                t.column("audio_sha256", .text).notNull()
                t.column("title", .text).notNull()
                t.column("created_at", .datetime).notNull()
                t.column("updated_at", .datetime).notNull()
                // Reserved for M4 (folders, trash) and M2/M4 (backend sync).
                t.column("folder_id", .blob)
                t.column("trashed_at", .datetime)
                t.column("remote_id", .text)
                t.column("remote_version", .integer)
            }
            try db.create(table: "sync_item") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("device_id", .blob).notNull().references("device", onDelete: .restrict)
                t.column("card_file_name", .text).notNull()
                t.column("card_file_size", .integer).notNull()
                t.column("state", .text).notNull()
                t.column("attempts", .integer).notNull().defaults(to: 0)
                t.column("last_error", .text)
                // A recording deleted in the app leaves its SyncItem `stored` (prd.md §4.3).
                t.column("recording_id", .blob).references("recording", onDelete: .setNull)
                t.column("deleted_on_card_at", .datetime)
                t.uniqueKey(["device_id", "card_file_name", "card_file_size"])
            }
        }

        // The build a `decryptFailed` item last failed in: a newer build retries it once (#59).
        migrator.registerMigration("v2") { db in
            try db.alter(table: "sync_item") { t in
                t.add(column: "failed_build", .text)
            }
        }

        // Marks set while recording (features.md X7), keyed by the card file like SyncItem, so a
        // mark made before the file is synced finds its recording later.
        migrator.registerMigration("v3") { db in
            try db.create(table: "recording_mark") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("device_id", .blob).notNull().references("device", onDelete: .cascade)
                t.column("card_file_name", .text).notNull()
                t.column("offset_ms", .integer).notNull()
                t.column("created_at", .datetime).notNull()
            }
            try db.create(index: "recording_mark_file", on: "recording_mark", columns: ["device_id", "card_file_name"])
        }

        // "不要这条" (features.md X10): the user does not want a card file. The request waits for
        // the file to be stored, then the recording goes to 最近删除 and the card copy is deleted.
        migrator.registerMigration("v4") { db in
            try db.create(table: "discard_request") { t in
                t.column("device_id", .blob).notNull().references("device", onDelete: .cascade)
                t.column("card_file_name", .text).notNull()
                t.column("created_at", .datetime).notNull()
                t.primaryKey(["device_id", "card_file_name"])
            }
        }

        // Text of a recording (features.md X9, later F1). One per recording; removed with it.
        migrator.registerMigration("v5") { db in
            try db.create(table: "transcript") { t in
                t.primaryKey("recording_id", .blob).references("recording", onDelete: .cascade)
                t.column("engine", .text).notNull()
                t.column("language", .text).notNull()
                t.column("segments", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
        }

        // Summary of a recording (features.md G1, G2a). One per recording; removed with it.
        // The list columns hold JSON.
        migrator.registerMigration("v6") { db in
            try db.create(table: "summary") { t in
                t.primaryKey("recording_id", .blob).references("recording", onDelete: .cascade)
                t.column("scene", .text).notNull()
                t.column("title", .text).notNull()
                t.column("summary", .text).notNull()
                t.column("sections", .text).notNull()
                t.column("todos", .text).notNull()
                t.column("tags", .text).notNull()
                t.column("people", .text).notNull()
                t.column("model", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
        }

        // Star a recording (features.md X21). Null means not starred.
        migrator.registerMigration("v7") { db in
            try db.alter(table: "recording") { t in
                t.add(column: "starred_at", .datetime)
            }
        }

        // Folders (features.md D1c). `recording.folder_id`, reserved in v1, points here; a deleted
        // folder leaves its recordings in place, outside any folder.
        migrator.registerMigration("v8") { db in
            try db.create(table: "folder") { t in
                t.primaryKey("id", .blob)
                t.column("name", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
        }

        // Who set the title (features.md G1, X6): "user" after a rename, "ai" from the user's AI
        // service, null for the default date title. A title the user typed is never replaced by
        // an AI one; telling them apart by the shape of the title is not enough once AI titles
        // exist. Rows renamed before v9 keep null and still count as the user's by their shape.
        migrator.registerMigration("v9") { db in
            try db.alter(table: "recording") { t in
                t.add(column: "title_source", .text)
            }
        }

        // Outline and quotes of a summary (features.md G1 大纲、金句). JSON like the other list
        // columns; summaries from before get empty lists.
        migrator.registerMigration("v10") { db in
            try db.alter(table: "summary") { t in
                t.add(column: "outline", .text).notNull().defaults(to: "[]")
                t.add(column: "quotes", .text).notNull().defaults(to: "[]")
            }
        }

        // 纠错词库 (#75): words the user corrected in a transcript, replaced in later ones.
        migrator.registerMigration("v11") { db in
            try db.create(table: "correction") { t in
                t.primaryKey("wrong", .text)
                t.column("right", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
        }

        // 逐句润色 (#75): the transcript as recognized, kept when its text is polished. JSON like
        // `segments`; null for a transcript that was never polished.
        migrator.registerMigration("v12") { db in
            try db.alter(table: "transcript") { t in
                t.add(column: "original_segments", .text)
            }
        }

        // When a sync pass last finished on each card (product-spec.md P08, §2.4 上次同步完成时间).
        // Null until the first pass after the upgrade finishes.
        migrator.registerMigration("v13") { db in
            try db.alter(table: "device") { t in
                t.add(column: "last_synced_at", .datetime)
            }
        }

        // D1c 标签: renames, merges and deletes of tags, applied to summaries saved later.
        migrator.registerMigration("v14") { db in
            try db.create(table: "tag_rule") { t in
                t.primaryKey("tag", .text)
                t.column("replacement", .text)
                t.column("created_at", .datetime).notNull()
            }
        }

        // 单词分级 (features.md X20): the graded words of a recording; removed with it.
        migrator.registerMigration("v15") { db in
            try db.create(table: "word_list") { t in
                t.primaryKey("recording_id", .blob).references("recording", onDelete: .cascade)
                t.column("words", .text).notNull()
                t.column("model", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
        }

        // 标重点 while recording with the phone (features.md X7, X18): no card file to hang the
        // marks on, so they belong to the recording.
        migrator.registerMigration("v16") { db in
            try db.create(table: "phone_mark") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("recording_id", .blob).notNull().references("recording", onDelete: .cascade)
                t.column("offset_ms", .integer).notNull()
                t.column("created_at", .datetime).notNull()
            }
            try db.create(index: "phone_mark_recording", on: "phone_mark", columns: ["recording_id"])
        }

        // Which recording on our backend a local one is, per 闻笺 account (product-spec.md §7.3b,
        // ADR-009): so a summary or a second transcription does not put the recording there again.
        // Keyed by account, as another account signing in on this phone has its own recordings.
        migrator.registerMigration("v17") { db in
            try db.create(table: "remote_recording") { t in
                t.column("account_id", .blob).notNull()
                t.column("recording_id", .blob).notNull().references("recording", onDelete: .cascade)
                t.column("server_id", .blob).notNull()
                t.column("has_audio", .boolean).notNull()
                t.column("created_at", .datetime).notNull()
                t.primaryKey(["account_id", "recording_id"])
            }
            try db.create(index: "remote_recording_recording", on: "remote_recording", columns: ["recording_id"])
        }

        // When the user last fixed a transcript line by hand (#153): transcribing again would
        // replace it, so P06 asks first. Earlier versions did not record edits, so a transcript
        // from before counts as edited (its own time): asked about once too often, never lost.
        migrator.registerMigration("v18") { db in
            try db.alter(table: "transcript") { t in
                t.add(column: "edited_at", .datetime)
            }
            try db.execute(sql: "UPDATE transcript SET edited_at = created_at")
        }

        // 术语与人名词库 (X23, prd.md §5.15, ADR-015): replaces `correction` (v11). Text is
        // compared as written (SQLite's binary collation, like the Glossary module), so one
        // canonical form per term and one term per misheard form. Force-replaced forms have
        // distinct positions. "Not empty" is `<> ''`, the same test as Swift's `isEmpty`:
        // SQLite's `length()` stops at a NUL character and would refuse "\u{0000}甲". The old rows
        // become legacy force-replaced aliases; the `correction` table is kept for one version.
        migrator.registerMigration("v19") { db in
            try db.create(table: "glossary_term") { t in
                t.primaryKey("id", .blob)
                t.column("canonical", .text).notNull().unique().check { $0 != "" }
                t.column("kind", .text).notNull()
                t.column("note", .text)
                t.column("source", .text).notNull()
                t.column("pack", .text)
                t.column("asr_hint", .boolean).notNull().defaults(to: true)
                t.column("confirmed_count", .integer).notNull().defaults(to: 0)
                t.column("created_at", .datetime).notNull()
                t.column("updated_at", .datetime).notNull()
            }
            try db.create(table: "glossary_alias") { t in
                t.column("term_id", .blob).notNull().references("glossary_term", onDelete: .cascade)
                t.primaryKey("text", .text)
                t.column("source", .text).notNull()
                t.column("force_replace", .boolean).notNull().defaults(to: false)
                t.column("position", .integer).notNull().defaults(to: 0)
                t.column("rejected_count", .integer).notNull().defaults(to: 0)
                t.column("created_at", .datetime).notNull()
                t.check(sql: "text <> ''")
            }
            try db.create(index: "glossary_alias_term", on: "glossary_alias", columns: ["term_id"])
            try db.execute(sql: """
                CREATE UNIQUE INDEX glossary_alias_forced_position ON glossary_alias(position) WHERE force_replace
                """)
            try Glossary.migrateCorrections(db, now: Date())
        }

        // 待核对的项 (X23, prd.md §5.16): what a review item was made against, and the items.
        // `transcript.generation` counts versions of the whole text (1 for what is there now);
        // `summary.id` tells one summary from the next made for the same recording. SQLite cannot
        // add a NOT NULL column without a constant default, so `summary.id` is filled in for
        // every row here, always written by `Summary` (non-optional), unique, and kept non-null
        // by triggers.
        migrator.registerMigration("v20") { db in
            try db.alter(table: "transcript") { t in
                t.add(column: "generation", .integer).notNull().defaults(to: 1)
            }
            try db.alter(table: "summary") { t in
                t.add(column: "id", .blob)
            }
            for recordingId in try Data.fetchAll(db, sql: "SELECT recording_id FROM summary") {
                try db.execute(sql: "UPDATE summary SET id = ? WHERE recording_id = ?", arguments: [UUID(), recordingId])
            }
            try db.create(index: "summary_id", on: "summary", columns: ["id"], unique: true)
            // The NOT NULL that ALTER TABLE cannot add, enforced for every later write.
            for event in ["INSERT", "UPDATE"] {
                try db.execute(sql: """
                    CREATE TRIGGER summary_id_not_null_\(event.lowercased()) BEFORE \(event) ON summary
                    WHEN NEW.id IS NULL BEGIN SELECT RAISE(ABORT, 'summary.id may not be NULL'); END
                    """)
            }
            try db.create(table: "review_flag") { t in
                t.primaryKey("id", .blob)
                t.column("recording_id", .blob).notNull().references("recording", onDelete: .cascade)
                t.column("target", .text).notNull()
                t.column("location", .text).notNull()
                t.column("basis", .text).notNull()
                t.column("text", .text).notNull()
                t.column("audio_ms", .integer)
                t.column("kind", .text).notNull()
                t.column("candidates", .text).notNull()
                t.column("status", .text).notNull()
                t.column("original", .text)
                t.column("sources", .text).notNull().defaults(to: "[]")
                t.column("created_at", .datetime).notNull()
            }
            try db.create(index: "review_flag_recording", on: "review_flag", columns: ["recording_id"])
        }

        // 章节速览 (features.md X27, prd.md §5.19): one list per recording, tied to the version of
        // the transcript it was made from.
        migrator.registerMigration("v21") { db in
            try db.create(table: "chapter_list") { t in
                t.primaryKey("recording_id", .blob).references("recording", onDelete: .cascade)
                t.column("chapters", .text).notNull()
                t.column("transcript_generation", .integer).notNull()
                t.column("model", .text).notNull()
                t.column("created_at", .datetime).notNull()
            }
        }

        // Notes and photos taken while recording or listening (features.md I1, prd.md §5.20). Keyed
        // by source, not by recording: a card or phone recording reaches the library later.
        migrator.registerMigration("v22") { db in
            try db.create(table: "recording_note") { t in
                t.primaryKey("id", .blob)
                t.column("source_key", .text).notNull().indexed()
                t.column("offset_ms", .integer).notNull()
                t.column("text", .text).notNull()
                t.column("photo_file", .text)
                t.column("created_at", .datetime).notNull()
                t.column("trashed_at", .datetime)
            }
        }

        // Voiceprints the user chose to keep, and who each numbered speaker of a recording is
        // (features.md X38, ADR-018, prd.md §5.21). Biometric data: these tables stay on this
        // device and are never exported, shared or synced.
        migrator.registerMigration("v23") { db in
            try db.create(table: "voiceprint") { t in
                t.primaryKey("id", .blob)
                t.column("name", .text).notNull()
                t.column("is_me", .boolean).notNull().defaults(to: false)
                t.column("consented_at", .datetime)
                t.column("created_at", .datetime).notNull()
                t.column("updated_at", .datetime).notNull()
            }
            try db.create(table: "voiceprint_sample") { t in
                t.primaryKey("id", .blob)
                t.column("voiceprint_id", .blob).notNull().indexed().references("voiceprint", onDelete: .cascade)
                t.column("model", .text).notNull()
                t.column("source", .text).notNull()
                t.column("vector", .blob).notNull()
                t.column("recording_id", .blob).references("recording", onDelete: .setNull)
                t.column("spans", .text).notNull()
                t.column("speech_ms", .integer).notNull()
                t.column("created_at", .datetime).notNull()
            }
            try db.create(table: "recording_speaker") { t in
                t.column("recording_id", .blob).notNull().references("recording", onDelete: .cascade)
                t.column("speaker", .integer).notNull()
                t.column("name", .text)
                t.column("voiceprint_id", .blob).indexed().references("voiceprint", onDelete: .setNull)
                t.column("match", .text).notNull()
                t.column("similarity", .double)
                t.primaryKey(["recording_id", "speaker"])
            }
        }

        // Beside a server recording with audio, a text-only one for summaries of text made
        // elsewhere, so the server's own transcript (with speakers) is never replaced (#150).
        migrator.registerMigration("v24") { db in
            try db.alter(table: "remote_recording") { t in
                t.add(column: "text_server_id", .blob)
            }
        }

        return migrator
    }

    /// On-disk database in Application Support (not Documents: prd.md §5).
    public static func onDisk(directory: URL) throws -> AppDatabase {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pool = try DatabasePool(path: directory.appendingPathComponent("library.sqlite").path)
        return try AppDatabase(pool)
    }

    /// Opens an existing on-disk library from another process (the `revive` command-line tool,
    /// features.md X19) without creating one, waiting up to `busyTimeout` seconds when the app
    /// holds the write lock. nil when `directory` holds no library.
    public static func existing(directory: URL, busyTimeout: TimeInterval = 5) throws -> AppDatabase? {
        let path = directory.appendingPathComponent("library.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var configuration = Configuration()
        configuration.busyMode = .timeout(busyTimeout)
        return try AppDatabase(try DatabasePool(path: path, configuration: configuration))
    }

    /// The library was last opened by a newer build that added migrations this one does not
    /// know. Reading still works (new columns are ignored); writing should be left to that build.
    public func isNewerThanThisBuild() throws -> Bool {
        try writer.read { try Self.migrator.hasBeenSuperseded($0) }
    }

    /// In-memory database for tests.
    public static func inMemory() throws -> AppDatabase {
        try AppDatabase(DatabaseQueue())
    }
}

import Foundation
import Glossary
import GRDB
import Testing
@testable import Library

/// The glossary in the library database (X23, prd.md §5.15, ADR-015): migration v19 from the old
/// 纠错词库, the learning rules when a sentence is fixed, and changes that commit together or not
/// at all.
struct GlossaryStorageTests {
    private func makeLibrary() throws -> (RecordingLibrary, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(UUID().uuidString)")
        return (RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root)), root)
    }

    /// Whole seconds: the database keeps milliseconds, so values compare equal after a round trip.
    private func time(_ seconds: Int) -> Date {
        Date(timeIntervalSince1970: 1_800_000_000 + TimeInterval(seconds))
    }

    /// A v18 library with these `correction` rows; returns the queue and the rows in the order
    /// `Correction.apply` received them before v19 (`corrections()`: newest first).
    private func v18Library(_ rows: [(wrong: String, right: String, at: Int)]) throws -> (DatabaseQueue, [Correction]) {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v18")
        try queue.write { db in
            for row in rows {
                try db.execute(sql: "INSERT INTO correction (wrong, right, created_at) VALUES (?, ?, ?)",
                               arguments: [row.wrong, row.right, time(row.at)])
            }
        }
        let old = try queue.read { try Correction.order(Column("created_at").desc).fetchAll($0) }
        return (queue, old)
    }

    // MARK: migration v19

    @Test func v19MovesCorrectionsIntoLegacyForcedAliasesAndKeepsTheTable() throws {
        let (queue, old) = try v18Library([("汇款", "回款", 1), ("汇款率", "回款比例", 2), ("张经", "章经", 3),
                                           ("老王", "回款", 4)])
        _ = try AppDatabase(queue)  // runs v19
        let glossary = try queue.read { try Glossary.fetch($0) }

        #expect(Set(glossary.terms.map(\.canonical)) == ["回款", "回款比例", "章经"])
        for term in glossary.terms {
            #expect(term.source == .legacy && term.kind == .term && term.asrHint && term.confirmedCount == 0)
            for alias in term.aliases {
                #expect(alias.source == .legacy && alias.forceReplace && alias.rejectedCount == 0)
            }
        }
        // Two old rows with the same right side are two forms of one term.
        #expect(Set(glossary.term(canonical: "回款")!.aliases.map(\.text)) == ["汇款", "老王"])
        // Positions follow Correction.apply: longest wrong first, then newest first.
        #expect(glossary.forcedAliases.map(\.alias.text) == ["汇款率", "老王", "张经", "汇款"])
        #expect(glossary.forcedAliases.map(\.alias.position) == [0, 1, 2, 3])
        #expect(glossary.term(canonical: "章经")!.aliases[0].createdAt == time(3))

        // The old table stays for one version, as it was.
        let kept = try queue.read { try Correction.order(Column("created_at").desc).fetchAll($0) }
        #expect(kept == old)
    }

    /// prd.md §5.15: the same text comes out the same, character for character, before and after.
    @Test func v19ReplacesExactlyAsCorrectionApplyDid() throws {
        let rows: [(wrong: String, right: String, at: Int)] = [
            ("汇款", "回款", 1), ("汇款率", "回款比例", 2),
            ("就和平台", "聚合平台", 3), ("和平", "和睦", 4),  // overlapping, different lengths
            ("cloud", "Claude", 5), ("Claude", "Cloud AI", 6),  // a chain: the order decides
            ("AB", "ab", 7), ("BC", "bc", 7),  // same length, same time
            ("caf\u{E9}", "咖啡", 8), ("cafe\u{301}", "咖啡馆", 9),  // composed and decomposed é
            ("供电", "供应链", 10),
        ]
        let (queue, old) = try v18Library(rows)
        _ = try AppDatabase(queue)
        let glossary = try queue.read { try Glossary.fetch($0) }
        #expect(glossary.forcedAliases.count == rows.count)

        let texts = [
            "汇款率和汇款都要查", "就和平台上线了，和平共处", "cloud computing 和 Claude", "ABC 和 BCD 和 ABBC",
            "caf\u{E9} 和 cafe\u{301}", "供电局说供电正常", "", "没有要改的",
        ]
        for text in texts {
            #expect(glossary.applyForced(to: text) == Correction.apply(old, to: text), "\(text)")
        }
    }

    @Test func v19WithNoCorrectionsLeavesTheGlossaryEmpty() throws {
        let (queue, _) = try v18Library([])
        _ = try AppDatabase(queue)
        #expect(try queue.read { try Glossary.fetch($0) }.terms.isEmpty)
    }

    /// prd.md §5.15: every row becomes one misheard form, a `wrong` equal to its `right` included
    /// (it replaced the text with itself, and still does). An empty `wrong` or `right` has no place
    /// in the glossary: `glossary_term.canonical` and `glossary_alias.text` cannot be empty, and
    /// `Glossary.migrating` throws `GlossaryError.emptyText` for them. `Correction.between` never
    /// made either, and an empty `wrong` replaced nothing; such a row stays only in `correction`.
    /// Opening the library never fails on them.
    @Test func v19KeepsIdenticalRowsAndSkipsEmptyOnesWithoutFailing() throws {
        let (queue, old) = try v18Library([("", "空", 1), ("一样", "一样", 2), ("删掉", "", 3), ("汇款", "回款", 4)])
        _ = try AppDatabase(queue)
        let glossary = try queue.read { try Glossary.fetch($0) }
        #expect(glossary.forcedAliases.map(\.alias.text) == ["汇款", "一样"])
        #expect(glossary.owner(ofAlias: "一样")?.canonical == "一样")
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM correction") } == 4)
        // The `删掉` row (only a hand edit could make it) no longer deletes the word.
        #expect(glossary.applyForced(to: "删掉") == "删掉")
        for text in ["一样的汇款", ""] {
            #expect(glossary.applyForced(to: text) == Correction.apply(old, to: text), "\(text)")
        }
    }

    /// SQLite's `length()` stops at a NUL character: a text starting with U+0000 is not empty
    /// for Swift and must not be refused, neither by the migration nor by a later write.
    @Test func textStartingWithNulMigratesAndRoundTrips() throws {
        let (queue, _) = try v18Library([("\u{0000}甲", "乙丙", 1), ("丁", "\u{0000}戊", 2)])
        _ = try AppDatabase(queue)
        let glossary = try queue.read { try Glossary.fetch($0) }
        #expect(glossary.owner(ofAlias: "\u{0000}甲")?.canonical == "乙丙")
        #expect(glossary.owner(ofAlias: "丁")?.canonical == "\u{0000}戊")

        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        try lib.updateGlossary { try $0.addTerm(canonical: "\u{0000}己", kind: .term, aliases: [("\u{0000}庚", true)],
                                                now: time(1)) }
        #expect(try lib.glossary().owner(ofAlias: "\u{0000}庚")?.canonical == "\u{0000}己")
    }

    /// A `created_at` that is not a date (the column is plain TEXT) must not keep the library from
    /// opening: the form gets the migration time instead.
    @Test func v19ToleratesACreatedAtThatIsNotADate() throws {
        let (queue, _) = try v18Library([("汇款", "回款", 1)])
        try queue.write { db in
            try db.execute(sql: "INSERT INTO correction (wrong, right, created_at) VALUES ('张经', '章经', 'bad-date')")
        }
        let start = Date().addingTimeInterval(-1)  // the database keeps milliseconds
        _ = try AppDatabase(queue)
        let glossary = try queue.read { try Glossary.fetch($0) }
        #expect(glossary.owner(ofAlias: "张经")?.canonical == "章经")
        #expect(glossary.owner(ofAlias: "汇款")?.aliases.first?.createdAt == time(1))
        #expect(try #require(glossary.owner(ofAlias: "张经")?.aliases.first).createdAt >= start)  // the migration time
        // Ordered by the stored `created_at` text (newest first), then longest first.
        #expect(glossary.forcedAliases.map(\.alias.text) == ["张经", "汇款"])
    }

    /// Guards every table, not just these two: SQLite's `length()` counts characters only up to
    /// a NUL, so a constraint like `length(x) > 0` refuses text Swift sees as not empty. Write
    /// "not empty" as `x <> ''` instead.
    @Test func noTableConstraintUsesLength() throws {
        let schema = try AppDatabase.inMemory().writer.read { db in
            try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL")
        }
        let offenders = schema.filter { $0.range(of: "length(", options: .caseInsensitive) != nil }
        #expect(offenders.isEmpty, "use `<> ''` instead of length() in a constraint: \(offenders)")
    }

    // MARK: storage

    @Test func everyFieldSurvivesARoundTrip() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        try lib.updateGlossary { g in
            try g.addTerm(canonical: "王小明", kind: .person, note: "设计组同事", source: .imported, pack: "团队",
                          aliases: [("王晓明", false)], now: time(1))
            try g.addTerm(canonical: "Token", kind: .term, aliases: [("taken", true), ("托肯", true)], now: time(2))
            try g.update(canonical: "Token", asrHint: false, now: time(3))
            try g.recordConfirmation(canonical: "王小明", now: time(4))
            try g.recordRejection(alias: "托肯", now: time(5))
        }
        let stored = try lib.glossary()
        var expected = Glossary()
        try expected.addTerm(canonical: "王小明", kind: .person, note: "设计组同事", source: .imported, pack: "团队",
                             aliases: [("王晓明", false)], now: time(1), id: stored.terms[0].id)
        try expected.addTerm(canonical: "Token", kind: .term, aliases: [("taken", true), ("托肯", true)], now: time(2),
                             id: stored.terms[1].id)
        try expected.update(canonical: "Token", asrHint: false, now: time(3))
        try expected.recordConfirmation(canonical: "王小明", now: time(4))
        try expected.recordRejection(alias: "托肯", now: time(5))
        #expect(stored == expected)
    }

    /// The tables hold what the Glossary module keeps, even against a direct write.
    @Test func tablesRejectDuplicatesAndEmptyText() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        try lib.updateGlossary { try $0.addTerm(canonical: "Claude", kind: .term, aliases: [("cloud", true)], now: time(1)) }
        let id = try lib.glossary().terms[0].id
        func insertTerm(_ canonical: String) throws {
            try lib.database.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO glossary_term (id, canonical, kind, source, created_at, updated_at)
                    VALUES (?, ?, 'term', 'manual', '2027-01-01', '2027-01-01')
                    """, arguments: [UUID(), canonical])
            }
        }
        func insertAlias(_ text: String, forced: Bool, position: Int) throws {
            try lib.database.writer.write { db in
                try db.execute(sql: """
                    INSERT INTO glossary_alias (term_id, text, source, force_replace, position, created_at)
                    VALUES (?, ?, 'manual', ?, ?, '2027-01-01')
                    """, arguments: [id, text, forced, position])
            }
        }
        #expect(throws: DatabaseError.self) { try insertTerm("Claude") }
        #expect(throws: DatabaseError.self) { try insertTerm("") }
        #expect(throws: DatabaseError.self) { try insertAlias("cloud", forced: false, position: 5) }
        #expect(throws: DatabaseError.self) { try insertAlias("", forced: false, position: 5) }
        #expect(throws: DatabaseError.self) { try insertAlias("克劳德", forced: true, position: 0) }  // position taken
        try insertAlias("克劳德", forced: false, position: 0)  // not forced: its position does not count
        try insertTerm("claude")  // case differs: another term (the app asks before merging)
    }

    // MARK: learning from a fixed sentence

    private func libraryWithLine(_ text: String) throws -> (RecordingLibrary, URL, UUID) {
        let (lib, root) = try makeLibrary()
        let id = UUID()
        let recording = Recording(id: id, deviceId: nil, source: .import, cardFileName: nil, cardFileSize: nil,
                                  startedAt: time(0), durationMs: 0, audioPath: "", audioSha256: "", title: "t",
                                  createdAt: time(0), updatedAt: time(0))
        try lib.database.writer.write { db in try recording.insert(db) }
        try lib.saveTranscript(Transcript(recordingId: id, engine: "t", language: "zh-CN",
                                          segments: [TranscriptSegment(startMs: 0, text: text)], createdAt: time(0)))
        return (lib, root, id)
    }

    /// ADR-015 item 4: re-learning a mapping that exists keeps the old form's source and switch.
    @Test func relearningAnExistingMappingKeepsALegacyFormForced() throws {
        let (queue, _) = try v18Library([("汇款", "回款", 1)])
        let lib = RecordingLibrary(database: try AppDatabase(queue),
                                   store: try AudioStore(root: FileManager.default.temporaryDirectory
                                       .appendingPathComponent("glossary-\(UUID().uuidString)")))
        let before = try lib.glossary()
        let id = UUID()
        try lib.database.writer.write { db in
            try Recording(id: id, deviceId: nil, source: .import, cardFileName: nil, cardFileSize: nil,
                          startedAt: time(0), durationMs: 0, audioPath: "", audioSha256: "", title: "t",
                          createdAt: time(0), updatedAt: time(0)).insert(db)
        }
        try lib.saveTranscript(Transcript(recordingId: id, engine: "t", language: "zh-CN",
                                          segments: [TranscriptSegment(startMs: 0, text: "汇款率还在排查")],
                                          createdAt: time(0)))
        try lib.editTranscriptLine(recordingId: id, index: 0, to: "回款率还在排查", now: time(9))
        #expect(try lib.glossary() == before)
        let alias = try #require(try lib.glossary().term(canonical: "回款")?.aliases.first)
        #expect(alias.source == .legacy && alias.forceReplace)
    }

    /// prd.md §5.15: a fix that points a form at another term moves it as learned, switch off.
    @Test func learningAFormForAnotherTermMovesItAndTurnsForcingOff() throws {
        let (lib, root, id) = try libraryWithLine("汇款率还在排查")
        defer { try? FileManager.default.removeItem(at: root) }
        try lib.updateGlossary { try $0.addTerm(canonical: "会款", kind: .term, aliases: [("汇款", true)], now: time(1)) }
        try lib.editTranscriptLine(recordingId: id, index: 0, to: "回款率还在排查", now: time(2))
        let glossary = try lib.glossary()
        #expect(glossary.term(canonical: "会款")?.aliases.isEmpty == true)
        let alias = try #require(glossary.owner(ofAlias: "汇款")?.aliases.first)
        #expect(glossary.owner(ofAlias: "汇款")?.canonical == "回款")
        #expect(alias.source == .learned && !alias.forceReplace && alias.createdAt == time(2))
        #expect(glossary.forcedAliases.isEmpty)
    }

    /// Pointing a form at another term in settings keeps its switch.
    @Test func retargetingInSettingsKeepsTheSwitch() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        try lib.updateGlossary { g in
            try g.addTerm(canonical: "会款", kind: .term, aliases: [("汇款", true)], now: time(1))
            try g.addTerm(canonical: "回款", kind: .term, now: time(1))
        }
        try lib.updateGlossary { try $0.retarget(alias: "汇款", to: "回款", now: time(2)) }
        let alias = try #require(try lib.glossary().owner(ofAlias: "汇款")?.aliases.first)
        #expect(try lib.glossary().owner(ofAlias: "汇款")?.canonical == "回款")
        #expect(alias.forceReplace && alias.source == .manual)
    }

    // MARK: all or nothing

    @Test func aChangeThatThrowsHalfWayStoresNothing() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        try lib.updateGlossary { try $0.addTerm(canonical: "Claude", kind: .term, aliases: [("cloud", true)], now: time(1)) }
        let before = try lib.glossary()
        #expect(throws: GlossaryError.duplicateAlias("cloud")) {
            try lib.updateGlossary { g in
                try g.addTerm(canonical: "Token", kind: .term, aliases: [("taken", true)], now: time(2))
                try g.setForceReplace(false, alias: "cloud", now: time(2))
                try g.addAlias("cloud", to: "Token", source: .manual, forceReplace: false, now: time(2))
            }
        }
        #expect(try lib.glossary() == before)
    }

    /// A write that fails in the database half way (here a trigger refuses one alias) rolls the
    /// whole change back, the rows already written included.
    @Test func aWriteThatFailsInTheDatabaseRollsBackEverything() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        try lib.updateGlossary { try $0.addTerm(canonical: "Claude", kind: .term, aliases: [("cloud", true)], now: time(1)) }
        let before = try lib.glossary()
        try lib.database.writer.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER refuse BEFORE INSERT ON glossary_alias WHEN NEW.text = 'boom'
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try lib.updateGlossary { g in
                try g.update(canonical: "Claude", note: "AI 模型", now: time(2))
                try g.addTerm(canonical: "Token", kind: .term, aliases: [("taken", true), ("boom", false)], now: time(2))
            }
        }
        #expect(try lib.glossary() == before)
    }

    /// The transcript fix and what it teaches are one transaction.
    @Test func aFixAndWhatItTeachesCommitTogether() throws {
        let (lib, root, id) = try libraryWithLine("汇款率还在排查")
        defer { try? FileManager.default.removeItem(at: root) }
        try lib.database.writer.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER refuse BEFORE INSERT ON glossary_alias
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try lib.editTranscriptLine(recordingId: id, index: 0, to: "回款率还在排查", now: time(2))
        }
        #expect(try lib.transcript(recordingId: id)?.segments.map(\.text) == ["汇款率还在排查"])
        #expect(try lib.glossary().terms.isEmpty)
    }

    // MARK: hotwords (T-M2-55)

    /// Transcribers read the hotwords from the stored glossary: only terms with the hint on,
    /// people first; none when the glossary is empty, and a learned mapping is a hotword at once.
    @Test func hotwordsComeFromTheStoredGlossary() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(lib.hotwords(.onDevice).isEmpty)
        try lib.updateGlossary { glossary in
            try glossary.addTerm(canonical: "聚合平台", kind: .term, now: time(1))
            try glossary.addTerm(canonical: "林晓", kind: .person, now: time(0))
            try glossary.addTerm(canonical: "回款率", kind: .term, now: time(2))
            try glossary.update(canonical: "回款率", asrHint: false, now: time(2))
        }
        #expect(lib.hotwords(.onDevice) == ["林晓", "聚合平台"])
        try lib.updateGlossary { try $0.learn(wrong: "克劳德", right: "Claude", now: time(3)) }
        #expect(lib.hotwords(.onDevice) == ["林晓", "Claude", "聚合平台"])
    }
}

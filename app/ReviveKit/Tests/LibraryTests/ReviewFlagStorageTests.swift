import Foundation
import Glossary
import GRDB
import Testing
@testable import Library

/// 待核对的项 in the library database (prd.md §5.16, migration v20): versions of the transcript
/// and summary, items made against them, and 核对 that changes one place in one transaction
/// (test-spec.md T-M2-57, T-M2-58).
struct ReviewFlagStorageTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeLibrary() throws -> (RecordingLibrary, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("review-\(UUID().uuidString)")
        return (RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root)), root)
    }

    private func addRecording(_ lib: RecordingLibrary) throws -> UUID {
        let id = UUID()
        let path = try lib.store.storeAudio(Data("OggS".utf8), id: id)
        let r = Recording(id: id, deviceId: nil, source: .phone, cardFileName: nil, cardFileSize: nil, startedAt: now, durationMs: 60_000, audioPath: path,
                          audioSha256: "x", title: "t", createdAt: now, updatedAt: now)
        try lib.database.writer.write { db in try r.insert(db) }
        return id
    }

    private func transcript(_ id: UUID, _ lines: [String]) -> Transcript {
        Transcript(recordingId: id, engine: "t", language: "zh-CN",
                   segments: lines.enumerated().map { TranscriptSegment(startMs: $0.offset * 1_000, text: $0.element) },
                   createdAt: now)
    }

    private func summary(_ id: UUID, people: [String], items: [String] = ["李斌负责测试"]) -> Summary {
        Summary(recordingId: id, scene: "meeting", title: "周会", summary: "和李斌对排期",
                sections: [SummarySection(heading: "结论", items: items)], todos: [SummaryTodo(text: "李斌周二前测完")],
                tags: ["排期"], people: people, model: "m", createdAt: now)
    }

    /// Stores the AI adjudication's suggestions (offsets in the stored lines) as open items.
    private func suggest(_ lib: RecordingLibrary, _ id: UUID, _ changes: [ReviewChange]) throws -> [ReviewFlag] {
        let stored = try #require(try lib.transcript(recordingId: id))
        try #require(try lib.saveTermCheck(recordingId: id, ifStill: stored, applied: [], suggestions: changes,
                                           now: now) != nil)
        return try lib.openReviewFlags(recordingId: id)
    }

    // MARK: migration v20

    /// A v19 library gains `transcript.generation` (1), a distinct `summary.id` for every summary
    /// and the `review_flag` table, which goes with its recording.
    @Test func v20AddsVersionsAndTheTable() throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v19")
        let ids = [UUID(), UUID()]
        try queue.write { db in
            for id in ids {
                try db.execute(sql: """
                    INSERT INTO recording (id, source, started_at, duration_ms, audio_path, audio_sha256, title,
                                           created_at, updated_at)
                    VALUES (?, 'import', ?, 1000, 'audio/x.ogg', 'x', 't', ?, ?)
                    """, arguments: [id, now, now, now])
                try db.execute(sql: """
                    INSERT INTO summary (recording_id, scene, title, summary, sections, todos, tags, people, model,
                                         created_at)
                    VALUES (?, 'meeting', 'T', 'S', '[]', '[]', '[]', '["李斌"]', 'm', ?)
                    """, arguments: [id, now])
                try db.execute(sql: """
                    INSERT INTO transcript (recording_id, engine, language, segments, created_at)
                    VALUES (?, 't', 'zh-CN', '[{"startMs":0,"text":"李斌"}]', ?)
                    """, arguments: [id, now])
            }
        }
        let db = try AppDatabase(queue)
        let lib = RecordingLibrary(database: db, store: try AudioStore(
            root: FileManager.default.temporaryDirectory.appendingPathComponent("review-\(UUID().uuidString)")))
        let summaries = try ids.map { try #require(try lib.summary(recordingId: $0)) }
        #expect(Set(summaries.map(\.id)).count == 2)
        #expect(try ids.map { try lib.transcript(recordingId: $0)?.generation } == [1, 1])
        #expect(try queue.read { try $0.tableExists("review_flag") })

        let flags = try lib.flagUnverifiedNames(recordingId: ids[0], now: now)
        #expect(flags.count == 1 && flags[0].audioMs == 0)
        try lib.deleteRecording(id: ids[0])
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM review_flag") } == 0)
    }

    // MARK: versions

    /// prd.md §5.16: the generation goes up when transcribed again, polished or restored; a line
    /// fixed by hand keeps it (its hash changes instead). A summary made again gets a new id.
    @Test func generationAndSummaryIdFollowTheContent() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        #expect(try lib.saveTranscript(transcript(id, ["一", "二"])).generation == 1)
        let first = try #require(try lib.transcript(recordingId: id))
        #expect(first.generation == 1)
        #expect(try lib.saveTranscript(transcript(id, ["一", "二"]), ifStill: first))
        #expect(try lib.transcript(recordingId: id)?.generation == 2)
        #expect(try lib.saveTranscript(transcript(id, ["三"]), ifStill: first) == false)
        #expect(try lib.savePolishedTranscript(recordingId: id, texts: ["一。", "二。"])?.generation == 3)
        #expect(try lib.editTranscriptLine(recordingId: id, index: 0, to: "一！", now: now)?.generation == 3)
        #expect(try lib.restoreOriginalTranscript(recordingId: id)?.generation == 4)
        // Not polished: nothing to restore, nothing changes.
        #expect(try lib.restoreOriginalTranscript(recordingId: id)?.generation == 4)

        let made = try lib.saveSummary(summary(id, people: []))
        #expect(try lib.setTodoDone(recordingId: id, index: 0, text: "李斌周二前测完", done: true)?.id == made.id)
        let again = try lib.saveSummary(made)
        #expect(again.id != made.id)
        let asked = try lib.summary(recordingId: id)
        let third = try #require(try lib.saveSummary(summary(id, people: []), ifStill: asked))
        #expect(third.id != again.id)
    }

    // MARK: 核对 (T-M2-58)

    /// Line 3's 李斌 was misheard, line 9's is the real name: accepting the item changes line 3
    /// only. The summary is not made again, and the spelling goes into the glossary.
    @Test func acceptingChangesOnlyThatPlaceAndWritesBack() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        var lines = (0..<10).map { "第\($0)句" }
        lines[3] = "我问了李斌"
        lines[9] = "李斌本人也同意"
        try lib.saveTranscript(transcript(id, lines))
        let made = try lib.saveSummary(summary(id, people: ["李斌"]))
        let flags = try suggest(lib, id, [ReviewChange(line: 3, start: 3, original: "李斌", suggested: "李彬")])
        let item = try #require(flags.first)
        #expect(item.candidates == ["李彬"] && item.audioMs == 3_000)
        #expect(try lib.hasOpenReviewFlags(recordingId: id))

        // Other places: line 9 and the summary, none an open item, so none ticked by default.
        let places = try lib.reviewPlaces(flagId: item.id)
        #expect(places.map(\.pointer.location.unit) == [.line(9), .field("summary"), .field("sections[0].items[0]"),
                                                        .field("todos[0]"), .field("people[0]")])
        #expect(places.allSatisfy { !$0.isSelectedByDefault })

        let outcome = try lib.acceptReview(flagId: item.id, spelling: "李彬", now: now)
        #expect(outcome == ReviewOutcome(.done, changedPlaces: 1, glossaryChanged: true))
        let stored = try #require(try lib.transcript(recordingId: id))
        #expect(stored.segments[3].text == "我问了李彬")
        #expect(stored.segments[9].text == "李斌本人也同意")
        #expect(stored.generation == 1 && stored.editedAt == now)
        #expect(try lib.summary(recordingId: id) == made)
        #expect(try lib.hasOpenReviewFlags(recordingId: id) == false)
        #expect(try lib.reviewFlags(recordingId: id).map(\.status) == [.accepted])

        let glossary = try lib.glossary()
        let term = try #require(glossary.term(canonical: "李彬"))
        #expect(term.confirmedCount == 1 && term.source == .learned)
        #expect(term.aliases.map(\.text) == ["李斌"] && term.aliases.allSatisfy { !$0.forceReplace })
        // Done once: the item is no longer open.
        #expect(try lib.acceptReview(flagId: item.id, spelling: "李彬", now: now) == ReviewOutcome(.unavailable))
    }

    /// Ticked places are written too, in the transcript and the summary; open items there are
    /// accepted with it. Without write-back the glossary stays as it was.
    @Test func tickedPlacesAreWrittenWithTheItem() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveTranscript(transcript(id, ["李斌说要找李斌对一下", "然后李斌走了"]))
        let made = try lib.saveSummary(summary(id, people: ["王芳"]))
        let flags = try suggest(lib, id, [ReviewChange(line: 0, start: 0, original: "李斌", suggested: "李彬"),
                                          ReviewChange(line: 1, start: 2, original: "李斌", suggested: "李彬")])
        #expect(flags.count == 2)
        let places = try lib.reviewPlaces(flagId: flags[0].id)
        #expect(places.map(\.isSelectedByDefault) == [false, true, false, false, false])
        let chosen = places.filter(\.isSelectedByDefault).map(\.pointer)
            + places.filter { $0.pointer.location.field == "summary" }.map(\.pointer)
        let outcome = try lib.acceptReview(flagId: flags[0].id, spelling: "李彬", alsoAt: chosen, writeBack: false,
                                           now: now)
        #expect(outcome == ReviewOutcome(.done, changedPlaces: 3))
        #expect(try lib.transcript(recordingId: id)?.segments.map(\.text) == ["李彬说要找李斌对一下", "然后李彬走了"])
        let stored = try #require(try lib.summary(recordingId: id))
        #expect(stored.summary == "和李彬对排期" && stored.todos[0].text == "李斌周二前测完" && stored.id == made.id)
        #expect(try lib.reviewFlags(recordingId: id).map(\.status) == [.accepted, .accepted])
        #expect(try lib.glossary().terms.isEmpty)
    }

    /// T-M2-58: the text at the place changed, or the transcript was made again with the same
    /// characters at the same place: the item is void and not a character changes.
    @Test func staleItemsChangeNothing() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveTranscript(transcript(id, ["我问了李斌", "李斌说好"]))
        let flags = try suggest(lib, id, [ReviewChange(line: 0, start: 3, original: "李斌", suggested: "李彬"),
                                          ReviewChange(line: 1, start: 0, original: "李斌", suggested: "李彬")])

        // Line 0 fixed by hand: its item is void.
        try lib.editTranscriptLine(recordingId: id, index: 0, to: "我又问了李斌", now: now)
        #expect(try lib.acceptReview(flagId: flags[0].id, spelling: "李彬", now: now) == ReviewOutcome(.stale))
        #expect(try lib.transcript(recordingId: id)?.segments[0].text == "我又问了李斌")

        // Transcribed again to the very same text: generation 2, line 1's item is void too.
        try lib.saveTranscript(transcript(id, ["我又问了李斌", "李斌说好"]))
        #expect(try lib.hasOpenReviewFlags(recordingId: id) == false)
        #expect(try lib.reviewFlags(recordingId: id).map(\.status) == [.stale, .stale])
        #expect(try lib.acceptReview(flagId: flags[1].id, spelling: "李彬", now: now) == ReviewOutcome(.unavailable))
        #expect(try lib.keepReview(flagId: flags[1].id, now: now) == ReviewOutcome(.unavailable))
        #expect(try lib.transcript(recordingId: id)?.segments[1].text == "李斌说好")
        #expect(try lib.glossary().terms.isEmpty)

        // A summary made again voids its items the same way.
        try lib.saveSummary(summary(id, people: ["赵六"]))
        let name = try #require(try lib.flagUnverifiedNames(recordingId: id, now: now).first)
        try lib.saveSummary(summary(id, people: ["赵六"]))
        #expect(try lib.acceptReview(flagId: name.id, spelling: "赵柳", now: now) == ReviewOutcome(.stale))
        #expect(try lib.summary(recordingId: id)?.people == ["赵六"])
    }

    /// 「原词无误」 keeps the item and the same place is not flagged again; 「这次不管」 only closes it.
    @Test func keptPlacesAreNotFlaggedAgain() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveTranscript(transcript(id, ["我问了李斌", "李斌说好"]))
        let changes = [ReviewChange(line: 0, start: 3, original: "李斌", suggested: "李彬"),
                       ReviewChange(line: 1, start: 0, original: "李斌", suggested: "李彬")]
        let flags = try suggest(lib, id, changes)
        #expect(try lib.keepReview(flagId: flags[0].id, now: now) == ReviewOutcome(.done))
        #expect(try lib.dismissReview(flagId: flags[1].id) == ReviewOutcome(.done))
        #expect(try lib.hasOpenReviewFlags(recordingId: id) == false)

        // Checked again: the kept place is left alone, the dismissed one is asked again.
        let again = try suggest(lib, id, changes)
        #expect(again.map(\.location) == [.line(1, start: 0, length: 2)])
        // Nor does the AI change a kept place on its own.
        let stored = try #require(try lib.transcript(recordingId: id))
        try lib.saveTermCheck(recordingId: id, ifStill: stored, applied: [changes[0]], suggestions: [], now: now)
        #expect(try lib.transcript(recordingId: id)?.segments[0].text == "我问了李斌")
        // A term with exactly that text counts the confirmation (none here: not written back).
        #expect(try lib.glossary().terms.isEmpty)
    }

    /// T-M2-57: names in the summary's people that are not in the glossary become items with the
    /// time of the first line that says them, nil when none does; 「原词无误」 adds them as persons.
    @Test func unverifiedNamesAreFlaggedAndKeptAsPersons() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.updateGlossary { try $0.addTerm(canonical: "王芳", kind: .person, now: now) }
        try lib.saveTranscript(transcript(id, ["开场", "李斌提出"]))
        try lib.saveSummary(summary(id, people: ["王芳", "李斌", "赵六"]))
        let flags = try lib.flagUnverifiedNames(recordingId: id, now: now)
        #expect(flags.map(\.text) == ["李斌", "赵六"])
        #expect(flags.map(\.audioMs) == [1_000, nil])
        #expect(try lib.flagUnverifiedNames(recordingId: id, now: now).isEmpty)  // not twice

        #expect(try lib.keepReview(flagId: flags[0].id, now: now) == ReviewOutcome(.done, glossaryChanged: true))
        let term = try #require(try lib.glossary().term(canonical: "李斌"))
        #expect(term.kind == .person && term.confirmedCount == 1 && term.isConfirmed)

        // Choosing another spelling for a name writes it in as a person.
        let outcome = try lib.acceptReview(flagId: flags[1].id, spelling: "赵柳", now: now)
        #expect(outcome == ReviewOutcome(.done, changedPlaces: 1, glossaryChanged: true))
        #expect(try lib.summary(recordingId: id)?.people == ["王芳", "李斌", "赵柳"])
        let named = try #require(try lib.glossary().term(canonical: "赵柳"))
        #expect(named.kind == .person && named.aliases.map(\.text) == ["赵六"])
        // A summary made again with known names flags nothing.
        try lib.saveSummary(summary(id, people: ["李斌", "赵柳"]))
        #expect(try lib.flagUnverifiedNames(recordingId: id, now: now).isEmpty)
    }

    // MARK: automatic changes

    /// prd.md §5.16: automatic changes are recorded as accepted items with the original kept.
    /// Undoing one puts the original back at that place only and counts a rejection of the
    /// misheard form; the second time it is no longer force-replaced (§5.15).
    @Test func undoingAnAutomaticChangeCountsARejection() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.updateGlossary {
            try $0.addTerm(canonical: "回款", kind: .term, aliases: [("汇款", true)], now: now)
        }
        for round in 1...2 {
            let raw = [TranscriptSegment(startMs: 0, text: "汇款到了吗"), TranscriptSegment(startMs: 2_000, text: "汇款汇款")]
            let corrected = lib.correctedTracked(raw)
            #expect(corrected.segments.map(\.text) == ["回款到了吗", "回款回款"])
            #expect(corrected.segments == lib.corrected(raw))
            try lib.saveTranscript(Transcript(recordingId: id, engine: "t", language: "zh-CN",
                                              segments: corrected.segments, createdAt: now),
                                   automatic: corrected.automatic, now: now)
            let accepted = try lib.reviewFlags(recordingId: id).filter(\.isUndoable)
            #expect(accepted.count == 3)
            #expect(accepted.map(\.location) == [.line(0, start: 0, length: 2), .line(1, start: 0, length: 2),
                                                 .line(1, start: 2, length: 2)])
            #expect(accepted.allSatisfy { $0.original == "汇款" && $0.text == "回款" })
            #expect(try lib.hasOpenReviewFlags(recordingId: id) == false)  // automatic changes do not block sharing

            let undone = try lib.undoAutomaticChange(flagId: accepted[2].id, now: now)
            #expect(undone == ReviewOutcome(.done, changedPlaces: 1, glossaryChanged: true))
            #expect(try lib.transcript(recordingId: id)?.segments.map(\.text) == ["回款到了吗", "回款汇款"])
            // The other change in that line still points at its text and can be undone.
            let stillThere = try #require(try lib.reviewFlags(recordingId: id).first { $0.id == accepted[1].id })
            #expect(ReviewEngine.isValid(stillThere.pointer, in: try lib.reviewDocument(recordingId: id)))
            let alias = try #require(try lib.glossary().owner(ofAlias: "汇款")?.aliases.first)
            #expect(alias.rejectedCount == round)
            #expect(alias.forceReplace == (round < 2))
            #expect(try lib.undoAutomaticChange(flagId: accepted[2].id, now: now) == ReviewOutcome(.unavailable))
        }
        // Forcing is off now: a new transcript keeps the form and records nothing.
        #expect(lib.correctedTracked([TranscriptSegment(startMs: 0, text: "汇款")]).automatic.isEmpty)
    }

    /// The AI adjudication: high-confidence changes are written and undoable, the rest are open;
    /// nothing is stored when the transcript changed meanwhile.
    @Test func termCheckIsStoredOnlyOverTheTranscriptItRan() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveTranscript(transcript(id, ["阿里斌和Kilo和里斌"]))
        let asked = try #require(try lib.transcript(recordingId: id))
        try lib.editTranscriptLine(recordingId: id, index: 0, to: "阿里斌和Kilo", now: now)
        let applied = [ReviewChange(line: 0, start: 0, original: "阿里斌", suggested: "阿李彬")]
        let suggestions = [ReviewChange(line: 0, start: 9, original: "里斌", suggested: "李彬")]
        #expect(try lib.saveTermCheck(recordingId: id, ifStill: asked, applied: applied, suggestions: suggestions,
                                      now: now) == nil)
        #expect(try lib.reviewFlags(recordingId: id).isEmpty)

        try lib.saveTranscript(transcript(id, ["阿里斌和Kilo和里斌"]))
        let current = try #require(try lib.transcript(recordingId: id))
        let applied2 = [ReviewChange(line: 0, start: 0, original: "阿里斌", suggested: "阿李彬同学")]
        let stored = try #require(try lib.saveTermCheck(recordingId: id, ifStill: current, applied: applied2,
                                                        suggestions: suggestions, now: now))
        #expect(stored.segments[0].text == "阿李彬同学和Kilo和里斌" && stored.generation == current.generation)
        #expect(stored.editedAt == nil)
        let flags = try lib.reviewFlags(recordingId: id)
        #expect(flags.map(\.status) == [.accepted, .open])
        #expect(flags.map(\.location) == [.line(0, start: 0, length: 5), .line(0, start: 11, length: 2)])
        #expect(flags[0].original == "阿里斌" && flags[1].candidates == ["李彬"])

        // Undoing the first moves the open item back with the text.
        #expect(try lib.undoAutomaticChange(flagId: flags[0].id, now: now).result == .done)
        let open = try lib.openReviewFlags(recordingId: id)
        #expect(open.map(\.location) == [.line(0, start: 9, length: 2)])
        #expect(try lib.acceptReview(flagId: open[0].id, spelling: "李彬", writeBack: false, now: now).result == .done)
        #expect(try lib.transcript(recordingId: id)?.segments[0].text == "阿里斌和Kilo和李彬")
    }

    // MARK: review round 1 regressions

    /// The transcript `saveTranscript` returns is what is stored (dates to the millisecond), so a
    /// term check started on it is stored, not refused as changed meanwhile.
    @Test func storedTranscriptIsUsableAsTheCheckBasis() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        var fresh = transcript(id, ["我问了李斌"])
        fresh.createdAt = Date(timeIntervalSince1970: 1_800_000_000.123456)
        let stored = try lib.saveTranscript(fresh)
        #expect(stored == (try lib.transcript(recordingId: id)))
        let viaIfStill = try #require(try lib.storeTranscript(fresh, ifStill: stored))
        #expect(viaIfStill == (try lib.transcript(recordingId: id)))
        #expect(try lib.saveTermCheck(recordingId: id, ifStill: viaIfStill, applied: [],
                                      suggestions: [ReviewChange(line: 0, start: 3, original: "李斌", suggested: "李彬")],
                                      now: now) != nil)
        #expect(try lib.openReviewFlags(recordingId: id).count == 1)
    }

    /// An item already out of date is not moved onto the new version when another item in the
    /// same line is accepted: it stays void.
    @Test func outOfDateItemsAreNotRevivedByAnEditInTheirLine() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveTranscript(transcript(id, ["李斌和李斌"]))
        let old = try #require(try suggest(lib, id, [ReviewChange(line: 0, start: 3, original: "李斌",
                                                                  suggested: "李彬")]).first)
        // Transcribed again to the same text (generation 2); the old item is not refreshed yet.
        try lib.saveTranscript(transcript(id, ["李斌和李斌"]))
        let current = try #require(try lib.transcript(recordingId: id))
        try lib.saveTermCheck(recordingId: id, ifStill: current, applied: [],
                              suggestions: [ReviewChange(line: 0, start: 0, original: "李斌", suggested: "李彬")],
                              now: now)
        let new = try #require(try lib.openReviewFlags(recordingId: id).first)
        #expect(try lib.acceptReview(flagId: new.id, spelling: "李彬", writeBack: false, now: now).result == .done)
        let all = try lib.reviewFlags(recordingId: id)
        #expect(all.first { $0.id == old.id }?.status == .stale)
        #expect(try lib.transcript(recordingId: id)?.segments[0].text == "李彬和李斌")
    }

    /// A summary made again with the same name flags it again, though an item of the summary
    /// before (not yet marked stale) points at the same field with the same text.
    @Test func aNewSummaryFlagsItsNamesAgain() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveSummary(summary(id, people: ["赵六"]))
        let first = try lib.flagUnverifiedNames(recordingId: id, now: now)
        try lib.saveSummary(summary(id, people: ["赵六"]))
        let second = try lib.flagUnverifiedNames(recordingId: id, now: now)
        #expect(first.count == 1 && second.count == 1 && first[0].id != second[0].id)
        #expect(try lib.openReviewFlags(recordingId: id).map(\.id) == [second[0].id])
        // A kept name stays kept across summaries.
        #expect(try lib.keepReview(flagId: second[0].id, writeBack: false, now: now).result == .done)
        try lib.saveSummary(summary(id, people: ["赵六"]))
        #expect(try lib.flagUnverifiedNames(recordingId: id, now: now).isEmpty)
    }

    /// A ticked place with other text is not one of the item's places and is left alone.
    @Test func placesWithOtherTextAreNotWritten() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveTranscript(transcript(id, ["我问了李斌", "王芳说好"]))
        let flag = try #require(try suggest(lib, id, [ReviewChange(line: 0, start: 3, original: "李斌",
                                                                   suggested: "李彬")]).first)
        let document = try lib.reviewDocument(recordingId: id)
        let other = try #require(ReviewEngine.pointer(at: .line(1, start: 0, length: 2), text: "王芳", in: document))
        let outcome = try lib.acceptReview(flagId: flag.id, spelling: "李彬", alsoAt: [other], writeBack: false,
                                           now: now)
        #expect(outcome == ReviewOutcome(.done, changedPlaces: 1, skippedPlaces: 1))
        #expect(try lib.transcript(recordingId: id)?.segments.map(\.text) == ["我问了李彬", "王芳说好"])
    }

    /// Every save gets a new summary id, even for a draft carrying an earlier one; the column
    /// never holds NULL.
    @Test func summaryIdsAreNeverReusedNorNull() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        let a = try lib.saveSummary(summary(id, people: []))
        let b = try lib.saveSummary(summary(id, people: []))
        var draft = summary(id, people: [])
        draft.id = a.id
        let c = try lib.saveSummary(draft)
        #expect(Set([a.id, b.id, c.id]).count == 3)
        #expect(throws: (any Error).self) {
            try lib.database.writer.write { try $0.execute(sql: "UPDATE summary SET id = NULL") }
        }
        #expect(try lib.summary(recordingId: id)?.id == c.id)
    }

    // MARK: review round 2 regressions

    /// Two force-replacements that ran into each other are one automatic change; undoing it
    /// restores the text and counts a rejection of each misheard form.
    @Test func undoingAChainedChangeCountsEachForm() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        // Longer forms are replaced first: 「甲乙丙」→「丁」, then 「丁戊」 matches across it.
        try lib.updateGlossary {
            try $0.addTerm(canonical: "丁", kind: .term, aliases: [("甲乙丙", true)], now: now)
            try $0.addTerm(canonical: "己", kind: .term, aliases: [("丁戊", true)], now: now)
        }
        let corrected = lib.correctedTracked([TranscriptSegment(startMs: 0, text: "甲乙丙戊说")])
        #expect(corrected.segments.map(\.text) == ["己说"])
        try lib.saveTranscript(Transcript(recordingId: id, engine: "t", language: "zh-CN",
                                          segments: corrected.segments, createdAt: now),
                               automatic: corrected.automatic, now: now)
        let change = try #require(try lib.reviewFlags(recordingId: id).first(where: \.isUndoable))
        #expect(change.original == "甲乙丙戊" && change.sources == ["甲乙丙", "丁戊"])
        #expect(try lib.undoAutomaticChange(flagId: change.id, now: now).glossaryChanged)
        #expect(try lib.transcript(recordingId: id)?.segments.map(\.text) == ["甲乙丙戊说"])
        let glossary = try lib.glossary()
        #expect(glossary.owner(ofAlias: "甲乙丙")?.aliases.first?.rejectedCount == 1)
        #expect(glossary.owner(ofAlias: "丁戊")?.aliases.first?.rejectedCount == 1)
    }

    /// The summary and its unverified names are stored in one transaction.
    @Test func summaryAndItsNamesAreStoredTogether() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveTranscript(transcript(id, ["赵六说"]))
        let stored = try lib.saveSummary(summary(id, people: ["赵六"]), flaggingNames: true, now: now)
        let flags = try lib.openReviewFlags(recordingId: id)
        #expect(flags.map(\.text) == ["赵六"] && flags[0].basis.summaryId == stored.id && flags[0].audioMs == 0)
        let again = try #require(try lib.saveSummary(summary(id, people: ["钱七"]), ifStill: stored,
                                                     flaggingNames: true, now: now))
        #expect(try lib.openReviewFlags(recordingId: id).map(\.text) == ["钱七"])
        #expect(try lib.openReviewFlags(recordingId: id).first?.basis.summaryId == again.id)
        // Without it, as for other callers, nothing is flagged.
        try lib.saveSummary(summary(id, people: ["孙八"]))
        #expect(try lib.openReviewFlags(recordingId: id).isEmpty)
    }

    // MARK: storage

    @Test func itemsAreStoredAsInTheSpec() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try addRecording(lib)
        try lib.saveTranscript(transcript(id, ["我问了李斌"]))
        let flag = try #require(try suggest(lib, id, [ReviewChange(line: 0, start: 3, original: "李斌",
                                                                   suggested: "李彬")]).first)
        let row = try #require(try lib.database.writer.read {
            try Row.fetchOne($0, sql: "SELECT * FROM review_flag WHERE id = ?", arguments: [flag.id])
        })
        #expect(row["target"] as String == "transcript")
        #expect(row["location"] as String == #"{"length":2,"line":0,"start":3}"#)
        #expect(row["basis"] as String == #"{"generation":1,"lineHash":"\#(ReviewEngine.hash("我问了李斌"))"}"#)
        #expect(row["candidates"] as String == #"["李彬"]"#)
        #expect(row["kind"] as String == "suggestion" && row["status"] as String == "open")
        #expect(row["audio_ms"] as Int? == 0 && row["original"] as String? == nil)
    }

    /// Every summary field a review item can point at can be written back by its path.
    @Test func summaryFieldsRoundTripByPath() throws {
        let s = Summary(recordingId: UUID(), scene: "meeting", title: "T", summary: "S",
                        sections: [SummarySection(heading: "H", items: ["a", "b"],
                                                  subsections: [SummarySection(heading: "SH", items: ["c"])])],
                        todos: [SummaryTodo(text: "t", done: true)], tags: ["tag"], people: ["p"],
                        outline: [OutlineItem(title: "O", points: ["op"])], quotes: ["q"], model: "m", createdAt: now)
        let fields = s.reviewFields
        #expect(fields.map(\.path) == ["title", "summary", "sections[0].heading", "sections[0].items[0]",
                                       "sections[0].items[1]", "sections[0].subsections[0].heading",
                                       "sections[0].subsections[0].items[0]", "todos[0]", "people[0]",
                                       "outline[0].title", "outline[0].points[0]", "quotes[0]"])
        for field in fields {
            let changed = try #require(s.settingField(field.path, to: field.text + "!"))
            #expect(changed.reviewFields.map(\.text) == fields.map { $0.path == field.path ? $0.text + "!" : $0.text })
            #expect(changed.id == s.id && changed.tags == s.tags && changed.todos[0].done)
        }
        for bad in ["tags[0]", "sections[1].heading", "sections[0]", "people", "outline[0].points", "x", ""] {
            #expect(s.settingField(bad, to: "x") == nil)
        }
    }
}

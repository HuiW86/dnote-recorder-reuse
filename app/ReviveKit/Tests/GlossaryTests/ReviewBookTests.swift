import Foundation
@testable import Glossary
import Testing

/// 待核对的项 kept in memory (`ReviewBook`, X23 PR E3): the same decisions as `Library`'s
/// review_flag storage (ReviewFlagStorageTests), for mac-beanpod's library.json. test-spec.md
/// T-M2-57 (unverified names, automatic changes undone) and T-M2-58 (one place only, stale on
/// any mismatch, other places ticked only where they are open too).
struct ReviewBookTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let recordingId = UUID()
    private let summaryId = UUID()

    private func document(_ lines: [String], generation: Int = 1, people: [String] = [], summary: String? = nil)
        -> ReviewDocument {
        var fields: [ReviewField] = []
        if let summary { fields.append(ReviewField(path: "summary", text: summary)) }
        fields += people.enumerated().map { ReviewField(path: "people[\($0)]", text: $1) }
        return ReviewDocument(generation: generation, lines: lines, lineStartsMs: lines.indices.map { $0 * 1_000 },
                              summaryId: fields.isEmpty ? nil : summaryId, fields: fields)
    }

    private func suggest(_ book: inout ReviewBook, _ changes: [ReviewChange], in doc: ReviewDocument) -> [ReviewFlag] {
        book.record(applied: [], suggestions: changes, recordingId: recordingId, in: doc, now: now)
    }

    // MARK: deciding

    /// One place only, then written back as a learned misheard form with a confirmation; the
    /// summary is left as it was.
    @Test func acceptingChangesOnlyThatPlace() throws {
        let doc = document(["我问了李斌", "李斌本人也同意"], summary: "和李斌对排期")
        var book = ReviewBook()
        let item = try #require(suggest(&book, [ReviewChange(line: 0, start: 3, original: "李斌", suggested: "李彬")],
                                        in: doc).first)
        #expect(item.audioMs == 0 && item.candidates == ["李彬"])
        #expect(book.open(in: doc).map(\.id) == [item.id])

        // Other places: line 1 and the summary, neither an open item, so neither ticked.
        let places = book.places(for: item.id, in: doc)
        #expect(places.map(\.pointer.location.unit) == [.line(1), .field("summary")])
        #expect(places.allSatisfy { !$0.isSelectedByDefault })

        let outcome = book.accept(item.id, spelling: "李彬", in: doc)
        #expect(outcome.status == .done && outcome.changedPlaces == 1)
        let after = try #require(outcome.document)
        #expect(after.lines == ["我问了李彬", "李斌本人也同意"])
        #expect(after.fields == doc.fields)
        #expect(book.open(in: after).isEmpty)
        #expect(book.flags.map(\.status) == [.accepted])
        let again = book.accept(item.id, spelling: "李彬", in: after)
        #expect(again.status == .unavailable)

        var glossary = Glossary()
        try ReviewBook.writeBack(accepting: item, spelling: "李彬", into: &glossary, now: now)
        let term = try #require(glossary.term(canonical: "李彬"))
        #expect(term.confirmedCount == 1 && term.source == .learned && term.kind == .term)
        #expect(term.aliases.map(\.text) == ["李斌"] && term.aliases.allSatisfy { !$0.forceReplace })
    }

    /// Ticked places are written too; open items there are accepted with it, and an item in the
    /// same line after the edit moves past it.
    @Test func tickedPlacesAreWrittenWithTheItem() throws {
        let doc = document(["李斌说要找李斌对一下", "然后李斌走了"], summary: "和李斌对排期")
        var book = ReviewBook()
        let flags = suggest(&book, [ReviewChange(line: 0, start: 0, original: "李斌", suggested: "李彬"),
                                    ReviewChange(line: 1, start: 2, original: "李斌", suggested: "李彬"),
                                    ReviewChange(line: 0, start: 7, original: "对一下", suggested: "对齐")], in: doc)
        #expect(flags.count == 3)
        let places = book.places(for: flags[0].id, in: doc)
        #expect(places.map(\.isSelectedByDefault) == [false, true, false])
        let chosen = places.filter(\.isSelectedByDefault).map(\.pointer)
            + places.filter { $0.pointer.location.field == "summary" }.map(\.pointer)
        let outcome = book.accept(flags[0].id, spelling: "李彬王", alsoAt: chosen, in: doc)
        #expect(outcome.status == .done && outcome.changedPlaces == 3)
        let after = try #require(outcome.document)
        #expect(after.lines == ["李彬王说要找李斌对一下", "然后李彬王走了"])
        #expect(after.fields.first?.text == "和李彬王对排期")
        #expect(book.flags.map(\.status) == [.accepted, .accepted, .open])
        // 「对一下」 moved one scalar right and still points at its text.
        let moved = try #require(book.flag(id: flags[2].id))
        #expect(moved.location.start == 8 && ReviewEngine.isValid(moved.pointer, in: after))
    }

    /// T-M2-58: the line changed, or the transcript was made again with the same characters at
    /// the same place: the item is void and not a character changes.
    @Test func staleItemsChangeNothing() throws {
        let doc = document(["我问了李斌", "李斌说好"])
        var book = ReviewBook()
        let flags = suggest(&book, [ReviewChange(line: 0, start: 3, original: "李斌", suggested: "李彬"),
                                    ReviewChange(line: 1, start: 0, original: "李斌", suggested: "李彬")], in: doc)
        var edited = doc
        edited.lines[0] = "我又问了李斌"
        #expect(book.open(in: edited).map(\.id) == [flags[1].id])
        let stale = book.accept(flags[0].id, spelling: "李彬", in: edited)
        #expect(stale == ReviewBook.Outcome(.stale))
        #expect(book.flag(id: flags[0].id)?.status == .stale)

        // Transcribed again to the very same text: generation 2 voids line 1's item too.
        var again = edited
        again.generation = 2
        #expect(book.open(in: again).isEmpty)
        let keep = book.keep(flags[1].id, in: again), dismiss = book.dismiss(flags[1].id)
        #expect(keep == ReviewBook.Outcome(.stale) && dismiss == ReviewBook.Outcome(.unavailable))
        // Pruned once the new generation is stored: nothing of the old version is kept.
        book.prune(generation: 2, summaryId: nil)
        #expect(book.flags.isEmpty)
    }

    /// 「原词无误」 keeps the item and the same place is not flagged again, nor changed by the AI;
    /// 「这次不管」 only closes it. Kept items survive pruning.
    @Test func keptPlacesAreNotFlaggedAgain() throws {
        let doc = document(["我问了李斌", "李斌说好"])
        let changes = [ReviewChange(line: 0, start: 3, original: "李斌", suggested: "李彬"),
                       ReviewChange(line: 1, start: 0, original: "李斌", suggested: "李彬")]
        var book = ReviewBook()
        let flags = suggest(&book, changes, in: doc)
        let keep = book.keep(flags[0].id, in: doc), dismiss = book.dismiss(flags[1].id)
        #expect(keep == ReviewBook.Outcome(.done) && dismiss == ReviewBook.Outcome(.done))
        #expect(book.open(in: doc).isEmpty)

        let again = suggest(&book, changes, in: doc)
        #expect(again.map(\.location) == [.line(1, start: 0, length: 2)])
        let after = book.saveTermCheck(applied: [changes[0]], suggestions: [], recordingId: recordingId, in: doc, now: now)
        #expect(after.lines == doc.lines)

        var regenerated = doc
        regenerated.generation = 2
        book.prune(generation: 2, summaryId: nil)
        #expect(book.flags.map(\.status) == [.kept])
        // Same line text in the new generation: still not asked again.
        #expect(suggest(&book, [changes[0]], in: regenerated).isEmpty)
    }

    /// T-M2-57: names in the summary's people that are not in the glossary become items with the
    /// time of the first line that says them; keeping one adds it as a confirmed person, another
    /// spelling is written as a person with the heard name as its misheard form.
    @Test func unverifiedNamesAreFlaggedAndKeptAsPersons() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "王芳", kind: .person, now: now)
        let doc = document(["开场", "李斌提出"], people: ["王芳", "李斌", "赵六"])
        var book = ReviewBook()
        let flags = book.flagUnverifiedNames(in: doc, glossary: glossary, recordingId: recordingId, now: now)
        #expect(flags.map(\.text) == ["李斌", "赵六"])
        #expect(flags.map(\.audioMs) == [1_000, nil])
        let twice = book.flagUnverifiedNames(in: doc, glossary: glossary, recordingId: recordingId, now: now)
        #expect(twice.isEmpty)

        let keep = book.keep(flags[0].id, in: doc)
        #expect(keep.status == .done)
        try ReviewBook.writeBack(keeping: flags[0], into: &glossary, now: now)
        let kept = try #require(glossary.term(canonical: "李斌"))
        #expect(kept.kind == .person && kept.isConfirmed)

        let outcome = book.accept(flags[1].id, spelling: "赵柳", in: doc)
        #expect(outcome.document?.fields.map(\.text) == ["王芳", "李斌", "赵柳"])
        try ReviewBook.writeBack(accepting: flags[1], spelling: "赵柳", into: &glossary, now: now)
        let named = try #require(glossary.term(canonical: "赵柳"))
        #expect(named.kind == .person && named.aliases.map(\.text) == ["赵六"])

        // No summary, no names; a summary made again (new id) is checked again.
        let none = book.flagUnverifiedNames(in: document(["开场"]), glossary: glossary, recordingId: recordingId, now: now)
        #expect(none.isEmpty)
        // Keeping a term that is not a name and not in the glossary writes nothing.
        let term = ReviewFlag(recordingId: recordingId, target: .transcript, location: .line(0, start: 0, length: 2),
                              basis: ReviewBasis(), text: "开场", kind: .suggestion, createdAt: now)
        let before = glossary
        try ReviewBook.writeBack(keeping: term, into: &glossary, now: now)
        #expect(glossary == before)
    }

    // MARK: automatic changes

    /// Force-replacements recorded at transcription are accepted, undoable items that never
    /// block sharing. Undoing one puts the original back there only and counts a rejection; the
    /// second time the misheard form is no longer force-replaced.
    @Test func undoingAnAutomaticChangeCountsARejection() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "回款", kind: .term, aliases: [("汇款", true)], now: now)
        for round in 1...2 {
            let raw = ["汇款到了吗", "汇款汇款"]
            var applied: [ReviewChange] = []
            var lines: [String] = []
            for (n, line) in raw.enumerated() {
                let tracked = glossary.applyForcedTracked(to: line)
                lines.append(tracked.text)
                applied += tracked.changes.map {
                    ReviewChange(line: n, start: $0.start, original: $0.alias, suggested: $0.canonical, sources: $0.sources)
                }
            }
            #expect(lines == ["回款到了吗", "回款回款"])
            let doc = document(lines, generation: round)
            var book = ReviewBook()
            book.record(applied: applied, suggestions: [], recordingId: recordingId, in: doc, now: now)
            let undoable = book.undoable(in: doc)
            #expect(undoable.map(\.location) == [.line(0, start: 0, length: 2), .line(1, start: 0, length: 2),
                                                 .line(1, start: 2, length: 2)])
            #expect(book.open(in: doc).isEmpty)

            let outcome = book.undo(undoable[2].id, in: doc)
            #expect(outcome.status == .done && outcome.changedPlaces == 1)
            let after = try #require(outcome.document)
            #expect(after.lines == ["回款到了吗", "回款汇款"])
            let stillThere = try #require(book.flag(id: undoable[1].id))
            #expect(ReviewEngine.isValid(stillThere.pointer, in: after))
            #expect(book.flag(id: undoable[2].id)?.status == .kept)

            let before = glossary
            try ReviewBook.countRejections(of: undoable[2], in: &glossary, now: now)
            let alias = try #require(glossary.owner(ofAlias: "汇款")?.aliases.first)
            #expect(alias.rejectedCount == round && alias.forceReplace == (round < 2))
            #expect(ReviewBook.stoppedForcing(forms: ReviewBook.undoForms(of: undoable[2]), before: before,
                                              after: glossary) == (round == 2))
            let twice = book.undo(undoable[2].id, in: after)
            #expect(twice.status == .unavailable)
        }
        #expect(glossary.applyForcedTracked(to: "汇款").changes.isEmpty)
    }

    /// The AI's high-confidence changes are written and undoable, its suggestions are open, and
    /// a suggestion after a change in the same line still points at its text.
    @Test func termCheckWritesAppliedAndOpensSuggestions() throws {
        let doc = document(["汇款和李斌都到了", "没有别的"])
        var book = ReviewBook()
        let after = book.saveTermCheck(
            applied: [ReviewChange(line: 0, start: 0, original: "汇款", suggested: "回款单")],
            suggestions: [ReviewChange(line: 0, start: 3, original: "李斌", suggested: "李彬")],
            recordingId: recordingId, in: doc, now: now)
        #expect(after.lines == ["回款单和李斌都到了", "没有别的"])
        #expect(after.generation == doc.generation)
        #expect(book.undoable(in: after).map(\.text) == ["回款单"])
        let open = book.open(in: after)
        #expect(open.map(\.location) == [.line(0, start: 4, length: 2)])
        #expect(open.first?.candidates == ["李彬"])
    }

    /// Reading order: transcript by line and place, then summary fields in order; stale last.
    @Test func itemsAreListedInReadingOrder() throws {
        let doc = document(["甲乙丙", "丁戊"], people: ["李斌"], summary: "甲")
        var book = ReviewBook()
        let names = book.flagUnverifiedNames(in: doc, glossary: Glossary(), recordingId: recordingId, now: now)
        let lines = suggest(&book, [ReviewChange(line: 1, start: 0, original: "丁", suggested: "丁一"),
                                    ReviewChange(line: 0, start: 1, original: "乙", suggested: "以")], in: doc)
        var edited = doc
        edited.lines[1] = "丁己"
        #expect(book.current(in: edited).map(\.id) == [lines[1].id, names[0].id, lines[0].id])
        #expect(book.current(in: edited).last?.status == .stale)
        // `current` reads; the book itself is unchanged until `refresh`.
        #expect(book.flags.allSatisfy { $0.status == .open })
        let first = book.refresh(in: edited), second = book.refresh(in: edited)
        #expect(first && !second)
    }
}

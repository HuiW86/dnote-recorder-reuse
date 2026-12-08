import Foundation
@testable import Glossary
import Testing

/// 待核对的项 (prd.md §5.16): the rules without storage. test-spec.md T-M2-57 (unverified names,
/// 听原声 bounds) and T-M2-58 (one place only, stale on any mismatch, other places).
struct ReviewEngineTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let recordingId = UUID()

    private func document(_ lines: [String], generation: Int = 1, summaryId: UUID? = nil,
                          fields: [ReviewField] = []) -> ReviewDocument {
        ReviewDocument(generation: generation, lines: lines, lineStartsMs: lines.indices.map { $0 * 1_000 },
                       summaryId: summaryId, fields: fields)
    }

    private func flag(_ text: String, line: Int, start: Int, in document: ReviewDocument,
                      status: ReviewStatus = .open, candidates: [String] = ["李彬"]) throws -> ReviewFlag {
        let location = ReviewLocation.line(line, start: start, length: text.unicodeScalars.count)
        let pointer = try #require(ReviewEngine.pointer(at: location, text: text, in: document))
        return ReviewFlag(recordingId: recordingId, target: .transcript, location: location, basis: pointer.basis,
                          text: text, kind: .suggestion, candidates: candidates, status: status, createdAt: now)
    }

    // MARK: hash

    /// The same digest as Python's hashlib on every platform: the empty string, a classic vector,
    /// Chinese text, and inputs at and past one 64-byte block.
    @Test func sha256MatchesPythonHashlib() {
        #expect(ReviewEngine.hash("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(ReviewEngine.hash("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(ReviewEngine.hash("李斌说要找李斌对一下")
                == "6931dc4ddcd535c9d2ecb40e1c17022c733258c14aa434965011235434455899")
        #expect(ReviewEngine.hash(String(repeating: "a", count: 64))
                == "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb")
        #expect(ReviewEngine.hash(String(repeating: "x", count: 1000))
                == "44f8354494a5ba03ba1792a8d3e9c534c47a9181980fde7a3f44b06ef2ae7c7f")
    }

    // MARK: checking

    /// T-M2-58: the generation, the line's hash and the text at the place must all match.
    @Test func anyMismatchMakesAnItemVoid() throws {
        let doc = document(["我们找李斌对一下"])
        let item = try flag("李斌", line: 0, start: 3, in: doc)
        #expect(ReviewEngine.isValid(item.pointer, in: doc))

        // Transcribed again (generation 2): the same characters at the same place do not count.
        var again = doc
        again.generation = 2
        #expect(!ReviewEngine.isValid(item.pointer, in: again))
        // The line changed elsewhere: its hash no longer matches.
        #expect(!ReviewEngine.isValid(item.pointer, in: document(["我们去找李斌对一下"])))
        // Another place or another text in the same line.
        var moved = item.pointer
        moved.location.start = 2
        #expect(!ReviewEngine.isValid(moved, in: doc))
        var other = item.pointer
        other.text = "李彬"
        #expect(!ReviewEngine.isValid(other, in: doc))
        // A line that is gone, a location that names neither a line nor a field.
        var gone = item.pointer
        gone.location.line = 5
        #expect(!ReviewEngine.isValid(gone, in: doc))
        var none = item.pointer
        none.location = ReviewLocation(start: 3, length: 2)
        #expect(!ReviewEngine.isValid(none, in: doc))
        // Compared as written: a canonically equivalent form is another text.
        let composed = document(["café"])
        let pointer = try #require(ReviewEngine.pointer(at: .line(0, start: 3, length: 1), text: "é", in: composed))
        #expect(!ReviewEngine.isValid(pointer, in: document(["cafe\u{301}"])))
    }

    @Test func summaryItemsCheckTheSummaryAndTheField() throws {
        let id = UUID()
        let fields = [ReviewField(path: "title", text: "周会"), ReviewField(path: "people[0]", text: "李斌")]
        let doc = document([], summaryId: id, fields: fields)
        let whole = try #require(ReviewEngine.pointer(at: .wholeField("people[0]"), text: "李斌", in: doc))
        #expect(whole.basis == ReviewBasis(summaryId: id, fieldHash: ReviewEngine.hash("李斌")))
        // A summary made again has another id.
        #expect(!ReviewEngine.isValid(whole, in: document([], summaryId: UUID(), fields: fields)))
        // A whole-field item needs the field to be exactly its text.
        #expect(ReviewEngine.pointer(at: .wholeField("title"), text: "周", in: doc) == nil)
        #expect(ReviewEngine.pointer(at: .field("title", start: 0, length: 1), text: "周", in: doc) != nil)
    }

    // MARK: one place only

    /// T-M2-56 / T-M2-58: in 「李斌说要找李斌对一下」 only the first 李斌 is misheard; only it changes.
    @Test func onlyThePlaceTheItemPointsAtChanges() throws {
        let doc = document(["李斌说要找李斌对一下"])
        let item = try flag("李斌", line: 0, start: 0, in: doc)
        let result = try #require(ReviewEngine.apply("李彬", at: item.pointer, in: doc))
        #expect(result.document.lines == ["李彬说要找李斌对一下"])
        #expect(result.changed == [item.pointer] && result.skipped.isEmpty)
    }

    /// T-M2-58: line 3's 李斌 is the misheard one, line 9's is the real name: only line 3 changes.
    @Test func anotherLineWithTheSameNameIsLeftAlone() throws {
        var lines = (0..<10).map { "第\($0)句" }
        lines[3] = "我问了李斌"
        lines[9] = "李斌本人也同意"
        let doc = document(lines)
        let item = try flag("李斌", line: 3, start: 3, in: doc)
        let result = try #require(ReviewEngine.apply("李彬", at: item.pointer, in: doc))
        #expect(result.document.lines[3] == "我问了李彬")
        #expect(result.document.lines[9] == "李斌本人也同意")
        #expect(result.document.lines.enumerated().allSatisfy { $0.offset == 3 || $0.element == lines[$0.offset] })
    }

    /// A stale item changes nothing; a ticked place that no longer holds the text, or overlaps
    /// one before it, is skipped while the rest are written.
    @Test func staleItemsChangeNothingAndStalePlacesAreSkipped() throws {
        let doc = document(["李斌说李斌", "找李斌"])
        let item = try flag("李斌", line: 0, start: 0, in: doc)
        var regenerated = doc
        regenerated.generation = 2
        #expect(ReviewEngine.apply("李彬", at: item.pointer, in: regenerated) == nil)

        let second = try #require(ReviewEngine.pointer(at: .line(0, start: 3, length: 2), text: "李斌", in: doc))
        let third = try #require(ReviewEngine.pointer(at: .line(1, start: 1, length: 2), text: "李斌", in: doc))
        var wrong = third
        wrong.location.start = 0
        let result = try #require(ReviewEngine.apply("李彬", at: item.pointer, alsoAt: [second, item.pointer, wrong],
                                                     in: doc))
        #expect(result.document.lines == ["李彬说李彬", "找李斌"])
        #expect(result.changed == [item.pointer, second])
        #expect(result.skipped == [item.pointer, wrong])
        #expect(result.edits[.line(0)] == [ReviewEngine.Edit(start: 0, oldLength: 2, newLength: 2),
                                           ReviewEngine.Edit(start: 3, oldLength: 2, newLength: 2)])
    }

    /// Other items in a changed line move past the change, or go when it touches them.
    @Test func rebaseMovesOtherItemsPastAChange() throws {
        let doc = document(["阿里斌和Kilo"])
        let first = try flag("阿里斌", line: 0, start: 0, in: doc)
        let later = try flag("Kilo", line: 0, start: 4, in: doc)
        let result = try #require(ReviewEngine.apply("阿李彬同学", at: first.pointer, in: doc))
        let moved = try #require(ReviewEngine.rebase(later.pointer, edits: result.edits, in: result.document))
        #expect(moved.location == .line(0, start: 6, length: 4))
        #expect(ReviewEngine.isValid(moved, in: result.document))
        let inside = try flag("里斌", line: 0, start: 1, in: doc)
        #expect(ReviewEngine.rebase(inside.pointer, edits: result.edits, in: result.document) == nil)
    }

    // MARK: other places

    /// prd.md §5.16: other places with the same text, in the transcript and the summary, each with
    /// context; only those that are open items with the same text are ticked by default.
    @Test func otherPlacesAreListedAndOnlyOpenItemsAreTicked() throws {
        let summaryId = UUID()
        let fields = [ReviewField(path: "title", text: "和李斌开会"), ReviewField(path: "people[0]", text: "李斌")]
        let doc = document(["李斌说要找李斌对一下", "然后李斌走了"], summaryId: summaryId, fields: fields)
        let item = try flag("李斌", line: 0, start: 0, in: doc)
        let open = try flag("李斌", line: 1, start: 2, in: doc)
        let dismissed = try flag("李斌", line: 0, start: 5, in: doc, status: .dismissed)
        let places = ReviewEngine.places(for: item, flags: [item, open, dismissed], in: doc)
        #expect(places.map(\.pointer.location) == [.line(0, start: 5, length: 2), .line(1, start: 2, length: 2),
                                                   .field("title", start: 1, length: 2),
                                                   .field("people[0]", start: 0, length: 2)])
        #expect(places.map(\.isSelectedByDefault) == [false, true, false, false])
        #expect(places[1].flagId == open.id)
        #expect(places[0].before == "李斌说要找" && places[0].after == "对一下")
        #expect(places[2].pointer.basis == ReviewBasis(summaryId: summaryId, fieldHash: ReviewEngine.hash("和李斌开会")))
        // The places can be written along with the item.
        let result = try #require(ReviewEngine.apply("李彬", at: item.pointer, alsoAt: places.map(\.pointer), in: doc))
        #expect(result.document.lines == ["李彬说要找李彬对一下", "然后李彬走了"])
        #expect(result.document.fields.map(\.text) == ["和李彬开会", "李彬"])
    }

    // MARK: unverified names (T-M2-57)

    @Test func namesNotInTheGlossaryAreFlaggedWithTheirFirstLine() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "王芳", kind: .person, now: now)
        try glossary.addTerm(canonical: "李彬", kind: .person, aliases: [("李宾", false)], now: now)
        let summaryId = UUID()
        let fields = [ReviewField(path: "people[0]", text: "王芳"), ReviewField(path: "people[1]", text: "李宾"),
                      ReviewField(path: "people[2]", text: "赵六"), ReviewField(path: "people[3]", text: "李斌"),
                      ReviewField(path: "people[4]", text: " ")]
        let doc = document(["开场", "李宾提出", "然后李斌说"], summaryId: summaryId, fields: fields)
        var ids = [UUID(), UUID(), UUID()].makeIterator()
        let flags = ReviewEngine.unverifiedNames(in: doc, glossary: glossary, recordingId: recordingId, now: now,
                                                 makeID: { ids.next()! })
        #expect(flags.map(\.text) == ["李宾", "赵六", "李斌"])
        #expect(flags.allSatisfy { $0.kind == .unverifiedName && $0.status == .open && $0.target == .summary })
        #expect(flags.map(\.location) == [.wholeField("people[1]"), .wholeField("people[2]"), .wholeField("people[3]")])
        // Where it is first said in the transcript; not said anywhere: no 听原声.
        #expect(flags.map(\.audioMs) == [1_000, nil, 2_000])
        // A known misheard form offers its term; a homophone of a person term is offered too.
        #expect(flags[0].candidates == ["李彬"])
        #expect(flags[2].candidates == ["李彬"])
        #expect(flags[1].candidates.isEmpty)
        #expect(flags[0].basis == ReviewBasis(summaryId: summaryId, fieldHash: ReviewEngine.hash("李宾")))
        // No summary: nothing to flag.
        #expect(ReviewEngine.unverifiedNames(in: document(["李宾"]), glossary: glossary, recordingId: recordingId,
                                             now: now).isEmpty)
    }

    // MARK: 听原声 (T-M2-57)

    @Test func snippetIsThreeSecondsEachSideCutAtTheEnds() {
        #expect(ReviewEngine.snippetRange(centerMs: 10_000, durationMs: 60_000) == 7_000...13_000)
        #expect(ReviewEngine.snippetRange(centerMs: 1_000, durationMs: 60_000) == 0...4_000)
        #expect(ReviewEngine.snippetRange(centerMs: 59_000, durationMs: 60_000) == 56_000...60_000)
        #expect(ReviewEngine.snippetRange(centerMs: 90_000, durationMs: 60_000) == 57_000...60_000)
        #expect(ReviewEngine.snippetRange(centerMs: -5, durationMs: 60_000) == 0...3_000)
        #expect(ReviewEngine.snippetRange(centerMs: 1_000, durationMs: 2_000) == 0...2_000)
        #expect(ReviewEngine.snippetRange(centerMs: 5_000, paddingMs: 1_000, durationMs: 0) == 4_000...6_000)
    }

    // MARK: automatic changes

    /// Force-replacement with its places: the text is exactly `applyForced`'s; each change can be
    /// put back at its own place. A change a later alias rewrote is not listed.
    @Test func forcedReplacementReportsWhereItChanged() throws {
        let glossary = try Glossary.migrating(vocabulary: [("汇款", "回款"), ("老王", "王总"), ("王总监", "王总")],
                                              now: now)
        let text = "老王说汇款到了，老王确认"
        let result = glossary.applyForcedTracked(to: text)
        #expect(result.text == glossary.applyForced(to: text))
        #expect(result.text == "王总说回款到了，王总确认")
        #expect(result.changes == [ForcedChange(start: 0, alias: "老王", canonical: "王总"),
                                   ForcedChange(start: 3, alias: "汇款", canonical: "回款"),
                                   ForcedChange(start: 8, alias: "老王", canonical: "王总")])

        // 「老王」→「王总」, then 「王总监」 matches across it: one change, from the original stretch,
        // so undoing it gives back exactly what was transcribed.
        let chained = glossary.applyForcedTracked(to: "老王监督")
        #expect(chained.text == glossary.applyForced(to: "老王监督") && chained.text == "王总督")
        #expect(chained.changes == [ForcedChange(start: 0, alias: "老王监", canonical: "王总",
                                                 sources: ["老王", "王总监"])])
        let longer = try Glossary.migrating(vocabulary: [("老王", "王总"), ("王总监", "王监"), ("汇款", "回款")],
                                            now: now)
        let rewritten = longer.applyForcedTracked(to: "老王监好，汇款，老王")
        #expect(rewritten.text == longer.applyForced(to: "老王监好，汇款，老王"))
        #expect(rewritten.text == "王监好，回款，王总")
        #expect(rewritten.changes == [ForcedChange(start: 0, alias: "老王监", canonical: "王监",
                                                   sources: ["老王", "王总监"]),
                                      ForcedChange(start: 4, alias: "汇款", canonical: "回款"),
                                      ForcedChange(start: 7, alias: "老王", canonical: "王总")])
        // Replaced and replaced back: no change at all.
        let roundTrip = try Glossary.migrating(vocabulary: [("甲乙", "丙丁"), ("丙丁", "甲乙")], now: now)
        #expect(roundTrip.applyForcedTracked(to: "甲乙").changes.isEmpty)
    }

    /// Round 2 review: a form Foundation matches as canonically equivalent (é composed in the
    /// glossary, e + U+0301 in the text) is recorded from the same match that wrote the text, so
    /// every change is listed and putting each `alias` back gives the text exactly as it was.
    @Test func forcedReplacementRecordsCanonicallyEquivalentMatches() throws {
        let glossary = try Glossary.migrating(vocabulary: [("老王", "王总"), ("\u{e9}", "X")], now: now)
        for text in ["老王e\u{301}", "e\u{301}老王\u{e9}", "老王说café与cafe\u{301}"] {
            let result = glossary.applyForcedTracked(to: text)
            #expect(result.text.unicodeScalars.elementsEqual(glossary.applyForced(to: text).unicodeScalars))
            if !result.text.unicodeScalars.elementsEqual(text.unicodeScalars) { #expect(!result.changes.isEmpty) }
            // Undo every change from the end: the original text, scalar for scalar.
            var scalars = Array(result.text.unicodeScalars)
            for change in result.changes.reversed() {
                let range = change.start..<change.start + change.canonical.unicodeScalars.count
                #expect(scalars[range].elementsEqual(change.canonical.unicodeScalars))
                scalars.replaceSubrange(range, with: change.alias.unicodeScalars)
            }
            var restored = String.UnicodeScalarView()
            restored.append(contentsOf: scalars)
            #expect(String(restored).unicodeScalars.elementsEqual(text.unicodeScalars))
        }
        let first = glossary.applyForcedTracked(to: "老王e\u{301}").changes
        #expect(first.map(\.sources) == [["老王"], ["\u{e9}"]] || first.map(\.sources) == [["老王"]])
        #expect(Glossary().applyForcedTracked(to: "原样").changes.isEmpty)
    }

    /// The AI adjudication reports offsets after its own changes; storing needs them before.
    @Test func adjudicationOffsetsMoveBackAndForward() {
        let before = ["阿里斌和Kilo和里斌"]
        // After 「阿里斌」→「阿李彬同学」 (applied), 「里斌」 at 9 was only suggested.
        let applied = [ReviewChange(line: 0, start: 0, original: "阿里斌", suggested: "阿李彬同学")]
        let suggestions = [ReviewChange(line: 0, start: 11, original: "里斌", suggested: "李彬")]
        let original = ReviewEngine.inOriginalOffsets(applied: applied, suggestions: suggestions)
        #expect(original.applied.map(\.start) == [0])
        #expect(original.suggestions.map(\.start) == [9])
        let result = ReviewEngine.applying(original.applied, to: before)
        #expect(result.lines == ["阿李彬同学和Kilo和里斌"])
        #expect(result.placed == applied && result.used == original.applied)
        #expect(ReviewEngine.shifted(original.suggestions, past: result.used) == suggestions)
        // A change whose text is not at its place is left out.
        let wrong = ReviewChange(line: 0, start: 1, original: "阿里", suggested: "x")
        #expect(ReviewEngine.applying([wrong], to: before).used.isEmpty)
    }

    /// Stored as prd.md §5.16 shows it.
    @Test func locationsEncodeAsInTheSpec() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func json(_ location: ReviewLocation) throws -> String {
            String(decoding: try encoder.encode(location), as: UTF8.self)
        }
        #expect(try json(.line(12, start: 5, length: 2)) == #"{"length":2,"line":12,"start":5}"#)
        #expect(try json(.field("sections[1].items[0]", start: 3, length: 2))
                == #"{"field":"sections[1].items[0]","length":2,"start":3}"#)
        #expect(try json(.wholeField("people[2]")) == #"{"field":"people[2]"}"#)
        #expect(ReviewKind.unverifiedName.rawValue == "unverified_name")
        #expect(ReviewKind.lowConfidence.rawValue == "low_confidence")
    }
}

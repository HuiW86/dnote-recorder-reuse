import AppModel
import Foundation
import Glossary
import Library
import Testing

/// The rules behind the review screens (X23 PR E2; test-spec.md T-M2-57, T-M2-58): the soft gate,
/// where the yellow marks go, the context, the spellings offered and the undo toast.
struct ReviewScreensTests {
    private let recording = UUID()

    private func flag(line: Int, start: Int, text: String, status: ReviewStatus = .open,
                      kind: ReviewKind = .suggestion, candidates: [String] = []) -> ReviewFlag {
        ReviewFlag(recordingId: recording, target: .transcript,
                   location: .line(line, start: start, length: text.unicodeScalars.count),
                   basis: ReviewBasis(generation: 1, lineHash: "x"), text: text, kind: kind, candidates: candidates,
                   status: status, createdAt: Date())
    }

    /// T-M2-57: no gate without open items; the words follow what is leaving.
    @Test func gateOnlyWithOpenItems() throws {
        #expect(ReviewGate(kind: .export, openCount: 0) == nil)
        #expect(ReviewGate(kind: .copy, openCount: 0) == nil)
        let export = try #require(ReviewGate(kind: .export, openCount: 2))
        #expect(export.title == "导出前有 2 处待核对")
        #expect(export.reviewButton == "核对后再导出" && export.proceedButton == "直接导出")
        #expect(export.continueButton == "继续导出")
        let copy = try #require(ReviewGate(kind: .copy, openCount: 1))
        #expect(copy.title == "拷贝前有 1 处待核对")
        #expect(copy.reviewButton == "核对后再拷贝" && copy.proceedButton == "直接拷贝")
        #expect(ReviewGate.message == "这些人名或术语可能听错了，核对后再发出去更稳妥。")
    }

    /// T-M2-58's example: only the second 「李斌」 is flagged, so only it is marked.
    @Test func marksTheFlaggedPlaceOnly() {
        let text = "李斌说要找李斌对一下"
        let second = flag(line: 0, start: 5, text: "李斌")
        let marks = ReviewMarks.marks(in: .line(0), text: text, flags: [second])
        #expect(marks == [ReviewMark(flagId: second.id, text: "李斌", occurrence: 1)])
        let found = ReviewMarks.offsets(of: marks, in: Array(text.unicodeScalars))
        #expect(found.map(\.range) == [5..<7])
    }

    /// Items that are not open, on another line, or whose text moved are not marked.
    @Test func leavesOutWhatIsNotOpenOrMoved() {
        let text = "我问了李斌"
        let flags = [
            flag(line: 0, start: 3, text: "李斌", status: .kept),
            flag(line: 1, start: 3, text: "李斌"),
            flag(line: 0, start: 2, text: "李斌"),
        ]
        #expect(ReviewMarks.marks(in: .line(0), text: text, flags: flags).isEmpty)
    }

    /// A field drawn without its `**` markers still gets the mark on the right word.
    @Test func findsTheMarkInTheDrawnText() {
        let stored = "**进度**：李斌负责，李斌确认"
        let item = ReviewFlag(recordingId: recording, target: .summary,
                              location: .field("sections[0].items[0]", start: 12, length: 2),
                              basis: ReviewBasis(summaryId: UUID(), fieldHash: "x"), text: "李斌", kind: .suggestion,
                              createdAt: Date())
        let marks = ReviewMarks.marks(in: .field("sections[0].items[0]"), text: stored, flags: [item])
        #expect(marks.map(\.occurrence) == [1])
        let drawn = AttributedString("进度：李斌负责，李斌确认")
        let ranges = ReviewMarks.ranges(of: marks, in: drawn)
        #expect(ranges.count == 1)
        #expect(ranges.first.map { String(drawn[$0.range].characters) } == "李斌")
        #expect(ranges.first.map { drawn.characters.distance(from: drawn.startIndex, to: $0.range.lowerBound) } == 8)
    }

    /// A name in 人物 is a whole field.
    @Test func marksAWholeField() {
        let name = ReviewFlag(recordingId: recording, target: .summary, location: .wholeField("people[1]"),
                              basis: ReviewBasis(summaryId: UUID(), fieldHash: "x"), text: "赵六",
                              kind: .unverifiedName, createdAt: Date())
        #expect(ReviewMarks.marks(in: .field("people[1]"), text: "赵六", flags: [name]).count == 1)
        #expect(ReviewMarks.marks(in: .field("people[1]"), text: "赵六六", flags: [name]).isEmpty)
        #expect(ReviewText.title(for: name) == "核对这个人名")
        #expect(ReviewText.location(of: name.pointer) == "纪要 · 人物")
    }

    @Test func snippetShowsTheWordsAround() throws {
        let item = flag(line: 1, start: 3, text: "李斌")
        let document = ReviewDocument(generation: 1, lines: ["开场", "我问了李斌，他同意"], lineStartsMs: [0, 1_000])
        let snippet = try #require(ReviewSnippet.make(for: item, in: document, radius: 2))
        #expect(snippet == ReviewSnippet(before: "…问了", text: "李斌", after: "，他…", location: "文字稿第 2 句"))
        #expect(ReviewText.title(for: item) == "核对这个词")
        // The line is gone: no context.
        #expect(ReviewSnippet.make(for: flag(line: 5, start: 0, text: "李斌"), in: document) == nil)
    }

    /// One-tap spellings: in order, trimmed, without repeats or the text already there.
    @Test func candidatesToOffer() {
        let item = flag(line: 0, start: 0, text: "李斌", candidates: ["李彬", " 李彬 ", "李斌", "", "李滨"])
        #expect(ReviewText.candidates(for: item) == ["李彬", "李滨"])
        #expect(ReviewText.accept("李彬") == "采用「李彬」")
    }

    /// 撤销 says so when it turned a force-replacement off (the second undo, prd.md §5.15).
    @Test func undoToastSaysWhenForcingStops() throws {
        let now = Date()
        var before = Glossary()
        try before.addTerm(canonical: "回款", kind: .term, aliases: [(text: "汇款", forceReplace: true)], now: now)
        var after = before
        try after.recordRejection(alias: "汇款", now: now)
        #expect(!ReviewText.stoppedForcing(forms: ["汇款"], before: before, after: after))
        try after.recordRejection(alias: "汇款", now: now)
        #expect(ReviewText.stoppedForcing(forms: ["汇款"], before: before, after: after))
        #expect(ReviewText.undone(stoppedForcing: false) == "已撤销自动改正")
        #expect(ReviewText.undone(stoppedForcing: true) == "已撤销自动改正，以后不再自动替换这个词")
    }

    @Test func linksNameTheirItem() {
        let id = UUID()
        #expect(ReviewLink.flagId(from: ReviewLink.url(for: id)) == id)
        #expect(ReviewLink.flagId(from: URL(string: "https://example.com")!) == nil)
    }
}

/// 术语与人名 in settings (prd.md §5.15, §5.17; T-M2-58): switches, adding by hand, packs.
@MainActor
struct CorrectionsModelTests {
    private func library() throws -> RecordingLibrary {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
    }

    @Test func emptyAndSourceLabels() throws {
        let model = CorrectionsModel(library: try library())
        #expect(model.terms.isEmpty)
        #expect(CorrectionsModel.emptyText == "还没有常用术语和人名。核对文字稿里的标黄词，或点击右上角手动添加，以后转写会更准。")
        #expect(EntrySource.allCases.map { CorrectionsModel.sourceLabel($0) } == ["自动学到", "手动添加", "导入", "旧词库"])
    }

    /// Adding by hand: misheard forms split and each force-replaced as chosen; switches and
    /// deleting change one term or form.
    @Test func addsAndSwitchesByHand() throws {
        let library = try library()
        let model = CorrectionsModel(library: library)
        #expect(!model.addTerm(canonical: "  ", kind: .term))
        #expect(model.addTerm(canonical: "Claude", kind: .term, note: "AI 模型", misheard: "克劳德、 Cloud\nClaude",
                              forceReplace: true))
        let term = try #require(model.terms.first)
        #expect(term.source == .manual && term.note == "AI 模型")
        #expect(term.aliases.map(\.text) == ["克劳德", "Cloud"] && term.aliases.allSatisfy(\.forceReplace))

        model.setASRHint(false, term: term)
        model.setForceReplace(false, alias: "Cloud")
        let stored = try #require(try library.glossary().term(canonical: "Claude"))
        #expect(!stored.asrHint)
        #expect(stored.aliases.map(\.forceReplace) == [true, false])

        // A form of another term is pointed here with its switch as it was.
        #expect(model.addTerm(canonical: "李彬", kind: .person, misheard: "克劳德"))
        #expect(try library.glossary().owner(ofAlias: "克劳德")?.canonical == "李彬")
        #expect(try library.glossary().term(canonical: "李彬")?.aliases.first?.forceReplace == true)

        #expect(model.similarTerms(to: "claude").map(\.canonical) == ["Claude"])
        model.deleteAlias("Cloud")
        #expect(try library.glossary().owner(ofAlias: "Cloud") == nil)
        model.deleteTerm(try #require(model.terms.first { $0.canonical == "Claude" }))
        #expect(model.terms.map(\.canonical) == ["李彬"])
    }

    /// T-M2-58: importing merges and keeps this device's switches; a form pointed elsewhere here
    /// is listed, not moved; a broken CSV says which line.
    @Test func importsMergingAndListsConflicts() throws {
        let library = try library()
        let model = CorrectionsModel(library: library)
        #expect(model.addTerm(canonical: "回款", kind: .term, misheard: "汇款", forceReplace: true))
        let pack = #"{"format":"wenjian-glossary","version":1,"terms":[{"term":"回款","type":"term","misheardAs":["汇款","回宽"]},{"term":"会款","type":"term","misheardAs":["汇款"]},{"term":"李彬","type":"person"}]}"#
        let report = try #require(model.importPack(Data(pack.utf8), fileName: "team.json"))
        #expect(report.addedTerms == 2 && report.addedAliases == 1)
        #expect(model.conflicts.map(\.alias) == ["汇款"] && model.conflicts.first?.local == "回款")
        #expect(model.toast?.text == "已导入 2 个词条、1 个常听错成，1 个错写本机已指向别的写法，没有改")
        let term = try #require(try library.glossary().term(canonical: "回款"))
        #expect(term.aliases.first { $0.text == "汇款" }?.forceReplace == true)
        #expect(term.aliases.first { $0.text == "回宽" }?.forceReplace == false)

        let before = try library.glossary()
        #expect(model.importPack(Data("标准词,类型,常听错成,说明\r\n李斌,人物,,\r\n".utf8), fileName: "x.csv") == nil)
        #expect(model.importError == "第 2 行：类型应为 人名 或 术语")
        #expect(try library.glossary() == before)
    }

    /// Export then import into an empty glossary gives the same terms and forms back.
    @Test func exportsPacksThatReadBack() throws {
        let model = CorrectionsModel(library: try library())
        #expect(model.addTerm(canonical: "A, \"B\"|C", kind: .person, note: "说明", misheard: "a b"))
        for format in CorrectionsModel.PackFormat.allCases {
            let url = try model.exportPack(format)
            let other = CorrectionsModel(library: try library())
            let report = try #require(other.importPack(try Data(contentsOf: url), fileName: url.lastPathComponent))
            #expect(report.addedTerms == 1 && report.addedAliases == 1)
            #expect(other.terms.first?.canonical == "A, \"B\"|C" && other.terms.first?.kind == .person)
            #expect(other.terms.first?.aliases.map(\.text) == ["a b"] && other.terms.first?.note == "说明")
        }
    }
}

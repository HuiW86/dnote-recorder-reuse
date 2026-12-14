import Foundation
import Glossary
import MeetingDocuments
import Testing
@testable import RevivePodApp

/// 待核对的项 in mac-beanpod (X23 PR E3; prd.md §5.16, §5.17; test-spec.md T-M2-57, T-M2-58):
/// stored on each recording in library.json, the pipeline hooks, the decisions through the
/// store with glossary write-back, the 外发软关卡, the marks and 词包 in and out.
@MainActor
struct ReviewTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func store(glossary: (inout Glossary) throws -> Void = { _ in }) throws -> BeanStore {
        let store = BeanStore(forTesting: true)
        try store.settings.changeGlossary(glossary)
        return store
    }

    /// A downloaded recording with sentences one second apart and, when `people` is given, a summary.
    private func recording(_ id: UInt32 = 7, lines: [String], people: [String]? = nil, glossary: Glossary = Glossary())
        -> Recording {
        var rec = Recording(id: id, size: 1, date: now, duration: Double(lines.count) + 5)
        rec.downloaded = true
        rec.installTranscript(lines.enumerated().map { Segment(start: Double($0), text: $1) }, glossary: glossary, now: now)
        if let people {
            rec.summary = "和李斌对排期"
            rec.sections = [NoteSection(heading: "进度", items: ["**李斌**负责测试"])]
            rec.todos = [Todo(text: "李斌周二前测完")]
            rec.people = people
            rec.summaryStored(glossary: glossary, now: now)
        }
        return rec
    }

    // MARK: storage

    /// Older library.json records have none of the new fields: no items, generation 0, and a
    /// summary gets an id so its names can be checked. New fields survive a save and a load.
    @Test func oldRecordsReadWithDefaultsAndNewFieldsRoundTrip() throws {
        let old = #"[{"id": 3, "transcript": "你好", "summary": "旧纪要", "people": ["李斌"]}, {"id": 4}]"#
        let list = try JSONDecoder().decode([Recording].self, from: Data(old.utf8))
        #expect(list[0].reviewFlags.isEmpty && list[0].transcriptGeneration == 0)
        #expect(list[0].summaryId != nil && list[1].summaryId == nil)
        #expect(list[0].reviewDocument.fields.map(\.path) == ["summary", "people[0]"])

        let rec = recording(lines: ["我问了李斌"], people: ["李斌"])
        #expect(rec.reviewFlags.count == 1 && rec.transcriptGeneration == 1)
        let back = try JSONDecoder().decode(Recording.self, from: JSONEncoder().encode(rec))
        #expect(back.reviewFlags == rec.reviewFlags)
        #expect(back.transcriptGeneration == 1 && back.summaryId == rec.summaryId)
    }

    @Test func reviewKeyIsFixedPerRecording() {
        let a = Recording(id: 1, size: 0, date: nil, duration: 0), b = Recording(id: 0xFFFF_FFFF, size: 0, date: nil, duration: 0)
        #expect(a.reviewKey == Recording(id: 1, size: 0, date: nil, duration: 0).reviewKey)
        #expect(a.reviewKey != b.reviewKey)
        #expect(b.reviewKey.uuidString.hasSuffix("0000FFFFFFFF"))
    }

    /// Summary fields by path, in reading order, written back one by one.
    @Test func summaryFieldsRoundTripByPath() throws {
        var rec = Recording(id: 1, size: 0, date: nil, duration: 0)
        rec.summary = "摘要"
        rec.summaryId = UUID()
        rec.sections = [NoteSection(heading: "甲", items: ["一"], subsections: [NoteSection(heading: "乙", items: ["二"])])]
        rec.todos = [Todo(text: "待办")]
        rec.people = ["李斌"]
        rec.outline = [OutlineItem(title: "主题", points: ["要点"])]
        let paths = rec.reviewFields.map(\.path)
        #expect(paths == ["summary", "sections[0].heading", "sections[0].items[0]", "sections[0].subsections[0].heading",
                          "sections[0].subsections[0].items[0]", "todos[0]", "people[0]", "outline[0].title",
                          "outline[0].points[0]"])
        for path in paths {
            let set = rec.setReviewField(path, to: "新\(path)")
            #expect(set, "\(path)")
        }
        #expect(rec.reviewFields.allSatisfy { $0.text == "新\($0.path)" })
        let missing = rec.setReviewField("people[3]", to: "x"), title = rec.setReviewField("title", to: "x")
        #expect(!missing && !title)
    }

    // MARK: pipeline

    /// Force-replacements at transcription are recorded as automatic changes that can be undone;
    /// a new transcription is a new version and drops what can never matter again.
    @Test func transcriptionRecordsForcedChangesAsUndoable() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "回款", kind: .term, aliases: [("汇款", true)], now: now)
        var rec = recording(lines: ["汇款到了吗", "好的"], glossary: glossary)
        #expect(rec.segments.map(\.text) == ["回款到了吗", "好的"])
        #expect(rec.transcript == "回款到了吗\n好的")
        #expect(rec.undoableReviewFlags.map(\.original) == ["汇款"] && rec.openReviewFlags.isEmpty)

        rec.installTranscript([Segment(start: 0, text: "没有错写")], glossary: glossary, now: now)
        #expect(rec.transcriptGeneration == 2 && rec.reviewFlags.isEmpty)
    }

    /// T-M2-57: a new summary flags its people not in the glossary, with the time of the first
    /// line saying the name; a summary made again voids the old items.
    @Test func newSummaryFlagsUnverifiedNames() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "王芳", kind: .person, now: now)
        var rec = recording(lines: ["开场", "李斌提出"], people: ["王芳", "李斌", "赵六"], glossary: glossary)
        let open = rec.openReviewFlags
        #expect(open.map(\.text) == ["李斌", "赵六"] && open.map(\.audioMs) == [1_000, nil])
        #expect(rec.canPlaySnippet(open[0]) && !rec.canPlaySnippet(open[1]))

        let first = rec.summaryId
        rec.summaryStored(glossary: glossary, now: now)
        #expect(rec.summaryId != first)
        #expect(rec.openReviewFlags.map(\.text) == ["李斌", "赵六"])
        #expect(rec.reviewFlags.count == 2)
    }

    /// No candidate anywhere: no request, and no model is needed for that answer.
    @Test func termCheckSendsNothingWithoutCandidates() async throws {
        let store = try store { try $0.addTerm(canonical: "闻笺", kind: .term, now: self.now) }
        store.recordings = [recording(lines: ["今天天气不错", "我们出去走走"])]
        #expect(!BeanStore.hasTermCandidates(["今天天气不错"], terms: store.settings.glossary.terms))
        let outcome = try await store.checkTerms(7)
        #expect(outcome == BeanStore.TermCheckOutcome())
        #expect(BeanStore.termCheckText(outcome) == "没有找到可能写错的术语或人名")
    }

    // MARK: decisions

    /// One place only plus the ticked places; the summary is not made again; the spelling goes
    /// into glossary.json as a learned misheard form, never force-replaced.
    @Test func acceptingWritesThePlaceAndTheGlossary() throws {
        let store = try store()
        var rec = recording(lines: ["我问了李斌", "李斌本人也同意"], people: ["李斌"])
        rec.segments[0].clean = "问了李斌。"
        store.recordings = [rec]
        let flag = try #require(store.recording(7)?.openReviewFlags.first)
        let places = store.recording(7)!.reviewBook.places(for: flag.id, in: store.recording(7)!.reviewDocument)
        #expect(places.map(\.pointer.location.unit) == [.line(0), .line(1), .field("summary"), .field("sections[0].items[0]"),
                                                        .field("todos[0]")])
        #expect(places.allSatisfy { !$0.isSelectedByDefault })

        let tickedLine = places.filter { $0.pointer.location.line == 1 }.map(\.pointer)
        let result = store.acceptReview(7, flagId: flag.id, spelling: "李彬", alsoAt: tickedLine, remember: true)
        #expect(result.status == .done && result.changedPlaces == 2 && result.glossaryError == nil)
        let after = try #require(store.recording(7))
        #expect(after.people == ["李彬"])
        #expect(after.segments.map(\.text) == ["我问了李斌", "李彬本人也同意"])
        #expect(after.summary == "和李斌对排期" && after.todos[0].text == "李斌周二前测完")
        #expect(after.openReviewFlags.isEmpty)
        // Saved: library.json has it.
        #expect(store.readLibraryFile()?.first?.people == ["李彬"])
        let term = try #require(store.settings.glossary.term(canonical: "李彬"))
        #expect(term.kind == .person && term.confirmedCount == 1)
        #expect(term.aliases.map(\.text) == ["李斌"] && term.aliases.allSatisfy { !$0.forceReplace })
    }

    /// The polished sentence gets the same edit when it holds the replaced text exactly once.
    @Test func polishedSentenceFollowsWhenUnambiguous() {
        #expect(Recording.carry(from: "我问了李斌", to: "我问了李彬", into: "问了李斌。") == "问了李彬。")
        #expect(Recording.carry(from: "我问了李斌", to: "我问了李彬", into: "李斌问了李斌") == "李斌问了李斌")
        #expect(Recording.carry(from: "我问了李斌", to: "我问了李斌", into: "问了李斌") == "问了李斌")
        #expect(Recording.carry(from: "回款", to: "汇款", into: "回款到了") == "汇款到了")

        var rec = recording(lines: ["我问了李斌"])
        rec.segments[0].clean = "问了李斌。"
        var document = rec.reviewDocument
        document.lines[0] = "我问了李彬"
        rec.apply(document)
        #expect(rec.segments[0].text == "我问了李彬" && rec.segments[0].clean == "问了李彬。")
        #expect(rec.transcript == "我问了李彬")
    }

    /// 「原词无误」 adds a name as a confirmed person; 「这次不管」 only closes the item; a line
    /// edited since makes the item stale and changes nothing.
    @Test func keepDismissAndStale() throws {
        let store = try store()
        store.recordings = [recording(lines: ["开场", "李斌提出"], people: ["李斌", "赵六"])]
        let open = try #require(store.recording(7)?.openReviewFlags)
        #expect(store.keepReview(7, flagId: open[0].id, remember: true).status == .done)
        #expect(store.settings.glossary.term(canonical: "李斌")?.kind == .person)
        #expect(store.dismissReview(7, flagId: open[1].id).status == .done)
        #expect(store.recording(7)?.openReviewFlags.isEmpty == true)
        #expect(store.recording(7)?.currentReviewFlags.map(\.status) == [.kept, .dismissed])

        store.recordings = [recording(lines: ["我问了李斌"], people: ["赵六"])]
        store.recordings[0].people = ["赵柳"]
        let stale = try #require(store.recording(7)?.currentReviewFlags.first)
        #expect(stale.status == .stale)
        #expect(store.acceptReview(7, flagId: stale.id, spelling: "赵陆", remember: true).status == .stale)
        #expect(store.recording(7)?.people == ["赵柳"])
        #expect(store.recording(7)?.reviewFlags.first?.status == .stale)
        #expect(store.settings.glossary.term(canonical: "赵陆") == nil)
    }

    /// Undo puts the original back at that place only; the second undo of the same misheard form
    /// turns its force-replacement off and says so.
    @Test func undoCountsRejections() throws {
        let store = try store { try $0.addTerm(canonical: "回款", kind: .term, aliases: [("汇款", true)], now: self.now) }
        for round in 1...2 {
            store.recordings = [recording(lines: ["汇款汇款"], glossary: store.settings.glossary)]
            let undoable = try #require(store.recording(7)?.undoableReviewFlags)
            #expect(undoable.count == 2)
            let result = store.undoAutomaticChange(7, flagId: undoable[1].id)
            #expect(result.status == .done && result.stoppedForcing == (round == 2))
            #expect(store.recording(7)?.segments.first?.text == "回款汇款")
            let alias = try #require(store.settings.glossary.owner(ofAlias: "汇款")?.aliases.first)
            #expect(alias.rejectedCount == round && alias.forceReplace == (round < 2))
        }
        #expect(ReviewText.undone(stoppedForcing: true) == "已撤销自动改正，以后不再自动替换这个词")
    }

    // MARK: 外发软关卡

    @Test func gateAsksOnlyWhileItemsAreOpen() throws {
        #expect(ReviewGate(kind: .export, openCount: 0) == nil)
        let export = try #require(ReviewGate(kind: .export, openCount: 2))
        #expect(export.title == "导出前有 2 处待核对")
        #expect(export.reviewButton == "核对后再导出" && export.proceedButton == "直接导出")
        let copy = try #require(ReviewGate(kind: .copy, openCount: 1))
        #expect(copy.title == "拷贝前有 1 处待核对" && copy.proceedButton == "直接拷贝")
        #expect(ReviewText.banner(count: 3) == "有 3 处人名或术语待核对")

        let flagged = recording(1, lines: ["开场"], people: ["李斌", "赵六"])
        let clean = recording(2, lines: ["开场"], people: [])
        let bulk = try #require(BulkReviewGate.make([clean, flagged]))
        #expect(bulk.gate.count == 2 && bulk.recordings == 1 && bulk.first == 1)
        #expect(BulkReviewGate.make([clean]) == nil)
        // 每周回顾's 「拷贝 Markdown」 asks with the copy words.
        let bulkCopy = try #require(BulkReviewGate.make([flagged, clean], kind: .copy))
        #expect(bulkCopy.gate.title == "拷贝前有 2 处待核对" && bulkCopy.gate.proceedButton == "直接拷贝")
    }

    /// Exports never carry marks: the text exported is the stored text, read when the export runs.
    @Test func exportsCarryNoMarksAndReadTheReviewedText() throws {
        let store = try store()
        store.recordings = [recording(lines: ["开场"], people: ["赵六"])]
        let before = try #require(store.recording(7)?.notesExportBody)
        #expect(before.contains("赵六") && !before.contains(ReviewLink.scheme))
        let flag = try #require(store.recording(7)?.openReviewFlags.first)
        store.acceptReview(7, flagId: flag.id, spelling: "赵柳", remember: false)
        #expect(store.recording(7)?.notesExportBody.contains("赵柳") == true)
        #expect(store.settings.glossary.terms.isEmpty)
    }

    /// Every 「拷贝文字稿」 in the app passes the 外发软关卡: the button's action, within the next
    /// lines, calls `outgoing(` (detail page) or checks `openReviewFlags` (list row menu). A new
    /// copy path that skips the gate fails here; wire it through one of those two.
    @Test func everyCopyTranscriptButtonIsGated() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App")
        let files = try FileManager.default.contentsOfDirectory(at: app, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        var found = 0
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains("Button(\"拷贝文字稿\")") {
                found += 1
                let action = lines[i..<min(lines.count, i + 4)].joined(separator: "\n")
                #expect(action.contains("outgoing(") || action.contains("openReviewFlags"),
                        "\(file.lastPathComponent):\(i + 1): 「拷贝文字稿」 must go through the review gate")
            }
        }
        #expect(found >= 2)
    }

    /// Every document export menu (纪要, 文字稿, 改写, 每周回顾), 导出字幕 and 分享这一段 is given the
    /// 外发软关卡: the call passes `gate:` within its next lines. Without it the menu's default
    /// exports at once; pass the page's `outgoing` (or a bulk gate, as 每周回顾 does).
    @Test func everyExportMenuIsGivenTheGate() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App")
        let files = try FileManager.default.contentsOfDirectory(at: app, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        let calls = ["MeetingDocumentMenu(", "SubtitleMenu(", ".clipSharing("]
        var found = 0
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"), !code.hasPrefix("struct "), !code.hasPrefix("func "),
                      let call = calls.first(where: { line.contains($0) }) else { continue }
                found += 1
                let args = lines[i..<min(lines.count, i + 3)].joined(separator: "\n")
                #expect(args.contains("gate:"), "\(file.lastPathComponent):\(i + 1): \(call) must be given gate: (外发软关卡)")
            }
        }
        #expect(found >= 6)
    }

    // MARK: marks

    /// Marks are counted in the stored text and found again in what is drawn (bold markers out).
    @Test func marksAreFoundAgainInRenderedText() throws {
        let stored = "**李斌**负责测试，李斌也来"
        let flag = ReviewFlag(recordingId: UUID(), target: .summary, location: .field("x", start: 11, length: 2),
                              basis: ReviewBasis(), text: "李斌", kind: .suggestion, createdAt: now)
        let marks = ReviewMarks.marks(in: .field("x"), text: stored, flags: [flag])
        #expect(marks == [ReviewMark(flagId: flag.id, text: "李斌", occurrence: 1)])
        let rendered = AttributedString("李斌负责测试，李斌也来")
        let ranges = ReviewMarks.ranges(of: marks, in: rendered)
        #expect(ranges.count == 1)
        #expect(String(rendered[ranges[0].range].characters) == "李斌")
        #expect(rendered.characters.distance(from: rendered.startIndex, to: ranges[0].range.lowerBound) == 7)

        let id = UUID()
        #expect(ReviewLink.flagId(from: ReviewLink.url(for: id)) == id)
        #expect(ReviewLink.flagId(from: URL(string: "https://example.com")!) == nil)
    }

    // MARK: 词包

    @Test func packsImportWithoutTouchingLocalSwitchesAndReportLines() throws {
        let store = try store { try $0.addTerm(canonical: "回款", kind: .term, aliases: [("汇款", true)], now: self.now) }
        let csv = "标准词,类型,常听错成,说明\n闻笺,术语,豆苍,产品\n闻笺,术语,文笺,\n会款,术语,汇款,\n"
        let pack = try GlossaryPackIO.read(Data(csv.utf8), fileName: "词包.CSV")
        let report = try store.settings.changeGlossary { try $0.importPack(pack, now: self.now) }
        #expect(report.addedTerms == 2 && report.addedAliases == 2)
        #expect(report.conflicts.map { GlossaryPackIO.conflictText($0) } == ["「汇款」本机指向「回款」，词包里是「会款」"])
        #expect(store.settings.glossary.owner(ofAlias: "汇款")?.canonical == "回款")
        #expect(store.settings.glossary.owner(ofAlias: "汇款")?.aliases.first?.forceReplace == true)
        #expect(GlossaryPackIO.importText(report) == "已导入 2 个词条、2 个常听错成，1 个错写本机已指向别的写法，没有改")

        // Out and back in: the same terms.
        let json = GlossaryPackIO.data(of: store.settings.glossary, as: .json)
        #expect(try GlossaryPackIO.read(json, fileName: "术语与人名.json").entries.map(\.term) == ["回款", "闻笺", "会款"])

        let bad = "标准词,类型,常听错成,说明\n\"闻笺,term,,\n"
        #expect(throws: GlossaryPackError.self) { try GlossaryPackIO.read(Data(bad.utf8), fileName: "a.csv") }
        do {
            _ = try GlossaryPackIO.read(Data(bad.utf8), fileName: "a.csv")
        } catch let error as GlossaryPackError {
            #expect(error.line != nil)
        }
        #expect(throws: GlossaryPackIO.ReadError.notUTF8) { try GlossaryPackIO.read(Data([0xFF, 0xFE, 0x00]), fileName: "a.csv") }
    }

    @Test func autoTermCheckIsOnByDefault() {
        let key = "autoTermCheck"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        #expect(AppSettings().autoTermCheck)
    }
}

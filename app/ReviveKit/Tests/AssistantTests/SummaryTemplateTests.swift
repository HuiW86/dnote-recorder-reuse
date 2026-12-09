import Foundation
import Testing
@testable import Assistant

/// 我的模板 (features.md X26, #218): the template itself, the book that stores and exchanges
/// them, and how they change the summary prompt and the reading of the reply.
struct SummaryTemplateTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func weekly(useWhen: String = "每周一的部门例会") -> SummaryTemplate {
        SummaryTemplate(name: "周报", scene: .meeting, useWhen: useWhen,
                        headings: ["本周进展", "下周计划", "需要支持"], instructions: "每个议题写明负责人", createdAt: t0)
    }

    // MARK: Template

    @Test func copyingASceneKeepsItsHeadings() {
        let copy = SummaryTemplate.copying(.sales, now: t0)
        #expect(copy.name == "销售" && copy.scene == .sales)
        #expect(copy.headings == RecordingScene.sales.headings)
        #expect(copy.useWhen.isEmpty && copy.instructions.isEmpty)
        #expect(copy.createdAt == t0 && copy.updatedAt == t0)
    }

    @Test func cleaningTrimsAndCaps() {
        let messy = SummaryTemplate(name: "  一个非常非常非常非常非常非常长的模板名字\n第二行 ", scene: .memo,
                                    useWhen: "写\n周记时",
                                    headings: [" 甲 ", "", "  "] + (1...12).map { "栏目\($0)" },
                                    instructions: String(repeating: "长", count: 400) + "  ")
        let clean = messy.cleaned()
        #expect(clean.name.count == SummaryTemplate.nameLimit && !clean.name.contains("\n"))
        #expect(clean.useWhen == "写 周记时")
        #expect(clean.headings.first == "甲" && clean.headings.count == SummaryTemplate.maxHeadings)
        #expect(clean.instructions.count == SummaryTemplate.instructionsLimit)
    }

    @Test func aTemplateNeedsANameAndAHeading() {
        #expect(weekly().isUsable)
        #expect(!SummaryTemplate(name: " ", scene: .other, headings: ["要点"]).isUsable)
        #expect(!SummaryTemplate(name: "空", scene: .other, headings: [" ", ""]).isUsable)
    }

    // MARK: Book

    @Test func savingAddsReplacesAndRefuses() {
        var book = SummaryTemplateBook()
        let later = t0.addingTimeInterval(60)
        let added = book.save(weekly(), now: t0)
        #expect(added)
        var edited = book.templates[0]
        edited.headings = ["进展"]
        let replaced = book.save(edited, now: later)
        #expect(replaced)
        #expect(book.templates.count == 1 && book.templates[0].headings == ["进展"])
        #expect(book.templates[0].updatedAt == later)
        let refused = book.save(SummaryTemplate(name: "", scene: .other, headings: ["x"]))
        #expect(!refused)
        #expect(book.templates.count == 1)
    }

    @Test func theBookIsCapped() {
        var book = SummaryTemplateBook()
        for n in 0..<SummaryTemplate.maxTemplates {
            let saved = book.save(SummaryTemplate(name: "模板\(n)", scene: .other, headings: ["要点"]))
            #expect(saved)
        }
        let overflow = book.save(SummaryTemplate(name: "多一个", scene: .other, headings: ["要点"]))
        #expect(!overflow)
        #expect(book.templates.count == SummaryTemplate.maxTemplates)
    }

    @Test func deletingTheDefaultFallsBackToScenes() {
        var book = SummaryTemplateBook()
        let template = weekly()
        book.save(template)
        book.defaultTemplateId = template.id
        #expect(book.defaultTemplate?.name == "周报")
        book.delete(template.id)
        #expect(book.templates.isEmpty && book.defaultTemplateId == nil && book.defaultTemplate == nil)
    }

    @Test func onlyTemplatesThatSayWhenAreCandidates() {
        var book = SummaryTemplateBook()
        book.save(weekly())
        book.save(SummaryTemplate(name: "手动", scene: .other, useWhen: "  ", headings: ["要点"]))
        #expect(book.candidates.map(\.name) == ["周报"])
    }

    @Test func theFileRoundTrips() throws {
        var book = SummaryTemplateBook()
        let template = weekly()
        book.save(template, now: t0)
        book.defaultTemplateId = template.id
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("templates-\(UUID().uuidString)/summary-templates.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(try SummaryTemplateBook.load(from: url) == SummaryTemplateBook())
        try book.write(to: url)
        #expect(try SummaryTemplateBook.load(from: url) == book)
    }

    @Test func badAndNewerFilesAreRefused() throws {
        #expect(throws: SummaryTemplateError.notATemplateFile) {
            try SummaryTemplateBook.decode(Data("{\"hello\": 1}".utf8))
        }
        let glossary = Data(#"{"format": "wenjian-glossary", "version": 1, "templates": []}"#.utf8)
        #expect(throws: SummaryTemplateError.notATemplateFile) { try SummaryTemplateBook.decode(glossary) }
        let newer = Data(#"{"format": "wenjian-summary-templates", "version": 99, "templates": []}"#.utf8)
        #expect(throws: SummaryTemplateError.newerVersion(99)) { try SummaryTemplateBook.decode(newer) }
    }

    @Test func exportLeavesTheDefaultOut() throws {
        var book = SummaryTemplateBook()
        let a = weekly(), b = SummaryTemplate(name: "访谈提纲", scene: .interview, headings: ["问题"])
        book.save(a)
        book.save(b)
        book.defaultTemplateId = a.id
        let all = try SummaryTemplateBook.decode(book.export())
        #expect(all.templates.map(\.name) == ["周报", "访谈提纲"] && all.defaultTemplateId == nil)
        let one = try SummaryTemplateBook.decode(book.export([b.id]))
        #expect(one.templates.map(\.name) == ["访谈提纲"])
    }

    @Test func importAddsNewAndNewerOnly() throws {
        var mine = SummaryTemplateBook()
        let kept = weekly()
        mine.save(kept, now: t0.addingTimeInterval(100))

        var theirs = SummaryTemplateBook()
        var older = kept
        older.headings = ["旧的"]
        theirs.templates = [older,
                            SummaryTemplate(name: "新模板", scene: .lesson, headings: ["知识点"], createdAt: t0),
                            SummaryTemplate(name: "", scene: .other, headings: ["坏的"], createdAt: t0)]
        let firstImport = try mine.importFile(theirs.export())
        #expect(firstImport == 1)
        #expect(mine.templates.map(\.name) == ["周报", "新模板"])
        #expect(mine.templates[0].headings == ["本周进展", "下周计划", "需要支持"])

        var newer = kept
        newer.headings = ["新的"]
        newer.updatedAt = t0.addingTimeInterval(200)
        theirs.templates = [newer]
        let secondImport = try mine.importFile(theirs.export())
        #expect(secondImport == 1)
        #expect(mine.templates[0].headings == ["新的"])
    }

    // MARK: Prompt

    @Test func aPickedTemplateWinsOverTheScene() {
        let prompt = Summarizer.systemPrompt(template: weekly(), profession: "", depth: .standard)
        let base = Summarizer.systemPrompt(fixedScene: .meeting, profession: "", depth: .standard)
        #expect(prompt.hasPrefix(base))
        #expect(prompt.contains("用户指定了自己的模板「周报」"))
        #expect(prompt.contains("sections 只用这些栏目，按这个顺序：本周进展、下周计划、需要支持。"))
        #expect(prompt.contains("用户的补充要求：每个议题写明负责人"))
        #expect(prompt.contains("每一条仍必须能在文字稿里找到出处"))
    }

    @Test func noInstructionsNoInstructionLines() {
        var template = weekly()
        template.instructions = "  "
        let prompt = Summarizer.systemPrompt(template: template, profession: "", depth: .concise)
        #expect(!prompt.contains("补充要求"))
    }

    /// Without candidates, or with a scene fixed, the prompt is the shared one, byte for byte.
    @Test func withoutCandidatesThePromptIsUnchanged() {
        let plain = Summarizer.systemPrompt(fixedScene: nil, profession: "律师", depth: .detailed)
        #expect(Summarizer.systemPrompt(fixedScene: nil, profession: "律师", depth: .detailed, candidates: []) == plain)
        let manualOnly = weekly(useWhen: "")
        #expect(Summarizer.systemPrompt(fixedScene: nil, profession: "律师", depth: .detailed,
                                        candidates: [manualOnly]) == plain)
        let fixed = Summarizer.systemPrompt(fixedScene: .call, profession: "", depth: .standard)
        #expect(Summarizer.systemPrompt(fixedScene: .call, profession: "", depth: .standard,
                                        candidates: [weekly()]) == fixed)
    }

    @Test func candidatesAreListedWithCodes() {
        let other = SummaryTemplate(name: "读书笔记", scene: .lesson, useWhen: "读书会", headings: ["书名", "摘抄"])
        let prompt = Summarizer.systemPrompt(fixedScene: nil, profession: "", depth: .standard,
                                             candidates: [weekly(), other])
        #expect(prompt.contains("- t1（周报）：适用于每周一的部门例会。栏目：本周进展、下周计划、需要支持。补充要求：每个议题写明负责人"))
        #expect(prompt.contains("- t2（读书笔记）：适用于读书会。栏目：书名、摘抄"))
    }

    @Test func candidatesAreCapped() {
        let many = (0..<15).map { SummaryTemplate(name: "模板\($0)", scene: .other, useWhen: "场合\($0)", headings: ["要点"]) }
        let prompt = Summarizer.systemPrompt(fixedScene: nil, profession: "", depth: .standard, candidates: many)
        #expect(prompt.contains("- t\(Summarizer.maxCandidates)（"))
        #expect(!prompt.contains("- t\(Summarizer.maxCandidates + 1)（"))
    }

    // MARK: Reply

    @Test func aCodePicksTheCandidate() throws {
        let other = SummaryTemplate(name: "读书笔记", scene: .lesson, useWhen: "读书会", headings: ["书名"])
        let reply = #"{"scene": "T2", "title": "读书会", "summary": "读完了第三章。"}"#
        let draft = try Summarizer.parse(reply, fixedScene: nil, candidates: [weekly(), other], model: "m")
        #expect(draft.scene == .lesson && draft.templateId == other.id)
    }

    @Test func aSceneCodeStillWorksBesideCandidates() throws {
        let reply = #"{"scene": "call", "summary": "约了周三。"}"#
        let draft = try Summarizer.parse(reply, fixedScene: nil, candidates: [weekly()], model: "m")
        #expect(draft.scene == .call && draft.templateId == nil)
        let unknown = try Summarizer.parse(#"{"scene": "t9", "summary": "s"}"#, fixedScene: nil,
                                           candidates: [weekly()], model: "m")
        #expect(unknown.scene == .other && unknown.templateId == nil)
    }

    @Test func aFixedSceneIgnoresCodes() throws {
        let draft = try Summarizer.parse(#"{"scene": "t1", "summary": "s"}"#, fixedScene: .memo,
                                         candidates: [weekly()], model: "m")
        #expect(draft.scene == .memo && draft.templateId == nil)
    }
}

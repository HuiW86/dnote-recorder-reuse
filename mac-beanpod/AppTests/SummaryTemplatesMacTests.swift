import Assistant
import Foundation
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X26 on the Mac (#237): 我的模板 in the same file format and with the same prompt
/// rules as the iPhone, picked in the same order, plugged into the Mac's Analyzer.
struct SummaryTemplatesMacTests {
    private let weekly = SummaryTemplate(name: "周报", scene: .talk, useWhen: "每周一的部门例会",
                                         headings: ["本周进展", "下周计划"], instructions: "每个议题写明负责人",
                                         createdAt: Date(timeIntervalSince1970: 1_000))
    private let review = SummaryTemplate(name: "评审", scene: .meeting, headings: ["结论"],
                                         createdAt: Date(timeIntervalSince1970: 1_000))

    // MARK: Which template

    @Test func pickOrderFollowsTheIPhone() {
        var book = SummaryTemplateBook(templates: [weekly, review])
        // Nothing fixed, no default: templates that say when to use them are candidates.
        var pick = TemplatePick.choose(picked: nil, sceneLocked: false, book: book)
        #expect(pick.template == nil && pick.candidates.map(\.id) == [weekly.id])
        // A scene the user fixed: no template at all.
        pick = TemplatePick.choose(picked: nil, sceneLocked: true, book: book)
        #expect(pick.template == nil && pick.candidates.isEmpty)
        // The default wins over candidates, but not over a fixed scene.
        book.defaultTemplateId = review.id
        #expect(TemplatePick.choose(picked: nil, sceneLocked: false, book: book).template?.id == review.id)
        #expect(TemplatePick.choose(picked: nil, sceneLocked: true, book: book).template == nil)
        // A template picked for this summary wins over everything.
        pick = TemplatePick.choose(picked: weekly, sceneLocked: true, book: book)
        #expect(pick.template?.id == weekly.id && pick.candidates.isEmpty)
        // An unusable pick (no headings) is ignored.
        var empty = weekly
        empty.headings = [" "]
        #expect(TemplatePick.choose(picked: empty, sceneLocked: false, book: book).template?.id == review.id)
    }

    // MARK: Prompt

    @Test func withoutTemplatesThePromptIsUnchanged() {
        let plain = Analyzer.systemPrompt(profession: .general, fixedScene: nil, depth: .standard)
        let plan = Analyzer.templatePlan(profession: .general, fixedScene: nil, template: nil, candidates: [], depth: .standard)
        #expect(plan.system == plain)
        #expect(plan.fixedScene == nil && plan.candidates.isEmpty && plan.templateId == nil)
    }

    @Test func aPickedTemplateFixesItsSceneAndAppendsTheIPhoneRule() {
        let plan = Analyzer.templatePlan(profession: .general, fixedScene: .meeting, template: weekly,
                                         candidates: [review], depth: .standard)
        let base = Analyzer.systemPrompt(profession: .general, fixedScene: .talk, depth: .standard)
        #expect(plan.system == base + "\n\n" + Summarizer.templateRule(weekly.cleaned()))
        #expect(plan.system.contains("用户指定了自己的模板「周报」"))
        #expect(plan.system.contains("本周进展、下周计划"))
        #expect(plan.system.contains("用户的补充要求：每个议题写明负责人"))
        #expect(plan.fixedScene == .talk)
        #expect(plan.candidates.isEmpty)
        #expect(plan.templateId == weekly.id)
    }

    @Test func candidatesAreOfferedOnlyWhenNothingIsFixed() {
        let open = Analyzer.templatePlan(profession: .general, fixedScene: nil, template: nil,
                                         candidates: [weekly, review], depth: .standard)
        #expect(open.candidates.map(\.id) == [weekly.id])   // 评审 says nowhere when to use it
        #expect(open.system.hasSuffix(Summarizer.candidatesRule([weekly.cleaned()])))
        #expect(open.system.contains("- t1（周报）：适用于每周一的部门例会"))

        let fixed = Analyzer.templatePlan(profession: .general, fixedScene: .meeting, template: nil,
                                          candidates: [weekly], depth: .standard)
        #expect(fixed.candidates.isEmpty)
        #expect(fixed.system == Analyzer.systemPrompt(profession: .general, fixedScene: .meeting, depth: .standard))
    }

    // MARK: Reply

    @Test func aCandidateCodeTakesThatTemplatesScene() throws {
        let reply = #"{"scene":"t1","title":"周会","summary":"定了排期。","sections":[{"heading":"本周进展","items":["上线"]}],"todos":[]}"#
        let analysis = try Analyzer.parse(reply, fixedScene: nil, candidates: [weekly], source: "fixture")
        #expect(analysis.scene == .talk)
        #expect(analysis.templateId == weekly.id)

        let unknown = try Analyzer.parse(reply.replacingOccurrences(of: "t1", with: "t2"),
                                         fixedScene: nil, candidates: [weekly], source: "fixture")
        #expect(unknown.scene == .other && unknown.templateId == nil)

        // A fixed scene ignores the code, as on the iPhone.
        let fixed = try Analyzer.parse(reply, fixedScene: .meeting, candidates: [weekly], source: "fixture")
        #expect(fixed.scene == .meeting && fixed.templateId == nil)
    }

    @Test func everyTemplateSceneMapsToTheMacScene() {
        for scene in RecordingScene.allCases {
            let template = SummaryTemplate.copying(scene)
            #expect(RevivePodApp.Scene(template: template).rawValue == scene.rawValue)
            #expect(RevivePodApp.Scene(template: template).headings == template.headings)
        }
    }

    // MARK: Store

    @MainActor @Test func storeSavesSetsDefaultAndUsesAPickOnce() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("templates-\(UUID().uuidString)").appendingPathComponent(MacSummaryTemplates.fileName)
        let store = MacSummaryTemplates(fileURL: url)
        #expect(store.save(weekly) && store.save(review))
        #expect(store.setDefault(review.id))
        #expect(!store.save(SummaryTemplate(name: "", scene: .other, headings: ["x"])))

        // Read back from the file.
        let reopened = MacSummaryTemplates(fileURL: url)
        #expect(reopened.templates.map(\.name) == ["周报", "评审"])
        #expect(reopened.defaultTemplate?.id == review.id)

        // A pick is used once, then the default applies again.
        reopened.pick(weekly, for: 9)
        #expect(reopened.take(for: 9, sceneLocked: false).template?.id == weekly.id)
        #expect(reopened.take(for: 9, sceneLocked: false).template?.id == review.id)

        // Deleting the default goes back to automatic.
        #expect(reopened.delete(review.id))
        #expect(reopened.defaultTemplate == nil)
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    @MainActor @Test func exportsAndImportsTheIPhoneFileFormat() throws {
        let mac = MacSummaryTemplates(fileURL: nil)
        mac.save(weekly)
        mac.setDefault(weekly.id)
        let data = try mac.exportData()
        let file = try SummaryTemplateBook.decode(data)
        #expect(file.format == SummaryTemplateBook.formatName)
        #expect(file.defaultTemplateId == nil)   // the default never travels

        let other = MacSummaryTemplates(fileURL: nil)
        #expect(try other.importData(data) == 1)
        #expect(try other.importData(data) == 0)   // same copy again: nothing new
        #expect(other.templates.first?.headings == ["本周进展", "下周计划"])
        var refused: SummaryTemplateError?
        do { _ = try other.importData(Data("{}".utf8)) } catch { refused = error as? SummaryTemplateError }
        #expect(refused == .notATemplateFile)
        #expect(other.templates.count == 1)
    }

    @MainActor @Test func aDamagedFileIsNeverOverwritten() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("templates-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(MacSummaryTemplates.fileName)
        try Data("not json".utf8).write(to: url)
        let store = MacSummaryTemplates(fileURL: url)
        #expect(store.loadFailed)
        #expect(!store.save(weekly))
        #expect(try Data(contentsOf: url) == Data("not json".utf8))
        try? FileManager.default.removeItem(at: dir)
    }
}

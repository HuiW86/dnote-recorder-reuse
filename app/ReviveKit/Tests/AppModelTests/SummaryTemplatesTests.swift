import Assistant
import Foundation
import Testing
@testable import AppModel

/// 我的模板 on this device (features.md X26): the file it keeps, the default, what a summary
/// nobody picked a template for uses, and a damaged file that must not be overwritten.
@MainActor
struct SummaryTemplatesTests {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("templates-\(UUID().uuidString)", isDirectory: true)
    }

    private func weekly(useWhen: String = "每周一的部门例会") -> SummaryTemplate {
        SummaryTemplate(name: "周报", scene: .meeting, useWhen: useWhen, headings: ["本周进展", "下周计划"], createdAt: t0)
    }

    @Test func savesToItsFileAndReadsItBack() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = SummaryTemplates.fileURL(in: dir)
        let templates = SummaryTemplates(fileURL: url, now: { self.t0 })
        let template = weekly()
        let saved = templates.save(template)
        #expect(saved)
        let defaulted = templates.setDefault(template.id)
        #expect(defaulted)

        let reopened = SummaryTemplates(fileURL: url)
        #expect(!reopened.loadFailed)
        #expect(reopened.templates.map(\.name) == ["周报"])
        #expect(reopened.defaultTemplate?.id == template.id)
    }

    @Test func automaticUsesTheDefaultOrElseTheCandidates() {
        let templates = SummaryTemplates(fileURL: nil)
        #expect(templates.automatic.template == nil && templates.automatic.candidates.isEmpty)
        let auto = weekly()
        let manual = SummaryTemplate(name: "手动", scene: .memo, headings: ["想法"])
        templates.save(auto)
        templates.save(manual)
        #expect(templates.automatic.template == nil)
        #expect(templates.automatic.candidates.map(\.id) == [auto.id])

        templates.setDefault(manual.id)
        #expect(templates.automatic.template?.id == manual.id && templates.automatic.candidates.isEmpty)

        // A default that is not in the book is not kept.
        templates.setDefault(UUID())
        #expect(templates.defaultTemplate == nil)
    }

    @Test func deletingTheDefaultGoesBackToScenes() {
        let templates = SummaryTemplates(fileURL: nil)
        let template = weekly()
        templates.save(template)
        templates.setDefault(template.id)
        templates.delete(template.id)
        #expect(templates.templates.isEmpty && templates.defaultTemplate == nil)
    }

    @Test func importAndExportGoThroughTheFile() throws {
        let source = SummaryTemplates(fileURL: nil)
        source.save(weekly())
        let data = try source.exportData()

        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = SummaryTemplates(fileURL: SummaryTemplates.fileURL(in: dir))
        let added = try target.importData(data)
        #expect(added == 1)
        let again = try target.importData(data)
        #expect(again == 0)
        #expect(SummaryTemplates(fileURL: SummaryTemplates.fileURL(in: dir)).templates.count == 1)
    }

    /// A file that cannot be read is left as it is: nothing is saved over it.
    @Test func aDamagedFileIsNotOverwritten() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = SummaryTemplates.fileURL(in: dir)
        let junk = Data("not json".utf8)
        try junk.write(to: url)

        let templates = SummaryTemplates(fileURL: url)
        #expect(templates.loadFailed)
        let saved = templates.save(weekly())
        #expect(!saved)
        #expect(templates.templates.isEmpty)
        #expect(try Data(contentsOf: url) == junk)
    }

    @Test func draftsCopyAScene() {
        let templates = SummaryTemplates(fileURL: nil, now: { self.t0 })
        let copy = templates.draft(from: .sales)
        #expect(copy.name == "销售" && copy.headings == RecordingScene.sales.headings && copy.createdAt == t0)
        let blank = templates.draft(from: nil)
        #expect(blank.name.isEmpty && !blank.isUsable)
    }
}

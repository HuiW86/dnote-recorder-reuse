import Assistant
import Foundation
import Observation

// 我的模板 on the Mac (features.md X26, #237): the same `SummaryTemplateBook` file format and the
// same prompt rules as the iPhone (Assistant.SummaryTemplate, Summarizer.templateRule /
// candidatesRule), plugged into mac-beanpod's own Analyzer. Not a device function: nothing here
// touches a card; the prompt goes out only through the analysis model the user configured.

extension Scene {
    /// The Mac scene a template stands for. Both enums use the same codes (meeting, talk…).
    nonisolated init(template: SummaryTemplate) {
        self = Scene(rawValue: template.scene.rawValue) ?? .other
    }
}

extension RecordingScene {
    /// The name shown on screen: ReviveKit's `name` is the Chinese prompt word, not localized.
    var displayName: String { (Scene(rawValue: rawValue) ?? .other).name }
}

extension SummaryTemplateError {
    /// ReviveKit's `errorDescription` is Chinese only; the Mac shows these through its own catalog.
    var macDescription: String {
        switch self {
        case .notATemplateFile: String(localized: "这不是闻笺的模板文件。")
        case .newerVersion: String(localized: "这个模板文件来自更新的闻笺，请先升级。")
        }
    }
}

/// Which template a summary uses (same order as the iPhone's RecordingDetailModel / AutoProcessor):
/// a template the user just picked; else none when the user fixed a built-in scene; else the
/// default template; else the templates the model may pick on its own.
nonisolated enum TemplatePick {
    static func choose(picked: SummaryTemplate?, sceneLocked: Bool,
                       book: SummaryTemplateBook) -> (template: SummaryTemplate?, candidates: [SummaryTemplate]) {
        if let picked, picked.isUsable { return (picked, []) }
        if sceneLocked { return (nil, []) }
        if let chosen = book.defaultTemplate, chosen.isUsable { return (chosen, []) }
        return (nil, book.candidates)
    }
}

/// The prompt and parse inputs for one summary.
nonisolated struct TemplatePlan: Sendable {
    var system: String
    /// What `Analyzer.parse` fixes the scene to.
    var fixedScene: Scene?
    /// The t1, t2… listed in `system`, in order.
    var candidates: [SummaryTemplate]
    /// Set when a template was given: the summary followed it.
    var templateId: UUID?
}

extension Analyzer {
    /// A picked template: its scene's prompt plus the iPhone's template rule, appended last.
    /// Candidates (only when nothing is fixed): the auto-scene prompt plus the iPhone's candidate list.
    /// Neither: exactly `systemPrompt(profession:fixedScene:depth:)`.
    nonisolated static func templatePlan(profession: Profession, fixedScene: Scene?, template: SummaryTemplate?,
                             candidates: [SummaryTemplate], depth: SummaryDetail.Depth) -> TemplatePlan {
        if let template = template?.cleaned(), template.isUsable {
            let scene = Scene(template: template)
            let system = systemPrompt(profession: profession, fixedScene: scene, depth: depth)
                + "\n\n" + Summarizer.templateRule(template)
            return TemplatePlan(system: system, fixedScene: scene, candidates: [], templateId: template.id)
        }
        let picks = fixedScene == nil ? Summarizer.usableCandidates(candidates) : []
        var system = systemPrompt(profession: profession, fixedScene: fixedScene, depth: depth)
        if !picks.isEmpty { system += "\n\n" + Summarizer.candidatesRule(picks) }
        return TemplatePlan(system: system, fixedScene: fixedScene, candidates: picks, templateId: nil)
    }
}

/// 我的模板 on this Mac: the book in `summary-templates.json` next to the recordings folder, as the
/// iPhone keeps it next to its library (prd.md §5.18). Mirrors ReviveKit's AppModel.SummaryTemplates,
/// which mac-beanpod may not import (scripts/check-m1-rules.sh).
@MainActor
@Observable
final class MacSummaryTemplates {
    static let fileName = "summary-templates.json"

    /// The app's book: Application Support/RevivePod (or RevivePod/Demo in the -demo mode).
    static let shared: MacSummaryTemplates = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent(BeanStore.demo ? "RevivePod/Demo" : "RevivePod", isDirectory: true)
        return MacSummaryTemplates(fileURL: dir.appendingPathComponent(fileName))
    }()

    private(set) var book: SummaryTemplateBook
    /// The file could not be read: saving is refused, so a damaged file is not replaced by an empty book.
    private(set) var loadFailed: Bool

    /// A template the user picked for one recording's next summary (「用模板重新整理」); taken once.
    @ObservationIgnored private var picked: [UInt32: SummaryTemplate] = [:]
    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let now: () -> Date

    /// `fileURL` nil keeps the book in memory only (tests).
    init(fileURL: URL?, now: @escaping () -> Date = Date.init) {
        self.fileURL = fileURL
        self.now = now
        if let fileURL {
            do {
                book = try SummaryTemplateBook.load(from: fileURL)
                loadFailed = false
            } catch {
                book = SummaryTemplateBook()
                loadFailed = true
            }
        } else {
            book = SummaryTemplateBook()
            loadFailed = false
        }
    }

    var templates: [SummaryTemplate] { book.templates }
    var defaultTemplate: SummaryTemplate? { book.defaultTemplate }

    @discardableResult
    func save(_ template: SummaryTemplate) -> Bool {
        var next = book
        guard next.save(template, now: now()) else { return false }
        return commit(next)
    }

    @discardableResult
    func delete(_ id: UUID) -> Bool {
        var next = book
        next.delete(id)
        return commit(next)
    }

    /// nil goes back to the built-in scenes.
    @discardableResult
    func setDefault(_ id: UUID?) -> Bool {
        var next = book
        next.defaultTemplateId = id.flatMap { id in book.templates.contains { $0.id == id } ? id : nil }
        return commit(next)
    }

    func exportData(_ ids: Set<UUID>? = nil) throws -> Data { try book.export(ids) }

    /// Merges an exported file (from this Mac or the iPhone); returns how many were added or replaced.
    func importData(_ data: Data) throws -> Int {
        var next = book
        let count = try next.importFile(data)
        guard count > 0 else { return 0 }
        guard commit(next) else { throw SummaryTemplatesMacError.notSaved }
        return count
    }

    /// A blank template, or one copied from a built-in scene, for 「新建模板」.
    func draft(from scene: RecordingScene?) -> SummaryTemplate {
        if let scene {
            var copy = SummaryTemplate.copying(scene, now: now())
            copy.name = scene.displayName
            return copy
        }
        return SummaryTemplate(name: "", scene: .other, headings: [""], createdAt: now())
    }

    func pick(_ template: SummaryTemplate, for id: UInt32) { picked[id] = template }

    /// What the summary of `id` uses now; a picked template is used up by this call.
    func take(for id: UInt32, sceneLocked: Bool) -> (template: SummaryTemplate?, candidates: [SummaryTemplate]) {
        let once = picked.removeValue(forKey: id)
        return TemplatePick.choose(picked: once, sceneLocked: sceneLocked, book: book)
    }

    private func commit(_ next: SummaryTemplateBook) -> Bool {
        guard !loadFailed else { return false }
        if let fileURL {
            do { try next.write(to: fileURL) } catch { return false }
        }
        book = next
        return true
    }
}

enum SummaryTemplatesMacError: Error, LocalizedError {
    case notSaved
    var errorDescription: String? { String(localized: "模板没有存上，请重试。") }
}

extension BeanStore {
    /// 「用模板重新整理纪要」: the next summary of this recording follows `template`. Like
    /// 「重新整理纪要」, an explicit request, so it runs even for card recordings. The template
    /// replaces a scene the user fixed earlier: later summaries go back to the default or candidates.
    func summarize(_ id: UInt32, with template: SummaryTemplate) {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].downloaded,
              recordings[i].transcript != nil, stages[id] == nil else { return }
        if recordings[i].sceneLocked {
            recordings[i].sceneLocked = false
            saveLibrary()
        }
        MacSummaryTemplates.shared.pick(template, for: id)
        process(id)
    }
}

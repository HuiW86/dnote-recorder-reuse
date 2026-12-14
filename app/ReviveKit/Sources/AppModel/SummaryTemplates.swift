import Assistant
import Foundation
import Observation

/// 我的模板 on this device (features.md X26, #218): the book in its JSON file next to the
/// library (prd.md §5.18), for the settings page, the recording page's 「用模板生成纪要」 and
/// 录完自动整理. Not a device function: nothing here touches the card or the network.
@MainActor
@Observable
public final class SummaryTemplates {
    public private(set) var book: SummaryTemplateBook
    /// Set when the file could not be read; the page says so and saving is refused, so a
    /// damaged file is not overwritten with an empty book.
    public private(set) var loadFailed: Bool

    @ObservationIgnored private let fileURL: URL?
    @ObservationIgnored private let now: () -> Date

    /// The file the app keeps next to the library folder.
    public static func fileURL(in folder: URL) -> URL {
        folder.appendingPathComponent("summary-templates.json")
    }

    /// `fileURL` nil keeps the book in memory only (tests, previews).
    public init(fileURL: URL?, now: @escaping () -> Date = Date.init) {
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

    public var templates: [SummaryTemplate] { book.templates }
    public var defaultTemplate: SummaryTemplate? { book.defaultTemplate }

    /// What a summary nobody picked a template for uses: the default template, or else the
    /// templates the model may pick on its own.
    public var automatic: (template: SummaryTemplate?, candidates: [SummaryTemplate]) {
        if let chosen = book.defaultTemplate { return (chosen, []) }
        return (nil, book.candidates)
    }

    /// Saves a new or edited template. False when it has no name or heading, the book is full,
    /// or the file cannot be written; the book is then as before.
    @discardableResult
    public func save(_ template: SummaryTemplate) -> Bool {
        var next = book
        guard next.save(template, now: now()) else { return false }
        return commit(next)
    }

    @discardableResult
    public func delete(_ id: UUID) -> Bool {
        var next = book
        next.delete(id)
        return commit(next)
    }

    /// nil goes back to the built-in scenes.
    @discardableResult
    public func setDefault(_ id: UUID?) -> Bool {
        let known = id.flatMap { id in book.templates.contains { $0.id == id } ? id : nil }
        var next = book
        next.defaultTemplateId = known
        return commit(next)
    }

    /// The file 导出 shares: the given templates, all when nil.
    public func exportData(_ ids: Set<UUID>? = nil) throws -> Data {
        try book.export(ids)
    }

    /// Merges an exported file in (prd.md §5.18); returns how many were added or replaced.
    public func importData(_ data: Data) throws -> Int {
        var next = book
        let count = try next.importFile(data)
        guard count > 0 else { return 0 }
        guard commit(next) else { throw SummaryTemplatesError.notSaved }
        return count
    }

    /// Empty fields copied from a scene, for 「新建模板」.
    public func draft(from scene: RecordingScene?) -> SummaryTemplate {
        if let scene { return SummaryTemplate.copying(scene, now: now()) }
        return SummaryTemplate(name: "", scene: .other, headings: [""], createdAt: now())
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

public enum SummaryTemplatesError: Error, LocalizedError {
    case notSaved

    public var errorDescription: String? { "模板没有存上，请重试。" }
}

// The user's own summary templates (features.md X26, #218): the headed sections a summary has,
// what else to keep in mind, and when to pick the template on its own. They live on this device
// only, as a JSON file the app keeps next to the library; the same format is what 导出 writes and
// 导入 reads (prd.md §5.18). Only Foundation, so the Linux tests cover it.

import Foundation

/// One template of 我的模板.
public struct SummaryTemplate: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    /// Shown in pickers and told to the model, such as "周报".
    public var name: String
    /// The built-in scene it stands for: the code stored in `Summary.scene`, and the scene the
    /// keyword fallback and the backend see.
    public var scene: RecordingScene
    /// When the model may pick this template on its own (自动判断场景), such as "每周一的部门例会".
    /// Empty: only when the user picks it.
    public var useWhen: String
    /// The section headings, in order.
    public var headings: [String]
    /// Anything else the summary should do, such as "每个议题写明负责人". Empty for none.
    public var instructions: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), name: String, scene: RecordingScene, useWhen: String = "",
                headings: [String], instructions: String = "", createdAt: Date = Date(), updatedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.scene = scene
        self.useWhen = useWhen
        self.headings = headings
        self.instructions = instructions
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// A new template copied from a built-in scene (复制后修改): its name, definition and headings.
    public static func copying(_ scene: RecordingScene, now: Date = Date()) -> SummaryTemplate {
        SummaryTemplate(name: scene.name, scene: scene, useWhen: "", headings: scene.headings,
                        instructions: "", createdAt: now)
    }

    // MARK: Limits

    public static let nameLimit = 16
    public static let useWhenLimit = 60
    public static let headingLimit = 20
    public static let maxHeadings = 8
    public static let instructionsLimit = 300
    /// Most templates kept; an import past it keeps the first ones.
    public static let maxTemplates = 50

    /// Trimmed, empty headings dropped, every field cut to its limit, line breaks in one-line
    /// fields turned into spaces. What the editor saves and what an import keeps.
    public func cleaned() -> SummaryTemplate {
        var copy = self
        copy.name = Self.line(name, limit: Self.nameLimit)
        copy.useWhen = Self.line(useWhen, limit: Self.useWhenLimit)
        copy.headings = Array(headings.map { Self.line($0, limit: Self.headingLimit) }
            .filter { !$0.isEmpty }
            .prefix(Self.maxHeadings))
        copy.instructions = String(instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(Self.instructionsLimit))
        return copy
    }

    /// Can be saved and used: a name and at least one heading, once cleaned.
    public var isUsable: Bool {
        let clean = cleaned()
        return !clean.name.isEmpty && !clean.headings.isEmpty
    }

    private static func line(_ text: String, limit: Int) -> String {
        let flat = text.components(separatedBy: .newlines).joined(separator: " ")
        return String(flat.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
    }
}

/// 我的模板 as stored on this device, and the file 导出 writes.
public struct SummaryTemplateBook: Codable, Equatable, Sendable {
    /// Format version; a file with a larger one is refused rather than half read.
    public static let currentVersion = 1
    /// What the file is, so a glossary pack or any other JSON is told apart (prd.md §5.18).
    public static let formatName = "wenjian-summary-templates"

    public var format: String
    public var version: Int
    public var templates: [SummaryTemplate]
    /// The template a summary uses when the user picks none. Nil: the built-in scenes as before.
    /// Never written into an export.
    public var defaultTemplateId: UUID?

    public init(templates: [SummaryTemplate] = [], defaultTemplateId: UUID? = nil) {
        self.format = Self.formatName
        self.version = Self.currentVersion
        self.templates = templates
        self.defaultTemplateId = defaultTemplateId
    }

    public var defaultTemplate: SummaryTemplate? {
        defaultTemplateId.flatMap { id in templates.first { $0.id == id } }
    }

    /// Templates the model may pick on its own: those that say when to use them.
    public var candidates: [SummaryTemplate] {
        templates.filter { !$0.useWhen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Adds or replaces (same id) a template, cleaned. False, and nothing changes, when it is not
    /// usable or the book is full.
    @discardableResult
    public mutating func save(_ template: SummaryTemplate, now: Date = Date()) -> Bool {
        var clean = template.cleaned()
        guard clean.isUsable else { return false }
        clean.updatedAt = now
        if let i = templates.firstIndex(where: { $0.id == clean.id }) {
            templates[i] = clean
            return true
        }
        guard templates.count < SummaryTemplate.maxTemplates else { return false }
        templates.append(clean)
        return true
    }

    /// Removes a template; the default falls back to the built-in scenes when it was this one.
    /// Summaries already written with it are not touched.
    public mutating func delete(_ id: UUID) {
        templates.removeAll { $0.id == id }
        if defaultTemplateId == id { defaultTemplateId = nil }
    }

    // MARK: File

    /// The book in a file; an empty book when there is no file yet.
    public static func load(from url: URL) throws -> SummaryTemplateBook {
        guard FileManager.default.fileExists(atPath: url.path) else { return SummaryTemplateBook() }
        return try decode(Data(contentsOf: url))
    }

    /// Written atomically, so a crash leaves the old file or the new one.
    public func write(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded().write(to: url, options: .atomic)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SummaryTemplateBook {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let book: SummaryTemplateBook
        do {
            book = try decoder.decode(SummaryTemplateBook.self, from: data)
        } catch {
            throw SummaryTemplateError.notATemplateFile
        }
        guard book.format == formatName else { throw SummaryTemplateError.notATemplateFile }
        guard book.version <= currentVersion else { throw SummaryTemplateError.newerVersion(book.version) }
        return book
    }

    // MARK: Export and import

    /// The file 导出 writes: the given templates (all when nil), without the default.
    public func export(_ ids: Set<UUID>? = nil) throws -> Data {
        let chosen = ids.map { ids in templates.filter { ids.contains($0.id) } } ?? templates
        return try SummaryTemplateBook(templates: chosen).encoded()
    }

    /// Reads an exported file into this book: a template with an id already here replaces it
    /// when the file's copy is newer; others are added while there is room. Unusable ones are
    /// skipped. Returns how many were added or replaced. The default is never changed.
    @discardableResult
    public mutating func importFile(_ data: Data) throws -> Int {
        let incoming = try Self.decode(data)
        var changed = 0
        for template in incoming.templates {
            let clean = template.cleaned()
            guard clean.isUsable else { continue }
            if let i = templates.firstIndex(where: { $0.id == clean.id }) {
                guard clean.updatedAt > templates[i].updatedAt else { continue }
                templates[i] = clean
                changed += 1
            } else if templates.count < SummaryTemplate.maxTemplates {
                templates.append(clean)
                changed += 1
            }
        }
        return changed
    }
}

public enum SummaryTemplateError: Error, Equatable, LocalizedError {
    case notATemplateFile
    case newerVersion(Int)

    public var errorDescription: String? {
        switch self {
        case .notATemplateFile: "这不是闻笺的模板文件。"
        case .newerVersion: "这个模板文件来自更新的闻笺，请先升级。"
        }
    }
}

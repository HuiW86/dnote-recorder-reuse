import Foundation
import Glossary
import Library
import Observation

/// 术语与人名 in settings (X23, prd.md §5.15, §5.17; product-spec.md P09): every term with where
/// it came from and its 「ASR 热词提示」 switch, every misheard form with its own 「强制替换」
/// switch, adding by hand, and glossary packs in and out (JSON, CSV). Replaces the 纠错词库 list.
/// Local only; the iPhone and ReviveMac pages share it.
@MainActor
@Observable
public final class CorrectionsModel {
    /// Newest change first; ties keep the glossary's order.
    public private(set) var terms: [GlossaryTerm] = []
    public var toast: Toast?
    /// Misheard forms in the last imported pack that this device points at another term: left
    /// as they are and listed for the user (prd.md §5.15 导入词包时不移动).
    public var conflicts: [PackImport.Conflict] = []
    /// Why the last pack could not be read, with the line for a CSV («第 3 行：类型应为 人名 或 术语»).
    public var importError: String?

    @ObservationIgnored private let library: RecordingLibrary
    @ObservationIgnored private let now: () -> Date

    public init(library: RecordingLibrary, now: @escaping () -> Date = Date.init) {
        self.library = library
        self.now = now
        reload()
    }

    public static let emptyText = "还没有常用术语和人名。核对文字稿里的标黄词，或点击右上角手动添加，以后转写会更准。"
    public static let hintFooter = "打开「ASR 热词提示」的词，转写时会提示给识别引擎。打开「强制替换」的常听错成，转写后会直接换成标准写法；其余只作提示和候选，不会自动替换。已经有的文字稿不变。"

    public func reload() {
        let glossary = (try? library.glossary()) ?? Glossary()
        terms = Self.ordered(glossary)
    }

    static func ordered(_ glossary: Glossary) -> [GlossaryTerm] {
        glossary.terms.enumerated()
            .sorted { ($0.element.updatedAt, $1.offset) > ($1.element.updatedAt, $0.offset) }
            .map(\.element)
    }

    /// 来源 shown on each term.
    public static func sourceLabel(_ source: EntrySource) -> String {
        switch source {
        case .learned: "自动学到"
        case .manual: "手动添加"
        case .imported: "导入"
        case .legacy: "旧词库"
        }
    }

    public static func kindLabel(_ kind: TermKind) -> String {
        kind == .person ? "人名" : "术语"
    }

    // MARK: switches and deleting

    public func setASRHint(_ on: Bool, term: GlossaryTerm) {
        change("保存失败，请重试") { try $0.update(canonical: term.canonical, asrHint: on, now: now()) }
    }

    public func setForceReplace(_ on: Bool, alias: String) {
        change("保存失败，请重试") { try $0.setForceReplace(on, alias: alias, now: now()) }
    }

    public func deleteAlias(_ alias: String) {
        change("删除失败，请重试") { $0.removeAlias(alias, now: now()) }
    }

    public func deleteTerm(_ term: GlossaryTerm) {
        change("删除失败，请重试") { $0.removeTerm(canonical: term.canonical) }
    }

    // MARK: adding by hand

    /// Terms that differ from `canonical` only in case or width (prd.md §5.15): the page asks
    /// before adding a near duplicate, it never merges on its own.
    public func similarTerms(to canonical: String) -> [GlossaryTerm] {
        let trimmed = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        return ((try? library.glossary()) ?? Glossary()).similar(to: trimmed)
    }

    /// Adds a term by hand with its misheard forms (one per line or separated by 、，,), each
    /// force-replaced when `forceReplace` is on. To an existing term the new forms are added; a
    /// form that belongs to another term is pointed here with its switch kept (an explicit edit,
    /// prd.md §5.15). Returns false, with a toast, when nothing could be stored.
    @discardableResult
    public func addTerm(canonical: String, kind: TermKind, note: String = "", misheard: String = "",
                        forceReplace: Bool = false) -> Bool {
        let canonical = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !canonical.isEmpty else {
            toast = Toast("请填写标准写法")
            return false
        }
        let forms = Self.forms(misheard).filter { !sameScalars($0, canonical) }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let added = change("保存失败，请重试") { glossary in
            let at = now()
            if glossary.term(canonical: canonical) == nil {
                try glossary.addTerm(canonical: canonical, kind: kind, note: trimmedNote.isEmpty ? nil : trimmedNote,
                                     source: .manual, now: at)
            } else {
                // An empty note leaves the term's note as it is.
                let noteChange: String?? = trimmedNote.isEmpty ? .none : .some(trimmedNote)
                try glossary.update(canonical: canonical, kind: kind, note: noteChange, now: at)
            }
            for form in forms {
                if glossary.owner(ofAlias: form) != nil {
                    try glossary.retarget(alias: form, to: canonical, now: at)
                } else {
                    try glossary.addAlias(form, to: canonical, source: .manual, forceReplace: forceReplace, now: at)
                }
            }
        }
        if added { toast = Toast("已添加「\(canonical)」") }
        return added
    }

    /// Misheard forms typed in one field: split on new lines and 、，, ; trimmed, empty ones and
    /// repeats dropped.
    static func forms(_ text: String) -> [String] {
        var list: [String] = []
        for part in text.components(separatedBy: CharacterSet(charactersIn: "\n、，,")) {
            let form = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !form.isEmpty, !list.contains(where: { sameScalars($0, form) }) { list.append(form) }
        }
        return list
    }

    // MARK: packs (prd.md §5.17)

    public enum PackFormat: String, CaseIterable, Identifiable, Sendable {
        case json, csv
        public var id: String { rawValue }
        public var title: String { self == .json ? "JSON 词包" : "CSV 表格" }
    }

    /// Reads a pack (CSV when the file name ends in .csv, JSON otherwise) and merges it: new
    /// terms and forms are added, nothing on this device changes, its switches included. Forms
    /// this device points elsewhere are listed in `conflicts`. A pack that cannot be read changes
    /// nothing and says why in `importError`.
    @discardableResult
    public func importPack(_ data: Data, fileName: String) -> PackImport? {
        importError = nil
        conflicts = []
        let pack: GlossaryPack
        do {
            if fileName.lowercased().hasSuffix(".csv") {
                guard let text = String(data: data, encoding: .utf8) else {
                    importError = "不是 UTF-8 编码的 CSV 文件"
                    return nil
                }
                pack = try GlossaryPack.parseCSV(text)
            } else {
                pack = try GlossaryPack.parseJSON(data)
            }
        } catch let error as GlossaryPackError {
            importError = error.description
            return nil
        } catch {
            importError = "读不了这个文件"
            return nil
        }
        do {
            let report = try library.updateGlossary { try $0.importPack(pack, now: now()) }
            conflicts = report.conflicts
            reload()
            toast = Toast(Self.importText(report))
            return report
        } catch {
            importError = "导入失败，词库没有改动"
            return nil
        }
    }

    static func importText(_ report: PackImport) -> String {
        var text = "已导入 \(report.addedTerms) 个词条、\(report.addedAliases) 个常听错成"
        if !report.conflicts.isEmpty { text += "，\(report.conflicts.count) 个错写本机已指向别的写法，没有改" }
        return text
    }

    /// Writes the glossary as a pack into a temporary folder, for the share sheet or a save
    /// panel. Counts, sources and switches are not in it (prd.md §5.17).
    public func exportPack(_ format: PackFormat) throws -> URL {
        let glossary = try library.glossary()
        let pack = GlossaryPack(name: "闻笺术语与人名", glossary: glossary)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-export", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("术语与人名.\(format.rawValue)")
        switch format {
        case .json: try pack.json().write(to: url, options: .atomic)
        case .csv: try Data(pack.csv().utf8).write(to: url, options: .atomic)
        }
        return url
    }

    // MARK: -

    /// Applies `edit` in one transaction and reloads; a failure stores nothing and shows `failure`.
    @discardableResult
    private func change(_ failure: String, _ edit: (inout Glossary) throws -> Void) -> Bool {
        do {
            try library.updateGlossary(edit)
            reload()
            return true
        } catch {
            toast = Toast(failure)
            return false
        }
    }
}

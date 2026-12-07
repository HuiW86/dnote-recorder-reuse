import Foundation

/// A glossary pack (prd.md §5.17): how a team shares its glossary as a file, without a server.
/// It carries terms, kinds, misheard forms and notes; never counts, sources or switches.
public struct GlossaryPack: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var term: String
        public var kind: TermKind
        public var misheardAs: [String]
        public var note: String?

        public init(term: String, kind: TermKind, misheardAs: [String] = [], note: String? = nil) {
            self.term = term
            self.kind = kind
            self.misheardAs = misheardAs
            self.note = note
        }
    }

    public static let format = "wenjian-glossary"
    public static let version = 1
    public static let csvHeader = ["标准词", "类型", "常听错成", "说明"]

    public var name: String?
    public var entries: [Entry]

    public init(name: String? = nil, entries: [Entry]) {
        self.name = name
        self.entries = entries
    }

    /// The pack of a glossary, terms in their order.
    public init(name: String? = nil, glossary: Glossary) {
        self.init(name: name, entries: glossary.terms.map {
            Entry(term: $0.canonical, kind: $0.kind, misheardAs: $0.aliases.map(\.text), note: $0.note)
        })
    }

    // MARK: JSON

    /// `{"format": "wenjian-glossary", "version": 1, "name": …, "terms": [{term, type, misheardAs, note}]}`.
    /// Entries with the same term are merged.
    public static func parseJSON(_ data: Data) throws -> GlossaryPack {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw GlossaryPackError(line: nil, message: "不是有效的 JSON")
        }
        guard let root = object as? [String: Any], root["format"] as? String == format else {
            throw GlossaryPackError(line: nil, message: "不是闻笺词包（format 应为 \(format)）")
        }
        // A missing version reads as 1. JSONDecoder, unlike JSONSerialization, tells true from 1.
        struct Version: Decodable { let version: Int? }
        let version = try? JSONDecoder().decode(Version.self, from: data)
        if root["version"] != nil, version?.version != Self.version {
            throw GlossaryPackError(line: nil, message: "不支持的词包版本 \(root["version"]!)")
        }
        guard let items = root["terms"] as? [Any] else {
            throw GlossaryPackError(line: nil, message: "缺少 terms 数组")
        }
        var entries: [Entry] = []
        for (n, item) in items.enumerated() {
            let where_ = "第 \(n + 1) 个词条"
            guard let item = item as? [String: Any], let term = item["term"] as? String, !term.isEmpty else {
                throw GlossaryPackError(line: nil, message: "\(where_)缺少 term")
            }
            guard let type = item["type"] as? String, let kind = TermKind(rawValue: type) else {
                throw GlossaryPackError(line: nil, message: "\(where_)的 type 应为 person 或 term")
            }
            let rawAliases = item["misheardAs"] ?? [String]()
            guard let aliases = rawAliases as? [String] else {
                throw GlossaryPackError(line: nil, message: "\(where_)的 misheardAs 应为字符串数组")
            }
            if let note = item["note"], !(note is String) {
                throw GlossaryPackError(line: nil, message: "\(where_)的 note 应为字符串")
            }
            merge(Entry(term: term, kind: kind, misheardAs: aliases, note: item["note"] as? String), into: &entries)
        }
        if let name = root["name"], !(name is String) {
            throw GlossaryPackError(line: nil, message: "name 应为字符串")
        }
        return GlossaryPack(name: root["name"] as? String, entries: entries)
    }

    public func json() -> Data {
        struct File: Encodable {
            let format: String
            let version: Int
            let name: String?
            let terms: [Term]
        }
        struct Term: Encodable {
            let term: String
            let type: String
            let misheardAs: [String]
            let note: String?
        }
        let file = File(format: Self.format, version: Self.version, name: name, terms: entries.map {
            Term(term: $0.term, type: $0.kind.rawValue, misheardAs: $0.misheardAs, note: $0.note)
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try! encoder.encode(file)
    }

    // MARK: CSV

    /// RFC 4180, UTF-8 (a BOM is skipped). Header `标准词,类型,常听错成,说明` (说明 may be left
    /// out); 类型 is 人名 or 术语; one 常听错成 per row, empty for a hint-only term; rows with
    /// the same 标准词 are merged. Errors name the physical line.
    public static func parseCSV(_ text: String) throws -> GlossaryPack {
        let records = try CSV.records(text)
        guard let header = records.first,
              header.fields.map({ $0.trimmingCharacters(in: .whitespaces) }) == Array(csvHeader.prefix(3))
              || header.fields.map({ $0.trimmingCharacters(in: .whitespaces) }) == csvHeader else {
            throw GlossaryPackError(line: 1, message: "表头应为 标准词,类型,常听错成,说明")
        }
        var entries: [Entry] = []
        for record in records.dropFirst() {
            let fields = record.fields
            if fields.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) { continue }
            guard (3...header.fields.count).contains(fields.count) else {
                throw GlossaryPackError(line: record.line,
                                        message: "有 \(fields.count) 列，表头是 \(header.fields.count) 列")
            }
            guard !fields[0].isEmpty else { throw GlossaryPackError(line: record.line, message: "标准词是空的") }
            guard let kind = Self.csvKind(fields[1]) else {
                throw GlossaryPackError(line: record.line, message: "类型应为 人名 或 术语")
            }
            let note = fields.count > 3 && !fields[3].isEmpty ? fields[3] : nil
            merge(Entry(term: fields[0], kind: kind, misheardAs: fields[2].isEmpty ? [] : [fields[2]], note: note),
                  into: &entries)
        }
        return GlossaryPack(entries: entries)
    }

    /// With a BOM (so spreadsheet apps read it as UTF-8) and CRLF line ends. A term with
    /// several misheard forms takes one row each, the note on the first.
    public func csv() -> String {
        var rows = [Self.csvHeader]
        for entry in entries {
            let type = entry.kind == .person ? "人名" : "术语"
            let aliases = entry.misheardAs.isEmpty ? [""] : entry.misheardAs
            for (i, alias) in aliases.enumerated() {
                rows.append([entry.term, type, alias, i == 0 ? entry.note ?? "" : ""])
            }
        }
        return "\u{FEFF}" + rows.map { $0.map(CSV.field).joined(separator: ",") + "\r\n" }.joined()
    }

    private static func csvKind(_ text: String) -> TermKind? {
        switch text.trimmingCharacters(in: .whitespaces) {
        case "人名", "person": .person
        case "术语", "term": .term
        default: nil
        }
    }

    /// Same term (as written): misheard forms added, kind and note kept from the first that has them.
    private static func merge(_ entry: Entry, into entries: inout [Entry]) {
        guard let i = entries.firstIndex(where: { same($0.term, entry.term) }) else {
            var entry = entry
            var seen = Set<Exact>()
            entry.misheardAs = entry.misheardAs.filter { !$0.isEmpty && seen.insert(Exact($0)).inserted }
            entries.append(entry)
            return
        }
        for alias in entry.misheardAs where !alias.isEmpty && !entries[i].misheardAs.contains(where: { same($0, alias) }) {
            entries[i].misheardAs.append(alias)
        }
        if entries[i].note == nil { entries[i].note = entry.note }
    }
}

public struct GlossaryPackError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The physical line (1 is the first) for a CSV; nil for JSON.
    public var line: Int?
    public var message: String

    public var description: String { line.map { "第 \($0) 行：\(message)" } ?? message }
}

// MARK: merging a pack into a glossary

/// What importing a pack did (prd.md §5.17).
public struct PackImport: Equatable, Sendable {
    public struct Conflict: Equatable, Sendable {
        /// The misheard form.
        public var alias: String
        /// Where it points on this phone; left as it is.
        public var local: String
        /// Where the pack points it.
        public var pack: String
    }

    public var addedTerms = 0
    public var addedAliases = 0
    /// Misheard forms this phone already points at another term: not moved, listed for the
    /// user to decide one by one.
    public var conflicts: [Conflict] = []
}

extension Glossary {
    /// Merges a pack: the same canonical form (as written) gains the new misheard forms; nothing
    /// that exists changes, its switches included; new terms and forms are `imported`, with the
    /// ASR hint on and force-replacement off. A misheard form this phone points at another term
    /// is a conflict, even when the pack lists the term's own spelling as one. A form equal to its
    /// own term is not added: replacing a word by itself does nothing. All or nothing: if one
    /// entry fails, the glossary is unchanged.
    @discardableResult
    public mutating func importPack(_ pack: GlossaryPack, now: Date, makeID: () -> UUID = UUID.init) throws -> PackImport {
        var copy = self
        var report = PackImport()
        for entry in pack.entries {
            guard !entry.term.isEmpty else { throw GlossaryError.emptyText }
            if copy.termIndex(entry.term) == nil {
                try copy.addTerm(canonical: entry.term, kind: entry.kind, note: entry.note, source: .imported,
                                 pack: pack.name, now: now, id: makeID())
                report.addedTerms += 1
            }
            for alias in entry.misheardAs where !alias.isEmpty {
                if let owner = copy.owner(ofAlias: alias) {
                    if !same(owner.canonical, entry.term) {
                        report.conflicts.append(.init(alias: alias, local: owner.canonical, pack: entry.term))
                    }
                    continue
                }
                if same(alias, entry.term) { continue }
                try copy.addAlias(alias, to: entry.term, source: .imported, forceReplace: false, now: now)
                report.addedAliases += 1
            }
        }
        self = copy
        return report
    }
}

// MARK: CSV reading and writing (RFC 4180)

enum CSV {
    struct Record {
        var fields: [String]
        /// The physical line the record ends on.
        var line: Int
    }

    static func records(_ text: String) throws -> [Record] {
        var scalars = Array(text.unicodeScalars)
        if scalars.first == "\u{FEFF}" { scalars.removeFirst() }
        var records: [Record] = []
        var fields: [String] = [], field = String.UnicodeScalarView()
        // `started`: the current record has anything at all, even only a comma or quotes.
        var line = 1, i = 0, quoted = false, afterQuote = false, started = false
        func endField() {
            fields.append(String(field))
            field = String.UnicodeScalarView()
            afterQuote = false
        }
        func endRecord() {
            endField()
            records.append(Record(fields: fields, line: line))
            fields = []
            started = false
        }
        while i < scalars.count {
            let c = scalars[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < scalars.count, scalars[i + 1] == "\"" {
                        field.append("\"")
                        i += 1
                    } else {
                        quoted = false
                        afterQuote = true
                    }
                } else {
                    if c == "\n" || (c == "\r" && !(i + 1 < scalars.count && scalars[i + 1] == "\n")) { line += 1 }
                    field.append(c)
                }
            } else if c == "," {
                endField()
                started = true
            } else if c == "\r" || c == "\n" {
                if c == "\r", i + 1 < scalars.count, scalars[i + 1] == "\n" { i += 1 }
                if started { endRecord() }
                line += 1
            } else if afterQuote {
                throw GlossaryPackError(line: line, message: "引号后面应是逗号或换行")
            } else if c == "\"" {
                guard field.isEmpty else { throw GlossaryPackError(line: line, message: "引号只能出现在格子开头") }
                quoted = true
                started = true
            } else {
                field.append(c)
                started = true
            }
            i += 1
        }
        if quoted { throw GlossaryPackError(line: line, message: "引号没有闭合") }
        if started { endRecord() }
        return records
    }

    /// Quoted when it holds a comma, quote, CR or LF, looked for scalar by scalar as `records`
    /// reads them (a comma followed by a combining mark is still a comma).
    static func field(_ value: String) -> String {
        let special: Set<Unicode.Scalar> = [",", "\"", "\n", "\r"]
        guard value.unicodeScalars.contains(where: special.contains) else { return value }
        var out = String.UnicodeScalarView()
        out.append("\"")
        for scalar in value.unicodeScalars {
            if scalar == "\"" { out.append("\"") }
            out.append(scalar)
        }
        out.append("\"")
        return String(out)
    }
}

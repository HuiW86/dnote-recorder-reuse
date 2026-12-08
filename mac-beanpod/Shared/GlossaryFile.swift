import Foundation
import Glossary

// mac-beanpod's term and name glossary (X23, ADR-015, prd.md §5.15) as one JSON file next to
// library.json. The rules are the Glossary module's, as on the iPhone and ReviveMac; this file
// only reads, writes and migrates the old 纠错词库 (`vocabulary` in UserDefaults) once.

/// What is on disk: a version and the glossary's terms, each with its misheard forms.
nonisolated struct GlossaryFile: Codable, Equatable {
    static let currentVersion = 1
    static let fileName = "glossary.json"
    /// The UserDefaults key of the old 纠错词库. Read once for the migration and kept as it was for
    /// one version (prd.md §5.15); nothing writes it any more.
    static let legacyKey = "vocabulary"
    /// Set in UserDefaults once the old 纠错词库 has been migrated, or a glossary.json was found.
    /// After that a missing glossary.json (moved aside, never rewritten) starts empty and the
    /// legacy rows, which stay in UserDefaults, are never migrated again.
    static let migratedKey = "glossaryMigratedFromVocabulary"

    var version: Int
    var terms: [GlossaryTerm]

    /// What `load` found.
    enum Outcome: Equatable {
        /// glossary.json was there and read.
        case loaded
        /// There was no glossary.json: the old 纠错词库 was migrated (`count` rows) and written.
        case migrated(count: Int)
        /// There was no glossary.json and writing the migrated one failed; it is used in memory
        /// and the migration runs again next launch.
        case migratedUnsaved(count: Int)
        /// glossary.json could not be read; it was moved aside to `keptAs` and an empty glossary
        /// is used. The old 纠错词库 is not migrated again.
        case unreadable(keptAs: String)
        /// glossary.json could not be read nor moved aside: an empty glossary is used in memory
        /// only, every change is refused, and nothing is written over the file.
        case unreadableInPlace
        /// There was no glossary.json but the migration had already run (an unreadable file was
        /// moved aside and the empty one was never written): an empty glossary, written again.
        case missingAfterMigration

        /// Whether changes may be written to the file.
        var writable: Bool { self != .unreadableInPlace }
        /// Whether the old 纠错词库 must not be migrated again on a later launch.
        var settlesMigration: Bool {
            if case .migratedUnsaved = self { return false }
            return true
        }
    }

    /// Dates as ISO 8601 with milliseconds, so the file stays readable and the hotword order
    /// (newest `updatedAt` first) survives a save and a load.
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer()
            let text = try c.decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text) { return date }
            if let date = try? Date.ISO8601FormatStyle().parse(text) { return date }
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not an ISO 8601 date: \(text)")
        }
        return d
    }

    /// Writes `glossary` to `url` atomically: a crash leaves the old file or the new one, never half.
    static func save(_ glossary: Glossary, to url: URL) throws {
        let data = try encoder().encode(GlossaryFile(version: currentVersion, terms: glossary.terms))
        try data.write(to: url, options: .atomic)
    }

    /// Reads `url`; throws if it is not a glossary this build understands or breaks the glossary's rules.
    static func read(_ url: URL) throws -> Glossary {
        let file = try decoder().decode(GlossaryFile.self, from: Data(contentsOf: url))
        guard file.version <= currentVersion else { throw GlossaryFileError.newerVersion(file.version) }
        return try Glossary(terms: file.terms)
    }

    /// The old 纠错词库 rows in list order, read as plain values like `AppSettings` used to: a row
    /// that is not a pair of strings, or whose `wrong` is empty, was never applied and is left out.
    static func legacyVocabulary(_ defaults: UserDefaults) -> [(wrong: String, right: String)] {
        (defaults.array(forKey: legacyKey) ?? []).compactMap { item in
            guard let e = item as? [String: Any], let w = e["wrong"] as? String, let r = e["right"] as? String,
                  !w.isEmpty else { return nil }
            return (w, r)
        }
    }

    /// The legacy rows `Glossary.migrating(vocabulary:)` takes, so that one bad row cannot stop
    /// the migration (as `GlossaryStorage.migrateCorrections` does for the iPhone's rows). Both
    /// follow prd.md §5.15, where a canonical form is never empty and a misheard form belongs to
    /// one term only (`Glossary.migrating` would throw `emptyText` / `duplicateAlias`):
    /// - an empty `right` is left out. `applyVocabulary` used to delete such a `wrong`; the new
    ///   glossary cannot hold that, and the row stays in UserDefaults for one version;
    /// - a `wrong` seen before (by Unicode scalars, as written) keeps its first row:
    ///   `Pipeline.applyVocabulary` had already replaced every occurrence of it by then. The app
    ///   never wrote such a row.
    static func migratableRows(_ rows: [(wrong: String, right: String)]) -> [(wrong: String, right: String)] {
        var seen = Set<[UInt32]>()
        return rows.filter { row in
            !row.right.isEmpty && seen.insert(row.wrong.unicodeScalars.map(\.value)).inserted
        }
    }

    /// The glossary at `url`. When there is none yet and `alreadyMigrated` is false, the old
    /// 纠错词库 `legacy` becomes legacy force-replaced aliases in list order and is written there at
    /// once. When there is none and the migration already ran, it starts empty: the old rows
    /// never come back after the glossary was emptied or an unreadable file was moved aside.
    static func load(at url: URL, legacy: [(wrong: String, right: String)], alreadyMigrated: Bool = false,
                     now: Date) -> (Glossary, Outcome) {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            if let glossary = try? read(url) { return (glossary, .loaded) }
            // Keep what was there for a person to look at, and start empty rather than overwrite it.
            let stamp = Int(now.timeIntervalSince1970)
            let aside = url.deletingPathExtension().appendingPathExtension("unreadable-\(stamp).json")
            guard (try? fm.moveItem(at: url, to: aside)) != nil else { return (Glossary(), .unreadableInPlace) }
            try? save(Glossary(), to: url)
            return (Glossary(), .unreadable(keptAs: aside.lastPathComponent))
        }
        if alreadyMigrated {
            try? save(Glossary(), to: url)
            return (Glossary(), .missingAfterMigration)
        }
        let rows = migratableRows(legacy)
        // Cannot throw on these rows; an empty glossary is the fallback should the rules ever tighten.
        let glossary = (try? Glossary.migrating(vocabulary: rows, now: now)) ?? Glossary()
        do {
            try save(glossary, to: url)
            return (glossary, .migrated(count: rows.count))
        } catch {
            return (glossary, .migratedUnsaved(count: rows.count))
        }
    }

    /// `load` with the old 纠错词库 and the migration mark from `defaults`. The mark is set before
    /// an existing file is touched (so a crash while moving an unreadable one aside cannot bring
    /// the old rows back) and after a migration that was written.
    static func load(at url: URL, defaults: UserDefaults, now: Date) -> (Glossary, Outcome) {
        if FileManager.default.fileExists(atPath: url.path) { defaults.set(true, forKey: migratedKey) }
        let result = load(at: url, legacy: legacyVocabulary(defaults),
                          alreadyMigrated: defaults.bool(forKey: migratedKey), now: now)
        if result.1.settlesMigration { defaults.set(true, forKey: migratedKey) }
        return result
    }
}

nonisolated extension Glossary {
    /// Adding by hand in Settings (prd.md §5.15 `source = manual`). A term for `right` is created
    /// if there is none (marked a person when `person`). A new `wrong` is added with the switch
    /// the user chose in the form; a `wrong` that already exists is an explicit re-pointing and
    /// moves by `retarget` with its own force-replace switch as it was (T-M2-53): the form's
    /// switch is not applied to it. An empty `wrong` adds only the term, as a hint.
    mutating func addByHand(wrong: String, right: String, person: Bool, forceReplace: Bool, now: Date) throws {
        var copy = self
        if copy.term(canonical: right) == nil {
            try copy.addTerm(canonical: right, kind: person ? .person : .term, now: now)
        } else if person {
            try copy.update(canonical: right, kind: .person, now: now)
        }
        if !wrong.isEmpty {
            if copy.owner(ofAlias: wrong) != nil {
                try copy.retarget(alias: wrong, to: right, now: now)
            } else {
                try copy.addAlias(wrong, to: right, source: .manual, forceReplace: forceReplace, now: now)
            }
        }
        self = copy
    }
}

nonisolated enum GlossaryFileError: LocalizedError, Equatable {
    /// A newer build wrote the file; reading it could drop fields it added.
    case newerVersion(Int)
    /// There is no glossary.json to write to (it could not be read nor moved aside): a change
    /// would only live in memory and be lost at the next launch, so it is refused.
    case notWritable

    var errorDescription: String? {
        switch self {
        case .newerVersion(let v): String(localized: "词库文件是更新的版本（\(v)）写的")
        case .notWritable: String(localized: "词库文件读不了也挪不开，改动存不下来")
        }
    }
}

/// 词包 in and out of mac-beanpod's settings (X23, prd.md §5.17): the Glossary module's
/// `GlossaryPack` (JSON or CSV, the same files as the iPhone app and ReviveMac), merged by
/// `Glossary.importPack`: new terms and forms are added, nothing on this Mac changes, switches
/// included, and forms this Mac points elsewhere are listed as conflicts.
nonisolated enum GlossaryPackIO {
    enum Format: String, CaseIterable, Identifiable {
        case json, csv
        var id: String { rawValue }
        var title: String { self == .json ? String(localized: "JSON 词包") : String(localized: "CSV 表格") }
    }

    /// The name written into exported packs (and onto imported terms as their pack elsewhere).
    static let packName = "闻笺术语与人名"
    static let fileStem = "术语与人名"

    /// Reads a pack: CSV when the file name ends in .csv, JSON otherwise. A `GlossaryPackError`
    /// says what is wrong, with the line for CSV (`description`: 「第 3 行：…」); a CSV file that is
    /// not UTF-8 is `ReadError.notUTF8`.
    static func read(_ data: Data, fileName: String) throws -> GlossaryPack {
        if fileName.lowercased().hasSuffix(".csv") {
            guard let text = String(data: data, encoding: .utf8) else { throw ReadError.notUTF8 }
            return try GlossaryPack.parseCSV(text)
        }
        return try GlossaryPack.parseJSON(data)
    }

    enum ReadError: LocalizedError, Equatable {
        case notUTF8
        var errorDescription: String? { String(localized: "不是 UTF-8 编码的 CSV 文件") }
    }

    static func data(of glossary: Glossary, as format: Format) -> Data {
        let pack = GlossaryPack(name: packName, glossary: glossary)
        return format == .json ? pack.json() : Data(pack.csv().utf8)
    }

    static func importText(_ report: PackImport) -> String {
        var text = String(localized: "已导入 \(report.addedTerms) 个词条、\(report.addedAliases) 个常听错成")
        if !report.conflicts.isEmpty {
            text += String(localized: "，\(report.conflicts.count) 个错写本机已指向别的写法，没有改")
        }
        return text
    }

    /// One line per conflict: 「豆苍」本机指向「豆仓」，词包里是「闻笺」.
    static func conflictText(_ conflict: PackImport.Conflict) -> String {
        String(localized: "「\(conflict.alias)」本机指向「\(conflict.local)」，词包里是「\(conflict.pack)」")
    }
}

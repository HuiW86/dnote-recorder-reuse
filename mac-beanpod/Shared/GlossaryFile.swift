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
        /// only, and nothing is written over the file.
        case unreadableInPlace

        /// Whether changes may be written to the file.
        var writable: Bool { self != .unreadableInPlace }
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
    /// the migration (as `GlossaryStorage.migrateCorrections` does for the iPhone's rows):
    /// - an empty `right` is left out: a canonical form cannot be empty (prd.md §5.15);
    /// - a `wrong` seen before (as written) keeps its first row: `Pipeline.applyVocabulary`
    ///   had already replaced every occurrence of it by then. The app never wrote such a row.
    static func migratableRows(_ rows: [(wrong: String, right: String)]) -> [(wrong: String, right: String)] {
        var seen = Set<[UInt32]>()
        return rows.filter { row in
            !row.right.isEmpty && seen.insert(row.wrong.unicodeScalars.map(\.value)).inserted
        }
    }

    /// The glossary at `url`. When there is none yet, the old 纠错词库 `legacy` becomes legacy
    /// force-replaced aliases in list order and is written there at once, so it is migrated only
    /// once: emptying the glossary later leaves an empty file, and the old rows never come back.
    static func load(at url: URL, legacy: [(wrong: String, right: String)], now: Date) -> (Glossary, Outcome) {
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
}

nonisolated enum GlossaryFileError: Error, Equatable {
    /// A newer build wrote the file; reading it could drop fields it added.
    case newerVersion(Int)
}

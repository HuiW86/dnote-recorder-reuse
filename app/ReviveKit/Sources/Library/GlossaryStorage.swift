import Foundation
import Glossary
import GRDB

// The term and name glossary of X23 in the library database (prd.md §5.15, ADR-015): tables
// `glossary_term` and `glossary_alias` (migration v19). The rules live in the Glossary module;
// here a whole `Glossary` is read, changed by its own methods and written back in one
// transaction, so a change that fails half way leaves the tables as they were.

/// A row of `glossary_term`.
struct GlossaryTermRow: Codable, FetchableRecord, PersistableRecord {
    var id: UUID
    var canonical: String
    var kind: String
    var note: String?
    var source: String
    var pack: String?
    var asrHint: Bool
    var confirmedCount: Int
    var createdAt: Date
    var updatedAt: Date

    static let databaseTableName = "glossary_term"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

/// A row of `glossary_alias`.
struct GlossaryAliasRow: Codable, FetchableRecord, PersistableRecord {
    var termId: UUID
    var text: String
    var source: String
    var forceReplace: Bool
    var position: Int
    var rejectedCount: Int
    var createdAt: Date

    static let databaseTableName = "glossary_alias"
    static let databaseColumnDecodingStrategy = DatabaseColumnDecodingStrategy.convertFromSnakeCase
    static let databaseColumnEncodingStrategy = DatabaseColumnEncodingStrategy.convertToSnakeCase
}

/// A stored value the Glossary module does not know (a newer build wrote it, or the file was edited).
public struct GlossaryStorageError: Error, Equatable, CustomStringConvertible {
    public let description: String
}

extension Glossary {
    /// The whole glossary, terms and their aliases in the order they were written.
    static func fetch(_ db: Database) throws -> Glossary {
        let termRows = try GlossaryTermRow.order(sql: "rowid").fetchAll(db)
        let aliasRows = try GlossaryAliasRow.order(sql: "rowid").fetchAll(db)
        var aliases: [UUID: [GlossaryAlias]] = [:]
        for row in aliasRows {
            guard let source = EntrySource(rawValue: row.source) else {
                throw GlossaryStorageError(description: "unknown alias source \(row.source)")
            }
            aliases[row.termId, default: []].append(
                GlossaryAlias(text: row.text, source: source, forceReplace: row.forceReplace, position: row.position,
                              rejectedCount: row.rejectedCount, createdAt: row.createdAt))
        }
        let terms = try termRows.map { row in
            guard let kind = TermKind(rawValue: row.kind), let source = EntrySource(rawValue: row.source) else {
                throw GlossaryStorageError(description: "unknown term kind \(row.kind) or source \(row.source)")
            }
            return GlossaryTerm(id: row.id, canonical: row.canonical, kind: kind, note: row.note, source: source,
                                pack: row.pack, asrHint: row.asrHint, confirmedCount: row.confirmedCount,
                                createdAt: row.createdAt, updatedAt: row.updatedAt, aliases: aliases[row.id] ?? [])
        }
        return try Glossary(terms: terms)
    }

    /// Replaces what the tables hold with this glossary. Call it inside a write transaction:
    /// the deletes and inserts then commit together or not at all.
    func save(_ db: Database) throws {
        try GlossaryAliasRow.deleteAll(db)
        try GlossaryTermRow.deleteAll(db)
        for term in terms {
            try GlossaryTermRow(id: term.id, canonical: term.canonical, kind: term.kind.rawValue, note: term.note,
                                source: term.source.rawValue, pack: term.pack, asrHint: term.asrHint,
                                confirmedCount: term.confirmedCount, createdAt: term.createdAt,
                                updatedAt: term.updatedAt).insert(db)
            for alias in term.aliases {
                try GlossaryAliasRow(termId: term.id, text: alias.text, source: alias.source.rawValue,
                                     forceReplace: alias.forceReplace, position: alias.position,
                                     rejectedCount: alias.rejectedCount, createdAt: alias.createdAt).insert(db)
            }
        }
    }

    /// Reads, changes and writes back in the caller's transaction; writes only if something changed.
    static func change<T>(_ db: Database, _ body: (inout Glossary) throws -> T) throws -> T {
        let before = try fetch(db)
        var glossary = before
        let result = try body(&glossary)
        if glossary != before { try glossary.save(db) }
        return result
    }

    /// v19: the old 纠错词库 rows (`correction`, prd.md §5.10) as legacy force-replaced aliases,
    /// in the order `Correction.apply` used them: it was given `corrections()` (newest first),
    /// so the rows are read with that same query. The `correction` table itself is kept.
    ///
    /// The rows are read as plain values, not as `Correction`, so one bad stored value cannot keep
    /// the library from opening: a `created_at` that is not a date gets `now`, and a `wrong` or
    /// `right` that is not text (which `corrections()` could not have read either) is left out.
    static func migrateCorrections(_ db: Database, now: Date) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT wrong, right, created_at FROM correction ORDER BY created_at DESC")
            .compactMap { row -> (wrong: String, right: String, createdAt: Date)? in
                guard let wrong = String.fromDatabaseValue(row["wrong"]),
                      let right = String.fromDatabaseValue(row["right"]) else { return nil }
                return (wrong, right, Date.fromDatabaseValue(row["created_at"]) ?? now)
            }
            // prd.md §5.15: every row becomes one misheard form, a `wrong` equal to its `right`
            // included. Only an empty side is left out: `glossary_term.canonical` and
            // `glossary_alias.text` cannot be empty, and `Glossary.migrating` throws
            // `GlossaryError.emptyText` for it. `Correction.between` never made such a row, an
            // empty `wrong` replaced nothing, and the row stays in `correction`.
            .filter { !$0.wrong.isEmpty && !$0.right.isEmpty }
        guard !rows.isEmpty else { return }
        let glossary = try Glossary.migrating(corrections: rows, now: now)
        try glossary.save(db)
    }
}

extension RecordingLibrary {
    /// 术语与人名词库 (X23): every term with its misheard forms.
    public func glossary() throws -> Glossary {
        try database.writer.read { try Glossary.fetch($0) }
    }

    /// Changes the glossary through its own methods, all in one transaction: if `change`
    /// throws, or writing fails, nothing is stored. Returns what `change` returns.
    @discardableResult
    public func updateGlossary<T>(_ change: (inout Glossary) throws -> T) throws -> T {
        try database.writer.write { db in try Glossary.change(db, change) }
    }

    /// The glossary's hotwords for one engine (ADR-015 item 9). Empty when there are none or the
    /// glossary cannot be read: a transcription never fails because of its hints.
    public func hotwords(_ limits: HotwordLimits) -> [String] {
        (try? glossary())?.hotwords(limits) ?? []
    }
}

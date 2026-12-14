import CloudLibrary
import Foundation
import GRDB

/// What this device last agreed with iCloud on (features.md X31, ADR-017): every exchange record
/// it holds, which of them still have to go up, and which local recording stands for which
/// exchange id. Its own database beside the library, so turning sync off drops it without
/// touching a recording.
public final class CloudState: Sendable {
    let writer: any DatabaseWriter

    /// `path` nil keeps it in memory (tests).
    public convenience init(path: String?) throws {
        if let path {
            try self.init(writer: DatabaseQueue(path: path))
        } else {
            try self.init(writer: DatabaseQueue())
        }
    }

    public init(writer: any DatabaseWriter) throws {
        self.writer = writer
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.create(table: "cloud_record") { t in
                t.primaryKey("name", .text)
                t.column("payload", .blob).notNull()
                // Still to be sent to iCloud.
                t.column("pending", .boolean).notNull()
                // The library here holds it (seen by a scan, or applied): only such a record turns
                // into a tombstone when it disappears from the library.
                t.column("local", .boolean).notNull()
            }
            try db.create(table: "cloud_alias") { t in
                t.primaryKey("local_id", .blob)
                t.column("exchange_id", .blob).notNull().unique()
            }
            try db.create(table: "cloud_conflict") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("field", .text).notNull()
                t.column("payload", .blob).notNull()
                t.column("created_at", .datetime).notNull()
            }
            try db.create(table: "cloud_meta") { t in
                t.primaryKey("key", .text)
                t.column("value", .blob).notNull()
            }
        }
        // The CloudKit layer's copy of each record's server fields (change tag), so a save
        // updates the server's record instead of colliding with it.
        migrator.registerMigration("v2") { db in
            try db.alter(table: "cloud_record") { t in t.add(column: "system_fields", .blob) }
        }
        try migrator.migrate(writer)
    }

    public struct Entry: Equatable, Sendable {
        public var record: ExchangeRecord
        public var pending: Bool
        public var local: Bool

        public init(record: ExchangeRecord, pending: Bool, local: Bool) {
            self.record = record
            self.pending = pending
            self.local = local
        }
    }

    // MARK: Records

    public func entry(_ name: RecordName) throws -> Entry? {
        try writer.read { db in try Self.entry(db, name) }
    }

    static func entry(_ db: Database, _ name: RecordName) throws -> Entry? {
        guard let row = try Row.fetchOne(db, sql: "SELECT payload, pending, local FROM cloud_record WHERE name = ?",
                                         arguments: [name.description]) else { return nil }
        return Entry(record: try ExchangeRecord(decoding: row["payload"]), pending: row["pending"], local: row["local"])
    }

    public func entries() throws -> [Entry] {
        try writer.read { db in
            try Row.fetchAll(db, sql: "SELECT payload, pending, local FROM cloud_record ORDER BY name").map {
                Entry(record: try ExchangeRecord(decoding: $0["payload"]), pending: $0["pending"], local: $0["local"])
            }
        }
    }

    public func save(_ entry: Entry) throws {
        try writer.write { db in try Self.save(db, entry) }
    }

    static func save(_ db: Database, _ entry: Entry) throws {
        try db.execute(sql: """
            INSERT INTO cloud_record (name, payload, pending, local) VALUES (?, ?, ?, ?)
            ON CONFLICT(name) DO UPDATE SET payload = excluded.payload, pending = excluded.pending, local = excluded.local
            """, arguments: [entry.record.name.description, try entry.record.encoded(), entry.pending, entry.local])
    }

    public func remove(_ name: RecordName) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM cloud_record WHERE name = ?", arguments: [name.description])
        }
    }

    /// Records to send, tombstones first so the other side never re-creates what was deleted.
    public func pending() throws -> [ExchangeRecord] {
        try entries().filter(\.pending).map(\.record)
            .sorted { ($0.type == .tombstone ? 0 : 1, $0.name) < ($1.type == .tombstone ? 0 : 1, $1.name) }
    }

    /// iCloud has these as sent. A record changed since it was handed over stays pending.
    public func markSent(_ records: [ExchangeRecord]) throws {
        try writer.write { db in
            for record in records {
                try db.execute(sql: "UPDATE cloud_record SET pending = 0 WHERE name = ? AND payload = ?",
                               arguments: [record.name.description, try record.encoded()])
            }
        }
    }

    // MARK: Aliases

    /// The exchange id a local recording goes by; itself unless it was folded into another.
    public func exchangeID(forLocal id: UUID) throws -> UUID {
        try writer.read { db in
            try UUID.fetchOne(db, sql: "SELECT exchange_id FROM cloud_alias WHERE local_id = ?", arguments: [id]) ?? id
        }
    }

    /// The local recording an exchange id stands for; itself unless a local one was folded into it.
    public func localID(forExchange id: UUID) throws -> UUID {
        try writer.read { db in
            try UUID.fetchOne(db, sql: "SELECT local_id FROM cloud_alias WHERE exchange_id = ?", arguments: [id]) ?? id
        }
    }

    public func setAlias(local: UUID, exchange: UUID) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM cloud_alias WHERE local_id = ? OR exchange_id = ?", arguments: [local, exchange])
            if local != exchange {
                try db.execute(sql: "INSERT INTO cloud_alias (local_id, exchange_id) VALUES (?, ?)", arguments: [local, exchange])
            }
        }
    }

    // MARK: For the CloudKit layer

    /// The server fields last seen for a record (CloudKit's encoded system fields); kept when the
    /// record is rewritten, dropped with it.
    public func systemFields(_ name: RecordName) throws -> Data? {
        try writer.read { db in
            try Data.fetchOne(db, sql: "SELECT system_fields FROM cloud_record WHERE name = ?", arguments: [name.description])
        }
    }

    public func setSystemFields(_ data: Data?, for name: RecordName) throws {
        try writer.write { db in
            try db.execute(sql: "UPDATE cloud_record SET system_fields = ? WHERE name = ?", arguments: [data, name.description])
        }
    }

    /// Small values the CloudKit layer keeps between launches (its engine state).
    public func meta(_ key: String) throws -> Data? {
        try writer.read { db in try Data.fetchOne(db, sql: "SELECT value FROM cloud_meta WHERE key = ?", arguments: [key]) }
    }

    public func setMeta(_ value: Data?, for key: String) throws {
        try writer.write { db in
            if let value {
                try db.execute(sql: "INSERT OR REPLACE INTO cloud_meta (key, value) VALUES (?, ?)", arguments: [key, value])
            } else {
                try db.execute(sql: "DELETE FROM cloud_meta WHERE key = ?", arguments: [key])
            }
        }
    }

    /// Everything is to be sent again (signed in to iCloud after being signed out, or the zone
    /// was deleted on the server): every record pending, no server fields.
    public func markAllPending() throws {
        try writer.write { db in try db.execute(sql: "UPDATE cloud_record SET pending = 1, system_fields = NULL") }
    }

    /// Forgets everything agreed with iCloud (another iCloud account, or sync turned off). The
    /// library is not touched; the clock's node stays.
    public func reset() throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM cloud_record")
            try db.execute(sql: "DELETE FROM cloud_alias")
            try db.execute(sql: "DELETE FROM cloud_meta WHERE key <> 'clock'")
        }
    }

    // MARK: Conflicts and clock

    /// Keeps a local version that a later write from another device replaced (ADR-017 decision 4).
    public func addConflict(name: RecordName, field: String, value: StampedField, now: Date) throws {
        try writer.write { db in
            try db.execute(sql: "INSERT INTO cloud_conflict (name, field, payload, created_at) VALUES (?, ?, ?, ?)",
                           arguments: [name.description, field, try JSONEncoder().encode(value), now])
        }
    }

    public func conflicts(for name: RecordName) throws -> [StampedField] {
        try writer.read { db in
            try Data.fetchAll(db, sql: "SELECT payload FROM cloud_conflict WHERE name = ? ORDER BY id",
                              arguments: [name.description])
        }.map { try JSONDecoder().decode(StampedField.self, from: $0) }
    }

    /// This installation's clock; its node id is made once, at random.
    public func clock() throws -> HybridClock {
        try writer.write { db in
            if let data = try Data.fetchOne(db, sql: "SELECT value FROM cloud_meta WHERE key = 'clock'") {
                return try JSONDecoder().decode(HybridClock.self, from: data)
            }
            let clock = HybridClock(node: String(UUID().uuidString.prefix(8)).lowercased())
            try Self.saveClock(db, clock)
            return clock
        }
    }

    public func saveClock(_ clock: HybridClock) throws {
        try writer.write { db in try Self.saveClock(db, clock) }
    }

    static func saveClock(_ db: Database, _ clock: HybridClock) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO cloud_meta (key, value) VALUES ('clock', ?)",
                       arguments: [try JSONEncoder().encode(clock)])
    }
}

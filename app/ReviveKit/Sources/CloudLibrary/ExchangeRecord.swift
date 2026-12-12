import Foundation

/// One field of an exchange record and when it was last written.
public struct StampedField: Codable, Hashable, Sendable {
    public var value: JSONValue
    public var stamp: Stamp

    public init(value: JSONValue, stamp: Stamp) {
        self.value = value
        self.stamp = stamp
    }

    private enum CodingKeys: String, CodingKey { case value = "v", stamp = "s" }
}

/// A record as it travels between devices (ADR-017): a name and a map of stamped fields. Two
/// copies merge field by field, the later stamp winning, so edits to different fields on two
/// devices both survive, and merging is order-free: any devices that have seen the same writes end
/// up with the same record, whatever order the writes arrived in.
public struct ExchangeRecord: Hashable, Sendable {
    /// Bumped when a field changes meaning. Fields this version does not know are kept as they are.
    public static let schema = 1
    /// What fits in one CloudKit record next to its system fields (1 MB in all); larger payloads go
    /// as an asset (the CloudKit layer's job).
    public static let inlinePayloadLimit = 800_000

    public let name: RecordName
    /// The highest schema of any device that wrote to this record.
    public var schema: Int
    public var fields: [String: StampedField]

    public init(name: RecordName, schema: Int = ExchangeRecord.schema, fields: [String: StampedField] = [:]) {
        self.name = name
        self.schema = schema
        self.fields = fields
    }

    public var type: RecordType { name.type }

    /// The latest write to any field.
    public var lastStamp: Stamp? { fields.values.map(\.stamp).max() }

    /// Writes the fields whose value differs from what the record holds, all with `stamp`. Returns
    /// whether anything changed, so an unchanged save makes no upload.
    @discardableResult
    public mutating func write(_ values: [String: JSONValue], stamp: Stamp) -> Bool {
        var changed = false
        for (key, value) in values where fields[key]?.value != value {
            fields[key] = StampedField(value: value, stamp: stamp)
            changed = true
        }
        return changed
    }

    /// The JSON object of the current field values.
    public var values: [String: JSONValue] { fields.mapValues(\.value) }

    // MARK: Merge

    public struct Merge: Equatable, Sendable {
        public var record: ExchangeRecord
        /// Local fields that a remote write replaced, e.g. a transcript edited on both devices:
        /// the losing version, for the conflict log (ADR-017 decision 4).
        public var overwrittenLocal: [String: StampedField]
        /// The merged record differs from the local one: write it to the local library.
        public var changesLocal: Bool
        /// The merged record differs from the remote one: send it back up.
        public var changesRemote: Bool
    }

    /// Field-by-field last-writer-wins. Commutative, associative and idempotent on the fields.
    public static func merge(local: ExchangeRecord?, remote: ExchangeRecord) -> Merge {
        guard let local else {
            return Merge(record: remote, overwrittenLocal: [:], changesLocal: true, changesRemote: false)
        }
        precondition(local.name == remote.name, "merging \(local.name) with \(remote.name)")
        var merged = local
        merged.schema = max(local.schema, remote.schema)
        var overwritten: [String: StampedField] = [:]
        for (key, theirs) in remote.fields {
            guard let ours = local.fields[key] else {
                merged.fields[key] = theirs
                continue
            }
            if theirs.stamp > ours.stamp {
                merged.fields[key] = theirs
                // An empty field losing is not worth a conflict entry.
                if theirs.value != ours.value && ours.value != .null { overwritten[key] = ours }
            }
        }
        return Merge(record: merged, overwrittenLocal: overwritten,
                     changesLocal: merged.fields != local.fields,
                     changesRemote: merged.fields != remote.fields)
    }

    // MARK: Wire form

    private struct Wire: Codable {
        var name: String
        var schema: Int
        var fields: [String: StampedField]
    }

    /// The payload stored in iCloud (in the record's encrypted values, or as an asset when larger
    /// than `inlinePayloadLimit`).
    public func encoded() throws -> Data {
        try ExchangeCoding.encoder().encode(Wire(name: name.description, schema: schema, fields: fields))
    }

    public init(decoding data: Data) throws {
        let wire = try ExchangeCoding.decoder().decode(Wire.self, from: data)
        self.init(name: try RecordName(parsing: wire.name), schema: wire.schema, fields: wire.fields)
    }
}

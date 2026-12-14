import Foundation

/// Folds two library ids that hold the same recording into one (ADR-017 decision 3): a card file
/// copied on the phone and again on the Mac before either device synced, or one file imported on
/// both. Every device reaches the same answer on its own, so no device has to coordinate.
public enum Duplicates {
    public struct Fold: Equatable, Sendable {
        /// The id that stays: the smallest of the group as lowercased text.
        public var keep: UUID
        /// The ids folded into `keep`; each gets a tombstone that points at it.
        public var drop: [UUID]

        public init(keep: UUID, drop: [UUID]) {
            self.keep = keep
            self.drop = drop
        }
    }

    /// Groups recordings by content key. Recordings without a key (text only) never fold.
    public static func folds(_ recordings: [UUID: ContentKey?]) -> [Fold] {
        var groups: [ContentKey: [UUID]] = [:]
        for (id, key) in recordings {
            guard let key else { continue }
            groups[key, default: []].append(id)
        }
        return groups.values.compactMap { ids in
            guard ids.count > 1 else { return nil }
            let sorted = ids.sorted { $0.uuidString.lowercased() < $1.uuidString.lowercased() }
            return Fold(keep: sorted[0], drop: Array(sorted.dropFirst()))
        }
        .sorted { $0.keep.uuidString < $1.keep.uuidString }
    }

    /// The kept recording's record with the dropped one's fields merged in, newer writes winning
    /// field by field, so a title given on one device and a star set on the other both survive.
    public static func fold(_ dropped: ExchangeRecord, into kept: ExchangeRecord) -> ExchangeRecord {
        ExchangeRecord.merge(local: kept, remote: dropped.renamed(to: kept.name)).record
    }

    /// A dropped recording's transcript, summary or chapters, for the kept one when it has none of
    /// its own or an older one: whole documents compare by their stamp.
    public static func adopt(_ document: ExchangeRecord, into kept: UUID, over existing: ExchangeRecord?) -> ExchangeRecord? {
        guard [.transcript, .summary, .chapters].contains(document.type) else { return nil }
        let name: RecordName = switch document.type {
        case .transcript: .transcript(kept)
        case .summary: .summary(kept)
        default: .chapters(kept)
        }
        let moved = document.renamed(to: name)
        guard let existing else { return moved }
        let merged = ExchangeRecord.merge(local: existing, remote: moved)
        return merged.changesLocal ? merged.record : nil
    }
}

extension ExchangeRecord {
    /// The same fields under another name of the same type.
    func renamed(to name: RecordName) -> ExchangeRecord {
        precondition(name.type == type, "renaming \(self.name) to \(name)")
        return ExchangeRecord(name: name, schema: schema, fields: fields)
    }
}

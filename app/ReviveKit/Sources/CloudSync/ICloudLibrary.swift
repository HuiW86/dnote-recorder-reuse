#if canImport(CloudKit)
import CloudKit
import CloudLibrary
import Foundation
import LibraryCloud
import os

/// Moves exchange records between this device and the user's iCloud private database with
/// `CKSyncEngine` (features.md X31, ADR-017 decision 1). What to send and how to apply what
/// arrives is `LibraryCloudSync`'s; this only talks to CloudKit.
///
/// Off unless the user turns it on (`CloudSyncSettings`). Nothing here is on the path of pairing,
/// recording, card sync, playback or export (CLAUDE.md rule 3; scripts/check-m1-rules.sh).
public final class ICloudLibrary: CKSyncEngineDelegate, Sendable {
    public static let containerIdentifier = "iCloud.com.huiw86.revive"
    static let zoneID = CKRecordZone.ID(zoneName: "Library", ownerName: CKCurrentUserDefaultName)
    private static let engineStateKey = "ck_engine_state"

    public let sync: LibraryCloudSync
    private let database: CKDatabase
    private let settings: @Sendable () -> CloudSyncSettings
    private let engine = OSAllocatedUnfairLock<CKSyncEngine?>(uncheckedState: nil)
    /// Moves on when sync stops or the iCloud account changes: a download that started before
    /// does not write into the library (`fetchAudio`).
    private let generation = OSAllocatedUnfairLock(initialState: 0)
    private let log = Logger(subsystem: "com.huiw86.revive", category: "icloud")

    public init(sync: LibraryCloudSync, container: CKContainer = CKContainer(identifier: ICloudLibrary.containerIdentifier),
                settings: @escaping @Sendable () -> CloudSyncSettings) {
        self.sync = sync
        self.database = container.privateCloudDatabase
        self.settings = settings
    }

    /// Starts the engine (it then fetches and sends on its own, and on pushes from iCloud).
    public func start() throws {
        let saved = try sync.state.meta(Self.engineStateKey)
            .flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        var configuration = CKSyncEngine.Configuration(database: database, stateSerialization: saved, delegate: self)
        configuration.automaticallySync = true
        let engine = CKSyncEngine(configuration)
        self.engine.withLockUnchecked { $0 = engine }
        if saved == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
        }
        try queueLocalChanges()
    }

    /// Finds what changed in the library and hands it to the engine. Call after the library
    /// changes and when the app comes to the foreground.
    public func queueLocalChanges(now: Date = Date()) throws {
        guard let engine = engine.withLockUnchecked({ $0 }) else { return }
        try sync.collectLocalChanges(now: now)
        let queued = engine.state.pendingRecordZoneChanges
        var changes: [CKSyncEngine.PendingRecordZoneChange] = []
        for record in try sync.state.pending() {
            let save = CKSyncEngine.PendingRecordZoneChange.saveRecord(Self.recordID(record.name))
            if !queued.contains(save) { changes.append(save) }
            if let target = record.name.target {
                let delete = CKSyncEngine.PendingRecordZoneChange.deleteRecord(Self.recordID(target))
                if !queued.contains(delete) { changes.append(delete) }
            }
        }
        if !changes.isEmpty { engine.state.add(pendingRecordZoneChanges: changes) }
    }

    /// Fetches and sends now (pull to refresh, or before showing that everything is up to date).
    public func syncNow() async throws {
        guard let engine = engine.withLockUnchecked({ $0 }) else { return }
        try queueLocalChanges()
        try await engine.fetchChanges()
        try await engine.sendChanges()
    }

    /// Turning sync off: the engine stops and what was agreed with iCloud is forgotten. The
    /// library keeps every recording. With `deleteFromICloud` the zone, and so every record and
    /// asset in it, is removed from iCloud too.
    public func stop(deleteFromICloud: Bool) async throws {
        let engine = engine.withLockUnchecked { state -> CKSyncEngine? in
            let current = state
            state = nil
            return current
        }
        generation.withLock { $0 += 1 }
        if deleteFromICloud {
            _ = try await database.deleteRecordZone(withID: Self.zoneID)
        }
        _ = engine
        try sync.state.reset()
    }

    // MARK: Audio on demand

    /// Downloads one recording's audio now (「下载音频」, ADR-017 decision 6), on the iPhone or the
    /// Mac. What can come of it is `AudioFetchResult`; nothing is written while sync is off, and
    /// not after sync was turned off or the account changed during the download.
    public func fetchAudio(recordingId: UUID) async -> AudioFetchResult {
        let started = generation.withLock { $0 }
        let allowed: @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.settings().enabled && self.engine.withLockUnchecked({ $0 }) != nil
                && self.generation.withLock({ $0 }) == started
        }
        let database = self.database
        let source = ClosureAudioSource { sha256 in try await Self.downloadAudio(sha256: sha256, from: database) }
        return await sync.fetchAudio(recordingId: recordingId, from: source, session: started, allowed: allowed)
    }

    /// The `audio-<sha256>` record's file. The asset's file is CloudKit's, so it is not deleted here.
    static func downloadAudio(sha256: String, from database: CKDatabase) async throws -> CloudAudioDownload {
        let id = recordID(try RecordName.audio(sha256: sha256))
        let record: CKRecord
        do {
            record = try await database.record(for: id)
        } catch let error as CKError {
            switch error.code {
            case .unknownItem, .zoneNotFound:
                throw CloudAudioSourceError.missing
            case .notAuthenticated, .userDeletedZone:
                throw CloudAudioSourceError.account
            case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy,
                 .operationCancelled:
                throw CloudAudioSourceError.network
            default:
                throw error
            }
        }
        guard let asset = record["file"] as? CKAsset, let url = asset.fileURL else { throw CloudAudioSourceError.missing }
        let audio = try decodedExchangeRecord(record)?.read(ExchangeAudio.self)
        guard let audio else { throw CloudAudioSourceError.missing }
        return CloudAudioDownload(file: url, format: audio.format, isTemporary: false)
    }

    // MARK: CKSyncEngineDelegate

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        do {
            switch event {
            case .stateUpdate(let update):
                try sync.state.setMeta(try JSONEncoder().encode(update.stateSerialization), for: Self.engineStateKey)
            case .accountChange(let change):
                try handleAccountChange(change, engine: syncEngine)
            case .fetchedDatabaseChanges(let changes):
                // The zone deleted on the server (from another device's 「同时删掉 iCloud 里的副本」):
                // everything here is sent again only if sync is still on.
                if changes.deletions.contains(where: { $0.zoneID == Self.zoneID }) {
                    try sync.state.markAllPending()
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                    try queueLocalChanges()
                }
            case .fetchedRecordZoneChanges(let changes):
                try receive(changes.modifications.map(\.record))
            case .sentRecordZoneChanges(let sent):
                try handleSent(sent, engine: syncEngine)
            default:
                break
            }
        } catch {
            log.error("iCloud event failed: \(String(describing: error), privacy: .public)")
        }
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                          syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let uploadsAudio = settings().uploadsAudio
        let changes = syncEngine.state.pendingRecordZoneChanges.filter { change in
            guard context.options.scope.contains(change) else { return false }
            // Audio waits while the user has audio uploads off; the rest goes.
            if case .saveRecord(let id) = change, !uploadsAudio, id.recordName.hasPrefix("audio-") { return false }
            return true
        }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: changes) { id in
            self.ckRecord(for: id)
        }
    }

    // MARK: Records

    static func recordID(_ name: RecordName) -> CKRecord.ID {
        CKRecord.ID(recordName: name.description, zoneID: zoneID)
    }

    /// The CloudKit record for a pending exchange record: its payload in the encrypted values (an
    /// asset when larger than fits), and for audio the file.
    private func ckRecord(for id: CKRecord.ID) -> CKRecord? {
        do {
            let name = try RecordName(parsing: id.recordName)
            guard let entry = try sync.state.entry(name) else { return nil }
            let record: CKRecord
            if let fields = try sync.state.systemFields(name),
               let coder = try? NSKeyedUnarchiver(forReadingFrom: fields),
               let known = CKRecord(coder: coder) {
                coder.finishDecoding()
                record = known
            } else {
                record = CKRecord(recordType: name.type.rawValue, recordID: id)
            }
            let payload = try entry.record.encoded()
            if payload.count <= ExchangeRecord.inlinePayloadLimit {
                record.encryptedValues["payload"] = payload
                record["payloadAsset"] = nil
            } else {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("payload-\(UUID().uuidString)")
                try payload.write(to: file)
                record.encryptedValues["payload"] = nil
                record["payloadAsset"] = CKAsset(fileURL: file)
            }
            if name.type == .audio, let file = try sync.audioFile(sha256: name.key) {
                record["file"] = CKAsset(fileURL: file)
            }
            return record
        } catch {
            log.error("cannot build \(id.recordName, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func exchangeRecord(_ record: CKRecord) throws -> ExchangeRecord? {
        try Self.decodedExchangeRecord(record)
    }

    static func decodedExchangeRecord(_ record: CKRecord) throws -> ExchangeRecord? {
        if let data = record.encryptedValues["payload"] as? Data { return try ExchangeRecord(decoding: data) }
        if let asset = record["payloadAsset"] as? CKAsset, let url = asset.fileURL {
            return try ExchangeRecord(decoding: Data(contentsOf: url))
        }
        return nil
    }

    private func receive(_ records: [CKRecord]) throws {
        var exchange: [ExchangeRecord] = []
        for record in records where record.recordID.zoneID == Self.zoneID {
            guard let decoded = try? exchangeRecord(record) else {
                log.error("unreadable iCloud record \(record.recordID.recordName, privacy: .public)")
                continue
            }
            exchange.append(decoded)
        }
        try sync.receive(exchange)
        // System fields after receive: the entries exist now.
        for record in records where record.recordID.zoneID == Self.zoneID {
            if let name = try? RecordName(parsing: record.recordID.recordName) {
                try sync.state.setSystemFields(Self.encodedSystemFields(record), for: name)
            }
        }
        for record in records where record.recordType == RecordType.audio.rawValue {
            guard let asset = record["file"] as? CKAsset, let url = asset.fileURL,
                  let name = try? RecordName(parsing: record.recordID.recordName),
                  let audio = try? exchangeRecord(record)?.read(ExchangeAudio.self) else { continue }
            try sync.attachDownloadedAudio(sha256: name.key, format: audio.format, file: url)
        }
        // Whatever the merge sent back up (writes the sender lacked).
        try queueLocalChanges()
    }

    private func handleSent(_ sent: CKSyncEngine.Event.SentRecordZoneChanges, engine: CKSyncEngine) throws {
        var accepted: [ExchangeRecord] = []
        for record in sent.savedRecords {
            guard let name = try? RecordName(parsing: record.recordID.recordName) else { continue }
            try sync.state.setSystemFields(Self.encodedSystemFields(record), for: name)
            if let decoded = try? exchangeRecord(record) { accepted.append(decoded) }
        }
        try sync.state.markSent(accepted)
        var retry: [CKSyncEngine.PendingRecordZoneChange] = []
        for failure in sent.failedRecordSaves {
            let id = failure.record.recordID
            switch failure.error.code {
            case .serverRecordChanged:
                // Another device saved first: merge its record field by field, then send ours.
                if let server = failure.error.serverRecord {
                    try receive([server])
                    retry.append(.saveRecord(id))
                }
            case .zoneNotFound:
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                retry.append(.saveRecord(id))
            case .unknownItem:
                if let name = try? RecordName(parsing: id.recordName) { try sync.state.setSystemFields(nil, for: name) }
                retry.append(.saveRecord(id))
            case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy,
                 .notAuthenticated, .operationCancelled:
                // The engine retries these itself.
                break
            default:
                log.error("iCloud save failed for \(id.recordName, privacy: .public): \(failure.error.code.rawValue)")
            }
        }
        if !retry.isEmpty { engine.state.add(pendingRecordZoneChanges: retry) }
    }

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange, engine: CKSyncEngine) throws {
        switch change.changeType {
        case .signIn:
            try sync.state.markAllPending()
            try queueLocalChanges()
        case .switchAccounts, .signOut:
            // Another account's iCloud is not this library's: forget it, keep every recording.
            generation.withLock { $0 += 1 }
            try sync.state.reset()
        @unknown default:
            break
        }
    }

    static func encodedSystemFields(_ record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }
}

#endif

/// The user's choices for iCloud sync, kept by the app.
public struct CloudSyncSettings: Codable, Equatable, Sendable {
    /// Off until the user turns it on (ADR-017 decision 7).
    public var enabled: Bool
    /// Upload audio, not only text and metadata.
    public var uploadsAudio: Bool

    public init(enabled: Bool = false, uploadsAudio: Bool = true) {
        self.enabled = enabled
        self.uploadsAudio = uploadsAudio
    }
}

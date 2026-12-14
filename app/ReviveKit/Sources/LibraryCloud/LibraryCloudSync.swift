import CloudLibrary
import Foundation
import Library

/// The library's side of iCloud sync (features.md X31, ADR-017), with no CloudKit in it: it turns
/// what changed in the library into exchange records to send, and applies records that arrive.
/// The CloudKit layer only moves records; everything decided about them is here and tested.
///
/// Rules it keeps:
/// - A local change is found by comparing the library with the records last agreed on, so the
///   library needs no hooks and a change made while sync was off is still sent.
/// - Nothing here reaches a card (CLAUDE.md rules 2 and 3): a deletion from another device
///   removes the library's copy only.
/// - Two copies of one recording (the same card file copied on the phone and on the Mac) end up as
///   one exchange record; this device keeps its own row and maps it with an alias.
public final class LibraryCloudSync: Sendable {
    public let library: RecordingLibrary
    public let state: CloudState
    let audioFetches = AudioFetches()
    let audioAttach = AudioAttachLock()

    public init(library: RecordingLibrary, state: CloudState) {
        self.library = library
        self.state = state
    }

    public struct Report: Equatable, Sendable {
        /// Records that changed: sent from here (collect) or applied here (receive).
        public var changed: [RecordName] = []
        /// Records that could not be applied yet (their recording has not arrived).
        public var deferred: [RecordName] = []
        /// sha256 of audio a recording here waits for.
        public var audioToFetch: Set<String> = []
    }

    // MARK: Library -> records

    /// Writes every local change into its exchange record with one new stamp and marks it to be
    /// sent; a recording, note or folder gone from the library becomes a tombstone.
    @discardableResult
    public func collectLocalChanges(now: Date = Date()) throws -> Report {
        try foldLocalTwins(now: now)
        let snapshot = try library.snapshotForSync()
        var clock = try state.clock()
        let stamp = clock.tick(now: now)
        var report = Report()
        let desired = try desiredRecords(snapshot)
        for (name, content) in desired {
            if try state.entry(.tombstone(for: name)) != nil { continue }
            let entry = try state.entry(name)
            var record = entry?.record ?? ExchangeRecord(name: name)
            let changed = try content.write(into: &record, stamp: stamp)
            if changed || entry?.local != true {
                try state.save(.init(record: record, pending: changed || entry?.pending == true, local: true))
            }
            if changed { report.changed.append(name) }
        }
        for entry in try state.entries() where entry.local && desired[entry.record.name] == nil
            && Self.deletable.contains(entry.record.type) {
            try writeTombstone(for: entry.record.name, mergedInto: nil, stamp: stamp, now: now)
            report.changed.append(.tombstone(for: entry.record.name))
        }
        try state.saveClock(clock)
        report.changed.sort()
        report.audioToFetch = try audioToFetch()
        return report
    }

    /// Records gone from the library that the other devices must hear about. Audio is shared by
    /// every recording with the same bytes and is never deleted through a tombstone.
    static let deletable: Set<RecordType> = [.recording, .transcript, .summary, .chapters, .note, .folder]

    private enum Desired {
        case recording(ExchangeRecording), audio(ExchangeAudio), transcript(ExchangeTranscript),
             summary(ExchangeSummary), chapters(ExchangeChapters), note(ExchangeNote), folder(ExchangeFolder)

        func write(into record: inout ExchangeRecord, stamp: Stamp) throws -> Bool {
            switch self {
            case .recording(let c): return try record.write(c, stamp: stamp)
            case .audio(let c): return try record.write(c, stamp: stamp)
            case .transcript(let c): return try record.write(c, stamp: stamp)
            case .summary(let c): return try record.write(c, stamp: stamp)
            case .chapters(let c): return try record.write(c, stamp: stamp)
            case .note(let c): return try record.write(c, stamp: stamp)
            case .folder(let c): return try record.write(c, stamp: stamp)
            }
        }
    }

    private func desiredRecords(_ s: LibrarySnapshot) throws -> [RecordName: Desired] {
        var out: [RecordName: Desired] = [:]
        let devices = Dictionary(s.devices.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let transcripts = Dictionary(s.transcripts.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, _ in a })
        var recordingByNoteKey: [String: UUID] = [:]
        var exchangeIDs: [UUID: UUID] = [:]
        for r in s.recordings {
            let ex = try state.exchangeID(forLocal: r.id)
            exchangeIDs[r.id] = ex
            for key in NoteSource.keys(for: r) { recordingByNoteKey[key] = r.id }
            var marks = s.phoneMarks.filter { $0.recordingId == r.id }.map(\.offsetMs)
            if let deviceId = r.deviceId, let name = r.cardFileName {
                marks += s.cardMarks.filter { $0.deviceId == deviceId && $0.cardFileName == name }.map(\.offsetMs)
            }
            marks = marks.filter { $0 <= r.durationMs }
            let previous = try state.entry(.recording(ex))?.record.read(ExchangeRecording.self)
            out[.recording(ex)] = .recording(Mapping.recording(r, device: r.deviceId.flatMap { devices[$0] },
                                                               marksMs: marks, previous: previous))
            if !r.audioSha256.isEmpty, let size = audioSize(r), let audio = Mapping.audio(r, size: size),
               let name = try? RecordName.audio(sha256: r.audioSha256) {
                out[name] = .audio(audio)
            }
            if let t = transcripts[r.id] { out[.transcript(ex)] = .transcript(Mapping.transcript(t)) }
        }
        for summary in s.summaries {
            guard let ex = exchangeIDs[summary.recordingId] else { continue }
            out[.summary(ex)] = .summary(Mapping.summary(summary))
        }
        for list in s.chapterLists {
            guard let ex = exchangeIDs[list.recordingId] else { continue }
            out[.chapters(ex)] = .chapters(Mapping.chapters(list, transcript: transcripts[list.recordingId]))
        }
        for folder in s.folders { out[.folder(folder.id)] = .folder(Mapping.folder(folder)) }
        for note in s.notes {
            // A note of a recording still being made waits until the recording is in the library.
            guard let local = recordingByNoteKey[note.sourceKey], let ex = exchangeIDs[local] else { continue }
            let previous = try state.entry(.note(note.id))?.record.read(ExchangeNote.self)
            out[.note(note.id)] = .note(Mapping.note(note, recordingID: ex, previous: previous))
        }
        return out
    }

    private func audioSize(_ r: Recording) -> Int? {
        guard !r.audioPath.isEmpty else { return nil }
        let url = library.store.url(forAudioPath: r.audioPath)
        return (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    }

    private func writeTombstone(for name: RecordName, mergedInto: UUID?, stamp: Stamp, now: Date) throws {
        let tomb = try ExchangeRecord.make(.tombstone(for: name), ExchangeTombstone(deletedAt: now, mergedInto: mergedInto),
                                           stamp: stamp)
        try state.save(.init(record: tomb, pending: true, local: true))
        try state.remove(name)
    }

    // MARK: Records -> library

    private static let applyOrder: [RecordType] = [.folder, .recording, .audio, .transcript, .summary, .chapters, .note, .tombstone]

    /// Merges records that arrived from iCloud and applies what changed to the library. A
    /// merged record that holds writes the sender lacks is marked to be sent back.
    @discardableResult
    public func receive(_ records: [ExchangeRecord], now: Date = Date()) throws -> Report {
        var report = Report()
        func rank(_ r: ExchangeRecord) -> Int { Self.applyOrder.firstIndex(of: r.type) ?? Self.applyOrder.count }
        for remote in records.sorted(by: { (rank($0), $0.name) < (rank($1), $1.name) }) {
            if let last = remote.lastStamp {
                // Saved at once: folding two copies below ticks the same clock.
                var clock = try state.clock()
                clock.observe(last, now: now)
                try state.saveClock(clock)
            }
            if remote.type == .tombstone {
                try receiveTombstone(remote, now: now)
                continue
            }
            if var tomb = try state.entry(.tombstone(for: remote.name)) {
                // Deleted here: deletion wins, and the sender hears of it again.
                tomb.pending = true
                try state.save(tomb)
                continue
            }
            let entry = try state.entry(remote.name)
            let merge = ExchangeRecord.merge(local: entry?.record, remote: remote)
            if [.transcript, .summary].contains(remote.type) {
                for (field, lost) in merge.overwrittenLocal {
                    try state.addConflict(name: remote.name, field: field, value: lost, now: now)
                }
            }
            try state.save(.init(record: merge.record, pending: entry?.pending == true || merge.changesRemote,
                                 local: entry?.local == true))
            if merge.changesLocal || entry?.local != true {
                let applied = try apply(remote.name, now: now)
                try setLocal(remote.name, applied)
                if applied { report.changed.append(remote.name) } else { report.deferred.append(remote.name) }
            }
        }
        report.deferred = try retryDeferred(now: now)
        report.changed.sort()
        report.audioToFetch = try audioToFetch()
        return report
    }

    private func setLocal(_ name: RecordName, _ local: Bool) throws {
        guard var entry = try state.entry(name), entry.local != local else { return }
        entry.local = local
        try state.save(entry)
    }

    /// Applies records held back for want of their recording, until nothing more can be applied.
    private func retryDeferred(now: Date) throws -> [RecordName] {
        var left: [RecordName] = []
        for _ in 0..<2 {
            left = []
            var progress = false
            for entry in try state.entries() where !entry.local && Self.applyOrder.contains(entry.record.type)
                && entry.record.type != .tombstone {
                if try apply(entry.record.name, now: now) {
                    try setLocal(entry.record.name, true)
                    progress = true
                } else {
                    left.append(entry.record.name)
                }
            }
            if !progress { break }
        }
        return left.sorted()
    }

    /// True once the library holds what the record says.
    private func apply(_ name: RecordName, now: Date) throws -> Bool {
        guard let record = try state.entry(name)?.record else { return false }
        switch name.type {
        case .folder:
            guard let id = UUID(uuidString: name.key), let f = try record.read(ExchangeFolder.self) else { return false }
            try library.upsertFolderFromOtherDevice(Folder(id: id, name: f.name, createdAt: f.createdAt))
            return true
        case .recording:
            return try applyRecording(record, now: now)
        case .audio:
            return true
        case .transcript, .summary, .chapters:
            guard let ex = name.recordingID else { return false }
            let local = try state.localID(forExchange: ex)
            guard try library.recording(id: local) != nil else { return false }
            switch name.type {
            case .transcript:
                guard let t = try record.read(ExchangeTranscript.self) else { return false }
                try library.replaceTranscriptFromOtherDevice(Mapping.transcript(t, recordingId: local))
            case .summary:
                guard let s = try record.read(ExchangeSummary.self) else { return false }
                try library.replaceSummaryFromOtherDevice(Mapping.summary(s, recordingId: local))
            default:
                guard let c = try record.read(ExchangeChapters.self) else { return false }
                try library.replaceChapterListFromOtherDevice(
                    Mapping.chapterList(c, recordingId: local, transcript: try library.transcript(recordingId: local)))
            }
            return true
        case .note:
            guard let id = UUID(uuidString: name.key), let n = try record.read(ExchangeNote.self) else { return false }
            let local = try state.localID(forExchange: n.recordingID)
            guard try library.recording(id: local) != nil else { return false }
            try library.upsertNoteFromOtherDevice(RecordingNote(
                id: id, sourceKey: NoteSource.recording(local), offsetMs: n.offsetMs, text: n.text,
                createdAt: n.createdAt, trashedAt: n.trashedAt))
            return true
        case .tombstone:
            return true
        }
    }

    private func applyRecording(_ record: ExchangeRecord, now: Date) throws -> Bool {
        guard let ex = record.name.recordingID, let e = try record.read(ExchangeRecording.self) else { return false }
        let local = try state.localID(forExchange: ex)
        if try library.recording(id: local) != nil {
            try library.applyFromOtherDevice(recordingId: local, title: e.title, titleSource: Mapping.titleSource(e.titleSource),
                                             starredAt: e.starredAt, folderId: e.folderID, trashedAt: e.trashedAt, now: now)
            try library.replaceMarksFromOtherDevice(recordingId: local, offsetsMs: e.markOffsetsMs, now: now)
            return true
        }
        if let key = e.parsedContentKey, let twin = try localRecording(withKey: key) {
            try fold(local: twin, into: ex, now: now)
            return true
        }
        try library.insertFromOtherDevice(Mapping.newRecording(id: ex, e), marksMs: e.markOffsetsMs)
        return true
    }

    private func receiveTombstone(_ remote: ExchangeRecord, now: Date) throws {
        let entry = try state.entry(remote.name)
        let merged = ExchangeRecord.merge(local: entry?.record, remote: remote).record
        try state.save(.init(record: merged, pending: entry?.pending == true, local: true))
        guard let target = remote.name.target, let tomb = try merged.read(ExchangeTombstone.self) else { return }
        defer { try? state.remove(target) }
        switch target.type {
        case .recording:
            guard let ex = target.recordingID else { return }
            let local = try state.localID(forExchange: ex)
            guard let r = try library.recording(id: local) else { return }
            if let into = tomb.mergedInto {
                if r.isAudioPending, try library.recording(id: state.localID(forExchange: into)) != nil {
                    try library.deleteRecording(id: local)
                } else {
                    try state.setAlias(local: local, exchange: into)
                }
                try markAllForReapply()
            } else {
                // Deleted for good on another device: the library's copy goes. Never the card's.
                try library.deleteRecording(id: local)
            }
        case .note:
            if let id = UUID(uuidString: target.key) { try library.deleteNoteFromOtherDevice(id: id) }
        case .folder:
            if let id = UUID(uuidString: target.key) { try library.deleteFolder(id: id) }
        default:
            // A transcript, summary or chapters go with their recording.
            break
        }
    }

    // MARK: Two copies of one recording

    /// The library's recording whose content key is `key`, by what this device can compute or was
    /// told by the record it last agreed on.
    private func localRecording(withKey key: ContentKey) throws -> UUID? {
        try localContentKeys().first { $0.value == key }?.key
    }

    private func localContentKeys() throws -> [UUID: ContentKey] {
        let s = try library.snapshotForSync()
        let devices = Dictionary(s.devices.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [UUID: ContentKey] = [:]
        for r in s.recordings {
            let ex = try state.exchangeID(forLocal: r.id)
            let previous = try state.entry(.recording(ex))?.record.read(ExchangeRecording.self)
            let mapped = Mapping.recording(r, device: r.deviceId.flatMap { devices[$0] }, marksMs: [], previous: previous)
            if let key = mapped.parsedContentKey { out[r.id] = key }
        }
        return out
    }

    /// Folds the exchange id of a local recording and another exchange id of the same recording
    /// into the smaller of the two (ADR-017 decision 3). The local row stays; the other id gets a
    /// tombstone that points at the kept one.
    private func fold(local: UUID, into other: UUID, now: Date) throws {
        let mine = try state.exchangeID(forLocal: local)
        guard mine != other else { return }
        let keep = mine.uuidString.lowercased() < other.uuidString.lowercased() ? mine : other
        let drop = keep == mine ? other : mine
        var clock = try state.clock()
        let stamp = clock.tick(now: now)
        for type in [RecordType.recording, .transcript, .summary, .chapters] {
            let keepName = Self.name(type, keep), dropName = Self.name(type, drop)
            guard let dropped = try state.entry(dropName)?.record else { continue }
            let kept = try state.entry(keepName)?.record
            var merged: ExchangeRecord?
            if type == .recording {
                var record = kept.map { Duplicates.fold(dropped, into: $0) }
                    ?? ExchangeRecord(name: keepName, schema: dropped.schema, fields: dropped.fields)
                if let kept, let a = try kept.read(ExchangeRecording.self), let b = try dropped.read(ExchangeRecording.self),
                   let c = try record.read(ExchangeRecording.self) {
                    try record.write(Self.combine(c, a, b), stamp: stamp)
                }
                merged = record
            } else {
                merged = Duplicates.adopt(dropped, into: keep, over: kept)
            }
            if let merged { try state.save(.init(record: merged, pending: true, local: false)) }
            try writeTombstone(for: dropName, mergedInto: keep, stamp: stamp, now: now)
        }
        try state.saveClock(clock)
        try state.setAlias(local: local, exchange: keep)
        try markAllForReapply()
        _ = try retryDeferred(now: now)
    }

    /// Two rows here for one recording: a copy that arrived from another device before this
    /// device stored its own (the same card file synced here later). The arrived row has no
    /// audio yet; it goes, and its records move to the stored one.
    private func foldLocalTwins(now: Date) throws {
        let keys = try localContentKeys()
        let groups = Dictionary(grouping: keys.keys, by: { keys[$0]! }).values.filter { $0.count > 1 }
        guard !groups.isEmpty else { return }
        for ids in groups {
            let rows = try ids.compactMap { try library.recording(id: $0) }
            let stored = rows.filter { !$0.isAudioPending }
            guard stored.count == 1, let keeper = stored.first else { continue }
            for twin in rows where twin.id != keeper.id {
                let twinExchange = try state.exchangeID(forLocal: twin.id)
                try library.deleteRecording(id: twin.id)
                try state.setAlias(local: twin.id, exchange: twin.id)
                try fold(local: keeper.id, into: twinExchange, now: now)
            }
        }
    }

    /// Two copies made apart have no shared history, so a newer stamp on one says nothing about
    /// what the user meant: what either copy was given by hand is kept. A title the user typed
    /// beats an AI one, which beats the file name and the default date; a star, a folder and the
    /// marks of either copy stay; the recording leaves 最近删除 unless both copies were in it.
    static func combine(_ merged: ExchangeRecording, _ a: ExchangeRecording, _ b: ExchangeRecording) -> ExchangeRecording {
        func rank(_ s: String?) -> Int {
            switch s {
            case "user": 3
            case "ai": 2
            case "imported": 1
            default: 0
            }
        }
        var out = merged
        for x in [a, b] where rank(x.titleSource) > rank(out.titleSource) {
            out.title = x.title
            out.titleSource = x.titleSource
        }
        if out.starredAt == nil { out.starredAt = a.starredAt ?? b.starredAt }
        if out.folderID == nil { out.folderID = a.folderID ?? b.folderID }
        if a.trashedAt == nil || b.trashedAt == nil { out.trashedAt = nil }
        out.markOffsetsMs = Array(Set(a.markOffsetsMs + b.markOffsetsMs)).sorted()
        return out
    }

    private static func name(_ type: RecordType, _ id: UUID) -> RecordName {
        switch type {
        case .transcript: .transcript(id)
        case .summary: .summary(id)
        case .chapters: .chapters(id)
        default: .recording(id)
        }
    }

    /// After a fold every record about a recording may point at another row: apply them again.
    private func markAllForReapply() throws {
        for var entry in try state.entries() where entry.local && entry.record.type != .tombstone {
            entry.local = false
            try state.save(entry)
        }
    }

    // MARK: Audio files

    /// A stored audio file with these bytes, to upload.
    public func audioFile(sha256: String) throws -> URL? {
        guard let r = try library.recordings().first(where: { $0.audioSha256 == sha256 && !$0.audioPath.isEmpty }) else {
            return nil
        }
        return library.store.url(forAudioPath: r.audioPath)
    }

    /// Downloaded audio: given to every recording here that waits for these bytes, each checked
    /// against its sha256. Returns how many got it; `file` is left where it was.
    @discardableResult
    public func attachDownloadedAudio(sha256: String, format: String, file: URL) throws -> Int {
        try audioAttach.withLock { try attachLocked(sha256: sha256, format: format, file: file) }
    }

    /// `attachDownloadedAudio` with `audioAttach` held. A copy not moved into the store is removed.
    func attachLocked(sha256: String, format: String, file: URL) throws -> Int {
        var attached = 0
        for r in try library.recordings() where r.isAudioPending && r.audioSha256 == sha256 {
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("cloud-\(UUID().uuidString)").appendingPathExtension(format)
            defer { try? FileManager.default.removeItem(at: copy) }
            try FileManager.default.copyItem(at: file, to: copy)
            if try library.attachAudio(recordingId: r.id, file: copy) { attached += 1 }
        }
        return attached
    }

    /// sha256 of audio that recordings here are waiting for.
    public func audioToFetch() throws -> Set<String> {
        Set(try library.recordings().filter(\.isAudioPending).map(\.audioSha256))
    }
}

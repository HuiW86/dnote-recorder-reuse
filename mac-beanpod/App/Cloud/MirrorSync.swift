import Foundation
import Library

/// beanpod's library and the iCloud mirror, both ways (features.md X31, ADR-017).
///
/// The mirror is a ReviveKit library under Application Support/RevivePod/Cloud that only this
/// class writes on the Mac side; `LibraryCloudSync` moves it to and from iCloud exactly as on the
/// iPhone. Each beanpod recording with audio gets one mirror row (a link). For each link and each
/// `MirrorPart`, the digest each side had after the last pass tells which side changed since:
/// that side's value is copied to the other. When both changed, beanpod's goes into the mirror
/// and iCloud's merge decides from there.
///
/// Deleting for good on either side deletes on the other, but what arrives from iCloud only ever
/// moves a beanpod recording to 最近删除. Nothing here touches a card or the D·NOTE library.
@MainActor
final class MirrorSync {
    struct Link: Codable, Equatable {
        var bean: UInt32
        var library: UUID
        /// Written before the mirror row: a run that stopped before the row was stored leaves a
        /// pending link, which is dropped and made again rather than read as a deletion.
        var pending = false
        var beanDigests: [String: String] = [:]
        var mirrorDigests: [String: String] = [:]
    }

    struct State: Codable, Equatable {
        var links: [Link] = []
        /// Projects / folders both sides had after the last pass, with their names.
        var folders: [UUID: String] = [:]
    }

    /// The card and file of a D·NOTE recording, so its mirror row gets the same content key as
    /// the iPhone's copy of that file (ADR-017 decision 3).
    struct CardOrigin: Sendable {
        var sn: String
        var fileName: String
        var fileSize: Int?
    }

    struct Report: Equatable {
        var pushed = 0
        var pulled = 0
        var uploaded = 0
        var imported = 0
        var deletedInMirror = 0
        var trashedHere = 0
        var held = false

        var isEmpty: Bool { self == Report() }
    }

    let mirror: RecordingLibrary
    private weak var store: BeanStore?
    private let stateURL: URL
    private(set) var state: State
    /// The D·NOTE library's card and file for a beanpod card recording (DEBUG builds only).
    var cardOrigin: (UUID) -> CardOrigin? = { _ in nil }
    private var libraryDirty = false
    private var trashDirty = false

    init(store: BeanStore, mirror: RecordingLibrary, stateURL: URL) {
        self.store = store
        self.mirror = mirror
        self.stateURL = stateURL
        state = (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    /// One pass: projects, then every linked pair, then new recordings on either side. Passes
    /// repeat while new links were made, so their content follows in the same call.
    @discardableResult
    func reconcile(now: Date = Date()) async throws -> Report {
        var report = Report()
        for _ in 0..<3 {
            try reconcileFolders()
            try settleLinks(now: now, report: &report)
            saveBean()
            saveState()
            var made = try await uploadNew(now: now, report: &report)
            made += try await importNew(report: &report)
            saveState()
            if made == 0 { break }
        }
        return report
    }

    // MARK: Projects and folders (the same UUID on both sides)

    private func reconcileFolders() throws {
        guard let store else { return }
        let folders = Dictionary(try mirror.folders().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let projects = Dictionary(store.projects.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for id in Set(folders.keys).union(projects.keys) {
            switch (projects[id], folders[id]) {
            case let (p?, f?) where p.name != f.name:
                if state.folders[id] != p.name {
                    try mirror.upsertFolderFromOtherDevice(Folder(id: id, name: p.name, createdAt: f.createdAt))
                } else {
                    store.renameProject(id, to: f.name)
                }
            case (_?, _?):
                break
            case let (p?, nil):
                if state.folders[id] != nil {
                    store.deleteProject(id)
                } else {
                    try mirror.upsertFolderFromOtherDevice(Folder(id: id, name: p.name, createdAt: p.created))
                }
            case let (nil, f?):
                if state.folders[id] != nil {
                    try mirror.deleteFolder(id: id)
                } else {
                    store.addProjectFromOtherDevice(Project(id: f.id, name: f.name, created: f.createdAt))
                }
            case (nil, nil):
                break
            }
        }
        state.folders = Dictionary(store.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: Linked pairs

    private func settleLinks(now: Date, report: inout Report) throws {
        guard let store else { return }
        let snapshot = try mirror.snapshotForSync()
        let rows = Dictionary(snapshot.recordings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let transcripts = Dictionary(snapshot.transcripts.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, _ in a })
        let summaries = Dictionary(snapshot.summaries.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, _ in a })
        var marks = Dictionary(grouping: snapshot.phoneMarks, by: \.recordingId).mapValues { $0.map(\.offsetMs) }
        for r in snapshot.recordings {
            guard let device = r.deviceId, let name = r.cardFileName else { continue }
            let card = snapshot.cardMarks.filter { $0.deviceId == device && $0.cardFileName == name }.map(\.offsetMs)
            if !card.isEmpty { marks[r.id, default: []] += card }
        }

        // A library that did not load whole must not read as the user deleting everything
        // (deleting for good reaches every device): hold the deletions of a pass that would
        // remove most linked recordings at once.
        let confirmed = state.links.filter { !$0.pending }
        let present = Set(store.recordings.filter(\.downloaded).map(\.id)).union(store.trash.map(\.recording.id))
        let goneHere = confirmed.filter { !present.contains($0.bean) && rows[$0.library] != nil }.count
        let goneThere = confirmed.filter { present.contains($0.bean) && rows[$0.library] == nil }.count
        let hold = confirmed.count > 3 && max(goneHere, goneThere) * 2 > confirmed.count
        if hold { report.held = true; store.addLog("iCloud 同步：这次要删的录音太多（\(max(goneHere, goneThere)) 条），先不动") }

        var kept: [Link] = []
        for var link in state.links {
            let here = bean(link.bean)
            let row = rows[link.library]
            if link.pending {
                // The row never made it: the recording is uploaded again as new.
                guard row != nil else { continue }
                link.pending = false
            }
            switch (here, row) {
            case (nil, nil):
                continue
            case (nil, _?):
                if hold { kept.append(link); continue }
                try mirror.deleteRecording(id: link.library)
                report.deletedInMirror += 1
                continue
            case (let b?, nil):
                if hold { kept.append(link); continue }
                // Deleted for good on another device, or merged into its twin: into 最近删除 here.
                if !b.trashed, store.moveToTrash(link.bean) != nil {
                    report.trashedHere += 1
                    store.addLog("iCloud 同步：另一台设备删掉了 \(link.bean)，移到最近删除")
                }
                continue
            case let (b?, r?):
                try settle(&link, bean: b.recording, trashed: b.trashed, row: r, transcript: transcripts[r.id],
                           summary: summaries[r.id], marks: Set(marks[r.id] ?? []).sorted(), now: now, report: &report)
                kept.append(link)
            }
        }
        state.links = kept
    }

    private func settle(_ link: inout Link, bean b: Recording, trashed: Bool, row: Library.Recording,
                        transcript: Transcript?, summary: Summary?, marks: [Int], now: Date, report: inout Report) throws {
        let id = b.id
        let libraryID = row.id
        try settle(.meta, &link, bean: MirrorView.meta(b, trashed: trashed), mirror: MirrorView.meta(row), report: &report,
                   push: { v in
                       var r = row
                       MirrorView.apply(v, to: &r, now: now)
                       if let folder = r.folderId, try !self.mirror.folders().contains(where: { $0.id == folder }) {
                           r.folderId = nil
                       }
                       try self.mirror.applyFromOtherDevice(recordingId: libraryID, title: r.title, titleSource: r.titleSource,
                                                            starredAt: r.starredAt, folderId: r.folderId,
                                                            trashedAt: r.trashedAt, now: now)
                       return MirrorView.meta(r)
                   },
                   pull: { v in
                       self.moveBean(id, toTrash: v.trashed)
                       self.updateBean(id) { r in
                           var meta = v
                           if let folder = meta.folder, self.store?.project(folder) == nil { meta.folder = nil }
                           MirrorView.apply(meta, to: &r)
                       }
                       return self.bean(id).map { MirrorView.meta($0.recording, trashed: $0.trashed) } ?? v
                   })
        try settle(.marks, &link, bean: MirrorView.marks(b), mirror: marks, report: &report,
                   push: { v in
                       try self.mirror.replaceMarksFromOtherDevice(recordingId: libraryID, offsetsMs: v, now: now)
                       return v
                   },
                   pull: { v in
                       self.updateBean(id) { MirrorView.apply(marks: v, to: &$0) }
                       return v
                   })
        try settle(.transcript, &link, bean: MirrorView.transcript(b), mirror: MirrorView.transcript(transcript), report: &report,
                   push: { v in
                       // A transcript is never taken away from the other side.
                       guard let v else { return MirrorView.transcript(transcript) }
                       let t = MirrorView.transcript(v, recordingId: libraryID, previous: transcript, now: now)
                       try self.mirror.replaceTranscriptFromOtherDevice(t)
                       return MirrorView.transcript(t)
                   },
                   pull: { v in
                       guard let v else { return MirrorView.transcript(b) }
                       self.updateBean(id) { MirrorView.apply(v, to: &$0) }
                       return self.bean(id).flatMap { MirrorView.transcript($0.recording) }
                   })
        try settle(.summary, &link, bean: MirrorView.summary(b), mirror: MirrorView.summary(summary), report: &report,
                   push: { v in
                       guard let v else { return MirrorView.summary(summary) }
                       let s = MirrorView.summary(v, recordingId: libraryID, title: b.displayTitle, previous: summary, now: now)
                       try self.mirror.replaceSummaryFromOtherDevice(s)
                       return MirrorView.summary(s)
                   },
                   pull: { v in
                       guard let v else { return MirrorView.summary(b) }
                       self.updateBean(id) { MirrorView.apply(v, to: &$0) }
                       return self.bean(id).flatMap { MirrorView.summary($0.recording) }
                   })
    }

    /// Copies one part to the side that did not change. `push` writes beanpod's value into the
    /// mirror, `pull` the mirror's into beanpod; each returns what its side holds afterwards.
    private func settle<V: Encodable & Equatable>(_ part: MirrorPart, _ link: inout Link, bean: V, mirror: V,
                                                  report: inout Report, push: (V) throws -> V, pull: (V) throws -> V) throws {
        let key = part.rawValue
        var beanDigest = MirrorView.digest(bean)
        var mirrorDigest = MirrorView.digest(mirror)
        if bean != mirror {
            if link.beanDigests[key] != beanDigest {
                mirrorDigest = MirrorView.digest(try push(bean))
                report.pushed += 1
            } else if link.mirrorDigests[key] != mirrorDigest {
                beanDigest = MirrorView.digest(try pull(mirror))
                report.pulled += 1
            }
        }
        link.beanDigests[key] = beanDigest
        link.mirrorDigests[key] = mirrorDigest
    }

    // MARK: New on beanpod's side

    /// beanpod recordings with audio and no mirror row yet. 最近删除, 语音输入 and text-only notes
    /// stay on this Mac.
    func uploadCandidates() -> [Recording] {
        guard let store else { return [] }
        let linked = Set(state.links.map(\.bean))
        let fm = FileManager.default
        return store.recordings.filter { r in
            r.downloaded && !r.inProgress && !r.isDictation && !r.textOnly && !linked.contains(r.id)
                && (fm.fileExists(atPath: store.wavURL(r.id).path) || fm.fileExists(atPath: store.oggURL(r.id).path))
        }
    }

    private func uploadNew(now: Date, report: inout Report) async throws -> Int {
        var made = 0
        for candidate in uploadCandidates() {
            guard let store, bean(candidate.id) != nil, !state.links.contains(where: { $0.bean == candidate.id }) else { continue }
            let libraryID = UUID()
            state.links.append(Link(bean: candidate.id, library: libraryID, pending: true))
            saveState()
            do {
                try await upload(candidate, as: libraryID, store: store, now: now)
                if let i = state.links.firstIndex(where: { $0.library == libraryID }) { state.links[i].pending = false }
                made += 1
                report.uploaded += 1
            } catch {
                state.links.removeAll { $0.library == libraryID }
                store.addLog("iCloud 同步：\(candidate.id) 没能放进同步库：\(error.localizedDescription)")
            }
            saveState()
        }
        return made
    }

    private func upload(_ r: Recording, as libraryID: UUID, store: BeanStore, now: Date) async throws {
        let card = r.isDNoteCard ? r.cardRecording.flatMap(cardOrigin) : nil
        let ogg = store.oggURL(r.id)
        let wav = store.wavURL(r.id)
        // A card recording goes up as the card's own Ogg, byte for byte what the iPhone stored.
        let keepsOgg = card != nil && FileManager.default.fileExists(atPath: ogg.path)
        let staged = FileManager.default.temporaryDirectory
            .appendingPathComponent("revivepod-cloud-\(libraryID.uuidString).\(keepsOgg ? "ogg" : "m4a")")
        let sha = try await Task.detached {
            if keepsOgg {
                try? FileManager.default.removeItem(at: staged)
                try FileManager.default.copyItem(at: ogg, to: staged)
            } else {
                try BridgeFiles.m4a(fromWAV: wav, to: staged)
            }
            return try BridgeFiles.sha256Hex(file: staged)
        }.value
        defer { try? FileManager.default.removeItem(at: staged) }
        var deviceID: UUID?
        if let card {
            deviceID = try mirror.upsertDevice(sn: card.sn) { d in if d.name.isEmpty { d.name = "录音卡" } }.id
        }
        let startedAt = r.date ?? now
        let row = Library.Recording(id: libraryID, deviceId: deviceID, source: card == nil ? .import : .card,
                                    cardFileName: card?.fileName, cardFileSize: card?.fileSize, startedAt: startedAt,
                                    durationMs: MirrorView.ms(r.duration), audioPath: "", audioSha256: sha,
                                    title: Library.Recording.defaultTitle(for: startedAt), createdAt: now, updatedAt: now)
        try mirror.insertFromOtherDevice(row, marksMs: [])
        guard try mirror.attachAudio(recordingId: libraryID, file: staged) else {
            try? mirror.deleteRecording(id: libraryID)
            throw BridgeFiles.NoAudio()
        }
    }

    // MARK: New on iCloud's side

    private func importNew(report: inout Report) async throws -> Int {
        guard let store else { return 0 }
        let linked = Set(state.links.map(\.library))
        var made = 0
        for row in try mirror.recordings() where !linked.contains(row.id) && row.trashedAt == nil && row.hasAudio {
            let audio = mirror.store.url(forAudioPath: row.audioPath)
            let staging = FileManager.default.temporaryDirectory.appendingPathComponent("revivepod-cloud-\(row.id.uuidString)")
            let wav = staging.appendingPathExtension("wav")
            let ogg = staging.appendingPathExtension("ogg")
            do {
                let seconds = try await Task.detached { try BridgeFiles.storeForBeanpod(audio: audio, wav: wav, ogg: ogg) }.value
                // Linked while this ran (another pass): nothing to add.
                guard !state.links.contains(where: { $0.library == row.id }) else { continue }
                let id = store.newRecordingID(near: row.startedAt)
                let fm = FileManager.default
                try fm.moveItem(at: wav, to: store.wavURL(id))
                if fm.fileExists(atPath: ogg.path) { try? fm.moveItem(at: ogg, to: store.oggURL(id)) }
                let size = (try? fm.attributesOfItem(atPath: audio.path)[.size] as? Int) ?? 0
                var rec = Recording(id: id, size: UInt32(clamping: size), date: row.startedAt, duration: seconds)
                rec.downloaded = true
                rec.origin = switch row.source {
                case .card: Recording.dnoteCardOrigin
                case .phone, .realtime: "iPhone"
                case .import: "iCloud"
                }
                store.recordings.append(rec)
                store.recordings.sort { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
                guard store.saveLibrary() else {
                    store.recordings.removeAll { $0.id == id }
                    try? fm.removeItem(at: store.wavURL(id))
                    try? fm.removeItem(at: store.oggURL(id))
                    continue
                }
                // beanpod's side is what it is now; the mirror's content follows on the next pass.
                var link = Link(bean: id, library: row.id)
                for part in MirrorPart.allCases { link.beanDigests[part.rawValue] = beanDigest(part, rec) }
                state.links.append(link)
                made += 1
                report.imported += 1
                store.addLog("iCloud 同步：收到另一台设备的录音 → \(id)（\(Int(seconds)) 秒）")
            } catch {
                try? FileManager.default.removeItem(at: wav)
                try? FileManager.default.removeItem(at: ogg)
                store.addLog("iCloud 同步：另一台设备的录音没转进来：\(error.localizedDescription)")
            }
        }
        return made
    }

    private func beanDigest(_ part: MirrorPart, _ r: Recording) -> String {
        switch part {
        case .meta: MirrorView.digest(MirrorView.meta(r, trashed: false))
        case .marks: MirrorView.digest(MirrorView.marks(r))
        case .transcript: MirrorView.digest(MirrorView.transcript(r))
        case .summary: MirrorView.digest(MirrorView.summary(r))
        }
    }

    // MARK: beanpod's side

    private func bean(_ id: UInt32) -> (recording: Recording, trashed: Bool)? {
        guard let store else { return nil }
        if let r = store.recordings.first(where: { $0.id == id && $0.downloaded }) { return (r, false) }
        if let e = store.trash.first(where: { $0.recording.id == id }) { return (e.recording, true) }
        return nil
    }

    private func updateBean(_ id: UInt32, _ change: (inout Recording) -> Void) {
        guard let store else { return }
        if let i = store.recordings.firstIndex(where: { $0.id == id && $0.downloaded }) {
            change(&store.recordings[i])
            libraryDirty = true
        } else if let k = store.trash.firstIndex(where: { $0.recording.id == id }) {
            change(&store.trash[k].recording)
            trashDirty = true
        }
    }

    private func moveBean(_ id: UInt32, toTrash: Bool) {
        guard let store, let current = bean(id), current.trashed != toTrash else { return }
        if toTrash {
            store.moveToTrash(id)
        } else if let entry = store.trash.first(where: { $0.recording.id == id }) {
            store.restore([entry.id])
        }
    }

    private func saveBean() {
        guard let store else { return }
        if libraryDirty { store.saveLibrary() }
        if trashDirty { store.saveTrash() }
        libraryDirty = false
        trashDirty = false
    }

    private func saveState() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }
}

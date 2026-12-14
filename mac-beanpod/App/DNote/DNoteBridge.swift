#if DEBUG
import AppModel
import BeanKit
import CardLink
import Foundation
import Library
import Observation
import SyncEngine

/// D·NOTE cards in this beanpod-based Mac app (docs/adr/014).
///
/// The card side is the iPhone's, unchanged: `CardCopyModel` copies the card's recordings into
/// a ReviveKit library on this Mac, read-only. It never pairs, never starts or stops a
/// recording and never deletes from the card (CLAUDE.md rules 1-3; `SyncEngine.Options
/// .downloadsOnly`). Only once a recording is committed there, audio complete, is it copied
/// into beanpod's library (`BeanStore.storeDNoteRecording`), where beanpod transcribes and
/// summarizes it like any other.
///
/// DEBUG builds only, as on the old Mac app (#166): a card serves its files to any device, so
/// a release build would copy anyone's card.
@MainActor
@Observable
final class DNoteBridge {
    /// beanpod's `Recording.origin` for these recordings; shown as 「录音卡」.
    static let origin = Recording.dnoteCardOrigin

    let library: RecordingLibrary?
    let libraryError: String?
    private(set) var cards: CardCopyModel?
    @ObservationIgnored private let preferences = Preferences()
    @ObservationIgnored private weak var store: BeanStore?
    @ObservationIgnored private var observation: LibraryObservation?
    @ObservationIgnored private var recovered = false
    /// ReviveKit recording id → beanpod recording id. Kept after the beanpod copy is deleted,
    /// so a recording deleted in beanpod is not copied again.
    @ObservationIgnored private var mirrored: [String: UInt32] {
        didSet { UserDefaults.standard.set(mirrored.mapValues { NSNumber(value: $0) }, forKey: Self.mirroredKey) }
    }
    private static let mirroredKey = "dnoteMirrored"

    init(forTesting: Bool = false) {
        if forTesting {
            mirrored = [:]
            library = nil
            libraryError = nil
            return
        }
        mirrored = (UserDefaults.standard.dictionary(forKey: Self.mirroredKey) as? [String: NSNumber] ?? [:])
            .mapValues(\.uint32Value)
        do {
            // Not beanpod's folder: the ReviveKit library keeps the card's sync state (what was
            // copied, partial downloads) apart from beanpod's JSON library.
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(BeanStore.demo ? "RevivePod/Demo/DNote" : "RevivePod/DNote", isDirectory: true)
            let opened = RecordingLibrary(database: try AppDatabase.onDisk(directory: root), store: try AudioStore(root: root))
            recovered = (try? opened.recoverAfterLaunch(removesOrphans: false)) != nil
            library = opened
            libraryError = nil
        } catch {
            library = nil
            libraryError = String(describing: error)
        }
    }

    /// Starts copying committed card recordings into `store`, and waits for a card connected
    /// before (no Bluetooth prompt until the user has connected one).
    func attach(_ store: BeanStore) {
        self.store = store
        guard let library, observation == nil else { return }
        observation = library.observeRecordings(onError: { _ in }) { [weak self] recordings in
            self?.mirror(recordings)
        }
        if preferences.currentDeviceId != nil, !BeanStore.demo { startCards() }
    }

    /// Bluetooth and the card model; asks for Bluetooth the first time.
    @discardableResult
    func startCards() -> CardCopyModel? {
        if let cards { return cards }
        guard let library else { return nil }
        // Partial downloads from before a crash are not trusted until launch recovery ran.
        if !recovered { recovered = (try? library.recoverAfterLaunch(removesOrphans: false)) != nil }
        guard recovered else { return nil }
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        cards = try? CardCopyModel(link: BluetoothCardLink(), library: library, preferences: preferences,
                                   syncOptions: SyncEngine.Options(appBuild: build))
        return cards
    }

    /// The card and file a copied recording came from, for iCloud sync's content key (ADR-017
    /// decision 3): read from this Mac's D·NOTE library, never from the card.
    func cardOrigin(of id: UUID) -> MirrorSync.CardOrigin? {
        guard let library, let r = try? library.recording(id: id), let deviceId = r.deviceId, let name = r.cardFileName,
              let device = try? library.device(id: deviceId) else { return nil }
        return MirrorSync.CardOrigin(sn: device.sn, fileName: name, fileSize: r.cardFileSize)
    }

    private func mirror(_ recordings: [Library.Recording]) {
        guard let store, let library else { return }
        for recording in recordings where recording.source == .card && mirrored[recording.id.uuidString] == nil {
            // Already in beanpod (or its 最近删除) from a run that stopped before noting it. Matched by
            // the ReviveKit id stored with it, not the start time: two cards can start in the same
            // second (#181 review).
            if let existing = store.recordings.first(where: { $0.cardRecording == recording.id })
                ?? store.trash.map(\.recording).first(where: { $0.cardRecording == recording.id }) {
                mirrored[recording.id.uuidString] = existing.id
                continue
            }
            let url = library.store.url(forAudioPath: recording.audioPath)
            guard let ogg = try? Data(contentsOf: url) else { continue }
            // nil: not stored (beanpod said why); tried again on the next change or launch.
            // Ids this bridge ever handed out stay taken, even after the beanpod copy was deleted
            // for good, so a later recording never reuses one (#181 review).
            if let id = store.storeDNoteRecording(ogg: ogg, startedAt: recording.startedAt, cardRecording: recording.id,
                                                  taken: Set(mirrored.values)) {
                mirrored[recording.id.uuidString] = id
            }
        }
    }
}

private struct IndexNotSaved: LocalizedError {
    var errorDescription: String? { "录音库索引没能写盘（磁盘可能满了）" }
}

/// The Ogg held no Opus packet beanpod could read.
private struct NoOpusAudio: LocalizedError {
    var errorDescription: String? { "文件里没有能解码的音频" }
}

extension BeanStore {
    static let dnoteIDBit: UInt32 = 0x8000_0000

    /// A D·NOTE recording, already stored as Ogg Opus by ReviveKit: kept as .ogg and decoded to
    /// beanpod's 16 kHz WAV for playback and transcription, like `storeCardFile`. Returns the
    /// beanpod id, or nil when it could not be stored.
    func storeDNoteRecording(ogg: Data, startedAt: Date, cardRecording: UUID? = nil, taken: Set<UInt32> = []) -> UInt32? {
        // beanpod numbers 录音豆 recordings by their start second, and its 录音豆 sync matches by
        // that number alone. D·NOTE ids take the upper half (start second | 2^31), which 录音豆
        // seconds do not reach before 2038, so a 录音豆 file never replaces one of these.
        let startSecond = UInt32(max(0, min(Double(Int32.max), startedAt.timeIntervalSince1970)))
        var id = Self.dnoteIDBit | startSecond
        // Not one in 最近删除 either: restoring that one would replace this recording's files.
        let used = taken.union(recordings.map(\.id)).union(trash.map(\.recording.id))
        while used.contains(id) { id = Self.dnoteIDBit | (id &+ 1) }
        do {
            let packets = OggOpus.packets(fromOgg: ogg)
            guard let first = packets.first, let perPacket = OggOpus.samplesPerPacket(first) else { throw NoOpusAudio() }
            try ogg.write(to: oggURL(id), options: .atomic)
            let seconds = try OpusDecoder.writeWAV(packets: packets, to: wavURL(id), framesPerPacket: UInt32(perPacket))
            var rec = Recording(id: id, size: UInt32(ogg.count), date: startedAt, duration: seconds)
            rec.downloaded = true
            rec.origin = DNoteBridge.origin
            rec.cardRecording = cardRecording
            recordings.append(rec)
            recordings.sort { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
            // Not on disk: undo, so the bridge tries again instead of marking it copied.
            guard saveLibrary() else {
                recordings.removeAll { $0.id == id }
                throw IndexNotSaved()
            }
            // No serial, Bluetooth address or bond id in beanpod's log (CLAUDE.md rule 4).
            addLog("录音卡的录音存好了 → \(id)（\(Int(seconds)) 秒）")
            // Copied only: transcribing and summarizing wait for the user (docs/adr/014).
            return id
        } catch {
            try? FileManager.default.removeItem(at: oggURL(id))
            try? FileManager.default.removeItem(at: wavURL(id))
            addLog("录音卡的录音没转进来：\(error.localizedDescription)")
            return nil
        }
    }
}
#endif

import Foundation
import Library
import LibraryCloud
import Observation

/// 等待下载的音频 (features.md X31, ADR-017 decision 6): recordings another device put in iCloud
/// whose text arrived here but whose audio waits for the user to ask. `MirrorSync.importNew` only
/// takes rows that have their audio, so these never reach beanpod's library on their own.
///
/// Asking downloads them one at a time with `ICloudLibrary.fetchAudio(recordingId:)` into the
/// mirror, then runs the usual reconcile so `importNew` adds each to beanpod's library once. Nothing
/// is written to beanpod's side here: no file and no entry before `importNew` makes them.
///
/// Each connect (sync started, stopped, started again) is a new session: what an older session's
/// download comes back with changes nothing on screen.
@MainActor
@Observable
final class MirrorAudioDownloads {
    struct Item: Identifiable, Equatable {
        let id: UUID
        var title: String
        var startedAt: Date
        var durationMs: Int
        /// Its audio is in the mirror already (downloaded here, not yet in beanpod's library).
        var downloaded = false
    }

    enum Phase: Equatable {
        case queued
        case downloading
        /// Downloaded into the mirror; reconcile is adding it to beanpod's library.
        case importing
        case failed(String, canRetry: Bool)

        var isActive: Bool {
            switch self {
            case .queued, .downloading, .importing: true
            case .failed: false
            }
        }
    }

    /// What one session downloads from and imports with.
    struct Source {
        var sync: MirrorSync
        var fetch: @MainActor (UUID) async -> AudioFetchResult
        /// One reconcile pass that has finished when this returns (it waits for a pass already running).
        var importNow: @MainActor () async -> Void
        var log: @MainActor (String) -> Void = { _ in }
    }

    /// Waiting for their audio, newest first.
    private(set) var items: [Item] = []
    private(set) var phases: [UUID: Phase] = [:]
    /// Downloaded and added to the library since sync was turned on, newest first.
    private(set) var finished: [Item] = []

    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var session = 0
    @ObservationIgnored private var queue: [UUID] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    /// Each asked-for recording as listed when asked: another download of the same bytes can take
    /// it off the list before its turn.
    @ObservationIgnored private var asked: [UUID: Item] = [:]

    /// Sync is on: asking is possible.
    var isAvailable: Bool { source != nil }
    var isBusy: Bool { phases.values.contains(where: \.isActive) }
    /// Where this run of asks is: the one downloading now, of how many.
    var progress: (current: Int, total: Int)? {
        isBusy ? (min(runDone + 1, runTotal), runTotal) : nil
    }

    /// Asks since the queue was last empty, and how many of them have come back.
    private var runTotal = 0
    private var runDone = 0

    /// Starts a new session (`source` set when sync starts, nil when it stops). Downloads of the old
    /// one still finish in the mirror, but their results are dropped.
    func connect(_ source: Source?) {
        session += 1
        worker?.cancel()
        worker = nil
        queue = []
        asked = [:]
        phases = [:]
        finished = []
        runTotal = 0
        runDone = 0
        self.source = source
        refresh()
    }

    /// Reads the list again from the mirror (after a reconcile pass, or when the sheet opens).
    func refresh() {
        guard let source else {
            items = []
            return
        }
        do {
            items = try source.sync.audioToDownload().map {
                Item(id: $0.id, title: $0.title, startedAt: $0.startedAt, durationMs: $0.durationMs, downloaded: $0.hasAudio)
            }
        } catch {
            source.log("iCloud 同步：读不到等待下载的音频：\(error.localizedDescription)")
            items = []
        }
        // A failure of something no longer waiting (deleted, or downloaded by the engine) goes.
        let listed = Set(items.map(\.id))
        phases = phases.filter { listed.contains($0.key) || $0.value.isActive }
    }

    /// Whether asking for this one does anything now: sync is on, it is listed, it is not queued or
    /// downloading, and its last ask did not end in a result that asking again cannot change
    /// (`canRetry` false, such as sync off or another account) in this session.
    func canAsk(_ id: UUID) -> Bool {
        guard source != nil, items.contains(where: { $0.id == id }) else { return false }
        switch phases[id] {
        case nil: return true
        case let .failed(_, canRetry): return canRetry
        case .queued, .downloading, .importing: return false
        }
    }

    /// Asks for one recording's audio. Ignored unless `canAsk`.
    func download(_ id: UUID) {
        guard canAsk(id) else { return }
        if !isBusy {
            runTotal = 0
            runDone = 0
        }
        runTotal += 1
        asked[id] = items.first { $0.id == id }
        phases[id] = .queued
        queue.append(id)
        guard worker == nil else { return }
        let session = self.session
        worker = Task { [weak self] in await self?.drain(session) }
    }

    /// Every listed one that is not already on its way.
    func downloadAll() {
        for item in items where canAsk(item.id) { download(item.id) }
    }

    /// One at a time, until the queue is empty or the session changes.
    private func drain(_ session: Int) async {
        defer { if session == self.session { worker = nil } }
        while session == self.session, let source, !queue.isEmpty {
            let id = queue.removeFirst()
            phases[id] = .downloading
            let result = await source.fetch(id)
            guard session == self.session else { return }
            await settle(id, result, source: source, session: session)
            guard session == self.session else { return }
            runDone += 1
        }
    }

    private func settle(_ id: UUID, _ result: AudioFetchResult, source: Source, session: Int) async {
        switch result {
        case .stored, .alreadyStored:
            phases[id] = .importing
            await source.importNow()
            guard session == self.session else { return }
            let item = asked.removeValue(forKey: id)
            refresh()
            if source.sync.isImported(id) {
                phases[id] = nil
                if let item { finished.insert(item, at: 0) }
            } else {
                phases[id] = .failed(String(localized: "音频下载好了，但没能放进录音库"), canRetry: true)
            }
        case .notFound, .noAudio:
            // Deleted on the other device, or it has no audio after all: it leaves the list.
            asked[id] = nil
            phases[id] = nil
            refresh()
        default:
            asked[id] = nil
            if case let .failed(text) = result { source.log("iCloud 同步：音频没下载下来：\(text)") }
            phases[id] = .failed(Self.message(result), canRetry: result.canRetry)
            refresh()
        }
    }

    static func message(_ result: AudioFetchResult) -> String {
        switch result {
        case .syncOff: String(localized: "iCloud 同步已关闭或换了 Apple 账户，没有下载")
        case .missingInCloud: String(localized: "iCloud 里还没有这条录音的音频，可能另一台设备还没传完")
        case .corrupt: String(localized: "下载的音频和原文件对不上，没有保存")
        case .networkFailed: String(localized: "没有网络或 iCloud 暂时不可用")
        case .failed: String(localized: "下载没有完成")
        case .stored, .alreadyStored, .notFound, .noAudio: ""
        }
    }
}

extension MirrorSync {
    /// Recordings from iCloud not in beanpod's library yet, newest first: those waiting for their
    /// audio (`isAudioPending`), and those whose audio is in the mirror but that `importNew` has not
    /// taken (downloaded before a failed import, a restart or sync turned off and on), so they can be
    /// asked for again without downloading again. Linked ones (in beanpod's library, or in its
    /// 最近删除), ones in the mirror's 最近删除 and text-only ones are left out.
    func audioToDownload() throws -> [Library.Recording] {
        let linked = Set(state.links.map(\.library))
        return try mirror.recordings()
            .filter { r in
                !linked.contains(r.id) && r.trashedAt == nil && !r.audioSha256.isEmpty
                    && (r.isAudioPending || r.hasAudio)
            }
            .sorted { ($0.startedAt, $0.id.uuidString) > ($1.startedAt, $1.id.uuidString) }
    }

    /// The mirror row is in beanpod's library now.
    func isImported(_ library: UUID) -> Bool {
        state.links.contains { $0.library == library && !$0.pending }
    }
}

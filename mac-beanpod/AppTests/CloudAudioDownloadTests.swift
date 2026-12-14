import Foundation
import Library
import LibraryCloud
import Testing
@testable import RevivePodApp

/// 另一台设备的录音 (features.md X31, ADR-017 decision 6, #268): recordings whose text came from
/// iCloud and whose audio waits for the user to ask. Downloaded with the shared
/// `LibraryCloudSync.fetchAudio` from a fake iCloud into a temporary mirror, then into beanpod's
/// library by the usual reconcile pass.
@MainActor
struct CloudAudioDownloadTests {
    let store: BeanStore
    let mirror: RecordingLibrary
    let sync: MirrorSync
    let cloudSync: LibraryCloudSync
    let fake: FakeICloud
    let sessions = FakeSessions()
    let downloads: MirrorAudioDownloads
    /// Real audio from another device: one second of tone as AAC.
    let audio: URL
    let sha: String

    init() throws {
        store = BeanStore(forTesting: true)
        downloads = MirrorAudioDownloads()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        mirror = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        sync = MirrorSync(store: store, mirror: mirror, stateURL: root.appendingPathComponent("bridge.json"))
        cloudSync = LibraryCloudSync(library: mirror, state: try CloudState(path: nil))

        let phone = try Self.phoneAudio(hz: 440)
        audio = phone.0
        sha = phone.1
        fake = FakeICloud(file: audio)
    }

    /// One second of tone as the iPhone would store it (AAC), with its sha256.
    static func phoneAudio(hz: Double) throws -> (URL, String) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString)")
        let wav = base.appendingPathExtension("wav")
        let samples = (0..<16_000).map { Float(sin(Double($0) * 2 * .pi * hz / 16_000) * 0.3) }
        try QwenASR.wav(samples).write(to: wav)
        let m4a = base.appendingPathExtension("m4a")
        try BridgeFiles.m4a(fromWAV: wav, to: m4a)
        try? FileManager.default.removeItem(at: wav)
        return (m4a, try BridgeFiles.sha256Hex(file: m4a))
    }

    /// What `CloudBridge` connects when sync starts, with the session rules of `ICloudLibrary`:
    /// an ask belongs to the session it started in, shares a download only within it, and may
    /// write only while that same session is still on. A session that ended never comes back.
    private func source() -> MirrorAudioDownloads.Source {
        let cloudSync = cloudSync, fake = fake, sessions = sessions, sync = sync
        return MirrorAudioDownloads.Source(
            sync: sync,
            fetch: { id in
                let started = sessions.current
                let result = await cloudSync.fetchAudio(recordingId: id, from: fake, session: started,
                                                        allowed: { sessions.allows(started) })
                sessions.record(result)
                return result
            },
            importNow: { _ = try? await sync.reconcile() })
    }

    /// A recording the iPhone stored, here as text and metadata only.
    @discardableResult
    private func fromPhone(_ title: String, at seconds: TimeInterval, sha256: String? = nil,
                           trashed: Bool = false) throws -> UUID {
        let id = UUID()
        let started = Date(timeIntervalSince1970: seconds)
        var row = Library.Recording(id: id, deviceId: nil, source: .phone, cardFileName: nil, cardFileSize: nil,
                                    startedAt: started, durationMs: 1000, audioPath: "", audioSha256: sha256 ?? sha,
                                    title: title, createdAt: started, updatedAt: started)
        if trashed { row.trashedAt = started }
        try mirror.insertFromOtherDevice(row, marksMs: [])
        return id
    }

    private func settled() async throws {
        for _ in 0..<500 where downloads.isBusy {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!downloads.isBusy)
    }

    @Test func listsOnlyRecordingsWaitingForTheirAudio() async throws {
        let waiting = try fromPhone("iPhone 录的", at: 1_700_000_500)
        try fromPhone("在最近删除里", at: 1_700_000_600, trashed: true)
        try fromPhone("只有文字", at: 1_700_000_700, sha256: "")
        // Its audio already here (the engine downloaded it): reconcile imports it, it is not listed.
        let stored = try fromPhone("已经有音频", at: 1_700_000_800)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try FileManager.default.copyItem(at: audio, to: copy)
        #expect(try mirror.attachAudio(recordingId: stored, file: copy))
        // A Mac recording already sent up: linked, has its file.
        try QwenASR.wav((0..<16_000).map { _ in Float(0.1) }).write(to: store.wavURL(1_700_000_900))
        var bean = RevivePodApp.Recording(id: 1_700_000_900, size: 32_000, date: Date(timeIntervalSince1970: 1_700_000_900), duration: 1)
        bean.downloaded = true
        store.recordings.append(bean)
        try await sync.reconcile()

        downloads.connect(source())
        #expect(downloads.isAvailable)
        #expect(downloads.items.map(\.id) == [waiting])
        let item = try #require(downloads.items.first)
        #expect(item.title == "iPhone 录的")
        #expect(item.startedAt == Date(timeIntervalSince1970: 1_700_000_500))
        #expect(item.durationMs == 1000)
        // Nothing on beanpod's side for it before it is asked for: the Mac's own and the stored one.
        #expect(store.recordings.count == 2)
        #expect(sync.isImported(stored))
        #expect(!sync.isImported(waiting))

        // Moved to 最近删除 on this Mac: still linked, still not listed.
        let imported = try #require(store.recordings.first { $0.origin == "iPhone" })
        #expect(store.moveToTrash(imported.id) != nil)
        try await sync.reconcile()
        downloads.connect(source())
        #expect(downloads.items.map(\.id) == [waiting])
    }

    @Test func downloadsIntoTheLibraryOnceAndPlays() async throws {
        let id = try fromPhone("iPhone 录的", at: 1_700_000_500)
        downloads.connect(source())
        #expect(store.recordings.isEmpty)

        downloads.download(id)
        downloads.download(id)
        #expect(downloads.phases[id] == .queued)
        try await settled()

        #expect(fake.calls == 1)
        #expect(downloads.items.isEmpty)
        #expect(downloads.finished.map(\.id) == [id])
        #expect(downloads.phases.isEmpty)
        let bean = try #require(store.recordings.first)
        #expect(store.recordings.count == 1)
        #expect(bean.origin == "iPhone")
        #expect(bean.date == Date(timeIntervalSince1970: 1_700_000_500))
        #expect(FileManager.default.fileExists(atPath: store.wavURL(bean.id).path))
        #expect(abs(bean.duration - 1) < 0.2)
        #expect(sync.isImported(id))

        // Coming back to it: nothing listed, nothing added twice, nothing downloaded again.
        try await sync.reconcile()
        downloads.refresh()
        downloads.download(id)
        #expect(downloads.items.isEmpty)
        #expect(!downloads.isBusy)
        #expect(store.recordings.count == 1)
        #expect(fake.calls == 1)
    }

    @Test func aFailureWritesNothingAndCanBeRetried() async throws {
        let id = try fromPhone("iPhone 录的", at: 1_700_000_500)
        downloads.connect(source())

        for (error, expected) in [(CloudAudioSourceError.network, AudioFetchResult.networkFailed),
                                  (.missing, .missingInCloud)] {
            fake.error = error
            downloads.download(id)
            try await settled()
            #expect(downloads.phases[id] == .failed(MirrorAudioDownloads.message(expected), canRetry: true))
            #expect(downloads.items.map(\.id) == [id])
            #expect(store.recordings.isEmpty)
            #expect(beanAudio().isEmpty)
            #expect(try mirror.recording(id: id)?.isAudioPending == true)
        }

        // Bytes that are not the recording's.
        fake.error = nil
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data("not the audio".utf8).write(to: other)
        fake.file = other
        downloads.download(id)
        try await settled()
        #expect(downloads.phases[id] == .failed(MirrorAudioDownloads.message(.corrupt), canRetry: true))
        #expect(store.recordings.isEmpty)
        #expect(try mirror.recording(id: id)?.isAudioPending == true)

        // Retry with the network back.
        fake.file = audio
        downloads.download(id)
        try await settled()
        #expect(downloads.phases[id] == nil)
        #expect(store.recordings.count == 1)
        #expect(downloads.finished.map(\.id) == [id])
    }

    /// Audio files in beanpod's folder.
    private func beanAudio() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.folder.path)) ?? [])
            .filter { $0.hasSuffix(".wav") || $0.hasSuffix(".ogg") }
    }

    @Test func audioThatDoesNotDecodeStaysListedAndLeavesNoFile() async throws {
        // The bytes match the recording's sha256 but are not audio beanpod can decode.
        let garbage = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data("not decodable".utf8).write(to: garbage)
        let id = try fromPhone("坏的", at: 1_700_000_500, sha256: try BridgeFiles.sha256Hex(file: garbage))
        fake.file = garbage
        downloads.connect(source())
        downloads.download(id)
        try await settled()

        #expect(downloads.phases[id] == .failed(String(localized: "音频下载好了，但没能放进录音库"), canRetry: true))
        #expect(downloads.items.map(\.id) == [id])
        #expect(downloads.items.first?.downloaded == true)
        #expect(store.recordings.isEmpty)
        #expect(beanAudio().isEmpty)
        #expect(!sync.isImported(id))

        // Asking again does not download again; it only tries the library again.
        downloads.download(id)
        try await settled()
        #expect(fake.calls == 1)
        #expect(store.recordings.isEmpty)
        #expect(beanAudio().isEmpty)

        // Sync turned off and on (or the app started again): still listed, still asked for.
        downloads.connect(nil)
        downloads.connect(source())
        #expect(downloads.phases.isEmpty)
        #expect(downloads.items.map(\.id) == [id])
        #expect(downloads.items.first?.downloaded == true)
        #expect(downloads.canAsk(id))
        downloads.download(id)
        try await settled()
        #expect(fake.calls == 1)
        #expect(store.recordings.isEmpty)
        #expect(downloads.phases[id] == .failed(String(localized: "音频下载好了，但没能放进录音库"), canRetry: true))
    }

    @Test func syncOffIsNotOfferedAsARetry() async throws {
        let id = try fromPhone("iPhone 录的", at: 1_700_000_500)
        downloads.connect(source())
        sessions.enabled = false
        downloads.download(id)
        try await settled()
        #expect(downloads.phases[id] == .failed(MirrorAudioDownloads.message(.syncOff), canRetry: false))
        #expect(fake.calls == 0)
        #expect(store.recordings.isEmpty)

        // Not asked again in this session, from the row or from 全部下载, even with sync back.
        sessions.enabled = true
        #expect(!downloads.canAsk(id))
        downloads.download(id)
        downloads.downloadAll()
        #expect(!downloads.isBusy)
        try await settled()
        #expect(fake.calls == 0)
        #expect(downloads.phases[id] == .failed(MirrorAudioDownloads.message(.syncOff), canRetry: false))

        // Sync started again: a new session asks normally.
        downloads.connect(source())
        #expect(downloads.canAsk(id))
        downloads.download(id)
        try await settled()
        #expect(fake.calls == 1)
        #expect(store.recordings.count == 1)
        #expect(downloads.finished.map(\.id) == [id])
    }

    @Test func retryableFailuresCanBeAskedAgainButNotWhileRunning() async throws {
        let id = try fromPhone("iPhone 录的", at: 1_700_000_500)
        fake.error = CloudAudioSourceError.network
        fake.delay = .milliseconds(50)
        downloads.connect(source())
        downloads.download(id)
        #expect(!downloads.canAsk(id))
        downloads.downloadAll()
        try await settled()
        #expect(fake.calls == 1)
        #expect(downloads.canAsk(id))
    }

    @Test func audioDownloadedEarlierIsImportedWithoutDownloadingAgain() async throws {
        // Downloaded in an earlier session (then sync was turned off, or the app quit) and never
        // imported: still listed, and asking only imports it.
        let id = try fromPhone("iPhone 录的", at: 1_700_000_500)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try FileManager.default.copyItem(at: audio, to: copy)
        #expect(try mirror.attachAudio(recordingId: id, file: copy))
        downloads.connect(source())
        #expect(downloads.items.map(\.id) == [id])
        #expect(downloads.items.first?.downloaded == true)
        #expect(store.recordings.isEmpty)

        downloads.download(id)
        try await settled()
        #expect(fake.calls == 0)
        #expect(store.recordings.count == 1)
        #expect(downloads.finished.map(\.id) == [id])

        // Connected again: imported once, not listed, not added twice.
        downloads.connect(nil)
        downloads.connect(source())
        try await sync.reconcile()
        downloads.refresh()
        #expect(downloads.items.isEmpty)
        #expect(store.recordings.count == 1)
    }

    @Test func nothingIsAskedWhileSyncIsOff() throws {
        let id = try fromPhone("iPhone 录的", at: 1_700_000_500)
        downloads.connect(nil)
        #expect(!downloads.isAvailable)
        #expect(downloads.items.isEmpty)
        downloads.download(id)
        #expect(downloads.phases.isEmpty)
        #expect(fake.calls == 0)
    }

    @Test func downloadsOneAtATime() async throws {
        let (otherAudio, otherSha) = try Self.phoneAudio(hz: 660)
        fake.files[otherSha] = otherAudio
        let first = try fromPhone("第一条", at: 1_700_000_500)
        let second = try fromPhone("第二条", at: 1_700_000_600, sha256: otherSha)
        fake.delay = .milliseconds(30)
        downloads.connect(source())
        #expect(downloads.items.map(\.id) == [second, first])

        downloads.downloadAll()
        #expect(downloads.progress?.total == 2)
        try await settled()
        #expect(fake.calls == 2)
        #expect(fake.maxAtOnce == 1)
        #expect(Set(downloads.finished.map(\.id)) == [first, second])
        #expect(store.recordings.count == 2)
        #expect(downloads.progress == nil)
    }

    @Test func twoRecordingsOfTheSameAudioComeWithOneDownload() async throws {
        let first = try fromPhone("第一条", at: 1_700_000_500)
        let second = try fromPhone("同一段音频", at: 1_700_000_600)
        downloads.connect(source())
        downloads.downloadAll()
        try await settled()
        #expect(fake.calls == 1)
        #expect(Set(downloads.finished.map(\.id)) == [first, second])
        #expect(downloads.items.isEmpty)
        #expect(store.recordings.count == 2)
    }

    @Test func turningSyncOffMidDownloadLeavesTheNewScreenAlone() async throws {
        let id = try fromPhone("iPhone 录的", at: 1_700_000_500)
        let gate = fake.holdNextDownload()
        downloads.connect(source())
        downloads.download(id)
        try await until { fake.calls == 1 }
        #expect(downloads.phases[id] == .downloading)

        // Sync turned off, then on again: a new session. The old one stays over even though
        // sync is on again.
        sessions.stop()
        downloads.connect(nil)
        #expect(downloads.phases.isEmpty)
        sessions.start()
        downloads.connect(source())

        // The old download arrives now, in the new session.
        gate.open()
        try await until { sessions.results.count == 1 }
        #expect(sessions.results == [.syncOff])
        await Task.yield()

        // The old download came back to nothing: no result shown, nothing written anywhere.
        #expect(downloads.phases.isEmpty)
        #expect(downloads.finished.isEmpty)
        #expect(downloads.items.map(\.id) == [id])
        #expect(store.recordings.isEmpty)
        #expect(try mirror.recording(id: id)?.isAudioPending == true)

        // The new session downloads it again, on its own, and it lands once.
        downloads.download(id)
        try await settled()
        #expect(fake.calls == 2)
        #expect(sessions.results == [.syncOff, .stored])
        #expect(downloads.phases.isEmpty)
        #expect(downloads.finished.map(\.id) == [id])
        #expect(store.recordings.count == 1)
        #expect(try mirror.recording(id: id)?.isAudioPending == false)
    }

    /// Waits on the main actor until `condition` holds (or about five seconds have passed).
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func anotherRecordingsResultStaysOnItsOwnRow() async throws {
        let first = try fromPhone("第一条", at: 1_700_000_500)
        let second = try fromPhone("第二条", at: 1_700_000_600)
        fake.error = CloudAudioSourceError.network
        downloads.connect(source())
        downloads.download(first)
        try await settled()
        #expect(downloads.phases[first] == .failed(MirrorAudioDownloads.message(.networkFailed), canRetry: true))
        #expect(downloads.phases[second] == nil)
    }
}

/// Sync sessions as `ICloudLibrary` keeps them: each stop moves the generation on for good, so an
/// ask from an older one is never allowed again, whatever `enabled` says later.
nonisolated final class FakeSessions: @unchecked Sendable {
    private let lock = NSLock()
    private var _generation = 0
    private var _enabled = true
    private var _results: [AudioFetchResult] = []

    var current: Int { lock.withLock { _generation } }
    /// Sync's switch within the current session (off: nothing may be written).
    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }
    /// What each ask came to, in the order they returned.
    var results: [AudioFetchResult] { lock.withLock { _results } }

    func allows(_ session: Int) -> Bool { lock.withLock { _enabled && _generation == session } }

    func stop() {
        lock.withLock {
            _enabled = false
            _generation += 1
        }
    }

    func start() { lock.withLock { _enabled = true } }

    func record(_ result: AudioFetchResult) { lock.withLock { _results.append(result) } }
}

/// Holds one download until the test opens it.
nonisolated final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock {
                if isOpen { return true }
                waiting.append(c)
                return false
            }
            if resumeNow { c.resume() }
        }
    }

    func open() {
        let resumed = lock.withLock {
            isOpen = true
            defer { waiting = [] }
            return waiting
        }
        for c in resumed { c.resume() }
    }
}

/// iCloud's audio record, faked: hands out a temporary copy of `file`, or throws `error`.
nonisolated final class FakeICloud: CloudAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private var _running = 0
    private var _maxAtOnce = 0
    private var _file: URL
    private var _error: (any Error)?
    private var _delay: Duration = .zero
    private var _files: [String: URL] = [:]
    private var _gate: Gate?

    init(file: URL) { _file = file }

    var calls: Int { lock.withLock { _calls } }
    var maxAtOnce: Int { lock.withLock { _maxAtOnce } }
    var file: URL {
        get { lock.withLock { _file } }
        set { lock.withLock { _file = newValue } }
    }
    var error: (any Error)? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }
    /// Files by sha256; any other sha256 gets `file`.
    var files: [String: URL] {
        get { lock.withLock { _files } }
        set { lock.withLock { _files = newValue } }
    }
    /// The next download waits for the returned gate to open.
    func holdNextDownload() -> Gate {
        let gate = Gate()
        lock.withLock { _gate = gate }
        return gate
    }
    var delay: Duration {
        get { lock.withLock { _delay } }
        set { lock.withLock { _delay = newValue } }
    }

    func downloadAudio(sha256: String) async throws -> CloudAudioDownload {
        let (file, error, delay, gate) = lock.withLock {
            _calls += 1
            _running += 1
            _maxAtOnce = max(_maxAtOnce, _running)
            defer { _gate = nil }
            return (_files[sha256] ?? _file, _error, _delay, _gate)
        }
        defer { lock.withLock { _running -= 1 } }
        if let gate { await gate.wait() }
        if delay != .zero { try await Task.sleep(for: delay) }
        if let error { throw error }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("ck-\(UUID().uuidString).m4a")
        try FileManager.default.copyItem(at: file, to: copy)
        return CloudAudioDownload(file: copy, format: "m4a", isTemporary: true)
    }
}

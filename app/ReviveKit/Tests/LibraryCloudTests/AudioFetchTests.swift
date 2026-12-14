import CloudLibrary
import Foundation
import Library
import LibraryCloud
import Testing

// X31, ADR-017 decision 6: one recording's audio fetched when the user asks for it, from a fake
// iCloud and temporary libraries.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private final class Device {
    let root: URL
    let library: RecordingLibrary
    let sync: LibraryCloudSync

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fetch-\(UUID().uuidString)")
        library = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        sync = LibraryCloudSync(library: library, state: try CloudState(path: nil))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func addAudio(_ bytes: String) throws -> Recording {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("in-\(UUID().uuidString).m4a")
        try Data(bytes.utf8).write(to: file)
        return try library.addLocalRecording(file: file, source: .import, startedAt: t0, durationMs: 60_000,
                                             title: nil, now: t0)
    }

    /// Files in the library's audio folder.
    func storedFiles() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("audio").path))?.sorted() ?? []
    }
}

/// A recording made on the phone that the Mac has as text and metadata, waiting for its audio.
private func waitingPair(_ bytes: String = "meeting audio") throws -> (phone: Device, mac: Device, id: UUID) {
    let phone = try Device(), mac = try Device()
    let r = try phone.addAudio(bytes)
    try phone.sync.collectLocalChanges(now: t0)
    try mac.sync.receive(try phone.sync.state.pending(), now: t0)
    #expect(try mac.library.recording(id: r.id)?.isAudioPending == true)
    return (phone, mac, r.id)
}

/// A fake iCloud: hands out `bytes` (or throws `error`) as a fresh temporary file, and counts calls.
private final class FakeICloud: CloudAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private var _files: [URL] = []
    var bytes: String
    var error: (any Error)?
    var format = "m4a"
    var isTemporary = true
    /// Waits this long before answering, so two asks overlap.
    var delay: Duration = .zero
    /// Runs after the download, before the answer (sync turned off meanwhile).
    var afterDownload: (@Sendable () -> Void)?

    init(bytes: String) { self.bytes = bytes }

    var calls: Int { lock.withLock { _calls } }
    var files: [URL] { lock.withLock { _files } }

    func downloadAudio(sha256: String) async throws -> CloudAudioDownload {
        lock.withLock { _calls += 1 }
        if delay != .zero { try await Task.sleep(for: delay) }
        if let error { throw error }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ck-\(UUID().uuidString)")
        try Data(bytes.utf8).write(to: file)
        lock.withLock { _files.append(file) }
        afterDownload?()
        return CloudAudioDownload(file: file, format: format, isTemporary: isTemporary)
    }
}

private final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var _on = true
    var on: Bool {
        get { lock.withLock { _on } }
        set { lock.withLock { _on = newValue } }
    }
}

private let always: @Sendable () -> Bool = { true }

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

struct AudioFetchTests {
    @Test func storesCheckedAudioAndCleansUp() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")

        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .stored)
        let row = try #require(try mac.library.recording(id: id))
        #expect(row.hasAudio && !row.isAudioPending)
        #expect(try Data(contentsOf: mac.library.store.url(forAudioPath: row.audioPath)) == Data("meeting audio".utf8))
        #expect(try mac.sync.audioToFetch().isEmpty)
        #expect(cloud.files.allSatisfy { !exists($0) })
        #expect(mac.storedFiles() == ["\(id.uuidString).m4a"])
    }

    @Test func secondAskDownloadsNothing() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .stored)
        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .alreadyStored)
        #expect(cloud.calls == 1)
    }

    @Test func localAudioIsNeverWrittenOver() async throws {
        let phone = try Device()
        let r = try phone.addAudio("phone's own")
        let before = try Data(contentsOf: phone.library.store.url(forAudioPath: r.audioPath))
        let cloud = FakeICloud(bytes: "phone's own")

        #expect(await phone.sync.fetchAudio(recordingId: r.id, from: cloud, allowed: always) == .alreadyStored)
        #expect(cloud.calls == 0)
        #expect(try Data(contentsOf: phone.library.store.url(forAudioPath: r.audioPath)) == before)
        // Even an attach of the same bytes leaves a stored recording alone.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("x-\(UUID().uuidString)")
        try Data("phone's own".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try phone.sync.attachDownloadedAudio(sha256: r.audioSha256, format: "m4a", file: file) == 0)
        #expect(try phone.library.recording(id: r.id)?.audioPath == r.audioPath)
    }

    @Test func unknownRecording() async throws {
        let mac = try Device()
        let cloud = FakeICloud(bytes: "x")
        #expect(await mac.sync.fetchAudio(recordingId: UUID(), from: cloud, allowed: always) == .notFound)
        #expect(cloud.calls == 0)
    }

    @Test func syncOffDownloadsNothing() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        let result = await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: { false })
        #expect(result == .syncOff && !result.canRetry)
        #expect(cloud.calls == 0)
        #expect(try mac.library.recording(id: id)?.isAudioPending == true)
    }

    @Test func syncTurnedOffDuringDownloadWritesNothing() async throws {
        let (_, mac, id) = try waitingPair()
        let enabled = Switch()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.afterDownload = { enabled.on = false }

        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: { enabled.on }) == .syncOff)
        #expect(try mac.library.recording(id: id)?.isAudioPending == true)
        #expect(mac.storedFiles().isEmpty)
        #expect(cloud.files.allSatisfy { !exists($0) })
    }

    @Test func accountErrorIsSyncOff() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.error = CloudAudioSourceError.account
        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .syncOff)
        #expect(mac.storedFiles().isEmpty)
    }

    @Test func corruptBytesAreRefusedThenRetried() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "damaged")
        let result = await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always)
        #expect(result == .corrupt && result.canRetry)
        #expect(try mac.library.recording(id: id)?.isAudioPending == true)
        #expect(mac.storedFiles().isEmpty)
        #expect(cloud.files.allSatisfy { !exists($0) })

        cloud.bytes = "meeting audio"
        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .stored)
    }

    @Test func missingThenRetried() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.error = CloudAudioSourceError.missing
        let result = await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always)
        #expect(result == .missingInCloud && result.canRetry)
        #expect(try mac.library.recording(id: id)?.isAudioPending == true)

        cloud.error = nil
        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .stored)
    }

    @Test func networkFailureThenRetried() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.error = CloudAudioSourceError.network
        let result = await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always)
        #expect(result == .networkFailed && result.canRetry)
        #expect(mac.storedFiles().isEmpty)

        cloud.error = nil
        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .stored)
    }

    @Test func otherErrorIsRetryableFailure() async throws {
        struct Odd: Error {}
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.error = Odd()
        let result = await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always)
        guard case .failed = result else { Issue.record("expected failed, got \(result)"); return }
        #expect(result.canRetry)
    }

    @Test func badFormatWritesNothing() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.format = "../m4a"
        let result = await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always)
        guard case .failed = result else { Issue.record("expected failed, got \(result)"); return }
        #expect(mac.storedFiles().isEmpty)
        #expect(try mac.library.recording(id: id)?.isAudioPending == true)
    }

    @Test func sourceOwnedFileIsLeftAlone() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.isTemporary = false
        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .stored)
        #expect(cloud.files.count == 1 && cloud.files.allSatisfy(exists))
        for file in cloud.files { try? FileManager.default.removeItem(at: file) }
    }

    @Test func askingTwiceAtOnceDownloadsOnce() async throws {
        let (_, mac, id) = try waitingPair()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.delay = .milliseconds(200)
        let sync = mac.sync
        async let a = sync.fetchAudio(recordingId: id, from: cloud, allowed: always)
        async let b = sync.fetchAudio(recordingId: id, from: cloud, allowed: always)
        let results = await [a, b]

        #expect(results == [.stored, .stored])
        #expect(cloud.calls == 1)
        #expect(mac.storedFiles() == ["\(id.uuidString).m4a"])
        let row = try #require(try mac.library.recording(id: id))
        #expect(try Data(contentsOf: mac.library.store.url(forAudioPath: row.audioPath)) == Data("meeting audio".utf8))
    }

    @Test func manualFetchAndArrivingAssetDoNotClash() async throws {
        // The sync engine's own download (attachDownloadedAudio) lands while a manual one runs:
        // the recording keeps exactly one file, and the manual one reports it stored.
        let (_, mac, id) = try waitingPair()
        let sha = try #require(try mac.library.recording(id: id)?.audioSha256)
        let cloud = FakeICloud(bytes: "meeting audio")
        let sync = mac.sync
        cloud.afterDownload = {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("eng-\(UUID().uuidString)")
            try? Data("meeting audio".utf8).write(to: file)
            _ = try? sync.attachDownloadedAudio(sha256: sha, format: "m4a", file: file)
            try? FileManager.default.removeItem(at: file)
        }
        #expect(await mac.sync.fetchAudio(recordingId: id, from: cloud, allowed: always) == .alreadyStored)
        #expect(mac.storedFiles() == ["\(id.uuidString).m4a"])
        #expect(try mac.library.recording(id: id)?.hasAudio == true)
    }

    @Test func everyRecordingWaitingForTheBytesGetsThem() async throws {
        // Two recordings here wait for the same bytes (two imports of one file on the phone).
        let phone = try Device(), mac = try Device()
        let a = try phone.addAudio("same bytes")
        let b = try phone.addAudio("same bytes")
        try phone.sync.collectLocalChanges(now: t0)
        try mac.sync.receive(try phone.sync.state.pending(), now: t0)
        let waiting = try mac.library.recordings().filter(\.isAudioPending).map(\.id)
        try #require(!waiting.isEmpty)
        let cloud = FakeICloud(bytes: "same bytes")

        #expect(await mac.sync.fetchAudio(recordingId: waiting[0], from: cloud, allowed: always) == .stored)
        #expect(try mac.sync.audioToFetch().isEmpty)
        #expect(cloud.calls == 1)
        _ = (a, b)
    }
}

/// A fake iCloud whose first download waits until `release()`; later ones answer at once.
private final class GatedICloud: CloudAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private var _files: [URL] = []
    let bytes: String

    init(bytes: String) { self.bytes = bytes }

    var calls: Int { lock.withLock { _calls } }
    var files: [URL] { lock.withLock { _files } }

    func release() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { gate = nil }
            return gate
        }
        waiting?.resume()
    }

    func downloadAudio(sha256: String) async throws -> CloudAudioDownload {
        let first = lock.withLock { () -> Bool in _calls += 1; return _calls == 1 }
        if first {
            await withCheckedContinuation { c in
                let now = lock.withLock { () -> Bool in
                    if released { return true }
                    gate = c
                    return false
                }
                if now { c.resume() }
            }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("gk-\(UUID().uuidString)")
        try Data(bytes.utf8).write(to: file)
        lock.withLock { _files.append(file) }
        return CloudAudioDownload(file: file, format: "m4a", isTemporary: true)
    }
}

/// Moves on when sync stops or the account changes, like ICloudLibrary's generation.
private final class Generation: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.withLock { _value } }
    func bump() { lock.withLock { _value += 1 } }
}

struct AudioFetchSessionTests {
    /// Waits up to about 2.5 s until `cloud` has been asked `n` times; true when it was.
    private func waitForCalls(_ cloud: GatedICloud, _ n: Int) async throws -> Bool {
        for _ in 0..<500 where cloud.calls < n { try await Task.sleep(for: .milliseconds(5)) }
        return cloud.calls >= n
    }

    /// A hangs in its download; sync goes off and on again (or the account changes); B asks for
    /// the same bytes in the new session; A comes back late.
    private func lateOldDownload(sameSession: Bool) async throws -> (a: AudioFetchResult, b: AudioFetchResult,
                                                                    calls: Int, mac: Device, id: UUID, cloud: GatedICloud) {
        let (_, mac, id) = try waitingPair()
        let sync = mac.sync
        let cloud = GatedICloud(bytes: "meeting audio")
        let generation = Generation()
        let a = Task { await sync.fetchAudio(recordingId: id, from: cloud, session: 0,
                                             allowed: { generation.value == 0 }) }
        let aStarted = try await waitForCalls(cloud, 1)
        if !sameSession { generation.bump() }
        let session = generation.value
        let b = Task { await sync.fetchAudio(recordingId: id, from: cloud, session: session,
                                             allowed: { generation.value == session }) }
        // B gets its own download, or (same session) joins A's. Either way A is let go below,
        // so a wrong join cannot hang the test.
        _ = try await waitForCalls(cloud, 2)
        cloud.release()
        let (ra, rb) = (await a.value, await b.value)
        #expect(aStarted)
        return (ra, rb, cloud.calls, mac, id, cloud)
    }

    @Test func askAfterSyncWasTurnedOffAndOnIsNotTheOldDownload() async throws {
        let r = try await lateOldDownload(sameSession: false)
        #expect(r.b == .stored)
        #expect(r.calls == 2)
        // A came back late: it wrote nothing and left B's file alone.
        #expect(r.a == .syncOff)
        #expect(r.mac.storedFiles() == ["\(r.id.uuidString).m4a"])
        let row = try #require(try r.mac.library.recording(id: r.id))
        #expect(try Data(contentsOf: r.mac.library.store.url(forAudioPath: row.audioPath)) == Data("meeting audio".utf8))
        #expect(r.cloud.files.allSatisfy { !exists($0) })
    }

    @Test func sameSessionStillSharesOneDownload() async throws {
        let r = try await lateOldDownload(sameSession: true)
        #expect(r.a == .stored && r.b == .stored)
        #expect(r.calls == 1)
        #expect(r.mac.storedFiles() == ["\(r.id.uuidString).m4a"])
    }
}

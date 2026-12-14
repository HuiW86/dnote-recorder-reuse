import CloudLibrary
import Foundation
import Library
import LibraryCloud
import Testing

// 「从 iCloud 下载」 on the recording page (features.md X31, ADR-017 decision 6): the page's side,
// `ICloudAudioRequest`, against a fake iCloud and temporary libraries. The download itself is
// LibraryCloudSync.fetchAudio, the same one ICloudLibrary.fetchAudio(recordingId:) calls.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private final class Device {
    let root: URL
    let library: RecordingLibrary
    let sync: LibraryCloudSync

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-fetch-\(UUID().uuidString)")
        library = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        sync = LibraryCloudSync(library: library, state: try CloudState(path: nil))
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

/// A recording made on another device that this one has as text and metadata, waiting for its audio.
private func waiting(_ bytes: String = "meeting audio") throws -> (other: Device, here: Device, id: UUID) {
    let other = try Device(), here = try Device()
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("in-\(UUID().uuidString).m4a")
    try Data(bytes.utf8).write(to: file)
    let r = try other.library.addLocalRecording(file: file, source: .import, startedAt: t0, durationMs: 60_000,
                                                title: nil, now: t0)
    try other.sync.collectLocalChanges(now: t0)
    try here.sync.receive(try other.sync.state.pending(), now: t0)
    #expect(try here.library.recording(id: r.id)?.isAudioPending == true)
    return (other, here, r.id)
}

/// A fake iCloud: hands out `bytes` (or throws `error`) as a temporary file, counts calls, and can
/// hold each download until `release()`.
private final class FakeICloud: CloudAudioSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private var _bytes: String
    private var _error: (any Error)?
    private var _held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(bytes: String) { _bytes = bytes }

    var calls: Int { lock.withLock { _calls } }
    var bytes: String {
        get { lock.withLock { _bytes } }
        set { lock.withLock { _bytes = newValue } }
    }
    var error: (any Error)? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }

    /// Downloads wait from now on until `release()`.
    func hold() { lock.withLock { _held = true } }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            _held = false
            defer { waiters = [] }
            return waiters
        }
        waiting.forEach { $0.resume() }
    }

    func downloadAudio(sha256: String) async throws -> CloudAudioDownload {
        lock.withLock { _calls += 1 }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let held = lock.withLock { () -> Bool in
                if _held { waiters.append(c) }
                return _held
            }
            if !held { c.resume() }
        }
        if let error { throw error }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ck-\(UUID().uuidString)")
        try Data(bytes.utf8).write(to: file)
        return CloudAudioDownload(file: file, format: "m4a", isTemporary: true)
    }
}

/// Whether sync is on and which session it is in, readable from the download's own check, as
/// `ICloudLibrary`'s generation is.
private final class LiveSync: @unchecked Sendable {
    private let lock = NSLock()
    private var _on = true
    private var _generation = 1

    var on: Bool {
        get { lock.withLock { _on } }
        set { lock.withLock { _on = newValue } }
    }
    var generation: Int {
        get { lock.withLock { _generation } }
        set { lock.withLock { _generation = newValue } }
    }

    func allows(_ started: Int) -> Bool { lock.withLock { _on && _generation == started } }
}

/// What the app holds: whether sync is on, and which session it is in (`AppEnvironment`).
@MainActor
private final class FakeEnvironment {
    let live = LiveSync()
    var syncOn: Bool {
        get { live.on }
        set { live.on = newValue }
    }
    var generation: Int {
        get { live.generation }
        set { live.generation = newValue }
    }
    /// What the iCloud layer's own check says (off once the account changed underneath).
    var cloudAllows = true
    /// Downloads that have come back, whether or not the page took their answer.
    var answered = 0

    var session: Int? { syncOn ? generation : nil }

    func request(_ id: UUID, here: Device, cloud: FakeICloud) -> ICloudAudioRequest {
        ICloudAudioRequest(recordingId: id, session: { self.session }, fetch: { id in
            guard self.syncOn else { return nil }
            let allows = self.cloudAllows, live = self.live, started = self.generation
            let result = await here.sync.fetchAudio(recordingId: id, from: cloud, session: started,
                                                    allowed: { allows && live.allows(started) })
            self.answered += 1
            return result
        })
    }
}

/// Waits until `done` holds, a few seconds at most.
@MainActor
private func until(_ done: @MainActor () -> Bool) async throws {
    for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(done())
}

@MainActor
struct ICloudAudioRequestTests {
    @Test func downloadsOnceThenThePlayerShows() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        let env = FakeEnvironment()
        let request = env.request(id, here: here, cloud: cloud)
        var stored = 0
        #expect(request.isAvailable && request.phase == .idle)

        cloud.hold()
        request.start { stored += 1 }
        #expect(request.phase == .downloading)
        // Tapping again while it runs starts nothing.
        request.start { stored += 1 }
        try await until { cloud.calls == 1 }
        cloud.release()
        try await until { request.phase != .downloading }

        #expect(request.phase == .idle && stored == 1 && cloud.calls == 1)
        let row = try #require(try here.library.recording(id: id))
        #expect(row.hasAudio && !row.isAudioPending)
        #expect(try Data(contentsOf: here.library.store.url(forAudioPath: row.audioPath)) == Data("meeting audio".utf8))

        // Opened again: plays from the library, and asking once more downloads nothing.
        let again = env.request(id, here: here, cloud: cloud)
        again.start { stored += 1 }
        try await until { env.answered == 2 }
        #expect(stored == 2 && cloud.calls == 1)
        #expect(try here.library.recordings().filter { $0.id == id }.count == 1)
    }

    @Test func nothingIsAskedWhileSyncIsOff() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        let env = FakeEnvironment()
        env.syncOn = false
        let request = env.request(id, here: here, cloud: cloud)

        #expect(!request.isAvailable)
        request.start {}
        #expect(request.phase == .idle)
        try await Task.sleep(for: .milliseconds(50))
        #expect(cloud.calls == 0 && env.answered == 0)
        #expect(try here.library.recording(id: id)?.isAudioPending == true)
    }

    @Test func networkFailureOffersRetry() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.error = CloudAudioSourceError.network
        let env = FakeEnvironment()
        let request = env.request(id, here: here, cloud: cloud)
        var stored = 0

        request.start { stored += 1 }
        try await until { request.phase != .downloading }
        #expect(request.phase == .failed(message: ICloudAudioRequest.message(for: .networkFailed), canRetry: true))
        #expect(stored == 0)
        #expect(try here.library.recording(id: id)?.isAudioPending == true)

        cloud.error = nil
        request.start { stored += 1 }
        try await until { request.phase != .downloading }
        #expect(request.phase == .idle && stored == 1 && cloud.calls == 2)
        #expect(try here.library.recording(id: id)?.hasAudio == true)
    }

    @Test func missingInICloudOffersRetry() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        cloud.error = CloudAudioSourceError.missing
        let request = FakeEnvironment().request(id, here: here, cloud: cloud)

        request.start {}
        try await until { request.phase != .downloading }
        #expect(request.phase == .failed(message: ICloudAudioRequest.message(for: .missingInCloud), canRetry: true))
    }

    @Test func corruptAudioIsRefusedThenRetried() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "damaged")
        let request = FakeEnvironment().request(id, here: here, cloud: cloud)
        var stored = 0

        request.start { stored += 1 }
        try await until { request.phase != .downloading }
        #expect(request.phase == .failed(message: ICloudAudioRequest.message(for: .corrupt), canRetry: true))
        #expect(try here.library.recording(id: id)?.isAudioPending == true)

        cloud.bytes = "meeting audio"
        request.start { stored += 1 }
        try await until { request.phase != .downloading }
        #expect(request.phase == .idle && stored == 1)
    }

    @Test func accountChangedUnderneathIsNotRetried() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        let env = FakeEnvironment()
        env.cloudAllows = false
        let request = env.request(id, here: here, cloud: cloud)

        request.start {}
        try await until { request.phase != .downloading }
        guard case .failed(_, let canRetry) = request.phase else { Issue.record("not failed"); return }
        #expect(!canRetry && cloud.calls == 0)
        #expect(try here.library.recording(id: id)?.isAudioPending == true)
    }

    @Test func answerFromBeforeSyncRestartedChangesNothing() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        let env = FakeEnvironment()
        let request = env.request(id, here: here, cloud: cloud)
        var stored = 0

        cloud.hold()
        request.start { stored += 1 }
        try await until { cloud.calls == 1 }
        // Sync turned off and on again meanwhile; the page resets on the change (onChange).
        env.generation += 1
        request.reset()
        cloud.release()
        try await until { env.answered == 1 }

        #expect(request.phase == .idle && stored == 0)
    }

    @Test func answerAfterSyncTurnedOffChangesNothing() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        let env = FakeEnvironment()
        let request = env.request(id, here: here, cloud: cloud)
        var stored = 0

        cloud.hold()
        request.start { stored += 1 }
        try await until { cloud.calls == 1 }
        // Even before the page has reset: the session it started in is gone.
        env.syncOn = false
        cloud.release()
        try await until { env.answered == 1 }
        try await until { request.phase != .downloading }

        // Not left busy, nothing shown, nothing written.
        #expect(request.phase == .idle && stored == 0 && !request.isAvailable)
        #expect(try here.library.recording(id: id)?.isAudioPending == true)
    }

    @Test func syncStoppedAndStartedDuringDownloadLeavesNothingBusy() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        let env = FakeEnvironment()
        let request = env.request(id, here: here, cloud: cloud)
        var stored = 0

        cloud.hold()
        request.start { stored += 1 }
        try await until { cloud.calls == 1 }
        // Off and on again while the download is held, without the page's reset.
        env.syncOn = false
        env.generation += 1
        env.syncOn = true
        cloud.release()
        try await until { request.phase != .downloading }

        #expect(request.phase == .idle && stored == 0 && request.isAvailable)
        #expect(try here.library.recording(id: id)?.isAudioPending == true)

        // The button works in the new session.
        request.start { stored += 1 }
        try await until { request.phase != .downloading }
        #expect(request.phase == .idle && stored == 1 && cloud.calls == 2)
        #expect(try here.library.recording(id: id)?.hasAudio == true)
    }

    @Test func closedPageIsNotRefreshedAndTheNextPageDownloads() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        let env = FakeEnvironment()
        var oldStored = 0, newStored = 0

        cloud.hold()
        var old: ICloudAudioRequest? = env.request(id, here: here, cloud: cloud)
        old?.start { oldStored += 1 }
        try await until { cloud.calls == 1 }
        // The page closes (onDisappear) while the download is held: it is not kept alive by it.
        old?.reset()
        weak var closed = old
        old = nil
        #expect(closed == nil)

        // Opened again before the first download came back.
        let page = env.request(id, here: here, cloud: cloud)
        page.start { newStored += 1 }
        #expect(page.phase == .downloading)
        cloud.release()
        try await until { page.phase != .downloading }

        #expect(oldStored == 0 && newStored == 1 && page.phase == .idle)
        #expect(cloud.calls == 1)
        #expect(try here.library.recording(id: id)?.hasAudio == true)
    }

    @Test func anotherRecordingsPageIsNotTouched() async throws {
        let first = try waiting("first audio"), second = try waiting("second audio")
        let cloud = FakeICloud(bytes: "first audio")
        let env = FakeEnvironment()
        var firstStored = 0, secondStored = 0

        cloud.hold()
        let firstPage = env.request(first.id, here: first.here, cloud: cloud)
        firstPage.start { firstStored += 1 }
        try await until { cloud.calls == 1 }
        firstPage.reset()  // The view now shows the second recording (.id(recordingId)).
        let secondPage = env.request(second.id, here: second.here, cloud: cloud)
        #expect(secondPage.phase == .idle)
        cloud.release()
        try await until { env.answered == 1 }
        #expect(firstStored == 0 && secondPage.phase == .idle && secondStored == 0)

        cloud.bytes = "second audio"
        secondPage.start { secondStored += 1 }
        try await until { secondPage.phase != .downloading }
        #expect(secondStored == 1 && firstStored == 0)
        #expect(try second.here.library.recording(id: second.id)?.hasAudio == true)
    }

    @Test func resetDropsTheAnswer() async throws {
        let (_, here, id) = try waiting()
        let cloud = FakeICloud(bytes: "meeting audio")
        let env = FakeEnvironment()
        let request = env.request(id, here: here, cloud: cloud)
        var stored = 0

        cloud.hold()
        request.start { stored += 1 }
        try await until { cloud.calls == 1 }
        request.reset()
        cloud.release()
        try await until { env.answered == 1 }
        #expect(request.phase == .idle && stored == 0)
        // The library has it all the same: the next page opened plays it.
        #expect(try here.library.recording(id: id)?.hasAudio == true)
    }

    @Test func everyFailureSaysSomething() {
        for result: AudioFetchResult in [.networkFailed, .missingInCloud, .corrupt, .failed("x"), .notFound, .noAudio, .syncOff] {
            #expect(!ICloudAudioRequest.message(for: result).isEmpty)
        }
    }
}

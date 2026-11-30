import CardLink
import CardProtocol
@testable import CardService
import CardTestSupport
import Foundation
import Library
import SyncEngine
import Testing

// Sync state machine against the fake card (prd.md §4; test-spec.md T-M1-20…32).

private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("CardProtocolTests/Fixtures")

private func fixture(_ name: String) -> Data {
    (try? Data(contentsOf: fixtures.appendingPathComponent(name))) ?? Data()
}

/// `encrypted.bin` decrypts to `plain.bin`; both wrap to `expected_ogg.bin` (make_fixtures.py).
private let encrypted = fixture("encrypted.bin")
private let expectedOgg = fixture("expected_ogg.bin")

private func plainOpus(frames: Int, seed: UInt8) -> Data {
    Data((0..<(frames * 40)).map { UInt8(truncatingIfNeeded: $0) &+ seed })
}

// Patient timeouts: in a parallel run on CI the shared main thread stays busy for about 5 s at
// the start, and 200 ms, then 2 s, request timeouts expired before the fake card's reply was
// handled. Replies that arrive return at once. The one test that waits for a timeout shortens
// only that timeout.
private let fastTiming = CardService.Timing(request: .seconds(30), listFiles: .seconds(30),
                                            downloadBytesPerSecond: 1_000_000, downloadSlack: .seconds(30))
/// Long retry delays so no timer fires during a test unless the test asks for it.
private let testOptions = SyncEngine.Options(retryDelays: [.seconds(60), .seconds(60), .seconds(60)],
                                             recordingStoppedDelay: .milliseconds(10), spaceMargin: 0)

/// Stands in for the retry timer's sleep (`Hooks.retryWait`): a scheduled retry waits here until
/// the test releases it, so retry tests never race the clock.
@MainActor
final class RetryGate {
    /// The delays asked for, in order.
    private(set) var delays: [Duration] = []
    /// Retry timers waiting now; a cancelled one leaves at once.
    private(set) var waiting = 0
    private var round = 0

    func wait(_ delay: Duration) async throws {
        delays.append(delay)
        let mine = round
        waiting += 1
        defer { waiting -= 1 }
        // Task.sleep throws on cancellation, as the real timer's does.
        while round == mine { try await Task.sleep(for: .milliseconds(2)) }
    }

    /// Lets every retry waiting now fire. The timer's task starts on its own, after the pass
    /// that schedules it: wait for `waiting` first, or the release comes before the wait and
    /// is lost.
    func release() { round += 1 }

    var hooks: SyncEngine.Hooks {
        var hooks = SyncEngine.Hooks()
        hooks.retryWait = { [unowned self] in try await self.wait($0) }
        return hooks
    }
}

/// Polls until `condition` holds; fails the test after `timeout`. Generous for the same reason
/// as `fastTiming`; a condition that holds returns at once.
@MainActor
private func waitUntil(_ what: String, timeout: Duration = .seconds(30),
                       _ condition: () throws -> Bool) async rethrows {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if try condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("timed out waiting for \(what)")
}

/// Fake card + CardService + library + engine; CardService events are forwarded to the
/// current engine, as the app does.
@MainActor
private final class Harness {
    let card: FakeCard
    let service: CardService
    let library: RecordingLibrary
    let root: URL
    private(set) var engine: SyncEngine
    private(set) var events: [CardEvent] = []
    private let freeSpace: Int64

    init(files: [FakeCard.StoredFile] = [], card given: FakeCard? = nil, options: SyncEngine.Options = testOptions,
         freeSpace: Int64 = .max, hooks: SyncEngine.Hooks = SyncEngine.Hooks(), faults: [FakeCard.Fault] = [],
         waitForFirstPass: Bool = true) async throws {
        let card = given ?? FakeCard(files: files)
        self.card = card
        card.faults = faults
        service = CardService(link: card, bondStore: InMemoryBondStore([card.serial: card.bondId!]), timing: fastTiming)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString)")
        library = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        self.freeSpace = freeSpace
        engine = try SyncEngine(source: CardSyncSource(service), library: library, options: options, freeSpace: { freeSpace })
        engine.hooks = hooks
        let stream = service.events
        Task { [weak self] in
            for await e in stream {
                self?.events.append(e)
                self?.engine.handle(e)
            }
        }
        try await service.connect(card.id)
        // Connecting triggers the first pass (prd.md §4.4).
        await waitUntil("connected event") { events.contains(.stateChanged(.connected)) }
        if waitForFirstPass { await engine.idle() }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// A new engine on the same database and files, as after the app was killed.
    func restart(options: SyncEngine.Options = testOptions) throws {
        // What the app does when it opens the library, here as a launch past the orphan grace
        // period (#166): a crash's leftover audio within it is removed one launch later.
        try library.recoverAfterLaunch(now: Date().addingTimeInterval(RecordingLibrary.orphanGrace + 60))
        engine = try SyncEngine(source: CardSyncSource(service), library: library, options: options, freeSpace: { [freeSpace] in freeSpace })
    }

    var items: [SyncItem] {
        get throws { try library.database.writer.read { try SyncItem.fetchAll($0) } }
    }

    var recordings: [Recording] {
        get throws { try library.recordings() }
    }

    /// Read in a synchronous getter: in an async test the same call picks GRDB's async `read`.
    var devices: [Device] {
        get throws { try library.database.writer.read { try Device.fetchAll($0) } }
    }

    var downloads: [CardRequest] { card.sentRequests.filter { $0.command == .fileData } }
    var deletes: [CardRequest] { card.sentRequests.filter { $0.command == .deleteFile } }

    func files(in dir: String) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(dir).path)) ?? []
    }

    /// test-spec.md §3.5 gate 2, asserted at the end of every case.
    func checkNoForbiddenWrites() {
        #expect(card.wroteOnlyWhitelistedCommands)
        let cmds = Set(card.writtenFrames.map { $0[$0.startIndex + 1] })
        #expect(cmds.isDisjoint(with: [0x93, 0x94, 0xB0, 0xB1]))
    }
}

@MainActor
struct SyncEngineTests {
    /// T-M1-20
    @Test func syncsThreeFiles() async throws {
        let h = try await Harness(files: [
            .init(name: "20261101090000.opus", content: encrypted),
            .init(name: "20261101100000.opus", content: plainOpus(frames: 50, seed: 1)),
            .init(name: "20261101110000.opus", content: plainOpus(frames: 75, seed: 2)),
        ])
        let recordings = try h.recordings
        #expect(recordings.count == 3)
        #expect(try h.items.allSatisfy { $0.state == .stored && $0.recordingId != nil })
        let byName = Dictionary(uniqueKeysWithValues: recordings.map { ($0.cardFileName!, $0) })
        let first = try #require(byName["20261101090000.opus"])
        #expect(try Data(contentsOf: h.library.store.url(forAudioPath: first.audioPath)) == expectedOgg)
        #expect(first.durationMs == 123 * 20)
        #expect(byName["20261101100000.opus"]?.durationMs == 50 * 20)
        for r in recordings {
            let ogg = try Data(contentsOf: h.library.store.url(forAudioPath: r.audioPath))
            #expect(ogg.prefix(4) == Data("OggS".utf8))
        }
        #expect(h.engine.status == .idle)
        #expect(h.files(in: "tmp").isEmpty && h.files(in: "staging").isEmpty)
        h.checkNoForbiddenWrites()
    }

    /// SyncStatusCard data (product-spec.md §2.4): pending count, "n of total", last completed pass.
    @Test func reportsProgressAndLastCompletedPass() async throws {
        var seen: [SyncEngine.Progress?] = []
        var pendingSeen: [Int] = []
        var hooks = SyncEngine.Hooks()
        var engineRef: SyncEngine?
        hooks.beforeDownload = { _ in
            seen.append(engineRef?.progress)
            pendingSeen.append(engineRef?.pendingCount ?? -1)
        }
        let h = try await Harness(files: [
            .init(name: "a.opus", content: plainOpus(frames: 10, seed: 1)),
            .init(name: "b.opus", content: plainOpus(frames: 10, seed: 2)),
        ], waitForFirstPass: false)
        #expect(h.engine.lastCompletedAt == nil)
        engineRef = h.engine
        h.engine.hooks = hooks
        await h.engine.idle()
        // The first pass may have started before the hook was set; run one more with new files.
        h.card.files += [.init(name: "c.opus", content: plainOpus(frames: 10, seed: 3)),
                         .init(name: "d.opus", content: plainOpus(frames: 10, seed: 4))]
        seen = []
        pendingSeen = []
        await h.engine.syncNow()
        #expect(seen == [.init(index: 1, total: 2), .init(index: 2, total: 2)])
        #expect(pendingSeen == [2, 1])
        #expect(h.engine.progress == nil)
        #expect(h.engine.pendingCount == 0)
        #expect(h.engine.lastCompletedAt != nil)

        // A new engine on the same library starts from the newest stored recording.
        try h.restart()
        #expect(h.engine.lastCompletedAt != nil)
        h.checkNoForbiddenWrites()
    }

    @Test func failedFileStaysPending() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)],
                                  faults: [.chunkStatus(index: 1, status: 0x40)])
        #expect(try h.items.first?.state == .failed)
        #expect(h.engine.pendingCount == 1)
        h.checkNoForbiddenWrites()
    }

    /// Only failed files still on the card are shown; one that left the card stops counting.
    @Test func failuresCountOnlyFilesStillOnCard() async throws {
        var corrupt = encrypted
        corrupt[corrupt.startIndex + 40] ^= 0xFF
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted),
                                          .init(name: "bad.opus", content: corrupt)],
                                  faults: [.chunkStatus(index: 1, status: 0x40)])
        #expect(try h.items.filter { $0.state == .failed }.count == 2)
        #expect(h.engine.failures == FailureCounts(retryable: 1, undecryptable: 1, autoRetrying: 1))

        h.card.files.removeAll()
        await h.engine.syncNow()
        #expect(try h.items.filter { $0.state == .failed }.count == 2)  // items stay; the count does not
        #expect(h.engine.failures == FailureCounts(retryable: 0, undecryptable: 0))
        h.checkNoForbiddenWrites()
    }

    @Test func absentFailedFileDoesNotCauseEmptyRetryLoop() async throws {
        let gate = RetryGate()
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], hooks: gate.hooks,
                                  faults: [.chunkStatus(index: 1, status: 0x40)])
        #expect(try h.items.first?.state == .failed)
        await waitUntil("retry scheduled") { gate.waiting == 1 }
        h.card.files.removeAll()
        // Let the already scheduled retry discover the missing file.
        gate.release()
        await waitUntil("missing file no longer counted") { h.engine.failures.retryable == 0 }
        await h.engine.idle()
        #expect(gate.waiting == 0 && gate.delays.count == 1)  // no retry scheduled for a file not there
        #expect(try h.items.first?.attempts == 1)
        #expect(h.deletes.isEmpty)
        h.checkNoForbiddenWrites()
    }

    @Test func removedFailedFileReturningCanBeSynced() async throws {
        let gate = RetryGate()  // never released: only the manual passes run
        let file = FakeCard.StoredFile(name: "a.opus", content: encrypted)
        let h = try await Harness(files: [file], hooks: gate.hooks, faults: [.chunkStatus(index: 1, status: 0x40)])
        h.card.files.removeAll()
        await h.engine.syncNow()
        #expect(h.engine.failures.retryable == 0)
        h.card.faults = []
        h.card.files = [file]
        await h.engine.syncNow()
        #expect(try h.recordings.count == 1)
        #expect(try h.items.first?.state == .stored)
        #expect(h.deletes.isEmpty)
        h.checkNoForbiddenWrites()
    }

    @Test func replacedSizeDoesNotKeepOldFailureRetrying() async throws {
        let gate = RetryGate()
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], hooks: gate.hooks,
                                  faults: [.chunkStatus(index: 1, status: 0x40)])
        await waitUntil("retry scheduled") { gate.waiting == 1 }
        h.card.faults = []
        h.card.files = [.init(name: "a.opus", content: plainOpus(frames: 10, seed: 0))]
        await h.engine.syncNow()
        // The pass cancelled the old file's retry and scheduled none.
        await waitUntil("old retry cancelled") { gate.waiting == 0 }
        #expect(gate.delays.count == 1)
        #expect(try h.recordings.count == 1)
        #expect(h.deletes.isEmpty)
        h.checkNoForbiddenWrites()
    }

    @Test func manualPassCancelsObsoleteRetryTimer() async throws {
        let gate = RetryGate()
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], hooks: gate.hooks,
                                  faults: [.chunkStatus(index: 1, status: 0x40)])
        await waitUntil("retry scheduled") { gate.waiting == 1 }
        h.card.faults = []
        await h.engine.syncNow()
        await waitUntil("obsolete retry cancelled") { gate.waiting == 0 }
        let lists = h.card.sentRequests.filter { $0.command == .listFiles }.count
        gate.release()  // nothing is waiting: no pass may follow
        await h.engine.idle()
        #expect(h.card.sentRequests.filter { $0.command == .listFiles }.count == lists)
        #expect(try h.recordings.count == 1)
        h.checkNoForbiddenWrites()
    }

    @Test func failedManualListDoesNotLoseScheduledRetry() async throws {
        // The retry fires only when the test releases it: after the manual pass has failed.
        let gate = RetryGate()
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], hooks: gate.hooks,
                                  faults: [.chunkStatus(index: 1, status: 0x40)])
        #expect(try h.items.first?.state == .failed)
        await waitUntil("retry scheduled") { gate.waiting == 1 }
        let before = h.card.sentRequests.filter { $0.command == .listFiles }.count
        h.service.timing.listFiles = .milliseconds(300)
        h.card.faults = [.noResponse(.listFiles)]
        await h.engine.syncNow()
        #expect(h.card.sentRequests.filter { $0.command == .listFiles }.count > before)
        #expect(try h.items.first?.state == .failed)  // the manual pass got no list and did nothing
        #expect(gate.waiting == 1)  // and left the scheduled retry in place
        h.card.faults = []
        h.service.timing.listFiles = fastTiming.listFiles
        gate.release()
        try await waitUntil("scheduled retry stored recording") { try h.items.first?.state == .stored }
        #expect(try h.recordings.count == 1)
        #expect(h.deletes.isEmpty)
        h.checkNoForbiddenWrites()
    }

    @Test func syncDiagnosticsExposeReasonAndCounts() async throws {
        let h = try await Harness()
        var requests: [(SyncEngine.Trigger, Bool)] = []
        var summaries: [(Int, Int, Int)] = []
        h.engine.onSyncRequested = { requests.append(($0, $1)) }
        h.engine.onPassCompleted = { summaries.append(($0, $1, $2)) }
        await h.engine.syncNow()
        #expect(requests.count == 1 && requests.first?.0 == .manual && requests.first?.1 == false)
        #expect(summaries.count == 1 && summaries.first?.0 == 0 && summaries.first?.1 == 0 && summaries.first?.2 == 0)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-21
    @Test func resumesAfterDrop() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)],
                                  faults: [.disconnectAfterChunks(3)])
        let partial = 3 * h.card.chunkSize
        #expect(h.engine.status == .stopped("disconnected"))
        #expect(try h.items.first?.state == .failed)
        #expect(try h.recordings.isEmpty)

        h.card.advertise()  // the card comes back; the pending connect completes
        try await waitUntil("stored after reconnect") { try h.items.first?.state == .stored }
        await h.engine.idle()
        #expect(h.downloads.last == .download(name: "a.opus", offset: partial))
        let recordings = try h.recordings
        #expect(recordings.count == 1)
        #expect(try Data(contentsOf: h.library.store.url(forAudioPath: recordings[0].audioPath)) == expectedOgg)
        #expect(h.files(in: "tmp").isEmpty)
        h.checkNoForbiddenWrites()
    }

    @Test func resumesAfterAFullBatchAndAnUnflushedTail() async throws {
        let content = plainOpus(frames: 1_800, seed: 2)
        let file = FakeCard.StoredFile(name: "long.opus", content: content)
        let h = try await Harness(files: [file], faults: [.disconnectAfterChunks(170)])
        let partial = 170 * h.card.chunkSize
        let item = try #require(try h.items.first)
        let id = try #require(item.id)
        #expect(h.engine.status == .stopped("disconnected"))
        #expect(try h.library.store.readPart(id) == content.prefix(partial))

        h.card.advertise()
        try await waitUntil("stored after a batched download reconnects") {
            try h.items.first?.state == .stored
        }
        await h.engine.idle()
        #expect(h.downloads == [.download(name: "long.opus", offset: 0), .download(name: "long.opus", offset: partial)])
        let recordings = try h.recordings
        #expect(recordings.count == 1)
        let recording = try #require(recordings.first)
        let expected = try CardAudioConverter().convert(content).ogg
        #expect(try Data(contentsOf: h.library.store.url(forAudioPath: recording.audioPath)) == expected)
        #expect(h.files(in: "tmp").isEmpty)
        h.checkNoForbiddenWrites()
    }

    @Test func interruptedWriteThenDisconnectRestartsFromZero() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        var hooks = SyncEngine.Hooks()
        var writes = 0
        hooks.appendChunk = { writer, chunk in
            writes += 1
            // Writes are batched (32 KiB): this small file is one write, which fails part way.
            if writes == 1 {
                try writer.append(chunk.prefix(7))
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try writer.append(chunk)
        }
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], options: options,
                                  hooks: hooks, faults: [.disconnectAfterChunks(4)])
        #expect(writes == 1)
        #expect(h.engine.status == .stopped("phoneStorageFull"))
        #expect(try h.recordings.isEmpty && h.deletes.isEmpty)
        #expect(h.files(in: "tmp").isEmpty && h.card.files.count == 1)
        h.card.advertise()
        try await waitUntil("stored and confirmed on reconnect") { try h.items.first?.state == .deletedOnCard }
        await h.engine.idle()
        #expect(h.downloads == [.download(name: "a.opus", offset: 0), .download(name: "a.opus", offset: 0)])
        let recording = try #require(try h.recordings.first)
        #expect(try Data(contentsOf: h.library.store.url(forAudioPath: recording.audioPath)) == expectedOgg)
        #expect(h.deletes.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-22
    @Test func decryptFailureKeepsCardFileAndRawBytes() async throws {
        var corrupt = encrypted
        corrupt[corrupt.startIndex + 40] ^= 0xFF  // inside the encrypted copy of the header
        let h = try await Harness(files: [.init(name: "bad.opus", content: corrupt)])
        let item = try #require(try h.items.first)
        #expect(item.state == .failed && item.lastError == "decryptFailed")
        #expect(try h.recordings.isEmpty)
        #expect(h.card.files.map(\.name) == ["bad.opus"])
        #expect(h.files(in: "diagnostics").count == 1)
        let before = h.downloads.count
        await h.engine.syncNow()
        #expect(h.downloads.count == before)  // not retried: same bytes, same result
        h.checkNoForbiddenWrites()
    }

    @Test func shortAudioKeepsOriginalEvenWithDeleteAfterSync() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        let files: [FakeCard.StoredFile] = [
            .init(name: "empty.opus", content: Data()),
            .init(name: "partial.opus", content: Data(repeating: 0, count: 39)),
            .init(name: "header.opus", content: encrypted.prefix(60)),
            .init(name: "complete.opus", content: plainOpus(frames: 1, seed: 0))
        ]
        let h = try await Harness(files: files, options: options)
        #expect(h.card.files.map(\.name).sorted() == ["empty.opus", "header.opus", "partial.opus"])
        #expect(try h.recordings.map(\.durationMs) == [20])
        #expect(h.deletes == [.delete(name: "complete.opus")])
        let failed = try h.items.filter { $0.state == .failed && $0.lastError == "decryptFailed" }
        #expect(failed.count == 3)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-22b (#59): an undecryptable file is downloaded again once per app build, never in the
    /// build it failed in. Rows from before builds were recorded count as another build.
    @Test func decryptFailureIsRetriedOnceByAnotherBuild() async throws {
        var corrupt = encrypted
        corrupt[corrupt.startIndex + 40] ^= 0xFF
        let h = try await Harness(files: [.init(name: "bad.opus", content: corrupt)])  // no build: an old row
        #expect(try h.items.first?.failedBuild == nil)
        var options = testOptions

        // The first launch of a build that records builds retries the old row once.
        options.appBuild = "1"
        try h.restart(options: options)
        #expect(try h.items.first?.state == .discovered)
        var before = h.downloads.count
        await h.engine.syncNow()
        #expect(h.downloads.count > before)
        var item = try #require(try h.items.first)
        #expect(item.state == .failed && item.lastError == "decryptFailed" && item.failedBuild == "1")

        // Same build after a relaunch: not downloaded again.
        try h.restart(options: options)
        #expect(try h.items.first?.state == .failed)
        before = h.downloads.count
        await h.engine.syncNow()
        #expect(h.downloads.count == before)
        #expect(h.engine.failures == FailureCounts(retryable: 0, undecryptable: 1))

        // A new build that still cannot decrypt it: one more download, then it stays put.
        options.appBuild = "2"
        try h.restart(options: options)
        #expect(try h.items.first?.state == .discovered)
        before = h.downloads.count
        await h.engine.syncNow()
        #expect(h.downloads.count > before)
        item = try #require(try h.items.first)
        #expect(item.state == .failed && item.failedBuild == "2")
        before = h.downloads.count
        await h.engine.syncNow()
        #expect(h.downloads.count == before)
        #expect(h.card.files.map(\.name) == ["bad.opus"])  // the card file is never touched
        #expect(h.deletes.isEmpty)
        h.checkNoForbiddenWrites()
    }

    /// #59: a build that fixed the cause stores the file; same name and size, so the same item.
    @Test func decryptFailureIsStoredByAFixedBuild() async throws {
        var corrupt = encrypted
        corrupt[corrupt.startIndex + 40] ^= 0xFF
        var options = testOptions
        options.appBuild = "1"
        let h = try await Harness(files: [.init(name: "bad.opus", content: corrupt)], options: options)
        #expect(try h.items.first?.state == .failed)

        // Stand-in for a decryption fix: the next download yields bytes this build can decrypt.
        h.card.files = [.init(name: "bad.opus", content: encrypted)]
        options.appBuild = "2"
        try h.restart(options: options)
        await h.engine.syncNow()
        let item = try #require(try h.items.first)
        #expect(item.state == .stored && item.lastError == nil && item.failedBuild == nil)
        let recordings = try h.recordings
        #expect(recordings.count == 1)
        #expect(try Data(contentsOf: h.library.store.url(forAudioPath: recordings[0].audioPath)) == expectedOgg)
        #expect(h.engine.failures == FailureCounts(retryable: 0, undecryptable: 0))
        h.checkNoForbiddenWrites()
    }

    /// T-M1-23: the app dies between writing the OGG and committing the transaction.
    @Test func crashBeforeCommitRedownloadsOnce() async throws {
        var frozen = false
        var hooks = SyncEngine.Hooks()
        hooks.beforeCommit = {
            frozen = true
            // Never returns: the process is "dead" from here on.
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in Frozen.keep(c) }
        }
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], hooks: hooks,
                                  waitForFirstPass: false)
        await waitUntil("frozen before commit") { frozen }
        #expect(h.files(in: "audio").count == 1)  // OGG in place, transaction not committed
        #expect(try h.items.first?.state == .downloading)

        try h.restart()
        #expect(h.files(in: "audio").isEmpty)  // orphan removed
        #expect(h.files(in: "tmp").isEmpty)
        #expect(try h.items.first?.state == .discovered)
        await h.engine.syncNow()
        #expect(try h.recordings.count == 1)
        #expect(h.files(in: "audio").count == 1)
        #expect(h.downloads.count == 2 && h.downloads.last == .download(name: "a.opus", offset: 0))
        h.checkNoForbiddenWrites()
    }

    /// X10: "不要" asked before the file is synced. It is still stored first, then trashed, and
    /// only then deleted from the card, with "同步后删除" off.
    @Test func discardedFileIsStoredThenTrashedThenDeletedFromCard() async throws {
        let h = try await Harness()
        let device = try #require(try h.devices.first)
        h.card.files = [.init(name: "a.opus", content: plainOpus(frames: 10, seed: 0)),
                        .init(name: "b.opus", content: plainOpus(frames: 10, seed: 1))]
        try h.library.requestDiscard(deviceId: device.id, cardFileName: "a.opus")
        await h.engine.syncNow()

        let recordings = try h.recordings
        #expect(recordings.count == 2)
        let discarded = try #require(recordings.first { $0.cardFileName == "a.opus" })
        #expect(discarded.trashedAt != nil)
        #expect(FileManager.default.fileExists(atPath: h.library.store.url(forAudioPath: discarded.audioPath).path))
        #expect(recordings.first { $0.cardFileName == "b.opus" }?.trashedAt == nil)
        // Only the discarded file left the card, and only after its download.
        #expect(h.deletes == [.delete(name: "a.opus")])
        #expect(h.card.files.map(\.name) == ["b.opus"])
        let sent = h.card.sentRequests
        let download = try #require(sent.firstIndex(of: .download(name: "a.opus", offset: 0)))
        let delete = try #require(sent.firstIndex(of: .delete(name: "a.opus")))
        #expect(download < delete)
        #expect(try h.items.first { $0.cardFileName == "a.opus" }?.state == .deletedOnCard)
        #expect(try h.items.first { $0.cardFileName == "b.opus" }?.state == .stored)
        #expect(try !h.library.discardRequested(deviceId: device.id, cardFileName: "a.opus"))
        h.checkNoForbiddenWrites()
    }

    /// X10: "不要" for a file already stored, then "撤销" before and after the card delete.
    @Test func discardAfterStoreAndUndo() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: plainOpus(frames: 10, seed: 0))])
        let device = try #require(try h.devices.first)
        #expect(try h.items.first?.state == .stored)

        // Undone before the next pass: nothing is sent to the card.
        try h.library.requestDiscard(deviceId: device.id, cardFileName: "a.opus")
        #expect(try h.recordings.first?.trashedAt != nil)
        #expect(try h.items.first?.state == .deletePending)
        #expect(try h.library.cancelDiscard(deviceId: device.id, cardFileName: "a.opus"))
        #expect(try h.recordings.first?.trashedAt == nil)
        #expect(try h.items.first?.state == .stored)
        await h.engine.syncNow()
        #expect(h.deletes.isEmpty && h.card.files.count == 1)

        // Not undone: the next pass deletes the card copy; the phone copy waits in 最近删除.
        try h.library.requestDiscard(deviceId: device.id, cardFileName: "a.opus")
        await h.engine.syncNow()
        #expect(h.deletes == [.delete(name: "a.opus")])
        #expect(h.card.files.isEmpty)
        #expect(try h.library.trashedRecordings().count == 1)
        #expect(try !h.library.cancelDiscard(deviceId: device.id, cardFileName: "a.opus"))  // request is done
        h.checkNoForbiddenWrites()
    }

    /// X10 and rule 2: a discarded file whose phone copy is gone is not deleted from the card.
    @Test func discardNeverDeletesWithoutALocalCopy() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: plainOpus(frames: 10, seed: 0))])
        let device = try #require(try h.devices.first)
        try h.library.requestDiscard(deviceId: device.id, cardFileName: "a.opus")
        try h.library.deleteRecording(id: try #require(try h.recordings.first).id)  // deleted for good
        await h.engine.syncNow()
        #expect(h.deletes.isEmpty)
        #expect(h.card.files.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-24
    @Test func storedFileIsNotDownloadedAgain() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: plainOpus(frames: 10, seed: 0))])
        #expect(h.downloads.count == 1)
        await h.engine.syncNow()
        await h.engine.syncNow()
        #expect(h.downloads.count == 1)
        #expect(try h.recordings.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-25
    @Test func sameNameDifferentSizeIsTwoFiles() async throws {
        let h = try await Harness(files: [.init(name: "20260101000000.opus", content: plainOpus(frames: 10, seed: 0))])
        // Card clock reset: a later recording gets the same name.
        h.card.files = [.init(name: "20260101000000.opus", content: plainOpus(frames: 20, seed: 9))]
        await h.engine.syncNow()
        #expect(try h.recordings.count == 2)
        #expect(try Set(h.items.map(\.cardFileSize)) == [400, 800])
        h.checkNoForbiddenWrites()
    }

    /// T-M1-26
    @Test func deleteOnlyAfterCommit() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        var commits: [String: Int] = [:]
        let card = FakeCard(files: [.init(name: "a.opus", content: plainOpus(frames: 5, seed: 0)),
                                    .init(name: "b.opus", content: encrypted)])
        var hooks = SyncEngine.Hooks()
        hooks.afterCommit = { item in commits[item.cardFileName] = card.sentRequests.count }
        let h = try await Harness(card: card, options: options, hooks: hooks)
        await h.engine.syncNow()

        #expect(h.deletes.count == 2)
        for (index, request) in h.card.sentRequests.enumerated() {
            guard case .delete(let name) = request else { continue }
            let committedAt = try #require(commits[name])
            #expect(committedAt <= index)
        }
        #expect(h.card.files.isEmpty)
        #expect(try h.items.allSatisfy { $0.state == .deletedOnCard && $0.deletedOnCardAt != nil })
        #expect(try h.recordings.count == 2)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-27, delete carried out, then the link dropped.
    @Test func deleteThenDropIsConfirmedByNextList() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], options: options,
                                  faults: [.disconnectAfter(.deleteFile)])
        #expect(try h.items.first?.state == .deletePending)
        h.card.advertise()
        try await waitUntil("deleted on card") { try h.items.first?.state == .deletedOnCard }
        #expect(h.deletes.count == 1)
        #expect(try h.recordings.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-27, link dropped before the delete took effect.
    @Test func deleteLostIsSentAgain() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], options: options,
                                  faults: [.disconnectInsteadOf(.deleteFile)])
        #expect(try h.items.first?.state == .deletePending)
        #expect(h.card.files.count == 1)
        h.card.advertise()
        try await waitUntil("deleted on card") { try h.items.first?.state == .deletedOnCard }
        #expect(h.deletes.count == 2)
        #expect(h.card.files.isEmpty)
        #expect(try h.recordings.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// CLAUDE.md rule 2: a recording deleted in the app leaves the card copy as the only one, so
    /// turning on "同步后删除" afterwards must not delete it.
    @Test func locallyDeletedRecordingIsNotDeletedFromCard() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)])
        try h.library.deleteRecording(id: try #require(try h.recordings.first).id)
        h.engine.options.deleteAfterSync = true
        await h.engine.syncNow()
        #expect(h.deletes.isEmpty)
        #expect(h.card.files.count == 1)
        #expect(try h.items.first?.state == .stored)
        h.checkNoForbiddenWrites()
    }

    @Test func oldHeaderOnlyRecordingCannotAuthorizeCardDelete() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)])
        let recording = try #require(try h.recordings.first)
        let audio = h.library.store.url(forAudioPath: recording.audioPath)
        try OggOpus.wrap([]).write(to: audio)
        try await h.library.database.writer.write { db in
            try db.execute(sql: "UPDATE recording SET duration_ms = 0 WHERE id = ?", arguments: [recording.id])
        }
        h.engine.options.deleteAfterSync = true
        await h.engine.syncNow()
        #expect(try h.items.first?.state == .stored)
        #expect(h.deletes.isEmpty && h.card.files.count == 1)
    }

    @Test func truncatedLocalAudioCannotAuthorizeCardDelete() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)])
        let recording = try #require(try h.recordings.first)
        try Data().write(to: h.library.store.url(forAudioPath: recording.audioPath))
        h.engine.options.deleteAfterSync = true
        await h.engine.syncNow()
        #expect(try h.items.first?.state == .stored)
        #expect(h.deletes.isEmpty && h.card.files.count == 1)
    }

    /// Same, when the delete was already queued: the recording is deleted in the app before the
    /// lost `0x91` is sent again.
    @Test func queuedDeleteIsDroppedOnceTheRecordingIsDeletedLocally() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], options: options,
                                  faults: [.disconnectInsteadOf(.deleteFile)])
        #expect(try h.items.first?.state == .deletePending)
        try h.library.deleteRecording(id: try #require(try h.recordings.first).id)
        h.card.advertise()
        try await waitUntil("back to stored") { try h.items.first?.state == .stored }
        await h.engine.idle()
        #expect(h.deletes.count == 1)  // only the one lost with the link
        #expect(h.card.files.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// A pass that started on one card must not delete on the card the link switched to, even
    /// when that card holds a file of the same name.
    @Test func passStopsWhenTheLinkSwitchesCards() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        let card = FakeCard(files: [.init(name: "a.opus", content: encrypted)])
        var hooks = SyncEngine.Hooks()
        hooks.beforeCommit = { card.switchToAnotherCard() }
        let h = try await Harness(card: card, options: options, hooks: hooks)
        #expect(try h.items.first?.state == .deletePending)  // stored on the phone all the same
        #expect(h.deletes.isEmpty)
        #expect(h.card.files.count == 1)
        #expect(h.engine.status == .stopped("disconnected"))
        h.checkNoForbiddenWrites()
    }

    /// T-M1-28
    @Test func defaultNeverDeletes() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted),
                                          .init(name: "b.opus", content: plainOpus(frames: 5, seed: 3))])
        await h.engine.syncNow()
        #expect(h.deletes.isEmpty)
        #expect(h.card.files.count == 2)
        #expect(try h.items.allSatisfy { $0.state == .stored })
        h.checkNoForbiddenWrites()
    }

    /// T-M1-29
    @Test func recordingStartedMidSyncPausesUntilStop() async throws {
        var pressed = false
        let card = FakeCard(files: [.init(name: "1.opus", content: plainOpus(frames: 5, seed: 1)),
                                    .init(name: "2.opus", content: plainOpus(frames: 5, seed: 2)),
                                    .init(name: "3.opus", content: plainOpus(frames: 5, seed: 3))])
        var hooks = SyncEngine.Hooks()
        hooks.afterDownload = { _ in
            guard !pressed else { return }
            pressed = true
            card.pressButtonToRecord()
        }
        let h = try await Harness(card: card, hooks: hooks)
        #expect(h.engine.status == .waitingForRecording)
        #expect(try h.recordings.count == 1)  // the file in flight was finished
        // The empty list of a recording card changes nothing.
        await h.engine.syncNow()
        #expect(try h.items.allSatisfy { $0.state == .stored || $0.state == .discovered })

        h.card.pressButtonToStop()  // adds the new recording and pushes recordingStopped
        try await waitUntil("all four stored") { try h.recordings.count == 4 }
        await h.engine.idle()
        #expect(h.engine.status == .idle)
        #expect(h.deletes.isEmpty)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-30
    @Test func phoneFullStopsWithoutTouchingCard() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], freeSpace: 1_000)
        #expect(h.engine.status == .stopped("phoneStorageFull"))
        #expect(try h.items.first?.lastError == "phoneStorageFull")
        #expect(h.downloads.isEmpty && h.deletes.isEmpty)
        #expect(h.card.files.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-31
    @Test func fileGoneBeforeDownloadRelists() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: encrypted)])
        var hooks = SyncEngine.Hooks()
        hooks.beforeDownload = { file in card.files.removeAll { $0.name == file.name } }
        let h = try await Harness(card: card, hooks: hooks)
        #expect(try h.items.first?.lastError == "fileNotFound")
        #expect(try h.recordings.isEmpty)
        #expect(h.card.sentRequests.filter { $0 == .listFiles }.count >= 2)
        h.checkNoForbiddenWrites()
    }

    @Test func staleListingGetsOnlyOneAutomaticRelistPerTrigger() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: encrypted)])
        var failuresLeft = 4
        var hooks = SyncEngine.Hooks()
        hooks.beforeDownload = { _ in
            if failuresLeft > 0 {
                failuresLeft -= 1
                card.faults.append(.chunkStatus(index: 0, status: 0xF0))
            }
        }
        let h = try await Harness(card: card, hooks: hooks)
        #expect(h.card.sentRequests.filter { $0 == .listFiles }.count == 2)
        #expect(h.downloads.count == 2 && h.deletes.isEmpty)
        #expect(try h.recordings.isEmpty)
        await h.engine.syncNow()
        #expect(h.downloads.count == 4)
        #expect(try h.recordings.isEmpty)
        await h.engine.syncNow()
        #expect(try h.recordings.count == 1)
        #expect(h.downloads.count == 5)
        h.checkNoForbiddenWrites()
    }

    /// T-M1-32
    @Test func localDeleteDoesNotResyncOrTouchCard() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)])
        let recording = try #require(try h.recordings.first)
        let written = h.card.writtenFrames.count
        try h.library.deleteRecording(id: recording.id)
        #expect(h.card.writtenFrames.count == written)
        #expect(try h.recordings.isEmpty)
        #expect(h.files(in: "audio").isEmpty)
        let item = try #require(try h.items.first)
        #expect(item.state == .stored && item.recordingId == nil)

        await h.engine.syncNow()
        #expect(h.downloads.count == 1)
        #expect(try h.recordings.isEmpty)
        #expect(h.card.files.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// prd.md §4.3: a failed transfer is retried by the timer.
    @Test func transferFailureIsRetried() async throws {
        let gate = RetryGate()
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], hooks: gate.hooks,
                                  faults: [.chunkStatus(index: 2, status: 0x40)])
        #expect(try h.items.first?.attempts == 1)
        await waitUntil("retry scheduled") { gate.waiting == 1 }
        #expect(gate.delays == [testOptions.retryDelays[0]])  // the first retry's delay
        gate.release()
        try await waitUntil("stored after retry") { try h.items.first?.state == .stored }
        await h.engine.idle()
        #expect(try h.recordings.count == 1)
        h.checkNoForbiddenWrites()
    }

    /// product-spec.md §7.1: after 3 automatic retries a failed file waits for the user, and
    /// the count says so instead of promising another retry.
    @Test func exhaustedRetriesStopCountingAsAutomatic() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)],
                                  faults: [.chunkStatus(index: 2, status: 0x40)])
        #expect(h.engine.failures == FailureCounts(retryable: 1, undecryptable: 0, autoRetrying: 1))
        for _ in 0..<testOptions.retryDelays.count {
            h.card.faults = [.chunkStatus(index: 2, status: 0x40)]
            await h.engine.syncNow()
        }
        #expect(try h.items.first?.attempts == 4)
        #expect(h.engine.failures == FailureCounts(retryable: 1, undecryptable: 0, autoRetrying: 0))
        h.checkNoForbiddenWrites()
    }

    /// #38 E: the card serves files when bonded elsewhere, so the engine checks 0xA1 itself.
    @Test func cardBondedElsewhereIsNotSynced() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], options: options)
        let deletesBefore = h.deletes.count
        h.card.bondId = Data(repeating: 0x77, count: 16)
        h.card.files.append(.init(name: "b.opus", content: plainOpus(frames: 5, seed: 3)))
        await h.engine.syncNow()
        #expect(h.engine.status == .stopped("notPaired"))
        #expect(h.downloads.count == 1)
        #expect(h.deletes.count == deletesBefore)
        #expect(h.card.files.map(\.name) == ["b.opus"])
        h.checkNoForbiddenWrites()
    }

    /// #166: an engine created after launch (先不连卡, the Mac's 连接录音卡) must not clean up the
    /// library: an import may have moved its audio in without having stored its row yet.
    @Test func creatingAnEngineLeavesAnImportInProgressAlone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        let importing = try library.store.storeAudio(Data("OggS".utf8), id: UUID())  // no row yet
        _ = try SyncEngine(source: CardSyncSource(CardService(link: FakeCard(), bondStore: InMemoryBondStore(),
                                                               timing: fastTiming)),
                           library: library, options: testOptions)
        #expect(FileManager.default.fileExists(atPath: library.store.url(forAudioPath: importing).path))
    }

    /// #165: the Mac copies a card bonded to the iPhone and never deletes from it, whatever
    /// "同步后删除" or a discard asks, and never writes a bond or a key.
    @Test func downloadsOnlyCopiesACardBondedElsewhereAndNeverDeletes() async throws {
        var options = testOptions
        options.deleteAfterSync = true
        options.downloadsOnly = true
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted)], options: options)
        #expect(try h.items.first?.state == .stored)
        h.card.bondId = Data(repeating: 0x77, count: 16)  // the iPhone's bond, not this device's
        h.card.files.append(.init(name: "b.opus", content: plainOpus(frames: 5, seed: 3)))
        let deviceId = try #require(try h.items.first?.deviceId)
        try h.library.requestDiscard(deviceId: deviceId, cardFileName: "a.opus")
        await h.engine.syncNow()
        #expect(h.engine.status == .idle)
        #expect(try h.recordings.count == 2)
        // The discard leaves a.opus waiting to be deleted by the device that owns the card.
        #expect(try h.items.first { $0.cardFileName == "b.opus" }?.state == .stored)
        #expect(try !h.items.contains { $0.state == .deletedOnCard })
        #expect(h.deletes.isEmpty)
        #expect(h.card.files.map(\.name) == ["a.opus", "b.opus"])
        let written = Set(h.card.writtenFrames.map { $0[$0.startIndex + 1] })
        #expect(written.isDisjoint(with: [0x91, 0xA0, 0xA2]))  // no delete, bond or key
        h.checkNoForbiddenWrites()
    }

    /// #38: a card that refuses every download stops the pass without spending attempts.
    @Test func refusedDownloadStopsPassWithoutAttempts() async throws {
        let h = try await Harness(files: [.init(name: "a.opus", content: encrypted),
                                          .init(name: "b.opus", content: plainOpus(frames: 5, seed: 4))],
                                  faults: [.refuseDownloads])
        #expect(h.engine.status == .stopped("cardBusy"))
        #expect(h.downloads.count == 1)
        let item = try #require(try h.items.first { $0.cardFileName == "a.opus" })
        #expect(item.lastError == "cardBusy" && item.attempts == 0)
        h.card.faults = []
        h.card.dropLink()
        h.card.advertise()
        try await waitUntil("both stored") { try h.recordings.count == 2 }
        h.checkNoForbiddenWrites()
    }

    @Test func noSyncWhileRecording() async throws {
        let h = try await Harness(files: [], waitForFirstPass: true)
        _ = try await h.service.startRecording()
        await h.engine.syncNow()
        #expect(h.engine.status == .waitingForRecording)
        #expect(h.card.sentRequests.filter { $0 == .listFiles }.count == 1)  // only the first, idle pass
        h.checkNoForbiddenWrites()
    }
}

/// Holds continuations that must never resume (a "dead" process in T-M1-23).
@MainActor
private enum Frozen {
    static var continuations: [CheckedContinuation<Void, Never>] = []
    static func keep(_ c: CheckedContinuation<Void, Never>) { continuations.append(c) }
}

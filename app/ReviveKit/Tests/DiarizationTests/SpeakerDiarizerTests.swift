import Foundation
import Library
import Testing
@testable import Diarization
import Transcription

// X30, ADR-016: the FluidAudio side. The models are not in CI, so these cover what happens
// around them: conversion of the diarizer's output, failing offline when they are missing, and
// process-wide mutual exclusion around FluidAudio's global offlineMode.
@Suite(.serialized)
struct SpeakerDiarizerTests {
    @Test func secondsBecomeTurnsInMs() {
        let turns = SpeakerDiarizer.turns(from: [
            (speaker: "S1", start: 0.0, end: 1.25),
            (speaker: "S2", start: 1.25, end: 1.25),  // empty: dropped
            (speaker: "S2", start: 3.0, end: 2.0),    // reversed: dropped
            (speaker: "S2", start: 2.0004, end: 4.5),
        ])
        #expect(turns == [SpeakerTurn(startMs: 0, endMs: 1_250, voice: "S1"),
                          SpeakerTurn(startMs: 2_000, endMs: 4_500, voice: "S2")])
    }

    @Test func missingModelsFailWithoutDownloading() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(!SpeakerModels.arePresent(in: empty))
        do {
            _ = try await SpeakerDiarizer.turns(in: empty.appendingPathComponent("none.wav"), modelsDirectory: empty)
            Issue.record("expected an error")
        } catch let error as DiarizationError {
            #expect(error == (SpeakerDiarizer.isSupportedSystem ? .modelsMissing : .unsupportedSystem))
        }
        // Nothing was fetched into the folder.
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
    }

    /// 「保存为说话人」 uses every sentence of that speaker, joined where they follow each other.
    @Test func spansOfOneSpeaker() {
        let lines = [TranscriptSegment(startMs: 0, text: "a", speaker: 0),
                     TranscriptSegment(startMs: 2_000, text: "b", speaker: 0),
                     TranscriptSegment(startMs: 5_000, text: "c", speaker: 1),
                     TranscriptSegment(startMs: 7_000, text: "d", speaker: 0),
                     TranscriptSegment(startMs: 9_000, text: "e", speaker: nil)]
        #expect(SpeakerRecognizer.spans(of: 0, in: lines, durationMs: 10_000) == [0...5_000, 7_000...9_000])
        #expect(SpeakerRecognizer.spans(of: 1, in: lines, durationMs: 10_000) == [5_000...7_000])
        #expect(SpeakerRecognizer.spans(of: 2, in: lines, durationMs: 10_000).isEmpty)
    }

    /// The diagnostics line the threshold evaluation reads: short ids, no names, no embeddings.
    @Test func scoreLinesForTheEvaluation() {
        let rec = UUID(uuidString: "ABCDEF01-0000-0000-0000-000000000000")!
        let a = UUID(uuidString: "11111111-0000-0000-0000-000000000000")!
        let b = UUID(uuidString: "22222222-0000-0000-0000-000000000000")!
        let lines = SpeakerRecognizer.scoreLines(recordingId: rec, scores: [1: [b: 0.5, a: 0.71234], 0: [a: 0.2]],
                                                 speakingMs: [40_000, 12_000])
        #expect(lines == ["voiceprint-scores rec=abcdef01 speaker=0 speech_ms=40000 11111111=0.2000",
                          "voiceprint-scores rec=abcdef01 speaker=1 speech_ms=12000 11111111=0.7123 22222222=0.5000"])
    }

    @Test func downloadBlocksDiarizationAndEmbeddingAcrossDirectories() async throws {
        let downloadDir = try makeTempDirectory()
        let diarizeDir = try makeTempDirectory()
        let embedDir = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: downloadDir)
            try? FileManager.default.removeItem(at: diarizeDir)
            try? FileManager.default.removeItem(at: embedDir)
        }

        let downloadStarted = Signal()
        let releaseDownload = Signal()
        let events = EventLog()

        let downloadTask = Task {
            try await SpeakerModels.download(from: .hfMirror, to: downloadDir) { _ in
                #expect(!FluidAudioGate.isOfflineMode)
                await events.append("download-start")
                await downloadStarted.open()
                await releaseDownload.wait()
                #expect(!FluidAudioGate.isOfflineMode)
                await events.append("download-end")
            }
        }
        await downloadStarted.wait()

        let offlineGateTask = Task {
            try await FluidAudioGate.shared.withOfflineAccess {
                await events.append("offline-gate")
                return FluidAudioGate.isOfflineMode
            }
        }
        let turnsTask: Task<DiarizationError?, Error>? = SpeakerDiarizer.isSupportedSystem ? Task {
            do {
                _ = try await SpeakerDiarizer.turns(in: diarizeDir.appendingPathComponent("none.wav"), modelsDirectory: diarizeDir)
                return nil
            } catch let error as DiarizationError {
                return error
            }
        } : nil
        let embedTask: Task<DiarizationError?, Error>? = SpeakerDiarizer.isSupportedSystem ? Task {
            do {
                _ = try await SpeakerRecognizer.embed(embedDir.appendingPathComponent("none.wav"), spans: [0...1_000], modelsDirectory: embedDir)
                return nil
            } catch let error as DiarizationError {
                return error
            }
        } : nil

        await waitForWaiters(SpeakerDiarizer.isSupportedSystem ? 3 : 1)
        #expect(!FluidAudioGate.isOfflineMode)
        #expect(await events.snapshot() == ["download-start"])

        await releaseDownload.open()
        try await downloadTask.value
        #expect(try await offlineGateTask.value)
        if let turnsTask, let embedTask {
            #expect(try await turnsTask.value == .modelsMissing)
            #expect(try await embedTask.value == .modelsMissing)
            #expect(try FileManager.default.contentsOfDirectory(atPath: diarizeDir.path).isEmpty)
            #expect(try FileManager.default.contentsOfDirectory(atPath: embedDir.path).isEmpty)
        }
        #expect(FluidAudioGate.isOfflineMode)
        #expect(await events.snapshot() == ["download-start", "download-end", "offline-gate"])
    }

    @Test func offlineRunBlocksDownloadAndNeverTurnsOnline() async throws {
        let downloadDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: downloadDir) }

        let offlineStarted = Signal()
        let releaseOffline = Signal()
        let events = EventLog()

        let offlineTask = Task {
            try await FluidAudioGate.shared.withOfflineAccess {
                #expect(FluidAudioGate.isOfflineMode)
                await events.append("offline-start")
                await offlineStarted.open()
                await releaseOffline.wait()
                #expect(FluidAudioGate.isOfflineMode)
                await events.append("offline-end")
            }
        }
        await offlineStarted.wait()

        let downloadTask = Task {
            try await SpeakerModels.download(from: .huggingface, to: downloadDir) { _ in
                #expect(!FluidAudioGate.isOfflineMode)
                await events.append("download-start")
                await events.append("download-end")
            }
        }
        await waitForWaiters(1)
        #expect(FluidAudioGate.isOfflineMode)
        #expect(await events.snapshot() == ["offline-start"])

        await releaseOffline.open()
        try await offlineTask.value
        try await downloadTask.value
        #expect(FluidAudioGate.isOfflineMode)
        #expect(await events.snapshot() == ["offline-start", "offline-end", "download-start", "download-end"])
    }

    @Test func concurrentDownloadsAreSerialized() async throws {
        let dir1 = try makeTempDirectory()
        let dir2 = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: dir1)
            try? FileManager.default.removeItem(at: dir2)
        }

        let firstStarted = Signal()
        let releaseFirst = Signal()
        let events = EventLog()

        let first = Task {
            try await SpeakerModels.download(from: .huggingface, to: dir1) { _ in
                #expect(!FluidAudioGate.isOfflineMode)
                await events.append("d1-start")
                await firstStarted.open()
                await releaseFirst.wait()
                #expect(!FluidAudioGate.isOfflineMode)
                await events.append("d1-end")
            }
        }
        await firstStarted.wait()

        let second = Task {
            try await SpeakerModels.download(from: .hfMirror, to: dir2) { _ in
                #expect(!FluidAudioGate.isOfflineMode)
                await events.append("d2-start")
                await events.append("d2-end")
            }
        }
        await waitForWaiters(1)
        #expect(!FluidAudioGate.isOfflineMode)
        #expect(await events.snapshot() == ["d1-start"])

        await releaseFirst.open()
        try await first.value
        try await second.value
        #expect(FluidAudioGate.isOfflineMode)
        #expect(await events.snapshot() == ["d1-start", "d1-end", "d2-start", "d2-end"])
    }

    @Test func downloadErrorRestoresOfflineModeAndUnblocksDiarization() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let downloadStarted = Signal()
        let releaseDownload = Signal()

        let downloadTask = Task {
            try await SpeakerModels.download(from: .huggingface, to: dir) { _ in
                #expect(!FluidAudioGate.isOfflineMode)
                await downloadStarted.open()
                await releaseDownload.wait()
                throw TestDownloadFailure()
            }
        }
        await downloadStarted.wait()

        let waitingOffline = Task {
            try await FluidAudioGate.shared.withOfflineAccess {
                FluidAudioGate.isOfflineMode
            }
        }
        await waitForWaiters(1)
        await releaseDownload.open()

        do {
            try await downloadTask.value
            Issue.record("expected download failure")
        } catch is TestDownloadFailure {
        }
        #expect(try await waitingOffline.value)
        #expect(FluidAudioGate.isOfflineMode)
    }

    @Test func downloadCancellationRestoresOfflineModeAndUnblocksDiarization() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let downloadStarted = Signal()

        let downloadTask = Task {
            try await SpeakerModels.download(from: .huggingface, to: dir) { _ in
                #expect(!FluidAudioGate.isOfflineMode)
                await downloadStarted.open()
                try await Task.sleep(for: .seconds(30))
            }
        }
        await downloadStarted.wait()

        let waitingOffline = Task {
            try await FluidAudioGate.shared.withOfflineAccess {
                FluidAudioGate.isOfflineMode
            }
        }
        await waitForWaiters(1)
        downloadTask.cancel()

        do {
            try await downloadTask.value
            Issue.record("expected cancellation")
        } catch is CancellationError {
        }
        #expect(try await waitingOffline.value)
        #expect(FluidAudioGate.isOfflineMode)
    }

    @Test func cancelledWaiterThrowsWithoutDisturbingDownloadOrNextWaiter() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let downloadStarted = Signal()
        let releaseDownload = Signal()

        let downloadTask = Task {
            try await SpeakerModels.download(from: .hfMirror, to: dir) { _ in
                await downloadStarted.open()
                await releaseDownload.wait()
                #expect(!FluidAudioGate.isOfflineMode)
            }
        }
        await downloadStarted.wait()

        let cancelledWaiter = Task {
            try await FluidAudioGate.shared.withOfflineAccess {
                FluidAudioGate.isOfflineMode
            }
        }
        await waitForWaiters(1)

        let nextWaiter = Task {
            try await FluidAudioGate.shared.withOfflineAccess {
                FluidAudioGate.isOfflineMode
            }
        }
        await waitForWaiters(2)

        cancelledWaiter.cancel()
        do {
            _ = try await cancelledWaiter.value
            Issue.record("expected cancellation")
        } catch is CancellationError {
        }
        #expect(!FluidAudioGate.isOfflineMode)

        await releaseDownload.open()
        try await downloadTask.value
        #expect(try await nextWaiter.value)
        #expect(FluidAudioGate.isOfflineMode)
    }

    @Test func waitingOnGateDoesNotBlockMainActor() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let downloadStarted = Signal()
        let releaseDownload = Signal()

        let downloadTask = Task {
            try await SpeakerModels.download(from: .huggingface, to: dir) { _ in
                await downloadStarted.open()
                await releaseDownload.wait()
            }
        }
        await downloadStarted.wait()

        let mainActorWaiter = Task { @MainActor in
            try await FluidAudioGate.shared.withOfflineAccess {
                FluidAudioGate.isOfflineMode
            }
        }
        await waitForWaiters(1)

        let mainActorResponsive = await MainActor.run { true }
        #expect(mainActorResponsive)

        await releaseDownload.open()
        try await downloadTask.value
        #expect(try await mainActorWaiter.value)
        #expect(FluidAudioGate.isOfflineMode)
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func waitForWaiters(_ count: Int) async {
        while await FluidAudioGate.shared.waiterCount < count {
            await Task.yield()
        }
    }
}

private struct TestDownloadFailure: Error, Equatable {}

private actor Signal {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        guard !isOpen else { return }
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor EventLog {
    private var items: [String] = []

    func append(_ event: String) {
        items.append(event)
    }

    func snapshot() -> [String] {
        items
    }
}


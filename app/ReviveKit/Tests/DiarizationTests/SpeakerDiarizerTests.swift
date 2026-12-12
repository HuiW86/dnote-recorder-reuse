import Foundation
import Library
import Testing
@testable import Diarization
import Transcription

// X30, ADR-016: the FluidAudio side. The models are not in CI, so these cover what happens
// around them: conversion of the diarizer's output, and failing offline when they are missing.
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
}


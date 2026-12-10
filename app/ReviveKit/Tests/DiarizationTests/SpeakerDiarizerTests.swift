import Foundation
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
}

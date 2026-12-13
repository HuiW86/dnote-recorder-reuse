// Who spoke when, on this device (features.md X30, ADR-016): FluidAudio's offline pipeline
// (pyannote community-1 segmentation, WeSpeaker embeddings, VBx clustering) on the whole
// recording, then `SpeakerAligner` puts the voices on the sentences of whatever path made the
// transcript. Never touches the network: models are loaded with FluidAudio's offline mode on,
// and only `SpeakerModels.download` (its own file) may turn it off.

import FluidAudio
import Foundation
import Library
import Player
import Transcription

public enum DiarizationError: Error, Equatable, Sendable {
    /// macOS 14 carries an Apple Core ML bug that crashes this pipeline (FluidAudio #878);
    /// fixed in macOS 15. iOS 17 is not affected.
    case unsupportedSystem
    /// The models are not on this device yet (`SpeakerModels.download`).
    case modelsMissing
    case audioMissing
    case failed(String)
}

/// Where the models live and whether they are there. Nothing here downloads.
public enum SpeakerModels {
    /// Application Support/SpeakerModels; FluidAudio keeps its repo folder inside.
    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeakerModels", isDirectory: true)
    }

    /// Every file the offline pipeline loads is on disk. A cheap check for the settings page;
    /// loading still verifies them.
    public static func arePresent(in directory: URL = directory) -> Bool {
        let repo = directory.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
        return ModelNames.OfflineDiarizer.requiredModels.allSatisfy {
            FileManager.default.fileExists(atPath: repo.appendingPathComponent($0).path)
        }
    }
}

public enum SpeakerDiarizer {
    /// False on macOS 14 (see `DiarizationError.unsupportedSystem`).
    public static var isSupportedSystem: Bool {
        #if os(macOS)
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15
        #else
        return true
        #endif
    }

    /// The voices in one audio file. `expectedSpeakers` is the user's 「大约几个人」, given to the
    /// clustering as a range of one either side (ADR-016 decision 5); nil lets it decide.
    public static func turns(in audio: URL, expectedSpeakers: Int? = nil,
                             modelsDirectory: URL = SpeakerModels.directory) async throws -> [SpeakerTurn] {
        try await diarize(audio, expectedSpeakers: expectedSpeakers, modelsDirectory: modelsDirectory).turns
    }

    /// What one run finds: the turns, and each voice's mean embedding by its label (FluidAudio's
    /// `speakerDatabase`), for matching against voiceprints (ADR-018). The embeddings are only
    /// held in memory; nothing here stores them.
    public struct Found: Sendable {
        public var turns: [SpeakerTurn]
        public var voices: [String: [Float]]
    }

    public static func diarize(_ audio: URL, expectedSpeakers: Int? = nil,
                               modelsDirectory: URL = SpeakerModels.directory) async throws -> Found {
        guard isSupportedSystem else { throw DiarizationError.unsupportedSystem }
        return try await FluidAudioGate.shared.withOfflineAccess {
            guard SpeakerModels.arePresent(in: modelsDirectory) else { throw DiarizationError.modelsMissing }
            let models: OfflineDiarizerModels
            do {
                models = try await OfflineDiarizerModels.load(from: modelsDirectory)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DiarizationError.modelsMissing
            }
            try Task.checkCancellation()
            var config = OfflineDiarizerConfig.default
            if let expectedSpeakers, expectedSpeakers > 0 {
                config = config.withSpeakers(min: max(1, expectedSpeakers - 1), max: expectedSpeakers + 1)
            }
            let manager = OfflineDiarizerManager(config: config)
            manager.initialize(models: models)
            do {
                let result = try await manager.process(audio)
                return Found(turns: Self.turns(from: result.segments.map { (speaker: $0.speakerId, start: $0.startTimeSeconds, end: $0.endTimeSeconds) }),
                             voices: result.speakerDatabase ?? [:])
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DiarizationError.failed(String(describing: error))
            }
        }
    }

    /// FluidAudio's segments as `SpeakerTurn`s, in ms; empty or reversed spans are dropped.
    static func turns(from segments: [(speaker: String, start: Float, end: Float)]) -> [SpeakerTurn] {
        segments.compactMap { segment in
            let start = Int((Double(segment.start) * 1000).rounded())
            let end = Int((Double(segment.end) * 1000).rounded())
            return end > start ? SpeakerTurn(startMs: max(0, start), endMs: end, voice: segment.speaker) : nil
        }
    }

    /// Tells the speakers of one recording apart and stores them on its transcript. Nil when
    /// the transcript changed meanwhile or there is none (nothing is written then).
    @discardableResult
    /// With `recognizeVoices`, the speakers are then matched against the voiceprints the user
    /// kept (features.md X38, ADR-018); either way the recording's old speaker names are replaced,
    /// since the numbers now mean other voices.
    public static func label(_ recording: Recording, library: RecordingLibrary, expectedSpeakers: Int? = nil,
                             recognizeVoices: Bool = false, thresholds: VoiceprintMatcher.Thresholds = .standard,
                             log: (@Sendable (String) -> Void)? = nil,
                             modelsDirectory: URL = SpeakerModels.directory) async throws -> SpeakerAligner.Result? {
        guard try library.transcript(recordingId: recording.id) != nil else { return nil }
        let audio: URL
        do {
            audio = try await RecordingExporter.decodedPCM(for: recording, library: library)
        } catch PlayerError.audioMissing {
            throw DiarizationError.audioMissing
        } catch {
            throw DiarizationError.failed(String(describing: error))
        }
        let found = try await diarize(audio, expectedSpeakers: expectedSpeakers, modelsDirectory: modelsDirectory)
        // Read again: a term check or a hand fix may have changed the text meanwhile. Only the
        // start times matter here, and those do not change with the text.
        guard let transcript = try library.transcript(recordingId: recording.id) else { return nil }
        let result = SpeakerAligner.align(transcript.segments, turns: found.turns, durationMs: recording.durationMs)
        guard try library.saveSpeakers(recordingId: recording.id, generation: transcript.generation,
                                       speakers: result.segments.map(\.speaker)) != nil else { return nil }
        let rows = recognizeVoices
            ? try SpeakerRecognizer.rows(for: recording.id, result: result, voices: found.voices, library: library,
                                         thresholds: thresholds) { scores in
                for line in SpeakerRecognizer.scoreLines(recordingId: recording.id, scores: scores,
                                                         speakingMs: result.speakingMs) { log?(line) }
            }
            : []
        try library.replaceRecordingSpeakers(recordingId: recording.id, with: rows)
        return result
    }
}

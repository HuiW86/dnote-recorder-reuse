// 声纹认人 on this device (features.md X38, ADR-018): keeps a person's voice from a speaker of a
// transcript (「保存为说话人」) or from a reading (「说话人管理」 朗读录入), and puts names on the
// speakers of a recording. Offline like the rest of the module: the embedding model is the
// diarizer's own, already on the device.

import FluidAudio
import Foundation
import Library
import Player
import Transcription

public enum SpeakerRecognizer {
    /// The embedding model of the voiceprints made here: FluidAudio's offline pipeline (pyannote
    /// community-1 with its WeSpeaker embedding). Samples of another model are not compared.
    public static let model = "fluidaudio-community-1"

    /// The voiceprint source of a recording's microphone.
    public static func source(of recording: Recording) -> VoiceSource {
        switch recording.source {
        case .card, .realtime:
            return .card
        case .phone:
            #if os(macOS)
            return .mac
            #else
            return .phone
            #endif
        case .import:
            return .other
        }
    }

    /// Rows for a recording whose speakers were just worked out: each numbered speaker's voice
    /// matched against everyone kept. Empty when nobody is kept.
    static func rows(for recordingId: UUID, result: SpeakerAligner.Result, voices: [String: [Float]],
                     library: RecordingLibrary, thresholds: VoiceprintMatcher.Thresholds,
                     onScores: (([Int: [UUID: Double]]) -> Void)? = nil) throws -> [RecordingSpeaker] {
        let people = try library.voiceprints()
        guard !people.isEmpty else { return [] }
        var samples: [UUID: [[Float]]] = [:]
        for sample in try library.voiceprintSamples(model: model) {
            samples[sample.voiceprintId, default: []].append(sample.embedding)
        }
        var speakers: [Int: [Float]] = [:]
        for (number, voice) in result.voices.enumerated() {
            if let embedding = voices[voice] { speakers[number] = embedding }
        }
        let scores = VoiceprintMatcher.scores(speakers: speakers, people: samples)
        onScores?(scores)
        let matches = VoiceprintMatcher.match(scores: scores, tentative: result.tentative, thresholds: thresholds)
        return VoiceprintMatcher.rows(recordingId: recordingId, matches: matches, people: people)
    }

    /// Where one numbered speaker talks in a transcript: each of their sentences, until the next
    /// sentence starts (the last until the end). Adjacent sentences are joined.
    public static func spans(of speaker: Int, in segments: [TranscriptSegment], durationMs: Int) -> [ClosedRange<Int>] {
        var out: [ClosedRange<Int>] = []
        for (i, segment) in segments.enumerated() where segment.speaker == speaker {
            let end = i + 1 < segments.count ? segments[i + 1].startMs : durationMs
            guard end > segment.startMs else { continue }
            if let last = out.last, last.upperBound >= segment.startMs {
                out[out.count - 1] = last.lowerBound...max(last.upperBound, end)
            } else {
                out.append(segment.startMs...end)
            }
        }
        return out
    }

    /// 「保存为说话人」: keeps the voice of `speaker` in this recording as a sample of `person`, and
    /// names that speaker after them. Returns the sample's speech length in ms (under
    /// `SpeakerAligner.steadySpeechMs` the UI says 「样本偏短，可能认不准」).
    @discardableResult
    public static func keep(speaker: Int, of recording: Recording, as person: UUID, library: RecordingLibrary,
                            modelsDirectory: URL = SpeakerModels.directory, now: Date = Date()) async throws -> Int {
        guard let transcript = try library.transcript(recordingId: recording.id) else { throw DiarizationError.failed("no transcript") }
        let speech = Self.spans(of: speaker, in: transcript.segments, durationMs: recording.durationMs)
        guard !speech.isEmpty else { throw DiarizationError.failed("no speech of speaker \(speaker)") }
        let audio = try await decoded(recording, library: library)
        let embedding = try await embed(audio, spans: speech, modelsDirectory: modelsDirectory)
        let speechMs = speech.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        try library.addVoiceprintSample(VoiceprintSample(
            voiceprintId: person, model: model, source: Self.source(of: recording), embedding: embedding,
            recordingId: recording.id, spans: speech, speechMs: speechMs, createdAt: now))
        try library.nameSpeaker(recordingId: recording.id, speaker: speaker, name: "", voiceprintId: person)
        return speechMs
    }

    /// 「朗读录入」: a sample of `person` from a reading (the whole file is their voice). The
    /// file is not kept by the library; the caller removes it.
    @discardableResult
    public static func keepReading(_ audio: URL, durationMs: Int, source: VoiceSource, as person: UUID,
                                   library: RecordingLibrary, modelsDirectory: URL = SpeakerModels.directory,
                                   now: Date = Date()) async throws -> Int {
        guard durationMs > 0 else { throw DiarizationError.failed("no transcript") }
        let embedding = try await embed(audio, spans: [0...durationMs], modelsDirectory: modelsDirectory)
        try library.addVoiceprintSample(VoiceprintSample(
            voiceprintId: person, model: model, source: source, embedding: embedding,
            recordingId: nil, spans: [0...durationMs], speechMs: durationMs, createdAt: now))
        return durationMs
    }

    private static func decoded(_ recording: Recording, library: RecordingLibrary) async throws -> URL {
        do {
            return try await RecordingExporter.decodedPCM(for: recording, library: library)
        } catch PlayerError.audioMissing {
            throw DiarizationError.audioMissing
        } catch {
            throw DiarizationError.failed(String(describing: error))
        }
    }

    /// One embedding for the given stretches of a file: FluidAudio embeds each span, and the
    /// spans are averaged by length.
    static func embed(_ audio: URL, spans: [ClosedRange<Int>], modelsDirectory: URL) async throws -> [Float] {
        guard SpeakerDiarizer.isSupportedSystem else { throw DiarizationError.unsupportedSystem }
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
            let manager = OfflineDiarizerManager(config: .default)
            manager.initialize(models: models)
            do {
                let (source, _) = try AudioSourceFactory().makeDiskBackedSource(
                    from: audio, targetSampleRate: OfflineDiarizerConfig.default.segmentation.sampleRate)
                defer { source.cleanup() }
                let ranges = spans.map { TimeInterval($0.lowerBound) / 1000 ..< TimeInterval($0.upperBound) / 1000 }
                let vectors = try await manager.embedSpans(audioSource: source, spans: ranges)
                let weighted = zip(vectors, spans).map { (vector: $0, weight: Double($1.upperBound - $1.lowerBound)) }
                guard let mean = VoiceprintMatcher.mean(weighted) else { throw DiarizationError.failed("no embedding") }
                return mean
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DiarizationError {
                throw error
            } catch {
                throw DiarizationError.failed(String(describing: error))
            }
        }
    }
}

extension SpeakerRecognizer {
    /// One diagnostics line per speaker for the threshold evaluation (asr-evaluation.md §9.5,
    /// `client/voiceprint_eval.py`): short ids, speech length and similarities only. No names,
    /// no embeddings.
    public static func scoreLines(recordingId: UUID, scores: [Int: [UUID: Double]], speakingMs: [Int]) -> [String] {
        scores.keys.sorted().map { speaker in
            let row = (scores[speaker] ?? [:]).sorted { $0.key.uuidString < $1.key.uuidString }
                .map { "\(short($0.key))=\(String(format: "%.4f", $0.value))" }
            let speech = speaker < speakingMs.count ? speakingMs[speaker] : 0
            return (["voiceprint-scores rec=\(short(recordingId)) speaker=\(speaker) speech_ms=\(speech)"] + row)
                .joined(separator: " ")
        }
    }

    static func short(_ id: UUID) -> String { String(id.uuidString.prefix(8)).lowercased() }
}

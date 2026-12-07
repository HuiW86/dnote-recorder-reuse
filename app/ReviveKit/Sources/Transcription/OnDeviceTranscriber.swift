import AVFoundation
import Foundation
import Glossary
import Library
import Player
@preconcurrency import Speech

/// The system speech recognizer, forced to stay on the device: the audio never leaves the
/// phone (features.md X9). Does not tell speakers apart. How well it does on long Chinese
/// recordings is not measured yet (#67); since product-spec.md §7.3b it is the first way to try.
public final class OnDeviceTranscriber: SpeechTranscribing {
    public static let engineName = "on-device"

    private let library: RecordingLibrary

    public init(library: RecordingLibrary) {
        self.library = library
    }

    /// This phone can recognize `language` without the network (§7.3b: the first 转成文字 uses
    /// the phone when it can). Asks no permission; that comes with the first transcription.
    public static func isSupported(language: String = "zh-CN") -> Bool {
        SFSpeechRecognizer(locale: Locale(identifier: language))?.supportsOnDeviceRecognition ?? false
    }

    /// Speech recognition was allowed already: transcribing asks nothing (录完自动整理).
    public static var isAuthorized: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    public func transcribe(_ recording: Recording, language: String) async throws -> [TranscriptSegment] {
        let recognizer = try await Self.recognizer(language: language)
        let audio: URL
        do {
            audio = try await RecordingExporter.decodedPCM(for: recording, library: library)
        } catch PlayerError.audioMissing {
            throw TranscriptionError.audioMissing
        } catch {
            // The file is there but could not be decoded: not the same as a missing file (#85).
            throw Self.failure("decode", error)
        }

        // The glossary's hotwords (ADR-015 item 9); none means the request is the same as before X23.
        let hotwords = library.hotwords(.onDevice)
        var pieces: [SpokenPiece] = []
        try await Self.readWindows(audio, startingAtMs: 0,
                                   recognize: { try await Self.recognize($0, with: recognizer, hotwords: hotwords) }) { _, _, window in
            pieces.append(contentsOf: window)
        }
        let segments = TranscriptGrouper.group(pieces.sorted { $0.startMs < $1.startMs })
        guard !segments.isEmpty else { throw TranscriptionError.noSpeech }
        return segments
    }

    /// Calls the consumer only after a complete window, including silent windows. `hotwords`
    /// become the requests' `contextualStrings`; cut them with `Hotwords.fit(_:.onDevice)`.
    public static func transcribeFile(_ audio: URL, language: String, startingAtMs: Int = 0, hotwords: [String] = [],
        didFinish: (Int, Int, [SpokenPiece]) async throws -> Void
    ) async throws {
        let recognizer = try await recognizer(language: language)
        try await readWindows(audio, startingAtMs: startingAtMs,
                              recognize: { try await recognize($0, with: recognizer, hotwords: hotwords) }, didFinish: didFinish)
    }

    private static func recognizer(language: String) async throws -> SFSpeechRecognizer {
        let status = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else { throw TranscriptionError.permissionDenied }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            throw TranscriptionError.unsupportedLanguage
        }
        return recognizer
    }

    static func readWindows(_ audio: URL, startingAtMs: Int, recognize: (URL) async throws -> [SpokenPiece],
        didFinish: (Int, Int, [SpokenPiece]) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input: AVAudioFile
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            input = try AVAudioFile(forReading: audio)
        } catch {
            throw Self.failure("prepare", error)
        }
        let rate = input.processingFormat.sampleRate
        let durationMs = Int(ceil(Double(input.length) / rate * 1000))
        for window in SpeechRecognitionWindow.covering(durationMs) where window.owned.upperBound > startingAtMs {
            try Task.checkCancellation()
            let chunk = directory.appendingPathComponent("\(window.owned.lowerBound).caf")
            defer { try? FileManager.default.removeItem(at: chunk) }
            let hasAudio: Bool
            do {
                hasAudio = try Self.writeWindow(window.input, from: input, to: chunk)
            } catch {
                throw Self.failure("window", error)
            }
            let words = hasAudio ? try await recognize(chunk) : []
            try await didFinish(window.owned.upperBound, durationMs, window.place(words))
        }
    }

    @discardableResult
    static func writeWindow(_ range: Range<Int>, from input: AVAudioFile, to url: URL) throws -> Bool {
        let format = input.processingFormat
        let framesPerMillisecond = format.sampleRate / 1000
        let start = min(input.length, AVAudioFramePosition(Double(range.lowerBound) * framesPerMillisecond))
        let end = min(input.length, AVAudioFramePosition(Double(range.upperBound) * framesPerMillisecond))
        input.framePosition = start
        let output = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: format.commonFormat,
                                     interleaved: format.isInterleaved)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else {
            throw CocoaError(.fileReadUnknown)
        }
        var hasAudio = false
        var remaining = end - start
        while remaining > 0 {
            try input.read(into: buffer, frameCount: AVAudioFrameCount(min(remaining, Int64(buffer.frameCapacity))))
            guard buffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
            if !hasAudio, let channels = buffer.floatChannelData, !format.isInterleaved {
                hasAudio = (0..<Int(format.channelCount)).contains { channel in
                    UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength)).contains { $0 != 0 }
                }
            } else if buffer.floatChannelData == nil || format.isInterleaved {
                hasAudio = true
            }
            try output.write(from: buffer)
            remaining -= AVAudioFramePosition(buffer.frameLength)
        }
        return hasAudio
    }

    /// One window's request. `contextualStrings` is set only when there are hotwords, so without
    /// a glossary the request is exactly what it was before X23.
    static func request(for audio: URL, hotwords: [String]) -> SFSpeechURLRecognitionRequest {
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.requiresOnDeviceRecognition = true  // never the network
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        let hints = Hotwords.fit(hotwords, .onDevice)
        if !hints.isEmpty { request.contextualStrings = hints }
        return request
    }

    private static func recognize(_ audio: URL, with recognizer: SFSpeechRecognizer,
                                  hotwords: [String]) async throws -> [SpokenPiece] {
        let request = request(for: audio, hotwords: hotwords)

        let results = AsyncThrowingStream<(words: [SpokenPiece], isFinal: Bool), Error> { continuation in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    let words = result.bestTranscription.segments.map {
                        SpokenPiece(text: $0.substring, startMs: Int($0.timestamp * 1000),
                                    durationMs: Int($0.duration * 1000))
                    }
                    continuation.yield((words, result.isFinal))
                    if result.isFinal { continuation.finish() }
                } else if let error {
                    let speechError = error as NSError
                    if speechError.domain == "kAFAssistantErrorDomain", speechError.code == 1110 {
                        continuation.yield(([], true))
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: failure("recognize", speechError))
                    }
                }
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason { task.cancel() }
            }
        }
        return try await withThrowingTaskGroup(of: [SpokenPiece].self) { group in
            group.addTask {
                var transcript = UtteranceHistory()
                for try await result in results { transcript.update(result.words, isFinal: result.isFinal) }
                try Task.checkCancellation()
                return transcript.words
            }
            group.addTask {
                try await Task.sleep(for: .seconds(120))
                throw TranscriptionError.failed("recognize: timeout")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }

    private static func failure(_ stage: String, _ error: any Error) -> TranscriptionError {
        let underlying = error as NSError
        return .failed("\(stage): \(underlying.domain) (\(underlying.code))")
    }
}

/// System dictation revises the active utterance and starts a fresh hypothesis after a pause.
/// Only timestamped words from earlier utterances survive a replacement hypothesis.
struct UtteranceHistory {
    private(set) var words: [SpokenPiece] = []

    mutating func update(_ hypothesis: [SpokenPiece], isFinal: Bool = false) {
        guard let first = hypothesis.first else { return }
        // Interim guesses without timings cannot be placed in the file.
        guard hypothesis.contains(where: { $0.durationMs > 0 }) else {
            if isFinal && words.isEmpty { words = hypothesis }
            return
        }
        words.removeAll { $0.startMs + $0.durationMs > first.startMs || $0.startMs == first.startMs }
        words.append(contentsOf: hypothesis)
    }
}

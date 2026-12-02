import AVFoundation
import Foundation
import Testing
@testable import Transcription

struct SpeechRecognitionWindowTests {
    @Test(arguments: [0, 1, 44_999, 45_000, 45_001, 46_000, 90_000, 90_001, 300_000, 1_800_000])
    func ownsTheWholeRecordingWithinTheTaskLimit(durationMs: Int) {
        let windows = SpeechRecognitionWindow.covering(durationMs)
        var next = 0
        for window in windows {
            #expect(window.owned.lowerBound == next)
            #expect(window.input.lowerBound >= 0)
            #expect(window.input.upperBound <= durationMs)
            #expect(window.input.count <= 47_000)
            #expect(window.input.lowerBound <= window.owned.lowerBound)
            #expect(window.owned.upperBound <= window.input.upperBound)
            next = window.owned.upperBound
        }
        #expect(next == durationMs)
    }

    @Test func placesOverlappingWordsOnceAtTheirOriginalTime() throws {
        let windows = SpeechRecognitionWindow.covering(90_000)
        let first = try #require(windows.first)
        let second = try #require(windows.last)
        let a = SpokenPiece(text: "一", startMs: 44_700, durationMs: 400)
        let b = SpokenPiece(text: "二", startMs: 44_900, durationMs: 400)
        let repeated = [a, b].map {
            SpokenPiece(text: $0.text, startMs: $0.startMs - second.input.lowerBound, durationMs: $0.durationMs)
        }
        #expect(first.place([a, b]) == [a])
        #expect(second.place(repeated) == [b])
    }

    @Test func keepsEarlierUtterancesAndReplacesTheCurrentHypothesis() {
        var history = UtteranceHistory()
        let first = SpokenPiece(text: "下午", startMs: 2_000, durationMs: 500)
        let guess = SpokenPiece(text: "开", startMs: 8_000, durationMs: 200)
        let revision = SpokenPiece(text: "开会", startMs: 8_030, durationMs: 500)
        history.update([first])
        history.update([SpokenPiece(text: "待定", startMs: 0, durationMs: 0)])
        history.update([guess])
        history.update([revision])
        history.update([revision])
        #expect(history.words == [first, revision])
        var untimed = UtteranceHistory()
        let short = SpokenPiece(text: "好", startMs: 0, durationMs: 0)
        untimed.update([short], isFinal: true)
        #expect(untimed.words == [short])
    }

    @Test func reportsSilentProgressAndResumesAfterAFailedWindow() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("resume-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: source) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: source, settings: format.settings)
            let second = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
            second.frameLength = second.frameCapacity
            let samples = try #require(second.floatChannelData?[0])
            for t in 0..<100 {
                samples.update(repeating: t >= 50 ? 0.00001 : 0, count: 8_000)
                try file.write(from: second)
            }
        }
        var finished: [Int] = []
        var calls = 0
        do {
            try await OnDeviceTranscriber.readWindows(source, startingAtMs: 0, recognize: { _ in
                calls += 1
                throw TranscriptionError.failed("test")
            }) { end, total, words in
                #expect(total == 100_000 && words.isEmpty)
                finished.append(end)
            }
            Issue.record("Expected recognition failure")
        } catch TranscriptionError.failed("test") {}
        #expect(calls == 1 && finished == [45_000])
        var starts: [Int] = []
        let resume = try #require(finished.last)
        try await OnDeviceTranscriber.readWindows(source, startingAtMs: resume, recognize: { _ in
            [SpokenPiece(text: "语音", startMs: 2_000, durationMs: 200)]
        }) { end, _, words in
            finished.append(end)
            starts.append(contentsOf: words.map(\.startMs))
        }
        #expect(finished == [45_000, 90_000, 100_000])
        #expect(starts == [46_000, 91_000])
    }

    @Test func slicesAACIntoTheRequestedPCMFrames() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("speech-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("input.m4a")
        let target = dir.appendingPathComponent("window.caf")
        let rate = 16_000.0
        do {
            let audio = try AVAudioFile(forWriting: source, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            ])
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 16_000))
            let channels = try #require(buffer.floatChannelData)
            buffer.frameLength = buffer.frameCapacity
            for channel in 0..<2 {
                channels[channel].initialize(repeating: 0.125, count: Int(buffer.frameLength))
            }
            try audio.write(from: buffer)
        }

        let input = try AVAudioFile(forReading: source)
        try OnDeviceTranscriber.writeWindow(125..<725, from: input, to: target)
        let window = try AVAudioFile(forReading: target)
        #expect(window.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM)
        #expect(window.processingFormat.sampleRate == rate)
        #expect(window.processingFormat.channelCount == 2)
        #expect(window.length == 9_600)
    }
}

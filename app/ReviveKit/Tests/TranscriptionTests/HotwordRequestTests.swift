import Foundation
import Speech
import Testing
@testable import Transcription

// On-device recognition with the glossary's hotwords (test-spec.md T-M2-55; ADR-015 item 9).
struct HotwordRequestTests {
    private let audio = URL(fileURLWithPath: "/dev/null")

    @Test func hotwordsBecomeContextualStrings() {
        let request = OnDeviceTranscriber.request(for: audio, hotwords: ["林晓", "聚合平台"])
        #expect(request.contextualStrings == ["林晓", "聚合平台"])
        #expect(request.requiresOnDeviceRecognition)
    }

    /// No hotwords: the request is the one of before X23.
    @Test func noHotwordsLeavesTheRequestAsBefore() {
        let request = OnDeviceTranscriber.request(for: audio, hotwords: [])
        #expect(request.contextualStrings.isEmpty)
        #expect(request.requiresOnDeviceRecognition && request.shouldReportPartialResults && request.addsPunctuation)
        #expect(OnDeviceTranscriber.request(for: audio, hotwords: ["  "]).contextualStrings.isEmpty)
    }

    @Test func cutToTheRecognizersLimit() {
        let request = OnDeviceTranscriber.request(for: audio, hotwords: (0..<150).map { "词\($0)" })
        #expect(request.contextualStrings.count == 100)
        #expect(request.contextualStrings.first == "词0")
    }
}

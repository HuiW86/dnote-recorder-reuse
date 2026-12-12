import Foundation
import Testing
@testable import RevivePodApp

// X29 on the Mac: a run of transcript lines as text and as an .m4a (test-spec.md T-M2-66).
@MainActor
struct ClipShareTests {
    private func meeting() -> Recording {
        var r = Recording(id: 237, size: 0, date: nil, duration: 40)
        r.title = "周会"
        r.speakers = ["王工"]
        r.segments = [
            Segment(start: 0, text: "嗯大家好", clean: "大家好", speaker: 0),
            Segment(start: 2.5, text: "今天说排期", speaker: 1),
            Segment(start: 30, text: "周三发布"),
        ]
        return r
    }

    @Test func runsFromItsFirstLineToTheNextLineOrTheEnd() throws {
        let r = meeting()
        let clip = try #require(r.clip(first: 0, last: 1))
        #expect(clip.startMs == 0 && clip.endMs == 30_000)
        let tail = try #require(r.clip(first: 2, last: 2))
        #expect(tail.startMs == 30_000 && tail.endMs == 40_000)
        #expect(r.clipTitle(tail) == "周会 · 00:00:30")
    }

    @Test func textFollowsTheVersionOnScreenAndTheEditedNames() throws {
        let r = meeting()
        let clip = try #require(r.clip(first: 0, last: 2))
        #expect(r.clipText(clip, clean: true) == "[00:00:00] 王工：大家好\n[00:00:02] 发言人 2：今天说排期\n[00:00:30] 周三发布")
        #expect(r.clipText(clip, clean: false).hasPrefix("[00:00:00] 王工：嗯大家好\n"))
    }

    @Test func refusedWithoutAudioOrderOrLength() {
        var r = meeting()
        #expect(r.clip(first: 1, last: 0) == nil)
        #expect(r.clip(first: 0, last: 3) == nil)
        r.segments[1].start = 0   // the first line now spans no time by itself
        #expect(r.clip(first: 0, last: 0) == nil && r.clip(first: 0, last: 1) != nil)
        r.textOnly = true
        #expect(r.clip(first: 0, last: 1) == nil)
    }

    @Test func holdsAtMostSixtyLines() {
        var r = meeting()
        r.duration = 100
        r.segments = (0..<70).map { Segment(start: Double($0), text: "第 \($0) 句") }
        #expect(r.clip(first: 5, last: 64) != nil)
        #expect(r.clip(first: 5, last: 65) == nil)
    }

    @Test func audioHoldsOnlyTheChosenPart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Silence, a tone from 1 s to 2 s, silence.
        let wav = folder.appendingPathComponent("in.wav")
        let samples = (0..<48_000).map { (i: Int) -> Float in
            (16_000..<32_000).contains(i) ? Float(sin(Double(i) * 2 * .pi * 440 / 16_000) * 0.3) : 0
        }
        try QwenASR.wav(samples).write(to: wav)

        func decoded(_ range: Range<Int>) throws -> [Float] {
            let out = folder.appendingPathComponent("\(range.lowerBound).m4a")
            try ClipAudio.m4a(fromWAV: wav, rangeMs: range).write(to: out)
            return try QwenASR.loadMono16k(out)
        }
        /// Loudness of the middle half, away from the encoder's edges.
        func level(_ s: [Float]) -> Float {
            let middle = s[(s.count / 4)..<(s.count * 3 / 4)]
            return (middle.reduce(0) { $0 + $1 * $1 } / Float(max(1, middle.count))).squareRoot()
        }
        let tone = try decoded(1_000..<2_000)
        #expect(abs(Double(tone.count) / 16_000 - 1) < 0.2)
        #expect(level(tone) > 0.1)
        #expect(level(try decoded(0..<1_000)) < 0.01)
        #expect(level(try decoded(2_000..<3_000)) < 0.01)
    }

    @Test func missingAudioFails() {
        let nowhere = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        #expect(throws: ClipAudio.Missing.self) { try ClipAudio.m4a(fromWAV: nowhere, rangeMs: 0..<1_000) }
    }
}

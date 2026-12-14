import Foundation
import Library
import Testing
@testable import Transcription

// X30, ADR-016 decision 4: speakers from a diarizer onto the sentences of any transcription path.
struct SpeakerAlignerTests {
    @Test func invalidSpeakerIDsDoNotControlAllocation() {
        var segments = lines([0, 100, 200])
        segments[0].speaker = 0
        segments[1].speaker = Int.max
        segments[2].speaker = -1
        #expect(SpeakerAligner.speakingMs(segments, durationMs: 300) == [100])
    }

    private func lines(_ starts: [Int]) -> [TranscriptSegment] {
        starts.enumerated().map { TranscriptSegment(startMs: $0.element, text: "第\($0.offset)句") }
    }

    private func turn(_ start: Int, _ end: Int, _ voice: String) -> SpeakerTurn {
        SpeakerTurn(startMs: start, endMs: end, voice: voice)
    }

    @Test func numbersSpeakersInTheOrderTheyFirstSpeak() {
        let turns = [turn(0, 4_000, "B"), turn(4_000, 6_000, "A"), turn(6_000, 10_000, "B")]
        let result = SpeakerAligner.align(lines([0, 4_000, 6_000]), turns: turns, durationMs: 10_000)
        #expect(result.segments.map(\.speaker) == [0, 1, 0])
        #expect(result.segments.map(\.text) == ["第0句", "第1句", "第2句"])  // text and times untouched
        #expect(result.voices == ["B", "A"])  // speaker number -> the diarizer's label (ADR-018)
        #expect(result.segments.map(\.startMs) == [0, 4_000, 6_000])
        #expect(result.speakingMs == [8_000, 2_000])
    }

    @Test func sentenceGoesToTheLargestOverlap() {
        // The sentence runs 0–5 s: A talks 1.5 s of it, B 3.5 s.
        let turns = [turn(0, 1_500, "A"), turn(1_500, 5_000, "B")]
        let result = SpeakerAligner.align(lines([0]), turns: turns, durationMs: 5_000)
        #expect(result.segments.map(\.speaker) == [0])
        #expect(result.speakingMs == [3_500])  // A got no sentence, so it has no number
    }

    @Test func tieGoesToTheVoiceHeardFirst() {
        let turns = [turn(0, 2_000, "late"), turn(2_000, 4_000, "early")]
        let early = [turn(0, 1, "early")] + turns  // "early" is heard first, briefly
        let result = SpeakerAligner.align(lines([1, 3_000]), turns: early, durationMs: 3_001)
        // 1–3000 ms: "late" 1999 ms, "early" 1000 ms -> late; 3000–3001: early.
        #expect(result.segments.map(\.speaker) == [0, 1])
        let tie = SpeakerAligner.align(lines([1_000]), turns: early, durationMs: 3_000)
        // 1000–3000 ms: 1000 ms each; "early" was heard first.
        #expect(tie.segments.map(\.speaker) == [0])
    }

    @Test func gapsTakeTheNearestTurnOrNothing() {
        let turns = [turn(0, 2_000, "A"), turn(10_000, 12_000, "B")]
        // Zero-length sentences (imported text, all at 0) and one in silence far from any turn.
        let segments = [TranscriptSegment(startMs: 2_500, text: "x"), TranscriptSegment(startMs: 2_500, text: "y"),
                        TranscriptSegment(startMs: 2_600, text: "z"), TranscriptSegment(startMs: 6_000, text: "w"),
                        TranscriptSegment(startMs: 6_000, text: "v")]
        let result = SpeakerAligner.align(segments, turns: turns, durationMs: 6_000)
        // Starting 0.5–0.6 s after A's turn: A. At 6 s, 4 s from either turn: nobody.
        #expect(result.segments.map(\.speaker) == [0, 0, 0, nil, nil])
        #expect(result.speakingMs == [2_000])  // B never got a sentence: not numbered
    }

    @Test func replacesEarlierLabels() {
        let segments = [TranscriptSegment(startMs: 0, text: "a", speaker: 3)]
        #expect(SpeakerAligner.align(segments, turns: [], durationMs: 1_000).segments.map(\.speaker) == [nil])
    }

    @Test func shortSpeechIsTentative() {
        let turns = [turn(0, 40_000, "A"), turn(40_000, 50_000, "B")]
        let result = SpeakerAligner.align(lines([0, 40_000]), turns: turns, durationMs: 50_000)
        #expect(result.tentative == [1])
    }

    @Test func speakingTimeFromStoredSentences() {
        let segments = [TranscriptSegment(startMs: 0, text: "a", speaker: 1),
                        TranscriptSegment(startMs: 4_000, text: "b", speaker: 0),
                        TranscriptSegment(startMs: 5_000, text: "c"),
                        TranscriptSegment(startMs: 6_000, text: "d", speaker: 1)]
        #expect(SpeakerAligner.speakingMs(segments, durationMs: 10_000) == [1_000, 8_000])
        #expect(SpeakerAligner.speakingMs([TranscriptSegment(startMs: 0, text: "a")], durationMs: 5) == [])
    }

    @Test func sharesAddUpToAHundred() {
        #expect(SpeakerAligner.shares([1, 1, 1]) == [34, 33, 33])
        #expect(SpeakerAligner.shares([8_000, 2_000]) == [80, 20])
        #expect(SpeakerAligner.shares([]) == [])
        #expect(SpeakerAligner.shares([0, 0]) == [])
    }

    @Test func storedJSONWithoutSpeakersIsUnchanged() throws {
        let plain = try JSONEncoder().encode(TranscriptSegment(startMs: 5, text: "好"))
        #expect(String(decoding: plain, as: UTF8.self).contains("speaker") == false)
        let old = Data(#"{"startMs":5,"text":"好"}"#.utf8)
        #expect(try JSONDecoder().decode(TranscriptSegment.self, from: old) == TranscriptSegment(startMs: 5, text: "好"))
        let labelled = TranscriptSegment(startMs: 5, text: "好", speaker: 1)
        let back = try JSONDecoder().decode(TranscriptSegment.self, from: JSONEncoder().encode(labelled))
        #expect(back.speaker == 1)
    }
}

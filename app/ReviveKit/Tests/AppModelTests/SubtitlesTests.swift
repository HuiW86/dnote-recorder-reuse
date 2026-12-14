import AppModel
import Library
import Testing

// X29: a run of lines as a clip; the transcript as SRT and WebVTT (test-spec.md T-M2-66).
struct SubtitlesTests {
    private let segments = [
        TranscriptSegment(startMs: 0, text: "大家好", speaker: 0),
        TranscriptSegment(startMs: 2_500, text: "今天说排期", speaker: 1),
        TranscriptSegment(startMs: 30_000, text: "周三发布 <定了>", speaker: 0),
    ]

    @Test func clipRunsFromItsFirstLineToTheNextLine() throws {
        let clip = try #require(TranscriptClip.make(segments: segments, first: 0, last: 1, durationMs: 40_000))
        #expect(clip.startMs == 0 && clip.endMs == 30_000 && clip.durationMs == 30_000)
        let tail = try #require(TranscriptClip.make(segments: segments, first: 2, last: 2, durationMs: 40_000))
        #expect(tail.startMs == 30_000 && tail.endMs == 40_000)
        #expect(TranscriptClip.make(segments: segments, first: 2, last: 1, durationMs: 40_000) == nil)
        #expect(TranscriptClip.make(segments: segments, first: 0, last: 3, durationMs: 40_000) == nil)
        #expect(TranscriptClip.make(segments: segments, first: 0, last: 0, durationMs: 0) == nil)
        #expect(clip.text(of: segments) == "[00:00:00] 发言人 1：大家好\n[00:00:02] 发言人 2：今天说排期")
    }

    @Test func srtWithAndWithoutSpeakers() {
        let srt = Subtitles.srt(segments, durationMs: 33_000, speakers: false)
        #expect(srt == """
            1
            00:00:00,000 --> 00:00:02,500
            大家好

            2
            00:00:02,500 --> 00:00:12,500
            今天说排期

            3
            00:00:30,000 --> 00:00:33,000
            周三发布 <定了>

            """)
        #expect(Subtitles.srt(segments, durationMs: 33_000, speakers: true).contains("发言人 2：今天说排期"))
    }

    @Test func vttEscapesMarkupAndTagsVoices() {
        let vtt = Subtitles.vtt(segments, durationMs: 33_000, speakers: true)
        #expect(vtt.hasPrefix("WEBVTT\n\n00:00:00.000 --> 00:00:02.500\n<v 发言人 1>大家好\n"))
        #expect(vtt.contains("<v 发言人 1>周三发布 &lt;定了&gt;"))
        #expect(!Subtitles.vtt(segments, durationMs: 33_000, speakers: false).contains("<v "))
    }

    @Test func shortAndLastCuesStillShow() {
        let close = [TranscriptSegment(startMs: 1_000, text: "嗯"), TranscriptSegment(startMs: 1_100, text: "好")]
        let srt = Subtitles.srt(close, durationMs: 0, speakers: false)
        #expect(srt.contains("00:00:01,000 --> 00:00:01,800"))
        #expect(srt.contains("00:00:01,100 --> 00:00:11,100"))
        #expect(Subtitles.hasSpeakers(segments) && !Subtitles.hasSpeakers(close))
    }
}

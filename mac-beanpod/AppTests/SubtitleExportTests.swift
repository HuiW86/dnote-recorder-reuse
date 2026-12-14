import Foundation
import Testing
@testable import RevivePodApp

// X29 on the Mac: the whole transcript as SRT and WebVTT (test-spec.md T-M2-66).
@MainActor
struct SubtitleExportTests {
    private func meeting() -> Recording {
        var r = Recording(id: 29, size: 0, date: nil, duration: 33)
        r.speakers = ["王 <PM>"]
        r.segments = [
            Segment(start: 0, text: "嗯大家好", clean: "大家好", speaker: 0),
            Segment(start: 2.5, text: "今天说排期", speaker: 1),
            Segment(start: 20, text: "  ", speaker: 0),
            Segment(start: 30, text: "周三发布 <定了>"),
        ]
        return r
    }

    @Test func srtFollowsTheIPhoneRules() {
        #expect(meeting().subtitles(.srt, speakers: false) == """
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
    }

    @Test func srtSpeakersUseTheirNamesOrTheirNumber() {
        let srt = meeting().subtitles(.srt, speakers: true)
        #expect(srt.contains("\n王 <PM>：大家好\n"))
        #expect(srt.contains("\n发言人 2：今天说排期\n"))
        #expect(srt.contains("\n周三发布 <定了>\n"))
        #expect(!srt.contains("\n4\n"))   // a blank line stays out even with a speaker
    }

    @Test func vttEscapesNamesAndText() {
        let vtt = meeting().subtitles(.vtt, speakers: true)
        #expect(vtt.hasPrefix("WEBVTT\n\n00:00:00.000 --> 00:00:02.500\n<v 王 &lt;PM&gt;>大家好\n"))
        #expect(vtt.contains("\n<v 发言人 2>今天说排期\n"))
        #expect(vtt.contains("\n周三发布 &lt;定了&gt;\n"))
        #expect(!meeting().subtitles(.vtt, speakers: false).contains("<v "))
    }

    @Test func vttNamesThatLookLikeNumbersDoNotMix() {
        var r = meeting()
        r.speakers = ["发言人 2", "发言人 1"]
        let vtt = r.subtitles(.vtt, speakers: true)
        #expect(vtt.contains("<v 发言人 2>大家好") && vtt.contains("<v 发言人 1>今天说排期"))
    }

    @Test func offeredOnlyWithAudioAndSpokenLines() {
        var r = meeting()
        #expect(r.canExportSubtitles && r.subtitlesHaveSpeakers)
        r.textOnly = true
        #expect(!r.canExportSubtitles)
        r.textOnly = false
        r.segments = [Segment(start: 0, text: " ")]
        #expect(!r.canExportSubtitles && !r.subtitlesHaveSpeakers)
    }
}

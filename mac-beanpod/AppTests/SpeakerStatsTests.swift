import Foundation
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X30 on the Mac (#237): talk time and share per speaker, iPhone rules.
struct SpeakerStatsTests {
    private func recording(_ segments: [Segment], speakers: [String] = ["甲", "乙"], duration: TimeInterval = 100) -> RevivePodApp.Recording {
        var r = RevivePodApp.Recording(id: 1, size: 1, date: nil, duration: duration)
        r.speakers = speakers
        r.segments = segments
        return r
    }

    @Test func sentencesLastUntilTheNextAndSharesAddUpTo100() {
        let r = recording([Segment(start: 0, text: "a", speaker: 0), Segment(start: 30, text: "b", speaker: 1),
                           Segment(start: 40, text: "c", speaker: 0), Segment(start: 70, text: "d", speaker: 1)])
        let stats = r.speakerStats
        #expect(stats.map(\.name) == ["甲", "乙"])
        #expect(stats.map(\.seconds) == [60, 40])
        #expect(stats.map(\.percent) == [60, 40])
        #expect(stats.map(\.durationText) == ["1:00", "0:40"])
    }

    @Test func roundingKeepsTheTotalAt100() {
        let r = recording([Segment(start: 0, text: "a", speaker: 0), Segment(start: 1, text: "b", speaker: 1),
                           Segment(start: 2, text: "c", speaker: 2)], speakers: ["甲", "乙", "丙"], duration: 3)
        #expect(r.speakerStats.map(\.percent).reduce(0, +) == 100)
    }

    @Test func silentNamesAreSkippedAndUnnamedNumbersGetAFallback() {
        let r = recording([Segment(start: 0, text: "a", speaker: 0), Segment(start: 50, text: "b", speaker: 2)],
                          speakers: ["甲", "没说话"])
        #expect(r.speakerStats.map(\.name) == ["甲", "发言人 3"])
    }

    @Test func emptyWithOneSpeakerOrNone() {
        #expect(recording([Segment(start: 0, text: "a", speaker: 0), Segment(start: 9, text: "b", speaker: 0)]).speakerStats.isEmpty)
        #expect(recording([Segment(start: 0, text: "a"), Segment(start: 9, text: "b")]).speakerStats.isEmpty)
        #expect(recording([]).speakerStats.isEmpty)
    }

    @Test func longTalkShowsHours() {
        #expect(SpeakerStat(speaker: 0, name: "甲", seconds: 3723, percent: 50).durationText == "1:02:03")
    }
}

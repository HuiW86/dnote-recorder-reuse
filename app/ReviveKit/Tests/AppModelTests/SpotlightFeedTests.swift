import AppModel
import Foundation
import Library
import Spotlight
import Testing

/// features.md X36 (T-M4-24): which recordings go to Spotlight, with what, and where a tapped
/// result opens.
@Test func spotlightGetsRecordingsNotInRecentlyDeletedWithTheirText() {
    let started = Date(timeIntervalSince1970: 1_765_500_000)
    func recording(_ title: String, trashed: Bool = false) -> Recording {
        var r = Recording(deviceId: nil, source: .phone, cardFileName: nil, cardFileSize: nil, startedAt: started,
                          durationMs: 90_000, audioPath: "audio/x.m4a", audioSha256: "", title: title,
                          createdAt: started, updatedAt: started)
        r.trashedAt = trashed ? started : nil
        return r
    }
    let kept = recording("周会")
    let trashed = recording("草稿", trashed: true)
    let transcript = Transcript(recordingId: kept.id, engine: "on-device", language: "zh-CN",
                                segments: [TranscriptSegment(startMs: 0, text: "我们开始吧")], createdAt: started)
    let summary = Summary(recordingId: kept.id, scene: "meeting", title: "周会", summary: "定了发布时间",
                          sections: [SummarySection(heading: "结论", items: ["下周三发布"])],
                          todos: [SummaryTodo(text: "发邮件")], tags: ["发布"], people: ["张三"], model: "m", createdAt: started)

    let feed = SpotlightFeed.recordings([kept, trashed], transcripts: [transcript], summaries: [summary])
    #expect(feed.map(\.id) == [kept.id.uuidString])
    let r = feed[0]
    #expect(r.title == "周会")
    #expect(r.durationSeconds == 90)
    #expect(r.synopsis == "定了发布时间")
    #expect(r.summaryLines == ["结论", "下周三发布", "发邮件"])
    #expect(r.keywords == ["发布", "张三"])
    #expect(r.lines == [SpotlightRecording.Line(startMs: 0, text: "我们开始吧")])

    let passage = SpotlightContent.entries(for: r)[1].identifier
    #expect(SpotlightFeed.target(of: passage)?.recording == kept.id)
    #expect(SpotlightFeed.target(of: passage)?.startMs == 0)
    #expect(SpotlightFeed.target(of: kept.id.uuidString)?.startMs == nil)
    #expect(SpotlightFeed.target(of: "not-a-recording") == nil)
}

/// features.md X37: with 面容 ID 锁 on, Spotlight gets names and dates only.
@Test func lockedLibraryGivesSpotlightNamesOnly() {
    let started = Date(timeIntervalSince1970: 1_765_500_000)
    let r = Recording(deviceId: nil, source: .phone, cardFileName: nil, cardFileSize: nil, startedAt: started,
                      durationMs: 1000, audioPath: "a.m4a", audioSha256: "", title: "周会", createdAt: started, updatedAt: started)
    let t = Transcript(recordingId: r.id, engine: "e", language: "zh-CN", segments: [TranscriptSegment(startMs: 0, text: "秘密")],
                       createdAt: started)
    let s = Summary(recordingId: r.id, scene: "meeting", title: "周会", summary: "机密", sections: [], todos: [],
                    tags: ["内部"], people: [], model: "m", createdAt: started)
    let feed = SpotlightFeed.recordings([r], transcripts: [t], summaries: [s], titlesOnly: true)
    #expect(feed.count == 1)
    #expect(feed[0].title == "周会")
    #expect(feed[0].synopsis == nil && feed[0].lines.isEmpty && feed[0].keywords.isEmpty && feed[0].summaryLines.isEmpty)
    #expect(SpotlightContent.entries(for: feed[0]).count == 1)
}

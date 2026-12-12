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

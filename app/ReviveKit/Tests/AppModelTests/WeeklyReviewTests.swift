import AppModel
import Foundation
import Library
import Testing

/// features.md X34 (T-M4-28): a natural week of recordings, decisions and open to-dos.
struct WeeklyReviewTests {
    let shanghai: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }()

    /// Wednesday 2026-12-09 10:00 in Shanghai.
    var wednesday: Date { shanghai.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))! }

    private func recording(_ title: String, _ date: Date, trashed: Bool = false) -> Recording {
        var r = Recording(deviceId: nil, source: .phone, cardFileName: nil, cardFileSize: nil, startedAt: date,
                          durationMs: 30 * 60_000, audioPath: "audio/x.m4a", audioSha256: "", title: title,
                          createdAt: date, updatedAt: date)
        r.trashedAt = trashed ? date : nil
        return r
    }

    @Test func weekRunsMondayToMonday() {
        let week = WeeklyReview.week(containing: wednesday, calendar: shanghai)
        #expect(week.start == shanghai.date(from: DateComponents(year: 2026, month: 12, day: 7))!)
        #expect(week.end == shanghai.date(from: DateComponents(year: 2026, month: 12, day: 14))!)
    }

    @Test func collectsTheWeeksRecordingsDecisionsAndOpenTodos() {
        let week = WeeklyReview.week(containing: wednesday, calendar: shanghai)
        let meeting = recording("周会", wednesday)
        let call = recording("电话", wednesday.addingTimeInterval(86_400))
        let lastWeek = recording("上周", wednesday.addingTimeInterval(-7 * 86_400))
        let deleted = recording("草稿", wednesday, trashed: true)
        let summary = Summary(recordingId: meeting.id, scene: "meeting", title: "周会", summary: "定了**发布**时间",
                              sections: [SummarySection(heading: "结论", items: ["下周三发布"]),
                                         SummarySection(heading: "讨论", items: ["测试进度"])],
                              todos: [SummaryTodo(text: "发邮件"), SummaryTodo(text: "订会议室", done: true)],
                              tags: [], people: [], model: "m", createdAt: wednesday)
        let review = WeeklyReview.make(week: week, recordings: [meeting, call, lastWeek, deleted], summaries: [summary])
        #expect(review.items.map(\.title) == ["电话", "周会"])
        #expect(review.items.last?.abstract == "定了发布时间")
        #expect(review.items.first?.abstract == nil)
        #expect(review.decisions.map(\.text) == ["下周三发布"])
        #expect(review.openTodos.map(\.text) == ["发邮件"])
        #expect(review.openTodos.first?.source == "周会")
        #expect(review.range(calendar: shanghai) == "12月7日–12月13日")
        #expect(review.countLine == "这周录了 2 条，共 1 小时 0 分钟")

        let md = review.markdown(paragraph: "这周主要在准备发布。", calendar: shanghai)
        #expect(md.hasPrefix("# 每周回顾 12月7日–12月13日\n\n这周录了 2 条"))
        #expect(md.contains("这周主要在准备发布。"))
        #expect(md.contains("- [周会](wenjian://recording/\(meeting.id.uuidString))：定了发布时间"))
        #expect(md.contains("## 做了哪些决定\n\n- 下周三发布（周会）"))
        #expect(md.contains("- [ ] 发邮件（周会）"))

        let drafts = review.reminderDrafts(calendar: shanghai)
        #expect(drafts.map(\.title) == ["发邮件"])
        #expect(drafts.first?.link == RecordingLink.url(for: meeting.id))
        #expect(review.material.contains("未完成的待办：\n- 发邮件（周会）"))
    }

    @Test func emptyWeekSaysSo() {
        let review = WeeklyReview.make(week: WeeklyReview.week(containing: wednesday, calendar: shanghai),
                                       recordings: [], summaries: [])
        #expect(review.countLine == "这周还没有录音")
        #expect(review.markdown(paragraph: nil, calendar: shanghai).contains("（没有录音）"))
    }
}

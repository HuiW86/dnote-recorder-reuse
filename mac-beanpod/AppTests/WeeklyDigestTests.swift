import Foundation
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X34 (T-M4-28) on the Mac: one natural week of recordings, decisions and to-dos.
struct WeeklyDigestTests {
    let shanghai: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }()

    @Test func collectsTheWeek() {
        let wednesday = shanghai.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))!
        let week = WeeklyDigest.week(containing: wednesday, calendar: shanghai)
        #expect(week.start == shanghai.date(from: DateComponents(year: 2026, month: 12, day: 7))!)

        var meeting = RevivePodApp.Recording(id: 2, size: 1, date: wednesday, duration: 1800)
        meeting.title = "周会"
        meeting.summary = "定了**发布**时间"
        meeting.sections = [NoteSection(heading: "结论", items: ["下周三发布"]), NoteSection(heading: "讨论", items: ["测试"])]
        meeting.todos = [Todo(text: "发邮件"), Todo(text: "订会议室", done: true)]
        var old = RevivePodApp.Recording(id: 1, size: 1, date: wednesday.addingTimeInterval(-7 * 86_400), duration: 600)
        old.title = "上周"

        let digest = WeeklyDigest.make(week: week, from: [meeting, old])
        #expect(digest.recordings == [2])
        #expect(digest.abstracts[2] == "定了发布时间")
        #expect(digest.decisions.map(\.text) == ["下周三发布"])
        #expect(digest.openTodos.map(\.text) == ["发邮件"])
        #expect(digest.range(calendar: shanghai) == "12月7日–12月13日")
        #expect(digest.countLine == "这周录了 1 条，共 30 分钟")
        let md = digest.text(paragraph: "忙发布。", markdown: true, calendar: shanghai)
        #expect(md.hasPrefix("# 每周回顾 12月7日–12月13日"))
        #expect(md.contains("## 做了哪些决定\n\n- 下周三发布（周会）"))
        #expect(md.contains("- [ ] 发邮件（周会）"))
        #expect(!digest.text(paragraph: nil, markdown: false, calendar: shanghai).contains("#"))
    }
}

import AppModel
import Foundation
import Library
import MeetingDocuments
import Testing

// X28: summary to-dos and dates go to Reminders and Calendar.
struct TodoHandoffTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    /// Wednesday 2026-12-09 10:00 in Shanghai.
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10))!
    }

    private func at(_ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    private func find(_ text: String) -> [FoundTime] {
        ChineseDateFinder.find(in: text, reference: reference, calendar: calendar)
    }

    @Test func weekdaysCountFromTheRecordingsWeek() {
        #expect(find("下周三下午三点前交初稿") == [FoundTime(date: at(12, 16, 15), hasTime: true, text: "下周三下午三点")])
        #expect(find("周五") == [FoundTime(date: at(12, 11), hasTime: false, text: "周五")])
        #expect(find("这周一") == [FoundTime(date: at(12, 7), hasTime: false, text: "这周一")])
        #expect(find("星期三") == [FoundTime(date: at(12, 9), hasTime: false, text: "星期三")])
        #expect(find("下下周日") == [FoundTime(date: at(12, 27), hasTime: false, text: "下下周日")])
    }

    @Test func datesAndTimes() {
        #expect(find("1月5日复盘") == [FoundTime(date: at(1, 5, year: 2027), hasTime: false, text: "1月5日")])
        #expect(find("2026年12月20日上午10:30") == [FoundTime(date: at(12, 20, 10, 30), hasTime: true,
                                                          text: "2026年12月20日上午10:30")])
        #expect(find("十二月二十五日") == [FoundTime(date: at(12, 25), hasTime: false, text: "十二月二十五日")])
        #expect(find("明晚") == [FoundTime(date: at(12, 10, 20), hasTime: true, text: "明晚")])
        #expect(find("今晚八点半") == [FoundTime(date: at(12, 9, 20, 30), hasTime: true, text: "今晚八点半")])
        #expect(find("明天中午1点") == [FoundTime(date: at(12, 10, 13), hasTime: true, text: "明天中午1点")])
        #expect(find("后天 9点一刻") == [FoundTime(date: at(12, 11, 9, 15), hasTime: true, text: "后天 9点一刻")])
    }

    @Test func uncertainWordsAreLeftOut() {
        #expect(find("三点开会").isEmpty)
        #expect(find("5号再说").isEmpty)
        #expect(find("2月30日").isEmpty)
    }

    @Test func linkOpensOnlyItsRecording() throws {
        let id = UUID()
        let url = RecordingLink.url(for: id)
        #expect(url.absoluteString == "wenjian://recording/\(id.uuidString)")
        #expect(RecordingLink.recordingId(in: url) == id)
        #expect(RecordingLink.recordingId(in: try #require(URL(string: "file:///tmp/a.m4a"))) == nil)
        #expect(RecordingLink.recordingId(in: try #require(URL(string: "wenjian://other/\(id.uuidString)"))) == nil)
    }

    @Test func remindersAndEventsFromASummary() {
        let id = UUID()
        let recording = Recording(id: id, deviceId: nil, source: .card, cardFileName: "a.opus", cardFileSize: 1,
                                  startedAt: reference, durationMs: 60_000, audioPath: "a", audioSha256: "",
                                  title: "t", createdAt: reference, updatedAt: reference)
        let summary = Summary(recordingId: id, scene: "meeting", title: "周会", summary: "定了下周三下午三点评审。其余照旧",
                              sections: [SummarySection(heading: "排期", items: ["**评审**：下周三下午三点"])],
                              todos: [SummaryTodo(text: "整理试点名单 — 市场部：周五前提交"), SummaryTodo(text: "老王测完")],
                              tags: [], people: [], model: "m", createdAt: reference)

        let reminders = TodoHandoff.reminders(summary: summary, recording: recording, title: "周会", calendar: calendar)
        #expect(reminders.count == 2)
        #expect(reminders[0].title == "整理试点名单")
        #expect(reminders[0].notes == "市场部：周五前提交\n来自录音「周会」（12月9日 10:00）")
        #expect(reminders[0].due == FoundTime(date: at(12, 11), hasTime: false, text: "周五"))
        #expect(reminders[0].link == RecordingLink.url(for: id))
        #expect(reminders[1].title == "老王测完")
        #expect(reminders[1].due == nil)

        let events = TodoHandoff.events(summary: summary, recording: recording, title: "周会", calendar: calendar)
        #expect(events.map(\.title) == ["整理试点名单", "定了下周三下午三点评审", "评审"])
        #expect(events[1].time.date == at(12, 16, 15))
        #expect(events[1].end == at(12, 16, 16))
        #expect(events[0].end == at(12, 12))
    }
}

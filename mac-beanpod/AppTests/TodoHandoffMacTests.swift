import Foundation
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X28 on the Mac (#237): what goes to Reminders and Calendar.
struct TodoHandoffMacTests {
    @Test func todosBecomeRemindersAndDatedLinesEvents() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let monday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 10))!
        var r = RevivePodApp.Recording(id: 1, size: 1, date: monday, duration: 600)
        r.title = "周会"
        r.summary = "定了发布节奏。下周三下午三点评审"
        r.todos = [Todo(text: "**发邮件** — 老王：明天"), Todo(text: "订会议室", done: true)]
        let items = MacHandoffItem.items(for: r, calendar: calendar)
        let reminders = items.filter { $0.kind == .reminder }
        #expect(reminders.map(\.title) == ["发邮件", "订会议室"])
        let tuesday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 12))!
        #expect(reminders.first?.due.map { calendar.isDate($0.date, inSameDayAs: tuesday) } == true)
        #expect(reminders.last?.due == nil)
        let events = items.filter { $0.kind == .event }
        #expect(events.map(\.title).contains("下周三下午三点评审"))
        #expect(events.first { $0.title == "下周三下午三点评审" }?.due?.hasTime == true)
    }
}

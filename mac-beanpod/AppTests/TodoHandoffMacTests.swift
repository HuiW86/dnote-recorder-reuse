import Foundation
import MeetingDocuments
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X28 on the Mac (#237): what goes to Reminders, and the file handed to Calendar.
struct TodoHandoffMacTests {
    private static let shanghai = TimeZone(identifier: "Asia/Shanghai")!

    private func date(_ day: Int, _ hour: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = Self.shanghai
        return calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))!
    }

    private func draft(_ day: Int, _ hour: Int, hasTime: Bool, title: String = "评审", notes: String = "来源") -> CalendarDraft {
        CalendarDraft(title: title, time: FoundTime(date: date(day, hour), hasTime: hasTime, text: "原文"), notes: notes)
    }

    /// The file's lines with folding undone.
    private func lines(_ draft: CalendarDraft) -> [String] {
        draft.ics(timeZone: Self.shanghai).replacingOccurrences(of: "\r\n ", with: "").components(separatedBy: "\r\n")
    }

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

    @Test func everyDateInALineIsAnEventEvenWithoutTodos() {
        var r = RevivePodApp.Recording(id: 2, size: 1, date: date(7, 10), duration: 60)
        r.summary = "12月15日初稿，12月20日定稿"
        let items = MacHandoffItem.items(for: r)
        #expect(items.map(\.kind) == [.event, .event])
        #expect(Set(items.map(\.id)).count == 2)
    }

    @Test func timedEventIsAnHourInUTC() {
        let out = lines(draft(16, 15, hasTime: true))
        #expect(out.contains("DTSTART:20261216T070000Z"))
        #expect(out.contains("DTEND:20261216T080000Z"))
        #expect(out.contains("SUMMARY:评审"))
    }

    @Test func allDayEventEndsTheDayAfterItsLastDay() {
        var d = draft(31, 0, hasTime: false)
        #expect(d.isValid)
        #expect(lines(d).contains("DTSTART;VALUE=DATE:20261231"))
        #expect(lines(d).contains("DTEND;VALUE=DATE:20270101"))
        d.setAllDay(false)
        #expect(d.end == d.start.addingTimeInterval(3600))
    }

    @Test func editsReachTheFileAndMovingKeepsTheLength() {
        var d = draft(16, 15, hasTime: true)
        d.title = "改过的标题"
        d.move(to: date(17, 9))
        #expect(lines(d).contains("SUMMARY:改过的标题"))
        #expect(lines(d).contains("DTSTART:20261217T010000Z"))
        #expect(lines(d).contains("DTEND:20261217T020000Z"))
        d.title = "  "
        #expect(!d.isValid)
        d.title = "评审"
        d.end = d.start
        #expect(!d.isValid)
    }

    @Test func textIsEscapedAndLongLinesFold() {
        let d = draft(16, 15, hasTime: true, title: #"甲,乙;丙\丁"#,
                      notes: "第一行\r\nEND:VEVENT\n" + String(repeating: "很长的备注", count: 30))
        let out = lines(d)
        #expect(out.contains(#"SUMMARY:甲\,乙\;丙\\丁"#))
        #expect(out.filter { $0 == "END:VEVENT" }.count == 1)
        #expect(out.contains { $0.hasPrefix(#"DESCRIPTION:第一行\nEND:VEVENT\n很长"#) })
        #expect(d.ics().components(separatedBy: "\r\n").allSatisfy { $0.utf8.count <= 75 })
    }

    @Test func handoffFileIsWrittenAndOldOnesGo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("x28-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try CalendarHandoff.write(draft(16, 15, hasTime: true), in: folder)
        #expect(first.pathExtension == "ics")
        let text = try String(contentsOf: first, encoding: .utf8)
        #expect(text.hasPrefix("BEGIN:VCALENDAR\r\n"))
        let second = try CalendarHandoff.write(draft(17, 15, hasTime: true), in: folder, now: Date().addingTimeInterval(7200))
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(FileManager.default.fileExists(atPath: second.path))
    }
}

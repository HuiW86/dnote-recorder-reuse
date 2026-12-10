import Foundation
import Library
import MeetingDocuments

/// `wenjian://recording/<uuid>`: put in a reminder or calendar event so a tap opens the
/// recording it came from (features.md X28). Only the id, never the title or any text.
public enum RecordingLink {
    public static let scheme = "wenjian"

    public static func url(for id: UUID) -> URL {
        URL(string: "\(scheme)://recording/\(id.uuidString)")!
    }

    /// The recording a `wenjian://recording/…` link names; nil for any other URL.
    public static func recordingId(in url: URL) -> UUID? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == "recording" else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}

/// A date (and maybe a time) written in Chinese in a summary line, such as 「下周三下午三点」 or
/// 「12月5日前」.
public struct FoundTime: Equatable, Sendable {
    public var date: Date
    /// False for a day without a time: an all-day event, a reminder due that day.
    public var hasTime: Bool
    /// The words it was read from.
    public var text: String

    public init(date: Date, hasTime: Bool, text: String) {
        self.date = date
        self.hasTime = hasTime
        self.text = text
    }
}

/// Finds dates in summary text, relative to when the recording was made: 「明天」 in a
/// recording from last Monday means last Tuesday. Only what the words say for certain: a time
/// with no day (「三点」) or a day of the month alone (「5号」) is left out.
public enum ChineseDateFinder {
    private static let number = "[0-9〇零一二两三四五六七八九十]{1,3}"
    private static let weekday = "[一二三四五六日天]"

    // NSRegularExpression is immutable and documented as safe to share between threads.
    nonisolated(unsafe) private static let dayPatterns: [(NSRegularExpression, Kind)] = [
        (regex("([0-9]{4}|[〇零一二三四五六七八九]{4})年(\(number))月(\(number))[日号]"), .yearMonthDay),
        (regex("(\(number))月(\(number))[日号]"), .monthDay),
        (regex("(下下|下个|下|这个|这|本)?(?:周|星期|礼拜)(\(weekday))"), .weekday),
        (regex("(大后天|后天|明天|明日|今天|今日|今晚|明晚)"), .relative),
    ]
    nonisolated(unsafe) private static let timePattern = regex(
        "^\\s*的?\\s*(凌晨|早上|早晨|上午|中午|下午|傍晚|晚上)?\\s*(?:(\(number))[点時时](半|一刻|三刻|(\(number))分?)?|([0-9]{1,2})[:：]([0-9]{2}))")

    private enum Kind { case yearMonthDay, monthDay, weekday, relative }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are fixed above, so a failure is a programming error.
        try! NSRegularExpression(pattern: pattern)
    }

    public static func find(in text: String, reference: Date, calendar: Calendar = .current) -> [FoundTime] {
        let whole = NSRange(text.startIndex..., in: text)
        var hits: [(range: NSRange, day: Date)] = []
        for (pattern, kind) in dayPatterns {
            for match in pattern.matches(in: text, range: whole) {
                guard !hits.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 }),
                      let day = day(kind, match, in: text, reference: reference, calendar: calendar) else { continue }
                hits.append((match.range, day))
            }
        }
        return hits.sorted { $0.range.location < $1.range.location }.compactMap { hit in
            var range = hit.range
            var date = hit.day
            var hasTime = false
            let after = NSRange(location: NSMaxRange(hit.range), length: whole.length - NSMaxRange(hit.range))
            let dayWord = Range(hit.range, in: text).map { String(text[$0]) } ?? ""
            if let time = timePattern.firstMatch(in: text, options: .anchored, range: after),
               let clock = clock(time, in: text, evening: dayWord.hasSuffix("晚")) {
                date = calendar.date(bySettingHour: clock.hour, minute: clock.minute, second: 0, of: hit.day) ?? hit.day
                hasTime = true
                range = NSUnionRange(range, time.range)
            } else if dayWord.hasSuffix("晚") {
                // 「今晚」「明晚」 without a time: 8 pm.
                date = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: hit.day) ?? hit.day
                hasTime = true
            }
            guard let words = Range(range, in: text) else { return nil }
            return FoundTime(date: date, hasTime: hasTime,
                             text: String(text[words]).trimmingCharacters(in: .whitespaces))
        }
    }

    private static func group(_ match: NSTextCheckingResult, _ index: Int, in text: String) -> String? {
        let range = match.range(at: index)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return nil }
        return String(text[swiftRange])
    }

    private static func day(_ kind: Kind, _ match: NSTextCheckingResult, in text: String, reference: Date,
                            calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: reference)
        switch kind {
        case .yearMonthDay:
            guard let year = group(match, 1, in: text).flatMap(value), let month = group(match, 2, in: text).flatMap(value),
                  let day = group(match, 3, in: text).flatMap(value) else { return nil }
            return date(year: year, month: month, day: day, calendar: calendar)
        case .monthDay:
            guard let month = group(match, 1, in: text).flatMap(value),
                  let day = group(match, 2, in: text).flatMap(value) else { return nil }
            let year = calendar.component(.year, from: today)
            guard let thisYear = date(year: year, month: month, day: day, calendar: calendar) else { return nil }
            // 「1月5日」 said in December is next January.
            let monthAgo = calendar.date(byAdding: .day, value: -30, to: today) ?? today
            return thisYear < monthAgo ? date(year: year + 1, month: month, day: day, calendar: calendar) : thisYear
        case .weekday:
            guard let name = group(match, 2, in: text), let target = weekdayIndex(name) else { return nil }
            // Monday-based week of the reference day; 周日 is its last day.
            let current = (calendar.component(.weekday, from: today) + 5) % 7  // Monday = 0
            let monday = calendar.date(byAdding: .day, value: -current, to: today) ?? today
            switch group(match, 1, in: text) {
            case "下", "下个": return calendar.date(byAdding: .day, value: 7 + target, to: monday)
            case "下下": return calendar.date(byAdding: .day, value: 14 + target, to: monday)
            case "这", "这个", "本": return calendar.date(byAdding: .day, value: target, to: monday)
            default:
                // Plain 「周三」: the next one, today included.
                return calendar.date(byAdding: .day, value: (target - current + 7) % 7, to: today)
            }
        case .relative:
            let offset: Int = switch group(match, 1, in: text) {
            case "明天", "明日", "明晚": 1
            case "后天": 2
            case "大后天": 3
            default: 0
            }
            return calendar.date(byAdding: .day, value: offset, to: today)
        }
    }

    private static func clock(_ match: NSTextCheckingResult, in text: String, evening: Bool) -> (hour: Int, minute: Int)? {
        var hour: Int
        var minute = 0
        if let digits = group(match, 5, in: text), let h = Int(digits), let m = group(match, 6, in: text).flatMap(Int.init) {
            hour = h
            minute = m
        } else if let h = group(match, 2, in: text).flatMap(value) {
            hour = h
            switch group(match, 3, in: text) {
            case "半": minute = 30
            case "一刻": minute = 15
            case "三刻": minute = 45
            default: minute = group(match, 4, in: text).flatMap(value) ?? 0
            }
        } else {
            return nil
        }
        let part = group(match, 1, in: text)
        if hour < 12, part == "下午" || part == "傍晚" || part == "晚上" || (part == nil && evening) { hour += 12 }
        if hour < 3, part == "中午" { hour += 12 }
        guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
        return (hour, minute)
    }

    private static func date(year: Int, month: Int, day: Int, calendar: Calendar) -> Date? {
        let parts = DateComponents(year: year, month: month, day: day)
        guard parts.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: parts)
    }

    private static func weekdayIndex(_ name: String) -> Int? {
        ["一": 0, "二": 1, "三": 2, "四": 3, "五": 4, "六": 5, "日": 6, "天": 6][name]
    }

    /// 「12」「十二」「二十五」「两」「2026」「二〇二六」 as a number.
    static func value(_ text: String) -> Int? {
        if let n = Int(text) { return n }
        let digits: [Character: Int] = ["〇": 0, "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
                                        "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        if !text.contains("十") {
            // Read digit by digit: 「二〇二六」.
            var n = 0
            for c in text {
                guard let d = digits[c] else { return nil }
                n = n * 10 + d
            }
            return text.isEmpty ? nil : n
        }
        let parts = text.split(separator: "十", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let tens = parts[0].isEmpty ? 1 : digits[parts[0].first!] ?? -1
        let ones = parts[1].isEmpty ? 0 : digits[parts[1].first!] ?? -1
        guard tens >= 0, ones >= 0, parts[0].count <= 1, parts[1].count <= 1 else { return nil }
        return tens * 10 + ones
    }
}

/// A to-do ready for the Reminders app.
public struct ReminderDraft: Equatable, Sendable {
    public var todoIndex: Int
    public var title: String
    public var notes: String
    public var due: FoundTime?
    public var link: URL
}

/// A date the summary mentions, ready for the Calendar app; the user edits it before saving.
public struct EventDraft: Equatable, Sendable {
    public var title: String
    public var time: FoundTime
    /// The line it was found in.
    public var line: String
    public var notes: String
    public var link: URL

    /// One hour for an event with a time; the whole day otherwise.
    public var end: Date {
        time.date.addingTimeInterval(time.hasTime ? 3600 : 86_400)
    }
}

/// Summary to-dos and dates leave 闻笺 for Reminders and Calendar (features.md X28). Nothing
/// is sent anywhere: the drafts go to the system's own stores on this device.
public enum TodoHandoff {
    public static let titleLimit = 40

    public static func reminders(summary: Summary, recording: Recording, title: String,
                                 calendar: Calendar = .current) -> [ReminderDraft] {
        let link = RecordingLink.url(for: recording.id)
        return summary.todos.enumerated().map { index, todo in
            let parts = SummaryMarkup.todoParts(todo.text)
            let task = parts?.task ?? SummaryMarkup.plain(todo.text)
            var notes: [String] = []
            if let rest = parts?.rest { notes.append(SummaryMarkup.plain(rest)) }
            notes.append(source(title: title, recording: recording, calendar: calendar))
            let due = ChineseDateFinder.find(in: todo.text, reference: recording.startedAt, calendar: calendar).first
            return ReminderDraft(todoIndex: index, title: clip(task), notes: notes.joined(separator: "\n"),
                                 due: due, link: link)
        }
    }

    /// Every dated line of the summary, to-dos first, then the abstract and the sections; one
    /// event per date and title.
    public static func events(summary: Summary, recording: Recording, title: String,
                              calendar: Calendar = .current) -> [EventDraft] {
        let link = RecordingLink.url(for: recording.id)
        let notes = source(title: title, recording: recording, calendar: calendar)
        var lines: [(title: String, line: String)] = summary.todos.map { todo in
            (SummaryMarkup.todoParts(todo.text)?.task ?? SummaryMarkup.plain(todo.text), SummaryMarkup.plain(todo.text))
        }
        let sentences = summary.summary.split(whereSeparator: { "。；;\n".contains($0) }).map(String.init)
        lines += sentences.map { (SummaryMarkup.plain($0), SummaryMarkup.plain($0)) }
        for section in summary.sections {
            section.walk { part, _ in
                lines += part.items.map { (SummaryMarkup.label($0), SummaryMarkup.plain($0)) }
            }
        }
        var drafts: [EventDraft] = []
        for (name, line) in lines {
            for time in ChineseDateFinder.find(in: line, reference: recording.startedAt, calendar: calendar) {
                let draft = EventDraft(title: clip(name), time: time, line: line, notes: notes + "\n" + line, link: link)
                guard !drafts.contains(where: { $0.time.date == time.date && $0.title == draft.title }) else { continue }
                drafts.append(draft)
            }
        }
        return drafts
    }

    /// 「来自录音「周会」（12月8日 14:02）」.
    static func source(title: String, recording: Recording, calendar: Calendar) -> String {
        "来自录音「\(title)」（\(RecordingText.dateTime(recording.startedAt, calendar: calendar))）"
    }

    static func clip(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > titleLimit ? String(trimmed.prefix(titleLimit - 1)) + "…" : trimmed
    }
}

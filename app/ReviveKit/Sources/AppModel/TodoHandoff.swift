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

import Foundation
import MeetingDocuments

/// 每周回顾 on the Mac (闻笺 features.md X34), as on the iPhone (ReviveKit `WeeklyReview`): one
/// natural week, Monday to Sunday, of recordings, the decisions their summaries record and the
/// to-dos still open. Built from the library; only the optional paragraph comes from a model.
nonisolated struct WeeklyDigest: Equatable, Sendable {
    struct Line: Equatable, Sendable, Identifiable {
        var id: String { "\(recordingID)-\(index)" }
        let recordingID: UInt32
        let source: String
        let index: Int
        let text: String
    }

    let week: DateInterval
    /// Newest first.
    let recordings: [UInt32]
    let titles: [UInt32: String]
    let abstracts: [UInt32: String]
    let decisions: [Line]
    let openTodos: [Line]
    let totalSeconds: TimeInterval

    static let decisionWords = ["决定", "决策", "结论", "决议", "共识", "定了"]

    static func week(containing date: Date, calendar: Calendar = .current) -> DateInterval {
        var c = calendar
        c.firstWeekday = 2
        return c.dateInterval(of: .weekOfYear, for: date) ?? DateInterval(start: date, duration: 7 * 86_400)
    }

    static func make(week: DateInterval, from all: [Recording]) -> WeeklyDigest {
        let inWeek = all.filter { r in r.date.map { $0 >= week.start && $0 < week.end } ?? false }
            .sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        var titles: [UInt32: String] = [:]
        var abstracts: [UInt32: String] = [:]
        var decisions: [Line] = []
        var todos: [Line] = []
        for r in inWeek {
            titles[r.id] = r.displayTitle
            if let s = r.summary.map(SummaryMarkup.plain), !s.isEmpty { abstracts[r.id] = s }
            var n = 0
            for section in r.sections where decisionWords.contains(where: { section.heading.contains($0) }) {
                for line in section.allLines {
                    decisions.append(Line(recordingID: r.id, source: r.displayTitle, index: n, text: SummaryMarkup.plain(line)))
                    n += 1
                }
            }
            for (i, todo) in r.todos.enumerated() where !todo.done {
                todos.append(Line(recordingID: r.id, source: r.displayTitle, index: i, text: SummaryMarkup.plain(todo.text)))
            }
        }
        return WeeklyDigest(week: week, recordings: inWeek.map(\.id), titles: titles, abstracts: abstracts,
                            decisions: decisions, openTodos: todos, totalSeconds: inWeek.reduce(0) { $0 + $1.duration })
    }

    func range(calendar: Calendar = .current) -> String {
        func day(_ d: Date) -> String {
            let c = calendar.dateComponents([.month, .day], from: d)
            return "\(c.month ?? 0)月\(c.day ?? 0)日"
        }
        return "\(day(week.start))–\(day(week.end.addingTimeInterval(-1)))"
    }

    var countLine: String {
        guard !recordings.isEmpty else { return String(localized: "这周还没有录音") }
        let minutes = Int(totalSeconds) / 60
        let time = minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分钟" : "\(minutes) 分钟"
        return "这周录了 \(recordings.count) 条，共 \(time)"
    }

    var material: String {
        var parts = ["时间：\(range())"]
        parts.append("录音：\n" + recordings.map { "- \(titles[$0] ?? "")：\(abstracts[$0] ?? "（还没有纪要）")" }.joined(separator: "\n"))
        if !decisions.isEmpty { parts.append("决定：\n" + decisions.map { "- \($0.text)（\($0.source)）" }.joined(separator: "\n")) }
        if !openTodos.isEmpty { parts.append("未完成的待办：\n" + openTodos.map { "- \($0.text)（\($0.source)）" }.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }

    /// Markdown, or the plain text PDF and Word get (no # or - marks).
    func text(paragraph: String?, markdown: Bool, calendar: Calendar = .current) -> String {
        let h = markdown ? "## " : ""
        let bullet = markdown ? "- " : "• "
        var out = markdown ? "# 每周回顾 \(range(calendar: calendar))\n\n" : ""
        out += countLine + "\n\n"
        if let paragraph, !paragraph.isEmpty { out += paragraph + "\n\n" }
        out += "\(h)录了什么\n\n"
        out += recordings.isEmpty ? "（没有录音）\n\n" : recordings.map { id in
            bullet + (titles[id] ?? "") + (abstracts[id].map { "：\($0)" } ?? "")
        }.joined(separator: "\n") + "\n\n"
        if !decisions.isEmpty {
            out += "\(h)做了哪些决定\n\n" + decisions.map { "\(bullet)\($0.text)（\($0.source)）" }.joined(separator: "\n") + "\n\n"
        }
        if !openTodos.isEmpty {
            out += "\(h)还没完成的待办\n\n" + openTodos.map { (markdown ? "- [ ] " : "☐ ") + "\($0.text)（\($0.source)）" }.joined(separator: "\n") + "\n"
        }
        return out
    }

    static let systemPrompt = """
        你帮用户写一段每周回顾。下面是这一周录音的名称和纪要摘要、记下的决定和还没完成的待办。
        用三到五句话写：这周主要在忙什么、定了哪些事、接下来最要紧的是什么。只用给出的内容，不要编。
        不要列表，不要标题，用中文。
        """
}

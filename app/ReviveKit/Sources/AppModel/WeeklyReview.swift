import Assistant
import Foundation
import Library
import MeetingDocuments
import Observation

/// 每周回顾 (features.md X34): one natural week (Monday to Sunday) of recordings, the decisions
/// their summaries record and the to-dos still open, each linked back to its recording. Built on
/// the phone from the library; only the optional paragraph is written by the user's own service.
public struct WeeklyReview: Equatable, Sendable {
    public struct Item: Equatable, Sendable, Identifiable {
        public var id: UUID { recordingId }
        public let recordingId: UUID
        public let title: String
        public let startedAt: Date
        public let durationMs: Int
        /// The summary's abstract; nil before it is summarized.
        public let abstract: String?
    }

    public struct Line: Equatable, Sendable, Identifiable {
        public var id: String { "\(recordingId)-\(index)" }
        public let recordingId: UUID
        /// The recording's title, for 「来自「周会」」.
        public let source: String
        /// Position in its list within the recording (to-do index for to-dos).
        public let index: Int
        public let text: String
    }

    public let week: DateInterval
    /// Newest first.
    public let items: [Item]
    public let decisions: [Line]
    public let openTodos: [Line]

    /// Headings whose points count as decisions.
    static let decisionWords = ["决定", "决策", "结论", "决议", "共识", "定了"]

    /// Monday 00:00 to the next Monday 00:00 around `date`.
    public static func week(containing date: Date, calendar: Calendar = .current) -> DateInterval {
        var c = calendar
        c.firstWeekday = 2
        return c.dateInterval(of: .weekOfYear, for: date) ?? DateInterval(start: date, duration: 7 * 86_400)
    }

    public static func make(week: DateInterval, recordings: [Recording], summaries: [Summary]) -> WeeklyReview {
        let summaryOf = Dictionary(summaries.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, b in
            a.createdAt >= b.createdAt ? a : b
        })
        let inWeek = recordings
            .filter { $0.trashedAt == nil && $0.startedAt >= week.start && $0.startedAt < week.end }
            .sorted { $0.startedAt > $1.startedAt }
        var items: [Item] = []
        var decisions: [Line] = []
        var todos: [Line] = []
        for r in inWeek {
            let summary = summaryOf[r.id]
            let title = summary.map { $0.title.isEmpty ? RecordingText.title(r) : $0.title } ?? RecordingText.title(r)
            let abstract = summary.map { SummaryMarkup.plain($0.summary) }.flatMap { $0.isEmpty ? nil : $0 }
            items.append(Item(recordingId: r.id, title: title, startedAt: r.startedAt, durationMs: r.durationMs,
                              abstract: abstract))
            guard let summary else { continue }
            var n = 0
            for section in summary.sections where decisionWords.contains(where: { section.heading.contains($0) }) {
                for line in section.allLines {
                    decisions.append(Line(recordingId: r.id, source: title, index: n, text: SummaryMarkup.plain(line)))
                    n += 1
                }
            }
            for (index, todo) in summary.todos.enumerated() where !todo.done {
                todos.append(Line(recordingId: r.id, source: title, index: index, text: SummaryMarkup.plain(todo.text)))
            }
        }
        return WeeklyReview(week: week, items: items, decisions: decisions, openTodos: todos)
    }

    /// 「12月7日–12月13日」.
    public func range(calendar: Calendar = .current) -> String {
        let last = week.end.addingTimeInterval(-1)
        func day(_ d: Date) -> String {
            let c = calendar.dateComponents([.month, .day], from: d)
            return "\(c.month ?? 0)月\(c.day ?? 0)日"
        }
        return "\(day(week.start))–\(day(last))"
    }

    /// 「这周录了 5 条，共 2 小时 10 分钟」.
    public var countLine: String {
        guard !items.isEmpty else { return "这周还没有录音" }
        let minutes = items.reduce(0) { $0 + $1.durationMs } / 60_000
        let time = minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分钟" : "\(minutes) 分钟"
        return "这周录了 \(items.count) 条，共 \(time)"
    }

    /// What the service reads to write the paragraph: titles, abstracts, decisions, open to-dos.
    public var material: String {
        var parts: [String] = ["时间：\(range())"]
        parts.append("录音：\n" + items.map { "- \($0.title)：\($0.abstract ?? "（还没有纪要）")" }.joined(separator: "\n"))
        if !decisions.isEmpty { parts.append("决定：\n" + decisions.map { "- \($0.text)（\($0.source)）" }.joined(separator: "\n")) }
        if !openTodos.isEmpty { parts.append("未完成的待办：\n" + openTodos.map { "- \($0.text)（\($0.source)）" }.joined(separator: "\n")) }
        return parts.joined(separator: "\n\n")
    }

    /// The review as Markdown; each recording links back with `wenjian://recording/<id>`.
    public func markdown(paragraph: String?, calendar: Calendar = .current) -> String {
        var md = "# 每周回顾 \(range(calendar: calendar))\n\n\(countLine)\n\n"
        if let paragraph, !paragraph.isEmpty { md += paragraph + "\n\n" }
        md += "## 录了什么\n\n"
        md += items.isEmpty ? "（没有录音）\n\n" : items.map { item in
            let line = "- [\(item.title)](\(RecordingLink.url(for: item.recordingId).absoluteString))"
            return item.abstract.map { line + "：\($0)" } ?? line
        }.joined(separator: "\n") + "\n\n"
        if !decisions.isEmpty {
            md += "## 做了哪些决定\n\n" + decisions.map { "- \($0.text)（\($0.source)）" }.joined(separator: "\n") + "\n\n"
        }
        if !openTodos.isEmpty {
            md += "## 还没完成的待办\n\n" + openTodos.map { "- [ ] \($0.text)（\($0.source)）" }.joined(separator: "\n") + "\n"
        }
        return md
    }

    /// The open to-dos for 「加到提醒事项」 (features.md X28), numbered in list order.
    public func reminderDrafts(calendar: Calendar = .current) -> [ReminderDraft] {
        let startedAt = Dictionary(items.map { ($0.recordingId, $0.startedAt) }, uniquingKeysWith: { a, _ in a })
        return openTodos.enumerated().map { n, todo in
            let parts = SummaryMarkup.todoParts(todo.text)
            let reference = startedAt[todo.recordingId] ?? week.start
            return ReminderDraft(todoIndex: n, title: TodoHandoff.clip(parts?.task ?? todo.text),
                                 notes: "来自闻笺录音「\(todo.source)」",
                                 due: ChineseDateFinder.find(in: todo.text, reference: reference, calendar: calendar).first,
                                 link: RecordingLink.url(for: todo.recordingId))
        }
    }
}

/// The 每周回顾 page (features.md X34): a week at a time, this week first, and the paragraph the
/// user's service wrote for it, kept on the phone.
@MainActor
@Observable
public final class WeeklyReviewModel {
    public private(set) var review: WeeklyReview
    public private(set) var paragraph: String?
    public private(set) var isWriting = false
    public var toast: Toast?

    @ObservationIgnored private let library: RecordingLibrary
    @ObservationIgnored private let assistant: AssistantConfigSource?
    @ObservationIgnored private let client: ChatClient
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var writeTask: Task<Void, Never>?

    public init(library: RecordingLibrary, assistant: AssistantConfigSource?, client: ChatClient = ChatClient(),
                calendar: Calendar = .current, now: @escaping () -> Date = Date.init) {
        self.library = library
        self.assistant = assistant
        self.client = client
        self.calendar = calendar
        self.now = now
        review = WeeklyReview(week: WeeklyReview.week(containing: now(), calendar: calendar), items: [], decisions: [],
                              openTodos: [])
        reload()
    }

    public var isConfigured: Bool { assistant?.current() != nil }
    public var isThisWeek: Bool { review.week.contains(now()) }

    public func previousWeek() { show(review.week.start.addingTimeInterval(-86_400)) }

    public func nextWeek() {
        guard !isThisWeek else { return }
        show(review.week.end.addingTimeInterval(3600))
    }

    private func show(_ date: Date) {
        writeTask?.cancel()
        isWriting = false
        review = WeeklyReview(week: WeeklyReview.week(containing: date, calendar: calendar), items: [], decisions: [],
                              openTodos: [])
        reload()
    }

    public func reload() {
        guard let snapshot = try? library.snapshotForSync() else {
            toast = Toast("读不了录音库，请重试")
            return
        }
        review = WeeklyReview.make(week: review.week, recordings: snapshot.recordings, summaries: snapshot.summaries)
        paragraph = Self.stored(in: library)[Self.key(review.week)]
    }

    static let systemPrompt = """
        你帮用户写一段每周回顾。下面是这一周录音的名称和纪要摘要、记下的决定和还没完成的待办。
        用三到五句话写：这周主要在忙什么、定了哪些事、接下来最要紧的是什么。只用给出的内容，不要编。
        不要列表，不要标题，用中文。
        """

    /// 「写一段回顾」: titles, abstracts, decisions and open to-dos go to the user's service.
    public func write() {
        guard !isWriting, !review.items.isEmpty, let config = assistant?.current() else { return }
        isWriting = true
        let week = review.week
        let material = review.material
        writeTask = Task {
            defer { isWriting = false }
            do {
                let reply = try await client.complete(config, system: Self.systemPrompt, user: material, json: false)
                let text = ChatClient.visibleText(reply).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !Task.isCancelled, review.week == week else { return }
                guard !text.isEmpty else {
                    toast = Toast(AssistantSettingsModel.text(for: .badReply("回复是空的")))
                    return
                }
                paragraph = text
                var all = Self.stored(in: library)
                all[Self.key(week)] = text
                Self.store(all, in: library)
            } catch is CancellationError {
                // Another week was opened.
            } catch {
                guard review.week == week else { return }
                toast = Toast((error as? AssistantError).map(AssistantSettingsModel.text(for:)) ?? "没写成，请重试")
            }
        }
    }

    public var markdown: String { review.markdown(paragraph: paragraph, calendar: calendar) }

    // Paragraphs are kept next to the library, by week start.
    static func key(_ week: DateInterval) -> String {
        ISO8601DateFormatter().string(from: week.start)
    }

    static func fileURL(_ library: RecordingLibrary) -> URL {
        library.store.root.appendingPathComponent("weekly-reviews.json")
    }

    static func stored(in library: RecordingLibrary) -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL(library)),
              let all = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return all
    }

    static func store(_ all: [String: String], in library: RecordingLibrary) {
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: fileURL(library), options: .atomic)
    }
}

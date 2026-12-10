// 章节速览 (features.md X27, #219): a recording split into chapters at the changes of topic,
// each with where it starts, a title and a short summary, from the user's own service (ADR-009).
// One request of the transcript's numbered lines, apart from the summary, so the summary prompt
// the backend shares stays as it is, and chapters can be added to a summary that already exists.
// Only the transcript's text goes; no audio.

import Foundation
import Library

public struct ChapterMaker: Sendable {
    /// Characters of transcript text sent at most; a longer transcript is sent in coarser steps.
    public static let textBudget = 24_000
    /// Entries (numbered lines or groups of lines) sent at most.
    public static let maxEntries = 600
    /// Chapters kept at most.
    public static let maxChapters = 20
    public static let titleLimit = 30
    public static let summaryLimit = 200

    public let client: ChatClient

    public init(client: ChatClient = ChatClient()) {
        self.client = client
    }

    /// Asks the service for the chapters of `segments`. Throws `badReply` when no chapter can be
    /// read from the answer.
    public func chapters(of segments: [TranscriptSegment], config: ServiceConfig) async throws -> [RecordingChapter] {
        guard config.isComplete else { throw AssistantError.notConfigured }
        let lines = segments.map(\.text)
        guard lines.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return [] }
        let reply = try await client.complete(config, system: Self.systemPrompt, user: Self.userMessage(lines),
                                              json: true)
        let chapters = Self.parse(reply, segments: segments)
        guard !chapters.isEmpty else { throw AssistantError.badReply("没有读出章节") }
        return chapters
    }

    static let systemPrompt = """
        你在帮人给一段录音分章节。下面是这段录音的文字稿，每行前面方括号里是句号；很长的录音几句合成一行，句号是其中第一句的。
        按话题的转换分章：一般 3 到 12 章，很短的录音可以只有一两章；章节按先后排列，第一章从第 1 句开始。
        每章给出：起始句号（必须是文字稿里出现过的句号）、标题（不超过 16 个字，说清这一章谈了什么）、摘要（一到三句，只写原文里有的内容，不评论，不编造）。
        只输出一个 JSON 对象，不要任何别的文字：
        {"chapters": [{"start": 1, "title": "章节标题", "summary": "这一章的摘要"}]}
        全部用简体中文。
        """

    /// The numbered lines, 1-based. A transcript over `textBudget` characters or `maxEntries`
    /// lines is sent as groups of consecutive lines, each under its first line's number and cut
    /// to an equal share of the budget, so the request stays one size whatever the length.
    static func userMessage(_ lines: [String]) -> String {
        let total = lines.reduce(0) { $0 + $1.count }
        if total <= textBudget, lines.count <= maxEntries {
            return lines.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n")
        }
        let groupSize = max(1, Int((Double(lines.count) / Double(maxEntries)).rounded(.up)))
        let groups = stride(from: 0, to: lines.count, by: groupSize).map { start in
            (start, lines[start..<min(start + groupSize, lines.count)].joined(separator: " "))
        }
        let share = max(30, textBudget / max(1, groups.count))
        return groups.map { "[\($0.0 + 1)] \(String($0.1.prefix(share)))" }.joined(separator: "\n")
    }

    /// The chapters of a reply, each tied to its line's start time. Entries without a title, or
    /// starting outside the transcript, are dropped; chapters are put in order, one per starting
    /// line, at most `maxChapters`; the first starts at the first line, whatever the reply said,
    /// so nothing before it is left out of every chapter.
    static func parse(_ reply: String, segments: [TranscriptSegment]) -> [RecordingChapter] {
        let text = ChatClient.stripThinking(reply)
        guard !segments.isEmpty, let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any],
              let items = object["chapters"] as? [Any] else { return [] }
        var byLine: [Int: RecordingChapter] = [:]
        for case let item as [String: Any] in items {
            let line = (item["start"] as? Int) ?? Int((item["start"] as? String ?? "").trimmingCharacters(in: .whitespaces)) ?? 0
            let title = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (item["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...segments.count).contains(line), !title.isEmpty, byLine[line - 1] == nil else { continue }
            byLine[line - 1] = RecordingChapter(segmentIndex: line - 1, startMs: segments[line - 1].startMs,
                                                title: String(title.prefix(titleLimit)),
                                                summary: String(summary.prefix(summaryLimit)))
        }
        var chapters = Array(byLine.values.sorted { $0.segmentIndex < $1.segmentIndex }.prefix(maxChapters))
        if !chapters.isEmpty, chapters[0].segmentIndex != 0 {
            chapters[0].segmentIndex = 0
            chapters[0].startMs = segments[0].startMs
        }
        return chapters
    }
}

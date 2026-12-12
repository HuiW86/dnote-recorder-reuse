// 章节速览 (features.md X27): the rules both apps share for asking a model for chapters and
// reading its answer. The iPhone (Assistant.ChapterMaker) and the Mac (mac-beanpod) send the
// same prompt and keep the same chapters from the same reply (#237). Foundation only, so the
// Mac can use it without the iPhone's library types.

import Foundation

public enum ChapterRules {
    /// Characters of transcript text sent at most; a longer transcript is sent in coarser steps.
    public static let textBudget = 24_000
    /// Entries (numbered lines or groups of lines) sent at most.
    public static let maxEntries = 600
    /// Chapters kept at most.
    public static let maxChapters = 20
    public static let titleLimit = 30
    public static let summaryLimit = 200
    /// Recordings at least this long get chapters right after their summary.
    public static let automaticMinimumSeconds: Double = 10 * 60

    /// One chapter as read from a reply: the 0-based transcript line it starts at.
    public struct Draft: Equatable, Sendable {
        public var line: Int
        public var title: String
        public var summary: String

        public init(line: Int, title: String, summary: String) {
            self.line = line
            self.title = title
            self.summary = summary
        }
    }

    public static let systemPrompt = """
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
    public static func userMessage(_ lines: [String]) -> String {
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

    /// Whether any line has words, so a request is worth sending.
    public static func hasText(_ lines: [String]) -> Bool {
        lines.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The chapters of a reply for a transcript of `lineCount` lines. Entries without a title,
    /// or starting outside the transcript, are dropped; chapters are put in order, one per
    /// starting line, at most `maxChapters`; the first starts at the first line, whatever the
    /// reply said, so nothing before it is left out of every chapter.
    public static func parse(_ reply: String, lineCount: Int) -> [Draft] {
        let text = stripThinking(reply)
        guard lineCount > 0, let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any],
              let items = object["chapters"] as? [Any] else { return [] }
        var byLine: [Int: Draft] = [:]
        for case let item as [String: Any] in items {
            let line = (item["start"] as? Int) ?? Int((item["start"] as? String ?? "").trimmingCharacters(in: .whitespaces)) ?? 0
            let title = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (item["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard (1...lineCount).contains(line), !title.isEmpty, byLine[line - 1] == nil else { continue }
            byLine[line - 1] = Draft(line: line - 1, title: String(title.prefix(titleLimit)),
                                     summary: String(summary.prefix(summaryLimit)))
        }
        var chapters = Array(byLine.values.sorted { $0.line < $1.line }.prefix(maxChapters))
        if !chapters.isEmpty { chapters[0].line = 0 }
        return chapters
    }

    /// Removes `<think>…</think>` blocks some models put before the answer.
    static func stripThinking(_ text: String) -> String {
        var s = text
        while let open = s.range(of: "<think>"),
              let close = s.range(of: "</think>", range: open.upperBound..<s.endIndex) {
            s.removeSubrange(open.lowerBound..<close.upperBound)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

}

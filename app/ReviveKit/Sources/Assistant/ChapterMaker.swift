// 章节速览 (features.md X27, #219): a recording split into chapters at the changes of topic,
// each with where it starts, a title and a short summary, from the user's own service (ADR-009).
// One request of the transcript's numbered lines, apart from the summary, so the summary prompt
// the backend shares stays as it is, and chapters can be added to a summary that already exists.
// Only the transcript's text goes; no audio. The prompt and the reading of the reply are
// MeetingDocuments.ChapterRules, shared with the Mac (#237).

import Foundation
import Library
import MeetingDocuments

public struct ChapterMaker: Sendable {
    public static let textBudget = ChapterRules.textBudget
    public static let maxEntries = ChapterRules.maxEntries
    public static let maxChapters = ChapterRules.maxChapters
    public static let titleLimit = ChapterRules.titleLimit
    public static let summaryLimit = ChapterRules.summaryLimit

    public let client: ChatClient

    public init(client: ChatClient = ChatClient()) {
        self.client = client
    }

    /// Asks the service for the chapters of `segments`. Throws `badReply` when no chapter can be
    /// read from the answer.
    public func chapters(of segments: [TranscriptSegment], config: ServiceConfig) async throws -> [RecordingChapter] {
        guard config.isComplete else { throw AssistantError.notConfigured }
        let lines = segments.map(\.text)
        guard ChapterRules.hasText(lines) else { return [] }
        let reply = try await client.complete(config, system: Self.systemPrompt, user: Self.userMessage(lines),
                                              json: true)
        let chapters = Self.parse(reply, segments: segments)
        guard !chapters.isEmpty else { throw AssistantError.badReply("没有读出章节") }
        return chapters
    }

    static var systemPrompt: String { ChapterRules.systemPrompt }

    static func userMessage(_ lines: [String]) -> String { ChapterRules.userMessage(lines) }

    /// The chapters of a reply, each tied to its line's start time (ChapterRules.parse).
    static func parse(_ reply: String, segments: [TranscriptSegment]) -> [RecordingChapter] {
        ChapterRules.parse(reply, lineCount: segments.count).map { draft in
            RecordingChapter(segmentIndex: draft.line, startMs: segments[draft.line].startMs,
                             title: draft.title, summary: draft.summary)
        }
    }
}

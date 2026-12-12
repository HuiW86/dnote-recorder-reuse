import Assistant
import Foundation
import Library

/// 全库问答 (features.md X32): finds, on this phone, the transcript sentences and summary points
/// that share words with the question, so only those go to the user's AI service, not whole
/// summaries. Nothing here uses the network.
public enum PassageSearch {
    /// At most this many passages are offered to the service.
    public static let passageLimit = 40
    /// No more than this many from one recording, so one long meeting does not fill the list.
    public static let perRecording = 6
    /// A transcript passage is consecutive sentences up to about this many characters.
    static let windowChars = 160
    /// Summary points are cut at this many characters.
    static let summaryChars = 400
    /// With nothing matching (「最近都聊了什么」), the summaries of this many newest recordings.
    static let fallbackRecordings = 10

    public struct Found: Equatable, Sendable {
        public var passages: [LibraryPassage]
        /// How many recordings the passages come from.
        public var recordingCount: Int {
            Set(passages.map(\.recordingId)).count
        }
    }

    public static func find(_ question: String, recordings: [Recording], transcripts: [Transcript],
                            summaries: [Summary]) -> Found {
        let live = recordings.filter { $0.trashedAt == nil }.sorted { $0.startedAt > $1.startedAt }
        let transcriptOf = Dictionary(transcripts.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, _ in a })
        let summaryOf = Dictionary(summaries.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, b in
            a.createdAt >= b.createdAt ? a : b
        })

        var all: [(rank: Int, passage: LibraryPassage)] = []
        for (rank, recording) in live.enumerated() {
            let summary = summaryOf[recording.id]
            let label = summary.map { $0.title.isEmpty ? RecordingText.title(recording) : $0.title }
                ?? RecordingText.title(recording)
            let date = RecordingText.dateTime(recording.startedAt)
            if let summary, let text = summaryText(summary) {
                all.append((rank, LibraryPassage(recordingId: recording.id, label: label, date: date, startMs: nil,
                                                 text: text)))
            }
            for window in windows(transcriptOf[recording.id]?.segments ?? []) {
                all.append((rank, LibraryPassage(recordingId: recording.id, label: label, date: date,
                                                 startMs: window.startMs, text: window.text)))
            }
        }

        let terms = QuestionSources.terms(of: question)
        let scored = all.map { (rank: $0.rank, passage: $0.passage,
                                score: QuestionSources.score($0.passage.text.lowercased() + "\n" + $0.passage.label.lowercased(),
                                                             terms: terms)) }
            .filter { $0.score > 0 }
            .sorted {
                if $0.score != $1.score { return $0.score > $1.score }
                if $0.rank != $1.rank { return $0.rank < $1.rank }
                return ($0.passage.startMs ?? -1) < ($1.passage.startMs ?? -1)
            }
        var perRecordingCount: [UUID: Int] = [:]
        var picked: [LibraryPassage] = []
        for item in scored where picked.count < passageLimit {
            let n = perRecordingCount[item.passage.recordingId, default: 0]
            guard n < perRecording else { continue }
            perRecordingCount[item.passage.recordingId] = n + 1
            picked.append(item.passage)
        }
        if !picked.isEmpty { return Found(passages: picked) }

        // Nothing shares a word: the newest summaries, else the start of the newest transcripts.
        var fallback: [LibraryPassage] = []
        var seen = Set<UUID>()
        for item in all where !seen.contains(item.passage.recordingId) && seen.count < fallbackRecordings {
            seen.insert(item.passage.recordingId)
            fallback.append(item.passage)
        }
        return Found(passages: fallback)
    }

    /// Summary, sections and to-dos on lines, cut at `summaryChars`; nil when empty.
    static func summaryText(_ summary: Summary) -> String? {
        var lines = [summary.summary]
        for section in summary.sections where !section.isEmpty {
            lines.append("\(section.heading)：" + section.allLines.joined(separator: "；"))
        }
        if !summary.todos.isEmpty { lines.append("待办：" + summary.todos.map(\.text).joined(separator: "；")) }
        let text = lines.filter { !$0.isEmpty }.joined(separator: "\n")
        return text.isEmpty ? nil : String(text.prefix(summaryChars))
    }

    /// Consecutive non-empty sentences joined up to about `windowChars`, each starting at its
    /// first sentence. A sentence is never split.
    static func windows(_ segments: [TranscriptSegment]) -> [(startMs: Int, text: String)] {
        var out: [(startMs: Int, text: String)] = []
        var start: Int?
        var text = ""
        for segment in segments {
            let line = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if start == nil { start = segment.startMs }
            text += line
            if text.count >= windowChars, let s = start {
                out.append((s, text))
                start = nil
                text = ""
            }
        }
        if let s = start, !text.isEmpty { out.append((s, text)) }
        return out
    }
}

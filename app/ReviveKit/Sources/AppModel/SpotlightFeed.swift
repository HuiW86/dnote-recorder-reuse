import Foundation
import Library
import Spotlight

/// The library as Spotlight sees it (features.md X36): recordings not in 最近删除, each with its
/// summary and transcript. Built off the main actor from one read of the library.
public enum SpotlightFeed {
    public static func recordings(_ recordings: [Recording], transcripts: [Transcript],
                                  summaries: [Summary]) -> [SpotlightRecording] {
        let texts = Dictionary(transcripts.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, _ in a })
        let notes = Dictionary(summaries.map { ($0.recordingId, $0) }, uniquingKeysWith: { a, _ in a })
        return recordings.filter { $0.trashedAt == nil }.map { r in
            let summary = notes[r.id]
            var lines: [String] = []
            if let summary {
                lines += summary.sections.flatMap { [$0.heading] + $0.allLines }
                lines += summary.todos.map(\.text)
                lines += summary.outline.flatMap { [$0.title] + $0.points }
                lines += summary.quotes
            }
            return SpotlightRecording(
                id: r.id.uuidString, title: r.title, startedAt: r.startedAt,
                durationSeconds: r.durationMs > 0 ? Double(r.durationMs) / 1000 : nil,
                synopsis: summary?.summary, summaryLines: lines,
                keywords: (summary?.tags ?? []) + (summary?.people ?? []),
                lines: texts[r.id]?.segments.map { SpotlightRecording.Line(startMs: $0.startMs, text: $0.text) } ?? [])
        }
    }

    /// The recording, and the time in it, a tapped Spotlight result names; nil for anything else.
    public static func target(of identifier: String) -> (recording: UUID, startMs: Int?)? {
        guard let parsed = SpotlightContent.parse(identifier), let id = UUID(uuidString: parsed.recording) else { return nil }
        return (id, parsed.startMs)
    }
}

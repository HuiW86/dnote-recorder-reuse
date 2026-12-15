import Foundation
import MeetingDocuments

/// An ephemeral index over the original lines of one recording. No persisted offsets.
@MainActor struct NoteSources {
    struct Hit: Equatable {
        let line: Int
        let passage: AskPassage
        let chapter: String?
    }

    let lines: [String]
    private let hits: [String: Hit]

    init(_ recording: Recording) {
        let transcript = recording.transcript ?? ""
        let segments = recording.textOnly ? [] : recording.segments
        let raw = segments.isEmpty ? transcript.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) : segments.map(\.text)
        lines = raw
        guard !transcript.isEmpty, segments.isEmpty || raw.joined(separator: "\n") == transcript else {
            hits = [:]
            return
        }
        let chapters = segments.isEmpty ? [] : recording.currentChapters
        let title = recording.displayTitle
        var seen = Set<String>()
        var index = [String: Hit]()
        for (line, text) in raw.enumerated() {
            let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard key.count >= 6 else { continue }
            guard seen.insert(key).inserted else {
                index[key] = nil
                continue
            }
            let time = segments.isEmpty ? nil : segments[line].start
            let start = time.flatMap { $0 >= 0 && $0 < Double(Int.max) ? $0 : nil }
            let chapter = start.flatMap { t in chapters.last { $0.start <= t }?.title }
            let passage = AskPassage(recordingID: recording.id, title: title,
                                     date: "", start: start, text: text)
            index[key] = Hit(line: line, passage: passage, chapter: chapter)
        }
        hits = index
    }

    /// A matching name, keyword, paraphrase or partial clause cannot establish a citation.
    func hit(for point: String) -> Hit? {
        let key = SummaryMarkup.plain(point)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return hits[key]
    }
}

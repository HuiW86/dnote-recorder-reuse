import Foundation
import Library
import MeetingDocuments

public typealias DOCXExport = MeetingDOCX

extension MeetingDOCX {
    public static func docx(title: String, recording: Recording, sceneName: String?, summary: Summary?,
                            transcript: Transcript?, chapters: [RecordingChapter] = [],
                            calendar: Calendar = .current) -> Data {
        package(document(title: title, recording: recording, sceneName: sceneName, summary: summary,
                         transcript: transcript, chapters: chapters, calendar: calendar))
    }

    /// `word/document.xml`: one paragraph per line of the PDF layout.
    public static func document(title: String, recording: Recording, sceneName: String?, summary: Summary?,
                                transcript: Transcript?, chapters: [RecordingChapter] = [],
                                calendar: Calendar = .current) -> String {
        var body: [String] = []
        let heading = summary.map { $0.title.isEmpty ? title : $0.title } ?? title
        body.append(paragraph(heading, .title))
        var meta = [RecordingText.dateTime(recording.startedAt, calendar: calendar),
                    RecordingText.duration(ms: recording.durationMs)]
        if let sceneName { meta.append(sceneName) }
        body.append(paragraph(meta.joined(separator: " · "), .muted))
        if let summary {
            var who: [String] = []
            if !summary.people.isEmpty { who.append("人物：" + summary.people.joined(separator: "、")) }
            if !summary.tags.isEmpty { who.append("标签：" + summary.tags.joined(separator: "、")) }
            if !who.isEmpty { body.append(paragraph(who.joined(separator: "　"), .muted)) }
            body.append(paragraph(markup: summary.summary, .body))
            for section in summary.sections where !section.isEmpty {
                section.walk { part, level in
                    let indent = String(repeating: "　", count: level - 1)
                    body.append(paragraph(indent + SummaryMarkup.plain(part.heading), level == 1 ? .heading : .subheading))
                    body += part.items.map { paragraph(markup: indent + "• " + $0, .body) }
                }
            }
            if !summary.todos.isEmpty {
                body.append(paragraph("待办", .heading))
                body += summary.todos.map { paragraph(markup: ($0.done ? "☑ " : "☐ ") + SummaryMarkup.todoMarkdown($0.text), .body) }
            }
            if !summary.outline.isEmpty {
                body.append(paragraph("大纲", .heading))
                for (i, item) in summary.outline.enumerated() {
                    body.append(paragraph("\(i + 1). \(SummaryMarkup.plain(item.title))", .body))
                    body += item.points.map { paragraph(markup: "    – " + $0, .body) }
                }
            }
            if !summary.quotes.isEmpty {
                body.append(paragraph("金句", .heading))
                body += summary.quotes.map { paragraph("「\($0)」", .body) }
            }
        }
        if !chapters.isEmpty {
            body.append(paragraph("章节", .heading))
            for chapter in chapters {
                let time = run(RecordingText.clock(seconds: chapter.startMs / 1000) + "  ", .muted)
                let words = chapter.title + (chapter.summary.isEmpty ? "" : "：" + chapter.summary)
                body.append("<w:p>\(spacing(.body))\(time)\(run(words, .body))</w:p>")
            }
        }
        if let transcript, !transcript.segments.isEmpty {
            body.append(paragraph("文字稿", .heading))
            for segment in transcript.segments {
                let time = run(RecordingText.clock(seconds: segment.startMs / 1000) + "  ", .muted)
                body.append("<w:p>\(spacing(.body))\(time)\(run(segment.text, .body))</w:p>")
            }
        }
        return wrap(body)
    }
}

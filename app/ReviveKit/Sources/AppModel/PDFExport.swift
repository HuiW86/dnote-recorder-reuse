#if canImport(CoreText)
import CoreText
import Foundation
import Library
import MeetingDocuments

public typealias PDFExport = MeetingPDF

extension MeetingPDF {
    public static func pdf(title: String, recording: Recording, sceneName: String?, summary: Summary?,
                           transcript: Transcript?, chapters: [RecordingChapter] = [],
                           calendar: Calendar = .current) -> Data {
        let heading = summary.map { $0.title.isEmpty ? title : $0.title } ?? title
        let text = NSMutableAttributedString()
        text.append(paragraph(heading, .title))

        var meta = [RecordingText.dateTime(recording.startedAt, calendar: calendar),
                    RecordingText.duration(ms: recording.durationMs)]
        if let sceneName { meta.append(sceneName) }
        text.append(paragraph(meta.joined(separator: " · "), .muted))
        if let summary {
            var who: [String] = []
            if !summary.people.isEmpty { who.append("人物：" + summary.people.joined(separator: "、")) }
            if !summary.tags.isEmpty { who.append("标签：" + summary.tags.joined(separator: "、")) }
            if !who.isEmpty { text.append(paragraph(who.joined(separator: "　"), .muted)) }

            text.append(paragraph(markup: summary.summary, .body))
            for section in summary.sections where !section.isEmpty {
                section.walk { part, level in
                    let indent = String(repeating: "　", count: level - 1)
                    text.append(paragraph(indent + SummaryMarkup.plain(part.heading), level == 1 ? .heading : .subheading))
                    for item in part.items { text.append(paragraph(markup: indent + "• " + item, .body)) }
                }
            }
            if !summary.todos.isEmpty {
                text.append(paragraph("待办", .heading))
                for todo in summary.todos {
                    text.append(paragraph(markup: (todo.done ? "☑ " : "☐ ") + SummaryMarkup.todoMarkdown(todo.text), .body))
                }
            }
            if !summary.outline.isEmpty {
                text.append(paragraph("大纲", .heading))
                for (i, item) in summary.outline.enumerated() {
                    text.append(paragraph("\(i + 1). \(SummaryMarkup.plain(item.title))", .body))
                    for point in item.points { text.append(paragraph(markup: "    – " + point, .body)) }
                }
            }
            if !summary.quotes.isEmpty {
                text.append(paragraph("金句", .heading))
                for quote in summary.quotes { text.append(paragraph("「\(quote)」", .body)) }
            }
        }
        if !chapters.isEmpty {
            text.append(paragraph("章节", .heading))
            for chapter in chapters {
                let line = NSMutableAttributedString(
                    attributedString: run(RecordingText.clock(seconds: chapter.startMs / 1000) + "  ", .muted))
                line.append(run(chapter.title + (chapter.summary.isEmpty ? "" : "：" + chapter.summary) + "\n", .body))
                line.addAttributes(paragraphAttributes(.body), range: NSRange(location: 0, length: line.length))
                text.append(line)
            }
        }
        if let transcript, !transcript.segments.isEmpty {
            text.append(paragraph("文字稿", .heading))
            for segment in transcript.segments {
                let line = NSMutableAttributedString(
                    attributedString: run(RecordingText.clock(seconds: segment.startMs / 1000) + "  ", .muted))
                line.append(run(segment.text + "\n", .body))
                line.addAttributes(paragraphAttributes(.body), range: NSRange(location: 0, length: line.length))
                text.append(line)
            }
        }
        return render(text, title: heading)
    }
}
#endif

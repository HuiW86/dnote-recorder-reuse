import Foundation

/// The little Markdown a summary carries: points written as `**核心概念**：阐述` and to-dos written
/// as `事项 — 责任方：说明` (the summary prompt asks for both). Screens render the bold; Markdown
/// exports keep it; PDF and Word draw it as bold runs; plain text and mind-map nodes drop it.
/// Older summaries have neither and come through unchanged. Shared by 闻笺 (iPhone, ReviveMac)
/// and the Mac beanpod app.
public enum SummaryMarkup {
    /// The text cut at `**` markers, bold and plain in turn. An odd number of markers on the line
    /// (an unclosed `**`) drops them all; spaces just inside a bold run are dropped; empty runs
    /// are left out. The same reading as `RichText.normalized` on screen.
    public static func runs(_ text: String) -> [(text: String, bold: Bool)] {
        let parts = text.components(separatedBy: "**")
        guard parts.count > 1 else { return text.isEmpty ? [] : [(text, false)] }
        guard parts.count % 2 == 1 else {
            let joined = parts.joined()
            return joined.isEmpty ? [] : [(joined, false)]
        }
        return parts.enumerated().compactMap { index, part in
            let bold = index % 2 == 1
            let text = bold ? part.trimmingCharacters(in: .whitespaces) : part
            return text.isEmpty ? nil : (text, bold)
        }
    }

    /// The text without its `**` markers.
    public static func plain(_ text: String) -> String {
        runs(text).map(\.text).joined()
    }

    /// A short name for a point, for a mind-map node: its bold lead when it starts with one
    /// (`**渠道节奏**：先跑通华东` → `渠道节奏`), else the whole point without markers.
    public static func label(_ text: String) -> String {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = runs(line).first, first.bold, line.hasPrefix("**") {
            let lead = first.text.trimmingCharacters(in: CharacterSet(charactersIn: "：:").union(.whitespaces))
            if !lead.isEmpty { return lead }
        }
        return plain(line).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The parts of a to-do written `事项 — 责任方：说明`: the task before the first dash (— or
    /// ——), the rest after it. Nil for a to-do without the dash (older summaries, a terse model)
    /// or with nothing on one side of it.
    public static func todoParts(_ text: String) -> (task: String, rest: String)? {
        guard let dash = text.range(of: "—") else { return nil }
        let task = plain(String(text[..<dash.lowerBound])).trimmingCharacters(in: .whitespaces)
        let rest = String(text[dash.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "—").union(.whitespaces))
        guard !task.isEmpty, !rest.isEmpty else { return nil }
        return (task, rest)
    }

    /// A to-do with its task in bold (`**事项** — 责任方：说明`), for screens and Markdown; a to-do
    /// without the structure is returned as it is.
    public static func todoMarkdown(_ text: String) -> String {
        guard let parts = todoParts(text) else { return text }
        return "**\(parts.task)** — \(parts.rest)"
    }
}

extension OutlineItem {
    /// A mind-map branch made from a summary chapter when the reply had no outline (the prompt
    /// leaves it out once sections are split by topic): the chapter is the branch, its points
    /// (by their bold lead) and then its sub-topics are the leaves. Markers are dropped. Nil for
    /// a chapter without a heading.
    public static func topic(heading: String, items: [String], subheadings: [String]) -> OutlineItem? {
        let title = SummaryMarkup.plain(heading).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let points = items.map(SummaryMarkup.label)
            + subheadings.map { SummaryMarkup.plain($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        return OutlineItem(title: title, points: points.filter { !$0.isEmpty })
    }

    /// The item without `**` markers, for a mind map drawn from the reply's own outline.
    public var plain: OutlineItem {
        OutlineItem(title: SummaryMarkup.plain(title), points: points.map(SummaryMarkup.plain))
    }
}

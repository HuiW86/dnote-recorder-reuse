import Foundation

extension MeetingDOCX {
    /// The overview is selectable Word text. Long outlines can flow to more pages.
    public static func docx(title: String, notes: MeetingNotes) -> Data {
        var body = overview(title: title, sections: notes.sections)
        body.append(paragraph(title, .title))
        body += notes.introduction.map { paragraph(markup: $0, .body) }
        body += chapters(notes.sections)
        body += notes.appendix.map { paragraph(markup: $0, .body) }
        return package(wrap(body))
    }

    private static func anchor(_ node: MeetingTree.Node) -> String {
        "section_" + node.id.replacingOccurrences(of: ".", with: "_")
    }

    package static func overview(title: String, sections: MeetingTree) -> [String] {
        guard !sections.roots.isEmpty else { return [] }
        var lines = [paragraph(title, .title)]
        for node in sections.rows {
            let left = (node.depth - 1) * 440
            let before = node.depth == 1 ? 160 : 50
            let style: Style = node.depth == 1 ? .heading : .subheading
            let text = run(node.label, style, link: true)
            lines.append(#"<w:p><w:pPr><w:spacing w:before="\#(before)" w:after="45"/><w:ind w:left="\#(left)"/></w:pPr><w:hyperlink w:anchor="\#(anchor(node))">\#(text)</w:hyperlink></w:p>"#)
        }
        lines.append(#"<w:p><w:r><w:br w:type="page"/></w:r></w:p>"#)
        return lines
    }

    package static func chapters(_ sections: MeetingTree) -> [String] {
        var lines: [String] = []
        for (index, node) in sections.rows.enumerated() {
            let style: Style = node.depth == 1 ? .heading : .subheading
            let props = #"<w:pPr><w:keepNext/><w:spacing w:before="180" w:after="80"/><w:outlineLvl w:val="\#(node.depth - 1)"/></w:pPr>"#
            let start = #"<w:bookmarkStart w:id="\#(index)" w:name="\#(anchor(node))"/>"#
            let end = #"<w:bookmarkEnd w:id="\#(index)"/>"#
            lines.append("<w:p>\(props)\(start)\(run(node.label, style))\(end)</w:p>")
            for item in node.items {
                lines.append(paragraph(markup: "• " + item, .body))
            }
        }
        return lines
    }
}

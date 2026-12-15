import Foundation

/// Both clients keep their own Codable sections. No extra model response or persisted tree.
public protocol MeetingSection {
    var heading: String { get }
    var items: [String] { get }
    var subsections: [Self] { get }
}

/// An immutable projection of one edition of the minutes. The path is positional: two
/// identically titled sections must still have distinct disclosure states and bookmarks.
public struct MeetingTree: Equatable, Sendable {
    public struct Node: Identifiable, Equatable, Sendable {
        public let id: String
        public let depth: Int
        public let heading: String
        public let items: [String]
        public let children: [Node]

        public var label: String { MeetingTree.label(heading, number: id) }
        public var descendants: [Node] { [self] + children.flatMap(\.descendants) }
    }

    public let roots: [Node]
    public var rows: [Node] { roots.flatMap(\.descendants) }

    public static func label(_ heading: String, number: String) -> String {
        let name = SummaryMarkup.plain(heading).trimmingCharacters(in: .whitespacesAndNewlines)
        // Old summaries may already have a numbered title.
        if name.range(of: #"^(?:[一二三四五六七八九十]+、|[0-9]+(?:\.[0-9]+)*(?:[、．\s]|\.\s))"#,
                      options: .regularExpression) != nil { return name }
        return number + "  " + name
    }

    public init<S: MeetingSection>(sections: [S], fallback: @autoclosure () -> [OutlineItem] = []) {
        func build(_ parts: [S], prefix: String, level: Int) -> [Node] {
            parts.enumerated().compactMap { index, section in
                let id = prefix + String(index + 1)
                let children = level < 3 ? build(section.subsections, prefix: id + ".", level: level + 1) : []
                let items = section.items.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                guard !items.isEmpty || !children.isEmpty else { return nil }
                return Node(id: id, depth: level, heading: section.heading, items: items, children: children)
            }
        }
        let chapters = build(sections, prefix: "", level: 1)
        roots = chapters.isEmpty ? Self.legacy(fallback()) : chapters
    }

    public init(outline: [OutlineItem]) { roots = Self.legacy(outline) }

    private static func legacy(_ outline: [OutlineItem]) -> [Node] {
        outline.enumerated().map { i, topic in
            Node(id: String(i + 1), depth: 1, heading: topic.title, items: topic.points, children: [])
        }
    }
}

/// Metadata, synopsis, and appendices stay outside the numbered section hierarchy.
public struct MeetingNotes: Sendable {
    public let introduction: [String]
    public let sections: MeetingTree
    public let appendix: [String]

    public init(introduction: [String], sections: MeetingTree, appendix: [String]) {
        self.introduction = introduction.filter { !$0.isEmpty }
        self.sections = sections
        self.appendix = appendix.filter { !$0.isEmpty }
    }

    public var plainText: String {
        let blocks = sections.roots.map { root in
            root.descendants.flatMap { part -> [String] in
                let indent = String(repeating: "　", count: part.depth - 1)
                return [indent + SummaryMarkup.plain(part.heading)] +
                    part.items.map { indent + "• " + SummaryMarkup.plain($0) }
            }.joined(separator: "\n")
        }
        return (introduction + blocks + appendix).joined(separator: "\n\n")
    }
}

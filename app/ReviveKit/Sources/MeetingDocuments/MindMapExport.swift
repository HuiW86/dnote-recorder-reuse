import Foundation

/// A summary's outline (G1 大纲) as OPML, the outline format XMind, 幕布, MindNode and most
/// outliners import (features.md J1 思维导图). The recording title is the root, each topic a
/// branch, each point a leaf. Made on the phone; nothing is sent anywhere.
public enum MindMapExport {
    public static func opml(title: String, outline: [OutlineItem]) -> String {
        opml(title: title, tree: MeetingTree(outline: outline), numbered: false)
    }

    public static func opml(title: String, tree: MeetingTree, numbered: Bool = true) -> String {
        var lines = [
            #"<?xml version="1.0" encoding="UTF-8"?>"#,
            #"<opml version="2.0">"#,
            "  <head><title>\(escape(title))</title></head>",
            "  <body>",
            "    <outline text=\"\(escape(title))\">",
        ]
        func append(_ node: MeetingTree.Node) {
            let indent = String(repeating: "  ", count: node.depth + 2)
            let name = numbered ? node.label : SummaryMarkup.plain(node.heading)
            let tag = indent + "<outline text=\"\(escape(name))\""
            if node.items.isEmpty && node.children.isEmpty {
                lines.append(tag + "/>")
                return
            }
            lines.append(tag + ">")
            for item in node.items {
                lines.append(indent + "  <outline text=\"\(escape(SummaryMarkup.plain(item)))\"/>")
            }
            for child in node.children { append(child) }
            lines.append(indent + "</outline>")
        }
        for root in tree.roots { append(root) }
        lines += ["    </outline>", "  </body>", "</opml>"]
        return lines.joined(separator: "\n") + "\n"
    }

    /// XML attribute text: markup characters escaped, control characters other than tab and
    /// newline dropped (they are not allowed in XML 1.0).
    static func escape(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\n": out += "&#10;"
            case "\t": out += "&#9;"
            default:
                if scalar.value < 0x20 { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

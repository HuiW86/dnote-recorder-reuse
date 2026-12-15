import Foundation

public enum MeetingDOCX {
    public static func docx(title: String, body: String) -> Data {
        let paragraphs = body.components(separatedBy: .newlines).map { paragraph($0, .body) }
        return package(wrap([paragraph(title, .title)] + paragraphs))
    }

    package static func package(_ xml: String) -> Data {
        ZipArchive.stored([
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(relationships.utf8)),
            ("word/document.xml", Data(xml.utf8)),
        ])
    }

    package static func wrap(_ body: [String]) -> String {
        // A4 with 2 cm margins (twentieths of a point).
        let parts: [String] = [
            #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#,
            "\n",
            #"<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>"#,
            body.joined(),
            #"<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>"#,
            #"<w:pgMar w:top="1134" w:right="1134" w:bottom="1134" w:left="1134" w:header="567" w:footer="567" w:gutter="0"/>"#,
            "</w:sectPr></w:body></w:document>",
        ]
        return parts.joined()
    }

    static let contentTypes: String = [
        #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#,
        "\n",
        #"<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">"#,
        #"<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>"#,
        #"<Default Extension="xml" ContentType="application/xml"/>"#,
        #"<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>"#,
        "</Types>",
    ].joined()

    static let relationships: String = [
        #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>"#,
        "\n",
        #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">"#,
        #"<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>"#,
        "</Relationships>",
    ].joined()

    // MARK: Paragraphs

    package enum Style {
        /// `subheading`: a summary's sub-topic (子主题, 细分要点) under a `heading`.
        case title, heading, subheading, body, muted
    }

    package static func paragraph(_ text: String, _ style: Style) -> String {
        "<w:p>\(spacing(style))\(run(text, style))</w:p>"
    }

    /// A paragraph with its `**bold**` runs set bold (`SummaryMarkup.runs`).
    package static func paragraph(markup text: String, _ style: Style) -> String {
        "<w:p>\(spacing(style))\(SummaryMarkup.runs(text).map { run($0.text, style, bold: $0.bold) }.joined())</w:p>"
    }

    package static func spacing(_ style: Style) -> String {
        let before = switch style {
        case .heading: 240
        case .subheading: 120
        default: 0
        }
        return #"<w:pPr><w:spacing w:before="\#(before)" w:after="80"/></w:pPr>"#
    }

    /// One run; line breaks inside the text become `<w:br/>`.
    package static func run(_ text: String, _ style: Style, bold strong: Bool = false, link: Bool = false) -> String {
        let (halfPoints, emphasized, color): (Int, Bool, String) = switch style {
        case .title: (40, true, "1A1A1A")
        case .heading: (28, true, "1A1A1A")
        case .subheading: (24, true, "1A1A1A")
        case .body: (22, false, "1A1A1A")
        case .muted: (20, false, "737373")
        }
        let boldTag = emphasized || strong ? "<w:b/>" : ""
        let properties = #"<w:rPr>\#(boldTag)<w:color w:val="\#(link ? "12646A" : color)"/><w:sz w:val="\#(halfPoints)"/><w:szCs w:val="\#(halfPoints)"/></w:rPr>"#
        let lines: [String] = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { #"<w:t xml:space="preserve">\#(escape(String($0)))</w:t>"# }
        let joined = lines.joined(separator: "<w:br/>")
        return "<w:r>\(properties)\(joined)</w:r>"
    }

    /// XML text: markup characters escaped, control characters other than tab dropped.
    static func escape(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default:
                if scalar.value < 0x20, scalar != "\t" { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

#if canImport(CoreText)
import CoreGraphics
import CoreText
import Foundation

/// Paginated text document shared by the Mac and iPhone clients.
public enum MeetingPDF {
    /// A4 in points.
    public static let pageSize = CGSize(width: 595, height: 842)
    static let margin: CGFloat = 50

    public static func pdf(title: String, body: String) -> Data {
        let text = NSMutableAttributedString(attributedString: paragraph(title, .title))
        text.append(paragraph(body, .body))
        return render(text, title: title)
    }

    /// Pages `text` onto A4 until all of it is drawn.
    package static func render(_ text: NSAttributedString, title: String) -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: pageSize)
        let info: [CFString: Any] = [kCGPDFContextTitle: title, kCGPDFContextCreator: "闻笺"]
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary) else { return Data() }
        let framesetter = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        let frameRect = box.insetBy(dx: margin, dy: margin)
        var position = 0
        repeat {
            context.beginPDFPage(nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: position, length: 0),
                                                 CGPath(rect: frameRect, transform: nil), nil)
            CTFrameDraw(frame, context)
            context.endPDFPage()
            let shown = CTFrameGetVisibleStringRange(frame).length
            // A line taller than a page would never fit; stop rather than loop.
            guard shown > 0 else { break }
            position += shown
        } while position < text.length
        context.closePDF()
        return data as Data
    }

    // MARK: Styles

    package enum Style: Equatable {
        /// `subheading`: a summary's sub-topic (子主题, 细分要点) under a `heading`.
        case title, heading, subheading, body, muted
    }

    /// A whole paragraph in one style.
    package static func paragraph(_ string: String, _ style: Style) -> NSAttributedString {
        NSAttributedString(string: string + "\n",
                           attributes: fontAttributes(style).merging(paragraphAttributes(style)) { a, _ in a })
    }

    /// A whole paragraph with its `**bold**` runs drawn bold (`SummaryMarkup.runs`).
    package static func paragraph(markup string: String, _ style: Style) -> NSAttributedString {
        let line = NSMutableAttributedString()
        for part in SummaryMarkup.runs(string) {
            line.append(NSAttributedString(string: part.text, attributes: fontAttributes(style, bold: part.bold)))
        }
        line.append(NSAttributedString(string: "\n", attributes: fontAttributes(style)))
        line.addAttributes(paragraphAttributes(style), range: NSRange(location: 0, length: line.length))
        return line
    }

    /// Part of a paragraph; the caller sets the paragraph style over the whole line.
    package static func run(_ string: String, _ style: Style) -> NSAttributedString {
        NSAttributedString(string: string, attributes: fontAttributes(style))
    }

    private static func fontAttributes(_ style: Style, bold: Bool = false) -> [NSAttributedString.Key: Any] {
        let (size, emphasized, gray): (CGFloat, Bool, CGFloat) = switch style {
        case .title: (20, true, 0.1)
        case .heading: (14, true, 0.1)
        case .subheading: (12, true, 0.1)
        case .body: (11, false, 0.1)
        case .muted: (10, false, 0.45)
        }
        let font = CTFontCreateUIFontForLanguage(emphasized || bold ? .emphasizedSystem : .system, size, "zh-Hans" as CFString)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        return [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: gray, alpha: 1),
        ]
    }

    package static func paragraphAttributes(_ style: Style) -> [NSAttributedString.Key: Any] {
        var before: CGFloat = switch style {
        case .heading: 12
        case .subheading: 8
        default: 0
        }
        var after: CGFloat = 4
        var lineSpacing: CGFloat = 2
        let size = MemoryLayout<CGFloat>.size
        let paragraphStyle = withUnsafeBytes(of: &before) { b in
            withUnsafeBytes(of: &after) { a in
                withUnsafeBytes(of: &lineSpacing) { l in
                    let settings = [
                        CTParagraphStyleSetting(spec: .paragraphSpacingBefore, valueSize: size, value: b.baseAddress!),
                        CTParagraphStyleSetting(spec: .paragraphSpacing, valueSize: size, value: a.baseAddress!),
                        CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: size, value: l.baseAddress!),
                    ]
                    return CTParagraphStyleCreate(settings, settings.count)
                }
            }
        }
        return [NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle]
    }
}
#endif

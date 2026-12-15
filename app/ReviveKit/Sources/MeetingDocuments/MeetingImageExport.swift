#if canImport(CoreText)
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// File renderers are independent of window size, scroll position and display scale.
public enum MeetingImageExport {
    public enum Failure: LocalizedError {
        case unavailable, tooLarge
        public var errorDescription: String? {
            switch self {
            case .unavailable: "无法创建导出图片。"
            case .tooLarge: "这张思维导图超出了单张图片的大小限制。"
            }
        }
    }

    public static func pages(title: String, body: String) throws -> [Data] {
        let pdf = MeetingPDF.pdf(title: title, body: body)
        guard let source = CGDataProvider(data: pdf as CFData), let doc = CGPDFDocument(source),
              doc.numberOfPages > 0 else { throw Failure.unavailable }
        return try (1...doc.numberOfPages).map { index in
            try autoreleasepool {
                guard let page = doc.page(at: index) else { throw Failure.unavailable }
                return try png(size: MeetingPDF.pageSize, scale: 2) { context in
                    context.drawPDFPage(page)
                }
            }
        }
    }

    private struct Node {
        let frame: CTFramesetter
        var box: CGRect
        let depth: Int

        init(_ label: String, x: CGFloat, y: CGFloat, width: CGFloat, depth: Int) {
            self.depth = depth
            let size: CGFloat = depth == 0 ? 20 : 16
            let font = CTFontCreateUIFontForLanguage(depth < 2 ? .emphasizedSystem : .system, size, "zh-Hans" as CFString)
                ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let text = NSAttributedString(string: label, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            frame = CTFramesetterCreateWithAttributedString(text)
            let measured = CTFramesetterSuggestFrameSizeWithConstraints(frame, CFRange(), nil,
                CGSize(width: width - 24, height: .greatestFiniteMagnitude), nil)
            box = CGRect(x: x, y: y, width: width, height: max(44, ceil(measured.height) + 26))
        }
    }

    public static func mindMap(title: String, outline: [OutlineItem]) throws -> Data {
        try mindMap(title: title, tree: MeetingTree(outline: outline))
    }

    public static func mindMap(title: String, tree: MeetingTree) throws -> Data {
        var nodes = [Node(title, x: 24, y: 24, width: 212, depth: 0)]
        var edges: [(Int, Int)] = []
        var y: CGFloat = 24
        func place(_ topic: MeetingTree.Node, after parent: Int) {
            let index = nodes.count
            let x = nodes[parent].box.maxX + 44
            nodes.append(Node(topic.label, x: x, y: y, width: 228, depth: topic.depth))
            edges.append((parent, index))
            let start = y
            for point in topic.items {
                let leaf = Node(SummaryMarkup.label(point), x: x + 272, y: y, width: 348, depth: topic.depth + 1)
                edges.append((index, nodes.count))
                nodes.append(leaf)
                y = leaf.box.maxY + 10
            }
            for child in topic.children { place(child, after: index) }
            let height = max(nodes[index].box.height, y - start - 10)
            nodes[index].box.origin.y += (height - nodes[index].box.height) / 2
            y = start + height + 14
        }
        for root in tree.roots { place(root, after: 0) }
        y += 10
        let height = max(y, nodes[0].box.height + 48)
        nodes[0].box.origin.y = (height - nodes[0].box.height) / 2
        let width = (nodes.map { $0.box.maxX }.max() ?? 236) + 24
        let size = CGSize(width: width, height: height)
        let scale = min(2, sqrt(24_000_000 / (width * height)), 32767 / height)
        guard scale >= 1 else { throw Failure.tooLarge }
        return try png(size: size, scale: scale) { context in
            func box(_ node: Node) -> CGRect {
                CGRect(x: node.box.minX, y: height - node.box.maxY, width: node.box.width, height: node.box.height)
            }
            context.setStrokeColor(CGColor(gray: 0.55, alpha: 1))
            context.setLineWidth(1.5)
            for (from, to) in edges {
                let a = box(nodes[from]), b = box(nodes[to])
                let mid = (a.maxX + b.minX) / 2
                context.move(to: CGPoint(x: a.maxX, y: a.midY))
                context.addCurve(to: CGPoint(x: b.minX, y: b.midY),
                                 control1: CGPoint(x: mid, y: a.midY), control2: CGPoint(x: mid, y: b.midY))
                context.strokePath()
            }
            for node in nodes {
                let rect = box(node)
                let fill = [0.79, 0.87, 0.91, 0.94, 0.96][node.depth]
                context.setFillColor(CGColor(red: fill, green: min(1, fill + 0.035), blue: 0.98, alpha: 1))
                context.addPath(CGPath(roundedRect: rect, cornerWidth: 9, cornerHeight: 9, transform: nil))
                context.fillPath()
                context.setFillColor(CGColor(gray: 0.1, alpha: 1))
                let path = CGPath(rect: rect.insetBy(dx: 12, dy: 10), transform: nil)
                CTFrameDraw(CTFramesetterCreateFrame(node.frame, CFRange(), path, nil), context)
            }
        }
    }

    private static func png(size: CGSize, scale: CGFloat, draw: (CGContext) -> Void) throws -> Data {
        guard let context = CGContext(data: nil, width: Int(ceil(size.width * scale)),
            height: Int(ceil(size.height * scale)), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure.unavailable }
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        draw(context)
        let data = NSMutableData()
        guard let image = context.makeImage(), let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure.unavailable }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure.unavailable }
        return data as Data
    }
}
#endif

#if canImport(PDFKit)
import AppModel
import Foundation
import ImageIO
import Library
import PDFKit
import Testing

struct MeetingImageExportTests {
    @Test func selectedTextPaginatesAndRasterizesEveryPage() throws {
        let body = (1...100).map { "第\($0)段 小张讨论交付时间。" }.joined(separator: "\n")
        let pdf = try #require(PDFDocument(data: PDFExport.pdf(title: "选中的改写", body: body)))
        #expect(pdf.pageCount > 1)
        #expect(pdf.string?.contains("第100段") == true)
        let images = try MeetingImageExport.pages(title: "选中的改写", body: body)
        #expect(images.count == pdf.pageCount)
        for data in images {
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == 1190 && image.height == 1684)
        }
    }

    @Test func fullMapGrowsWithOffscreenLeaves() throws {
        func height(_ count: Int) throws -> Int {
            let topic = OutlineItem(title: "排期", points: (1...count).map { "里程碑\($0)" })
            let data = try MeetingImageExport.mindMap(title: "讨论结果", outline: [topic])
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            return image.height
        }
        #expect(try height(24) > height(1) * 8)
    }
}
#endif

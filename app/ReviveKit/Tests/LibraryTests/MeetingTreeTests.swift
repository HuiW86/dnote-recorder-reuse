import Foundation
import Library
import MeetingDocuments
import Testing

struct MeetingTreeTests {
    private var sections: [SummarySection] {
        [
            SummarySection(heading: "会议要点", items: ["**待确认**：周五是否开放报名"]),
            SummarySection(heading: "方案 & 依据", items: [], subsections: [
                SummarySection(heading: "材料", items: [], subsections: [
                    SummarySection(heading: "示例", items: ["**甲**：保留 <图例>"]),
                    SummarySection(heading: "示例", items: ["**乙**：仅为建议"]),
                ]),
            ]),
        ]
    }

    @Test func sameTreeForThreeLevelsWithDuplicateNamesAndAnOlderOutline() {
        let summary = Summary(recordingId: UUID(), scene: "meeting", title: "周会", summary: "讨论",
                              sections: sections, todos: [], tags: [], people: [],
                              outline: [OutlineItem(title: "旧大纲", points: [])], model: "fixture", createdAt: Date())
        let tree = summary.meetingTree
        #expect(tree.rows.map(\.id) == ["1", "2", "2.1", "2.1.1", "2.1.2"])
        #expect(tree.rows.map(\.depth) == [1, 1, 2, 3, 3])
        #expect(tree.roots[1].children[0].children[1].items == ["**乙**：仅为建议"])
        #expect(tree.rows.last?.label == "2.1.2  示例")
        #expect(MeetingTree.label("一、原题", number: "1") == "一、原题")
        #expect(MeetingTree.label("1.2  原题", number: "1.2") == "1.2  原题")
        #expect(MeetingTree.label("3D 打印", number: "2") == "2  3D 打印")
        #expect(summary.outline.first?.title == "旧大纲")
    }

    @Test func opmlHasNestedHeadingsAndCompleteEditablePoints() {
        let xml = MindMapExport.opml(title: "A & B", tree: MeetingTree(sections: sections))
        #expect(xml.contains(#"          <outline text="2.1.1  示例">"#))
        #expect(xml.contains(#"            <outline text="甲：保留 &lt;图例&gt;"/>"#))
        #expect(!xml.contains("**"))
        #if canImport(Darwin)
        #expect(XMLParser(data: Data(xml.utf8)).parse())
        #endif
    }

    @Test func wordLinksEachHeadingToExactlyOneBookmarkAndLeavesOtherExportsAlone() {
        let tree = MeetingTree(sections: sections)
        let notes = MeetingNotes(introduction: ["概要"], sections: tree, appendix: ["☐ 待办"])
        let xml = String(decoding: MeetingDOCX.docx(title: "测试", notes: notes), as: UTF8.self)
        let pages = xml.components(separatedBy: #"<w:br w:type="page"/>"#)
        #expect(pages.count == 2)
        for row in tree.rows {
            let name = "section_" + row.id.replacingOccurrences(of: ".", with: "_")
            #expect(pages.first?.components(separatedBy: "w:anchor=\"\(name)\"").count == 2)
            #expect(pages.last?.components(separatedBy: "w:name=\"\(name)\"").count == 2)
            #expect(pages.last?.contains("w:outlineLvl w:val=\"\(row.depth - 1)\"") == true)
        }
        #expect(pages.last?.contains("保留 &lt;图例&gt;") == true)
        #expect(pages.last?.contains("☐ 待办") == true)
        let plain = MeetingDOCX.docx(title: "文字稿", body: "一段话")
        #expect(!String(decoding: plain, as: UTF8.self).contains("bookmarkStart"))
    }

    @Test func offlineHTMLHasLocalTargetsAndEscapesEveryField() {
        let tree = MeetingTree(sections: sections + [
            SummarySection(heading: "<img src=x>", items: ["**<script>**：</p>"])
        ])
        let html = MindMapExport.html(title: "</title><script>", tree: tree)
        #expect(html.contains("<details open>"))
        #expect(html.contains("default-src 'none'"))
        #expect(!html.contains("<script>") && !html.contains("<img"))
        #expect(html.contains("<strong>&lt;script&gt;</strong>：&lt;/p&gt;"))
        for node in tree.rows {
            #expect(html.components(separatedBy: "href=\"#s\(node.id)\"").count == 2)
            #expect(html.components(separatedBy: "id=\"s\(node.id)\"").count == 2)
        }
    }

    @Test func historicalAndEmptyNotesNeedNoNewGeneration() {
        let blank = [SummarySection(heading: "空", items: ["  "])]
        let outline = [OutlineItem(title: "话题", points: ["说明"])]
        #expect(MeetingTree(sections: blank, fallback: outline).roots.first?.heading == "话题")
        let empty = MeetingTree(sections: blank)
        #expect(empty.roots.isEmpty)
        let notes = MeetingNotes(introduction: ["摘要"], sections: empty, appendix: [])
        let xml = String(decoding: MeetingDOCX.docx(title: "短记", notes: notes), as: UTF8.self)
        #expect(!xml.contains("w:type=\"page\""))
        #expect(xml.contains("摘要"))
    }

    #if canImport(CoreText)
    @Test func threeLevelMapAlsoRendersAsAPNG() throws {
        let data = try MeetingImageExport.mindMap(title: "测试", tree: MeetingTree(sections: sections))
        #expect(data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
    }
    #endif
}

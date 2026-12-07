import Foundation
import Testing
@testable import Library
import MeetingDocuments

/// Summary blocks with sub-topics (栏目 → 子主题 → 细分要点), and rows written before them.
struct SummarySectionTests {
    @Test func rowWithoutSubsectionsStillReads() throws {
        let old = Data(#"[{"heading":"结论与决定","items":["周三上线"]}]"#.utf8)
        let sections = try JSONDecoder().decode([SummarySection].self, from: old)
        #expect(sections == [SummarySection(heading: "结论与决定", items: ["周三上线"])])
        #expect(sections[0].subsections.isEmpty)
    }

    @Test func flatBlockIsWrittenAsBefore() throws {
        let data = try JSONEncoder().encode(SummarySection(heading: "要点", items: ["一"]))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["subsections"] == nil)
        #expect(Set(object.keys) == ["heading", "items"])
    }

    @Test func nestedBlockRoundTrips() throws {
        let section = SummarySection(heading: "讨论要点", items: [], subsections: [
            SummarySection(heading: "排期", items: ["周三上线"], subsections: [SummarySection(heading: "灰度", items: ["先放三天"])]),
            SummarySection(heading: "预算", items: ["不超过五万"]),
        ])
        let back = try JSONDecoder().decode(SummarySection.self, from: JSONEncoder().encode(section))
        #expect(back == section)
        #expect(!back.isEmpty)
        #expect(back.allLines == ["排期", "周三上线", "灰度", "先放三天", "预算", "不超过五万"])
    }

    @Test func storedJSONDeeperThanThreeLevelsIsNotRead() throws {
        // Four levels, then one more: only the first three are read.
        let json = #"{"heading":"一","items":["a"],"subsections":[{"heading":"二","items":["b"],"subsections":[{"heading":"三","items":["c"],"subsections":[{"heading":"四","items":["d"],"subsections":[{"heading":"五","items":["e"]}]}]}]}]}"#
        let section = try JSONDecoder().decode(SummarySection.self, from: Data(json.utf8))
        let third = try #require(section.subsections.first?.subsections.first)
        #expect(third.heading == "三" && third.items == ["c"])
        #expect(third.subsections.isEmpty)
    }

    @Test func limitedFoldsTheFourthLevelIntoTheThird() {
        let deep = SummarySection(heading: "一", items: [], subsections: [
            SummarySection(heading: "二", items: [], subsections: [
                SummarySection(heading: "三", items: ["c"], subsections: [
                    SummarySection(heading: "四", items: ["d"], subsections: [SummarySection(heading: "五", items: ["e"])]),
                    SummarySection(heading: "空", items: []),
                ]),
            ]),
        ])
        let third = deep.limited().subsections[0].subsections[0]
        #expect(third.subsections.isEmpty)
        #expect(third.items == ["c", "四：d", "四：五", "四：e", "空"])
    }

    @Test func walkVisitsDepthFirstWithLevels() {
        let section = SummarySection(heading: "一", items: [], subsections: [
            SummarySection(heading: "二", items: [], subsections: [SummarySection(heading: "三", items: [])]),
            SummarySection(heading: "二b", items: []),
        ])
        var seen: [String] = []
        section.walk { part, level in seen.append("\(level)\(part.heading)") }
        #expect(seen == ["1一", "2二", "3三", "2二b"])
    }

    @Test func mindMapTakesChaptersAndSubTopicsWhenThereIsNoOutline() {
        let summary = Summary(recordingId: UUID(), scene: "meeting", title: "T", summary: "S",
                              sections: [SummarySection(heading: "讨论", items: ["总的"], subsections: [
                                  SummarySection(heading: "排期", items: ["周三"]),
                              ])],
                              todos: [], tags: [], people: [], model: "m", createdAt: Date())
        #expect(summary.mindMapTopics == [OutlineItem(title: "讨论", points: ["总的", "排期"])])
    }

    /// The prompt leaves the outline out once sections are split by topic: chapters become
    /// branches, each point is named by its bold lead, and no `**` reaches the map.
    @Test func mindMapFromTopicChaptersUsesBoldLeads() {
        let summary = Summary(recordingId: UUID(), scene: "meeting", title: "T", summary: "S", sections: [
            SummarySection(heading: "产品架构与技术方向", items: [], subsections: [
                SummarySection(heading: "端侧模型", items: ["**推理延迟**：目标压到 200 毫秒以内。"]),
                SummarySection(heading: "**数据闭环**", items: ["**回流机制**：用户纠错回流训练。"]),
            ]),
            SummarySection(heading: "市场定位与商业合作模式", items: [
                "**渠道节奏**：先在华东跑通，再评估扩张。",
                "**价格与账期：** 对方希望账期 90 天。",
                "没有加粗的旧要点",
                "**半截加粗要点",
            ]),
        ], todos: [], tags: [], people: [], model: "m", createdAt: Date())
        #expect(summary.mindMapTopics == [
            OutlineItem(title: "产品架构与技术方向", points: ["端侧模型", "数据闭环"]),
            OutlineItem(title: "市场定位与商业合作模式", points: ["渠道节奏", "价格与账期", "没有加粗的旧要点", "半截加粗要点"]),
        ])
    }

    @Test func mindMapKeepsTheRepliesOutlineWithoutMarkers() {
        let summary = Summary(recordingId: UUID(), scene: "call", title: "T", summary: "S",
                              sections: [SummarySection(heading: "来电目的", items: ["**续约**：确认续约"])],
                              todos: [], tags: [], people: [],
                              outline: [OutlineItem(title: "**续约**", points: ["**时间**：下周一"])],
                              model: "m", createdAt: Date())
        #expect(summary.mindMapTopics == [OutlineItem(title: "续约", points: ["时间：下周一"])])
    }
}

import Foundation
import Testing
@testable import Library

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

    @Test func mindMapUsesEveryLevel() {
        let summary = Summary(recordingId: UUID(), scene: "meeting", title: "T", summary: "S",
                              sections: [SummarySection(heading: "讨论", items: ["总的"], subsections: [
                                  SummarySection(heading: "排期", items: ["周三"]),
                              ])],
                              todos: [], tags: [], people: [], model: "m", createdAt: Date())
        #expect(summary.mindMapTopics.map(\.title) == ["讨论"])
        #expect(summary.mindMapTopics.first?.points == ["总的", "排期", "周三"])
    }
}

import Foundation
import MeetingDocuments
import Testing
@testable import RevivePodApp

@MainActor
struct NotesBriefTests {
    private func brief(_ items: [String]) -> NotesBrief {
        NotesBrief(tree: MeetingTree(sections: [NoteSection(heading: "讨论", items: items)]), mode: .business)
    }

    @Test func sameTreeAndDistinctPaths() {
        var recording = Recording(id: 279, size: 0, date: nil, duration: 0)
        let branch = NoteSection(heading: "评估", items: ["报价待定"], subsections: [
            NoteSection(heading: "对比", items: ["甲延迟 8 ms", "乙未测"]),
        ])
        recording.sections = [NoteSection(heading: "会议", items: [], subsections: [branch, branch])]
        let tree = recording.meetingTree
        for mode in [NotesBrief.Mode.business, .technical] {
            let groups = NotesBrief(tree: tree, mode: mode).groups
            let all = groups.flatMap(\.points)
            #expect(all.map(\.text).sorted() == tree.rows.flatMap(\.items).sorted())
            #expect(Set(all.map(\.id)).count == 6)
            #expect(all.contains { $0.path == "1.2.1  会议 › 评估 › 对比" })
            let focus = groups.first { $0.id == .focus }?.points.map(\.text)
            #expect(focus == (mode == .business ? ["报价待定", "报价待定"] : ["甲延迟 8 ms", "乙未测", "甲延迟 8 ms", "乙未测"]))
        }
    }

    @Test func noInventedDates() {
        #expect(brief(["明天交付", "周五", "3月2日", "2027-02-29", "2026年13月1日"]).timeline.isEmpty)
        let rows = brief(["2028年2月29日复盘", "建议 2027-09-02 验收", "日期待定"]).timeline
        #expect(rows.map(\.text) == ["建议 2027-09-02 验收", "2028年2月29日复盘"])
    }

    @Test func noPromotedSuggestions() {
        let groups = brief(["建议承诺交付", "承诺：建议先试用", "尚未承诺", "承诺：待确认", "**承诺**：提供样本"]).groups
        #expect(groups.first { $0.id == .commitments }?.points.map(\.text) == ["承诺：提供样本"])
        #expect(groups.first { $0.id == .proposals }?.points.count == 2)
    }

    @Test func legacyAndEmpty() throws {
        let old = try JSONDecoder().decode([NoteSection].self, from: Data(#"[{"heading":"旧版","items":["保留原句"]}]"#.utf8))
        let groups = NotesBrief(tree: MeetingTree(sections: old), mode: .technical).groups
        #expect(groups.first?.points.first?.text == "保留原句")
        #expect(brief([" "]).groups.isEmpty)
    }
}

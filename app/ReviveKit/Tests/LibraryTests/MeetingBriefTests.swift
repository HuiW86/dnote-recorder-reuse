import Foundation
import Library
import MeetingDocuments
import Testing

struct MeetingBriefTests {
    private func brief(_ items: [String]) -> MeetingBrief {
        MeetingBrief(tree: MeetingTree(sections: [SummarySection(heading: "讨论", items: items)]), mode: .business)
    }

    @Test func sameTreeAndDistinctPaths() {
        let branch = SummarySection(heading: "评估", items: ["报价待定"], subsections: [
            SummarySection(heading: "对比", items: ["甲延迟 8 ms", "乙未测"]),
        ])
        let sections = [SummarySection(heading: "会议", items: [], subsections: [branch, branch])]
        let tree = MeetingTree(sections: sections)
        for mode in [MeetingBrief.Mode.business, .technical] {
            let groups = MeetingBrief(tree: tree, mode: mode).groups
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
        #expect(groups.first { $0.id == .commitments }?.points.map(\.text) == ["**承诺**：提供样本"])
        #expect(groups.first { $0.id == .proposals }?.points.count == 2)
    }

    @Test func legacyAndEmpty() throws {
        let old = try JSONDecoder().decode([SummarySection].self, from: Data(#"[{"heading":"旧版","items":["保留原句"]}]"#.utf8))
        let groups = MeetingBrief(tree: MeetingTree(sections: old), mode: .technical).groups
        #expect(groups.first?.points.first?.text == "保留原句")
        #expect(brief([" "]).groups.isEmpty)
    }
}

struct SummarySourcesTests {
    @Test func requiresAudioAndReliableTiming() {
        let id = UUID()
        var recording = Recording(id: id, deviceId: nil, source: .phone, cardFileName: nil, cardFileSize: nil,
                                  startedAt: Date(), durationMs: 9000, audioPath: "fixture.m4a", audioSha256: "",
                                  title: "", createdAt: Date(), updatedAt: Date())
        let summary = Summary(recordingId: id, scene: "meeting", title: "", summary: "", sections: [],
                              todos: [], tags: [], people: [], model: "demo", createdAt: Date())
        func playable(_ engine: String, _ start: Int) -> Bool {
            let transcript = Transcript(recordingId: id, engine: engine, language: "zh",
                                        segments: [.init(startMs: start, text: "这是一句虚构的原文。")], createdAt: Date())
            return SummarySources(summary: summary, transcript: transcript)?.playableLine(0, recording: recording) != nil
        }
        #expect(playable("on-device", 1000))
        #expect(!playable("on-device", -1))
        #expect(!playable("on-device", 9000))
        #expect(!playable("cloud", 1000))
        #expect(!playable(TextImport.engine, 0))
        recording.audioPath = ""
        #expect(!playable("on-device", 1000))
    }

    @Test func onlyUniqueWholeCurrentLines() throws {
        let line = "小星确认周五交付样件。"
        let point = "**小星**确认周五交付样件。"
        let index = MeetingSources(lines: ["好。", line, "周五见！！！"])
        #expect(index.line(for: point) == 1)
        for text in ["好。", "周五见！！！", "确认周五交付样件。", "小星同意周五交付样件。"] {
            #expect(index.line(for: text) == nil)
        }
        #expect(MeetingSources(lines: [line, " " + line, line]).line(for: point) == nil)
        let id = UUID()
        var summary = Summary(recordingId: id, scene: "meeting", title: "", summary: "", sections: [],
                              todos: [], tags: [], people: [], model: "demo", createdAt: Date())
        var transcript = Transcript(recordingId: id, engine: "demo", language: "zh",
                                    segments: [.init(startMs: 0, text: line)], createdAt: Date())
        let source = try #require(SummarySources(summary: summary, transcript: transcript))
        #expect(source.isCurrent(summary: summary, transcript: transcript))
        transcript.generation += 1
        #expect(!source.isCurrent(summary: summary, transcript: transcript))
        transcript.generation -= 1
        transcript.originalSegments = transcript.segments
        transcript.segments[0].text = "小星取消周五交付样件。"
        #expect(!source.isCurrent(summary: summary, transcript: transcript))
        #expect(SummarySources(summary: summary, transcript: transcript)?.index.line(for: point) == nil)
        summary.id = UUID()
        #expect(!source.isCurrent(summary: summary, transcript: source.transcript))
        transcript.recordingId = UUID()
        #expect(SummarySources(summary: summary, transcript: transcript) == nil)
    }
}

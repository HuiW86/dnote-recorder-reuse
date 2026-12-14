import Foundation
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X32 (T-M4-27) on the Mac: what 问知识库 finds before anything is sent.
struct AskPassagesTests {
    private func recording(_ id: UInt32, _ title: String, summary: String? = nil,
                           lines: [(TimeInterval, String)] = []) -> RevivePodApp.Recording {
        var r = RevivePodApp.Recording(id: id, size: 1, date: Date(timeIntervalSince1970: 1_800_000_000), duration: 600)
        r.title = title
        r.summary = summary
        r.segments = lines.map { Segment(start: $0.0, text: $0.1) }
        return r
    }

    @Test func findsTheSentenceWithItsTime() {
        let meeting = recording(2, "周会", lines: [(0, "开会。"), (5, String(repeating: "闲聊", count: 90)), (90, "预算定在十万。")])
        let idea = recording(1, "灵感", summary: "做一期播客")
        let found = AskPassages.find("预算是多少？", in: [meeting, idea])
        #expect(found.map(\.start) == [90])
        #expect(found.first?.text == "预算定在十万。")
        #expect(AskPassages.material(found).hasPrefix("[1]《周会》（"))
        #expect(AskPassages.material(found).contains("01:30 原话）\n预算定在十万。"))
    }

    @Test func oneRecordingCannotFillTheList() {
        let lines = (0..<20).map { (TimeInterval($0 * 60), "上线计划第\($0)条" + String(repeating: "。", count: 160)) }
        let found = AskPassages.find("上线", in: [recording(2, "长会", lines: lines), recording(1, "短会", lines: [(0, "上线在周三。")])])
        #expect(found.filter { $0.recordingID == 2 }.count == AskPassages.perRecording)
        #expect(found.contains { $0.recordingID == 1 })
        #expect(AskPending(question: "上线", passages: found).recordingCount == 2)
    }

    @Test func generalQuestionsBringTheNewestSummaries() {
        let found = AskPassages.find("最近怎么样", in: [recording(2, "周会", summary: "定了排期"), recording(1, "访谈", summary: "聊了产品")])
        #expect(found.map(\.text) == ["定了排期", "聊了产品"])
        #expect(found.allSatisfy { $0.start == nil })
    }

    @Test func citationsDropNumbersThatNameNothing() {
        #expect(AskPassages.citations(in: "周三上线 [2][9]，另见 [1，2]。", count: 3) == [2, 1])
        #expect(AskPassages.clock(3723) == "1:02:03")
    }
}

import AppModel
import Assistant
import Foundation
import Library
import Testing

/// features.md X32 (T-M4-27): what 全库问答 finds on the phone before anything is sent.
struct PassageSearchTests {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func recording(_ title: String, hoursAgo: Double, trashed: Bool = false) -> Recording {
        var r = Recording(deviceId: nil, source: .phone, cardFileName: nil, cardFileSize: nil,
                          startedAt: start.addingTimeInterval(-hoursAgo * 3600), durationMs: 600_000,
                          audioPath: "audio/x.m4a", audioSha256: "", title: title, createdAt: start, updatedAt: start)
        r.trashedAt = trashed ? start : nil
        return r
    }

    private func transcript(_ r: Recording, _ lines: [(Int, String)]) -> Transcript {
        Transcript(recordingId: r.id, engine: "on-device", language: "zh-CN",
                   segments: lines.map { TranscriptSegment(startMs: $0.0, text: $0.1) }, createdAt: start)
    }

    private func summary(_ r: Recording, _ text: String) -> Summary {
        Summary(recordingId: r.id, scene: "meeting", title: r.title, summary: text, sections: [], todos: [],
                tags: [], people: [], model: "m", createdAt: start)
    }

    @Test func findsMatchingSentencesWithTheirTimeAndLeavesTheRest() {
        let meeting = recording("周会", hoursAgo: 1)
        let idea = recording("灵感", hoursAgo: 2)
        let deleted = recording("草稿", hoursAgo: 0, trashed: true)
        let found = PassageSearch.find(
            "预算是多少？",
            recordings: [meeting, idea, deleted],
            transcripts: [
                transcript(meeting, [(0, "开会。"), (5_000, String(repeating: "闲聊", count: 90)),
                                     (90_000, "预算定在十万。")]),
                transcript(idea, [(0, "做一期播客。")]),
                transcript(deleted, [(0, "预算草稿。")]),
            ],
            summaries: [summary(idea, "选题")])
        // The long chat closes the first window; the budget sentence starts its own at 1:30.
        #expect(found.passages.map(\.startMs) == [90_000])
        #expect(found.passages.first?.text == "预算定在十万。")
        #expect(found.passages.first?.label == "周会")
        #expect(found.recordingCount == 1)
    }

    @Test func oneRecordingCannotFillTheList() {
        let long = recording("长会", hoursAgo: 1)
        let other = recording("短会", hoursAgo: 2)
        let lines = (0..<20).map { ($0 * 60_000, "上线计划第\($0)条" + String(repeating: "。", count: 160)) }
        let found = PassageSearch.find("上线", recordings: [long, other],
                                       transcripts: [transcript(long, lines), transcript(other, [(0, "上线在周三。")])],
                                       summaries: [])
        #expect(found.passages.filter { $0.recordingId == long.id }.count == PassageSearch.perRecording)
        #expect(found.passages.contains { $0.recordingId == other.id })
        #expect(found.recordingCount == 2)
    }

    @Test func nothingMatchingFallsBackToTheNewestSummaries() {
        let newer = recording("周会", hoursAgo: 1)
        let older = recording("访谈", hoursAgo: 5)
        let found = PassageSearch.find("最近怎么样", recordings: [older, newer], transcripts: [],
                                       summaries: [summary(older, "聊了产品"), summary(newer, "定了排期")])
        #expect(found.passages.map(\.text) == ["定了排期", "聊了产品"])
        #expect(found.passages.allSatisfy { $0.startMs == nil })
    }

    @Test func emptyLibraryFindsNothing() {
        #expect(PassageSearch.find("预算", recordings: [], transcripts: [], summaries: []).passages.isEmpty)
    }
}

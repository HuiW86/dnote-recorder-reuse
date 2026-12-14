import Foundation
import Library
import Testing
@testable import Assistant

/// 章节速览 (features.md X27, #219): what is sent and how the reply is read.
struct ChapterMakerTests {
    private let segments = (0..<10).map { TranscriptSegment(startMs: $0 * 1000, text: "第\($0 + 1)句。") }

    @Test func shortTranscriptsGoLineByLine() {
        let message = ChapterMaker.userMessage(["开会。", "说排期。", "散会。"])
        #expect(message == "[1] 开会。\n[2] 说排期。\n[3] 散会。")
    }

    /// A long transcript is sent in groups under their first line's number, within the budget.
    @Test func longTranscriptsAreGrouped() {
        let lines = (0..<1500).map { "这是第\($0 + 1)句，内容比较长，用来凑够字数的一句话。" }
        let message = ChapterMaker.userMessage(lines)
        let entries = message.split(separator: "\n")
        #expect(entries.count <= ChapterMaker.maxEntries)
        #expect(entries.first?.hasPrefix("[1] ") == true)
        #expect(entries.dropFirst().first?.hasPrefix("[4] ") == true)
        #expect(message.count <= ChapterMaker.textBudget + entries.count * 8)
    }

    @Test func readsChaptersInOrderWithTheirTimes() {
        let reply = """
            好的：{"chapters": [
              {"start": 6, "title": " 定排期 ", "summary": "周三上线。"},
              {"start": 1, "title": "开场", "summary": "介绍议题。"},
              {"start": "8", "title": "分工", "summary": ""}
            ]}
            """
        let chapters = ChapterMaker.parse(reply, segments: segments)
        #expect(chapters.map(\.segmentIndex) == [0, 5, 7])
        #expect(chapters.map(\.startMs) == [0, 5000, 7000])
        #expect(chapters.map(\.title) == ["开场", "定排期", "分工"])
        #expect(chapters[1].summary == "周三上线。")
    }

    @Test func dropsBadEntriesAndStartsAtTheTop() {
        let reply = #"{"chapters": [{"start": 0, "title": "零"}, {"start": 11, "title": "越界"}, {"start": 3, "title": ""},"#
            + #" {"start": 4, "title": "第一章"}, {"start": 4, "title": "重复"}, "坏的"]}"#
        let chapters = ChapterMaker.parse(reply, segments: segments)
        // Only line 4 survives; it becomes the first chapter, moved to the first line.
        #expect(chapters == [RecordingChapter(segmentIndex: 0, startMs: 0, title: "第一章", summary: "")])
    }

    @Test func capsLengthsAndCount() {
        let long = String(repeating: "长", count: 300)
        let many = (1...30).map { #"{"start": \#($0), "title": "\#(long)", "summary": "\#(long)"}"# }
        let lines = (0..<40).map { TranscriptSegment(startMs: $0, text: "句") }
        let chapters = ChapterMaker.parse(#"{"chapters": [\#(many.joined(separator: ","))]}"#, segments: lines)
        #expect(chapters.count == ChapterMaker.maxChapters)
        #expect(chapters.allSatisfy { $0.title.count == ChapterMaker.titleLimit && $0.summary.count == ChapterMaker.summaryLimit })
    }

    @Test func unreadableRepliesGiveNothing() {
        #expect(ChapterMaker.parse("没有 JSON", segments: segments).isEmpty)
        #expect(ChapterMaker.parse(#"{"chapters": "x"}"#, segments: segments).isEmpty)
        #expect(ChapterMaker.parse(#"{"chapters": [{"start": 1, "title": "t"}]}"#, segments: []).isEmpty)
    }
}

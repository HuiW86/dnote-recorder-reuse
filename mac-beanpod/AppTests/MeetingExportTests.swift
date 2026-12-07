import Foundation
import Testing
@testable import RevivePodApp

@MainActor
struct MeetingExportTests {
    @Test func jointAnalysisAndHistoricalMeeting() throws {
        let reply = #"{"title":"周会","summary":"确认发布","sections":[{"heading":"发布决定","items":["周五发布"]}],"outline":[{"title":"发布","points":["周五上线"]}]}"#
        let analysis = try Analyzer.parse(reply, fixedScene: nil, source: "fixture")
        var recording = Recording(id: 194, size: 0, date: nil, duration: 100)
        recording.title = analysis.title
        recording.sections = analysis.sections
        recording.summary = analysis.summary
        recording.outline = analysis.outline
        let data = try JSONEncoder().encode(recording)
        let saved = try JSONDecoder().decode(Recording.self, from: data)
        #expect(saved.meetingOutline == analysis.outline)
        #expect(saved.meetingOutline.first?.points == ["周五上线"])
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "outline")
        let old = try JSONDecoder().decode(Recording.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.meetingOutline.first?.title == "发布决定")
        #expect(old.meetingOutline.first?.points == ["周五发布"])
    }

    @Test func historicalSummaryWithoutTranscriptIsVisibleAndProducesAnOfflineMap() {
        var old = Recording(id: 0, size: 0, date: nil, duration: 10)
        old.summary = "发布还需验收"
        #expect(old.hasMeetingContent)
        #expect(old.meetingOutline.first?.points == ["发布还需验收"])
    }

    @Test func silentRecordingHasNoMindMap() {
        var empty = Recording(id: 0, size: 0, date: nil, duration: 10)
        empty.transcript = "  "
        empty.summary = "这条录音里没有识别到说话内容。"
        #expect(empty.meetingOutline.isEmpty)
    }

    @Test func transcriptExportKeepsSpeakersTimesAndOriginalOrder() {
        var recording = Recording(id: 10, size: 0, date: nil, duration: 70)
        recording.transcript = "只有一段"
        #expect(recording.transcriptExportBody == "只有一段")
        recording.speakers = ["甲", "乙"]
        recording.segments = [Segment(start: 0, text: "开始", speaker: 0), Segment(start: 60, text: "结束", speaker: 1)]
        #expect(recording.transcriptExportBody == "\(clock(0))  甲  开始\n\n\(clock(60))  乙  结束")
    }

    @Test func paginatedImagesKeepExistingFilesAndOrder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try BeanStore.writeMeetingPages([Data([1]), Data([2])], to: directory, name: "纪要")
        try BeanStore.writeMeetingPages([Data([3])], to: directory, name: "纪要")
        #expect(try Data(contentsOf: directory.appendingPathComponent("纪要/0002.png")) == Data([2]))
        #expect(try Data(contentsOf: directory.appendingPathComponent("纪要 (2)/0001.png")) == Data([3]))
    }
}

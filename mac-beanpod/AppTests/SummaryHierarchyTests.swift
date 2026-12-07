import Foundation
import Testing
@testable import RevivePodApp

/// 多级纪要（栏目 → 子主题 → 细分要点）、流式回答、润色单独一步。
@MainActor
struct SummaryHierarchyTests {
    private let nested = #"{"summary":"S","sections":[{"heading":"讨论要点","items":[],"subsections":[{"heading":"排期","items":["周三上线"],"subsections":[{"heading":"灰度","items":["先放三天"],"subsections":[{"heading":"范围","items":["内测"]}]}]},{"heading":"空的","items":[" "]}]},{"heading":"空栏","items":[],"subsections":[{"heading":"也空","items":[]}]}]}"#

    @Test func readsThreeLevelsAndFoldsTheFourth() throws {
        let analysis = try Analyzer.parse(nested, fixedScene: nil, source: "fixture")
        #expect(analysis.sections == [
            NoteSection(heading: "讨论要点", items: [], subsections: [
                NoteSection(heading: "排期", items: ["周三上线"], subsections: [
                    NoteSection(heading: "灰度", items: ["先放三天", "范围：内测"]),
                ]),
            ]),
        ])
    }

    @Test func oldRecordingsReadAndFlatSectionsWriteAsBefore() throws {
        let old = try JSONDecoder().decode([NoteSection].self, from: Data(#"[{"heading":"决定","items":["周五发布"]}]"#.utf8))
        #expect(old == [NoteSection(heading: "决定", items: ["周五发布"])])
        let written = String(decoding: try JSONEncoder().encode(old), as: UTF8.self)
        #expect(!written.contains("subsections"))
    }

    @Test func exportsSearchAndMindMapKeepEveryLevel() throws {
        var recording = Recording(id: 196, size: 0, date: nil, duration: 100)
        recording.summary = "S"
        recording.sections = try Analyzer.parse(nested, fixedScene: nil, source: "fixture").sections
        let body = recording.notesExportBody
        #expect(body.contains("讨论要点\n　排期\n　• 周三上线\n　　灰度\n　　• 先放三天\n　　• 范围：内测"))
        #expect(recording.meetingOutline.first?.points == ["排期", "周三上线", "灰度", "先放三天", "范围：内测"])
    }

    @Test func streamReaderTakesDeltasAndPlainReplies() throws {
        var reader = SSEReader()
        #expect(try reader.feed(": keep-alive") == false)
        #expect(try reader.feed(#"data: {"choices":[{"delta":{"content":"你"}}]}"#))
        #expect(try reader.feed(#"data: {"choices":[{"delta":{"content":"好"},"finish_reason":"stop"}]}"#))
        #expect(try reader.finish() == "你好")

        var plain = SSEReader()
        _ = try plain.feed(#"{"choices":[{"message":{"content":"整段"}}]}"#)
        #expect(try plain.finish() == "整段")

        var cut = SSEReader()
        _ = try cut.feed(#"data: {"choices":[{"delta":{"content":"半"}}]}"#)
        #expect(throws: AnalyzerError.self) { try cut.finish() }
    }

    @Test func polishingIsItsOwnStageWithBatches() {
        #expect(Analyzer.polishBatches(0) == 0)
        #expect(Analyzer.polishBatches(30) == 1)
        #expect(Analyzer.polishBatches(31) == 2)
        #expect(Analyzer.polishWidth(LLMConfig(baseURL: "", model: "", key: "")) == 3)
        #expect(Analyzer.polishWidth(LLMConfig(baseURL: "", model: "", key: "", builtIn: true)) == 1)
        #expect(BeanStore.Stage.polishing(done: 1, total: 4).kind != BeanStore.Stage.analyzing.kind)
    }
}

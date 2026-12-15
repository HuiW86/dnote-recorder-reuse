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
        #expect(recording.meetingTree.rows.map(\.id) == ["1", "1.1", "1.1.1"])
        #expect(recording.meetingNotes.sections == recording.meetingTree)
        #expect(recording.meetingTree.rows.last?.items == ["先放三天", "范围：内测"])
        let body = recording.notesExportBody
        #expect(body.contains("讨论要点\n　排期\n　• 周三上线\n　　灰度\n　　• 先放三天\n　　• 范围：内测"))
        // 没有 outline 时思维导图从章节派生：一章一个分支，下面是子主题
        #expect(recording.meetingOutline.map(\.title) == ["讨论要点"])
        #expect(recording.meetingOutline.first?.points == ["排期"])
    }

    /// 长会议按议题分章、要点带加粗关键词：导图取关键词，导出的纯文本里没有星号，待办的事项加粗。
    @Test func topicChaptersDriveTheMindMapAndExportsWithoutMarkers() throws {
        let reply = #"{"summary":"S","sections":[{"heading":"市场定位与商业合作模式","items":["**渠道节奏**：先在华东跑通，再评估扩张。"],"subsections":[{"heading":"账期","items":["**价格与账期**：对方希望 90 天。"]}]}],"todos":["整理试点名单 — 市场部：周一前提交"],"outline":[]}"#
        var recording = Recording(id: 198, size: 0, date: nil, duration: 6_600)
        let analysis = try Analyzer.parse(reply, fixedScene: .meeting, source: "fixture")
        recording.summary = analysis.summary
        recording.sections = analysis.sections
        recording.todos = analysis.todos.map { Todo(text: $0) }
        #expect(recording.meetingOutline.map(\.title) == ["市场定位与商业合作模式"])
        #expect(recording.meetingOutline.first?.points == ["渠道节奏", "账期"])
        let body = recording.notesExportBody
        #expect(!body.contains("**"))
        #expect(body.contains("• 渠道节奏：先在华东跑通，再评估扩张。"))
        #expect(body.contains("☐ 整理试点名单 — 市场部：周一前提交"))
    }

    /// Mac 版和 iPhone 版用同一套分章、写法和待办要求
    @Test func promptSharesTheWritingRulesWithTheIPhoneApp() {
        let long = Analyzer.systemPrompt(profession: .general, fixedScene: .meeting, depth: .detailed)
        #expect(long.contains("分章：场景是 meeting、talk、interview、conference、lesson、sales 时，sections 不用场景栏目名"))
        #expect(long.contains("「**核心概念**：完整阐述」") && long.contains("去掉口语填充词"))
        #expect(long.contains(#""todos": ["事项 — 责任方或涉及方：目标与说明"#))
        #expect(long.contains("outline 给空数组 []"))
        #expect(!long.contains("sections 必须使用所选场景的栏目名"))
        let short = Analyzer.systemPrompt(profession: .general, fixedScene: nil, depth: .concise)
        #expect(short.contains("- sections 使用所选场景的栏目名") && !short.contains("分章："))
        #expect(short.contains("详略要求（精简）"))
        // 中文界面不加英文纪要那一条
        if !NotesLanguage.isEnglish { #expect(!short.contains(NotesLanguage.styleNote)) }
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

import AppModel
import Foundation
import Library
import Testing

// J1: summary and transcript as one Markdown file.
struct MarkdownExportTests {
    /// Points keep their bold lead; a structured to-do gets its task in bold; no `**` in headings.
    @Test func boldLeadsAndStructuredTodos() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let id = UUID()
        let recording = Recording(id: id, deviceId: nil, source: .card, cardFileName: "a.opus", cardFileSize: 1,
                                  startedAt: start, durationMs: 6_600_000, audioPath: "a", audioSha256: "",
                                  title: "t", createdAt: start, updatedAt: start)
        let summary = Summary(recordingId: id, scene: "meeting", title: "合作", summary: "S",
                              sections: [SummarySection(heading: "**市场定位**", items: ["**渠道节奏**：先跑通华东。"])],
                              todos: [SummaryTodo(text: "整理试点名单 — 市场部：周一前提交"), SummaryTodo(text: "老王测完")],
                              tags: [], people: [], model: "m", createdAt: start)
        let md = MarkdownExport.markdown(title: "t", recording: recording, sceneName: nil, summary: summary,
                                         transcript: nil)
        #expect(md.contains("## 市场定位\n\n- **渠道节奏**：先跑通华东。\n"))
        #expect(md.contains("- [ ] **整理试点名单** — 市场部：周一前提交\n- [ ] 老王测完\n"))

        let xml = DOCXExport.document(title: "t", recording: recording, sceneName: nil, summary: summary, transcript: nil)
        #expect(!xml.contains("**"))
        #expect(xml.contains(#"<w:r><w:rPr><w:b/><w:color w:val="1A1A1A"/><w:sz w:val="22"/><w:szCs w:val="22"/></w:rPr><w:t xml:space="preserve">渠道节奏</w:t></w:r>"#))
        #expect(xml.contains(#"<w:t xml:space="preserve">：先跑通华东。</w:t>"#))
        #expect(xml.contains(#"<w:t xml:space="preserve">整理试点名单</w:t>"#))
    }

    /// X27: chapters come before the transcript, with their start time.
    @Test func chaptersBeforeTranscript() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let id = UUID()
        let recording = Recording(id: id, deviceId: nil, source: .card, cardFileName: "a.opus", cardFileSize: 1,
                                  startedAt: start, durationMs: 700_000, audioPath: "a", audioSha256: "",
                                  title: "t", createdAt: start, updatedAt: start)
        let transcript = Transcript(recordingId: id, engine: "on-device", language: "zh-CN",
                                    segments: [TranscriptSegment(startMs: 0, text: "开场")], createdAt: start)
        let chapters = [RecordingChapter(segmentIndex: 0, startMs: 0, title: "开场", summary: "介绍议程。"),
                        RecordingChapter(segmentIndex: 5, startMs: 605_000, title: "排期", summary: "")]
        let md = MarkdownExport.markdown(title: "t", recording: recording, sceneName: nil, summary: nil,
                                         transcript: transcript, chapters: chapters)
        #expect(md.contains("## 章节\n\n- **00:00:00** 开场：介绍议程。\n- **00:10:05** 排期\n\n## 文字稿"))
        let xml = DOCXExport.document(title: "t", recording: recording, sceneName: nil, summary: nil,
                                      transcript: transcript, chapters: chapters)
        #expect(xml.contains(#"<w:t xml:space="preserve">开场：介绍议程。</w:t>"#))
    }

    @Test func layoutFollowsFrontMatterSummaryTodosTranscript() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 7, hour: 14, minute: 2)))
        let id = UUID()
        let recording = Recording(id: id, deviceId: nil, source: .card, cardFileName: "a.opus", cardFileSize: 1,
                                  startedAt: start, durationMs: 125_000, audioPath: "a", audioSha256: "",
                                  title: "2026-11-07 14:02", createdAt: start, updatedAt: start)
        let summary = Summary(recordingId: id, scene: "meeting", title: "定发布日", summary: "周三发布。",
                              sections: [SummarySection(heading: "结论与决定", items: ["下周三发布"]),
                                         SummarySection(heading: "空栏", items: [])],
                              todos: [SummaryTodo(text: "发通知", done: true), SummaryTodo(text: "排查汇款率", done: false)],
                              tags: ["发布", "a,b"], people: ["李工"],
                              outline: [OutlineItem(title: "排期", points: ["周三发布"])], quotes: ["那就下周三。"],
                              model: "m", createdAt: start)
        let transcript = Transcript(recordingId: id, engine: "on-device", language: "zh-CN",
                                    segments: [TranscriptSegment(startMs: 0, text: "那就下周三。"),
                                               TranscriptSegment(startMs: 65_000, text: "好的")],
                                    createdAt: start)
        let md = MarkdownExport.markdown(title: "11月7日 14:02", recording: recording, sceneName: "会议",
                                         summary: summary, transcript: transcript, calendar: calendar)
        #expect(md.hasPrefix("---\ndate: 2026-11-07 14:02\n"))
        #expect(md.contains("scene: 会议\ntags: [发布, \"a,b\"]\npeople: [李工]\n---\n\n# 定发布日\n\n周三发布。\n"))
        #expect(md.contains("## 结论与决定\n\n- 下周三发布\n"))
        #expect(!md.contains("空栏"))
        #expect(md.contains("## 待办\n\n- [x] 发通知\n- [ ] 排查汇款率\n"))
        #expect(md.contains("## 大纲\n\n- 排期\n  - 周三发布\n"))
        #expect(md.contains("## 金句\n\n> 那就下周三。\n"))
        #expect(md.contains("## 文字稿\n\n**00:00:00** 那就下周三。\n\n**00:01:05** 好的\n"))

        let bare = MarkdownExport.markdown(title: "11月7日 14:02", recording: recording, sceneName: nil,
                                           summary: nil, transcript: transcript, calendar: calendar)
        #expect(bare.contains("# 11月7日 14:02\n\n## 文字稿"))
        #expect(!bare.contains("scene:"))
    }
}

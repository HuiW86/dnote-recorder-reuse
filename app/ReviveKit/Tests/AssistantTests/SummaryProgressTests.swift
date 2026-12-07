import Foundation
import Testing
import Library
@testable import Assistant

/// 纪要实时预览: what a reply still arriving shows, and the summary request streamed.
struct SummaryPreviewTests {
    @Test func partialJSONShowsTitleSummaryHeadingsAndPoints() {
        let partial = #"{"scene": "meeting", "title": "周会排期", "summary": "下周三上线，先灰度"# + "\n"
            + #"三天", "sections": [{"heading": "结论与决定", "items": ["周三上线", "灰度三天"], "subsections": [{"heading": "排期", "items": ["周"#
        let preview = SummaryPreview.json(partial)
        #expect(preview.title == "周会排期")
        #expect(preview.summary == "下周三上线，先灰度\n三天")
        #expect(preview.headings == ["结论与决定", "排期"])
        #expect(preview.points == 2)  // the third is not finished
    }

    @Test func unfinishedSummaryShowsAsFarAsWritten() {
        let preview = SummaryPreview.json(#"{"scene": "meeting", "title": "周会", "summary": "下周三上"#)
        #expect(preview.title == "周会" && preview.summary == "下周三上")
        #expect(preview.headings.isEmpty)
    }

    @Test func outlineTitlesAreNotTheSummaryTitle() {
        let preview = SummaryPreview.json(#"{"title": "周会", "summary": "S", "outline": [{"title": "发布回顾", "points": ["崩溃率"]}]}"#)
        #expect(preview.title == "周会")
        #expect(preview.points == 0)
    }

    @Test func escapesAndCutOffEscapes() {
        #expect(SummaryPreview.json(#"{"title": "A\"B\\C"}"#).title == #"A"B\C"#)
        #expect(SummaryPreview.json(#"{"title": "半个\u5e"#).title == "半个")
        #expect(SummaryPreview.json(#"{"title": "表情\ud83d"#).title == "表情")
    }

    @Test func notesKeepTheTail() {
        #expect(SummaryPreview.notes("短").text == "短")
        let long = String(repeating: "长", count: 300) + "尾"
        let preview = SummaryPreview.notes(long, limit: 10)
        #expect(preview.text == "…" + String(repeating: "长", count: 9) + "尾")
    }

    @Test func progressCountsVisibleTextAndSeesThinking() {
        let thinking = SummaryProgress.of(.writing, raw: "<think>先想想", json: true)
        #expect(thinking.thinking && thinking.characters == 0 && thinking.preview.isEmpty)
        let writing = SummaryProgress.of(.writing, raw: #"<think>想好了</think>{"title": "周会""#, json: true)
        #expect(!writing.thinking)
        #expect(writing.characters == #"{"title": "周会""#.count)
        #expect(writing.preview.title == "周会")
    }

    @Test func statusLine() {
        let progress = SummaryProgress(step: .writing, characters: 1280, thinking: false)
        #expect(SummaryProgress.statusLine(progress, elapsed: 16.4) == "正在生成纪要 · 已输出 1,280 字 · 16 秒")
        #expect(SummaryProgress.statusLine(SummaryProgress(step: .chunk(index: 1, of: 2)), elapsed: 125)
            == "正在分块整理 1/2 · 2 分 05 秒")
        #expect(SummaryProgress.statusLine(nil, elapsed: nil) == "正在生成纪要")
        #expect(SummaryProgress.grouped(7) == "7" && SummaryProgress.grouped(1_234_567) == "1,234,567")
    }
}

struct SummaryStreamingTests {
    private func events(_ pieces: [String]) -> Data {
        let lines = pieces.map { piece -> String in
            let object: [String: Any] = ["choices": [["index": 0, "delta": ["content": piece]]]]
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
            return "data: " + String(decoding: data, as: UTF8.self)
        }
        return Data((lines + ["data: [DONE]", ""]).joined(separator: "\n\n").utf8)
    }

    @Test func watchedSummaryIsStreamedAndReported() async throws {
        let log = RequestLog()
        let pieces = [#"{"scene": "meeting", "title": "周会", "#, #""summary": "下周三上线。", "#,
                      #""sections": [{"heading": "讨论", "items": [], "subsections": [{"heading": "排期", "items": ["周三"]}]}]}"#]
        let body = events(pieces)
        let base = StubURLProtocol.register { request, data in
            log.append(request, data)
            return (200, body)
        }
        let seen = ProgressLog()
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        let config = ServiceConfig(baseURL: base, model: "m1", apiKey: "")
        let draft = try await summarizer.summarize(transcript: "各位，下周三上线。", durationMs: 125_000, config: config,
                                                   progress: { seen.append($0) })
        #expect(draft.summary == "下周三上线。")
        #expect(draft.sections == [SummarySection(heading: "讨论", items: [], subsections: [
            SummarySection(heading: "排期", items: ["周三"]),
        ])])
        #expect(log.entries.first?.json["stream"] as? Bool == true)
        let reports = seen.all
        #expect(reports.first == SummaryProgress(step: .writing))
        #expect(reports.last?.preview.title == "周会")
        #expect(reports.last?.preview.headings == ["讨论", "排期"])
        #expect(reports.last?.thinking == false)
    }

    @Test func unwatchedSummaryIsNotStreamed() async throws {
        let log = RequestLog()
        let base = StubURLProtocol.register { request, data in
            log.append(request, data)
            return (200, chatReply(#"{"scene": "meeting", "title": "周会", "summary": "S"}"#))
        }
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        _ = try await summarizer.summarize(transcript: "各位，下周三上线。", durationMs: 125_000,
                                           config: ServiceConfig(baseURL: base, model: "m1", apiKey: ""))
        #expect(log.entries.first?.json["stream"] == nil)
    }

    @Test func serviceThatRefusesStreamingIsAskedPlainly() async throws {
        let log = RequestLog()
        let base = StubURLProtocol.register { request, data in
            log.append(request, data)
            let streamed = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["stream"] as? Bool == true
            return streamed ? (400, Data(#"{"error":"stream not supported"}"#.utf8))
                : (200, chatReply(#"{"scene": "meeting", "title": "周会", "summary": "S"}"#))
        }
        let seen = ProgressLog()
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        let draft = try await summarizer.summarize(transcript: "各位，下周三上线。", durationMs: 125_000,
                                                   config: ServiceConfig(baseURL: base, model: "m1", apiKey: ""),
                                                   progress: { seen.append($0) })
        #expect(draft.title == "周会")
        #expect(log.entries.count == 2)
        #expect(seen.all.last?.preview.title == "周会")
    }

    @Test func serviceThatIgnoresStreamingAnswersInOnePiece() async throws {
        let base = StubURLProtocol.register { _, _ in (200, chatReply(#"{"scene": "meeting", "title": "周会", "summary": "S"}"#)) }
        let seen = ProgressLog()
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        let draft = try await summarizer.summarize(transcript: "各位，下周三上线。", durationMs: 125_000,
                                                   config: ServiceConfig(baseURL: base, model: "m1", apiKey: ""),
                                                   progress: { seen.append($0) })
        #expect(draft.summary == "S")
        #expect(seen.all.last?.characters ?? 0 > 0)
    }

    @Test func longTranscriptReportsEachChunk() async throws {
        let transcript = String(repeating: "这是一句用来测试长录音分段的话，没有别的意思。", count: 1_400)
        let chunks = Summarizer.split(transcript, size: Summarizer.chunkSize).count
        let base = StubURLProtocol.register { _, data in
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let wantsJSON = json?["response_format"] != nil
            return (200, chatReply(wantsJSON ? #"{"scene": "meeting", "title": "周会", "summary": "S"}"# : "这一段的笔记"))
        }
        let seen = ProgressLog()
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        _ = try await summarizer.summarize(transcript: transcript, durationMs: 3_600_000,
                                           config: ServiceConfig(baseURL: base, model: "m1", apiKey: ""),
                                           progress: { seen.append($0) })
        let steps = seen.all.map(\.step)
        for index in 1...chunks { #expect(steps.contains(.chunk(index: index, of: chunks))) }
        #expect(steps.last == .writing)
        #expect(seen.all.contains { $0.preview.text == "这一段的笔记" })
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [SummaryProgress] = []
    func append(_ progress: SummaryProgress) { lock.withLock { items.append(progress) } }
    var all: [SummaryProgress] { lock.withLock { items } }
}

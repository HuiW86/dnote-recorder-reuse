import Foundation
#if canImport(Security)
import Security
#endif
import Testing
import Library
@testable import Assistant

struct SummaryParsingTests {
    private let good = """
        {"scene": "meeting", "title": " 周会排期 ", "summary": "下周三上线。",
         "sections": [{"heading": "结论与决定", "items": ["下周三上线", " "]}, {"heading": "分歧与风险", "items": []}],
         "todos": ["老王周二前测完", ""], "tags": ["#排期", "上线"], "people": ["老王"]}
        """

    @Test func readsAGoodReply() throws {
        let draft = try Summarizer.parse(good, fixedScene: nil, model: "m1")
        #expect(draft.scene == .meeting)
        #expect(draft.title == "周会排期")
        #expect(draft.summary == "下周三上线。")
        // Empty items and sections with no items are dropped.
        #expect(draft.sections == [SummarySection(heading: "结论与决定", items: ["下周三上线"])])
        #expect(draft.todos == ["老王周二前测完"])
        #expect(draft.tags == ["排期", "上线"])
        #expect(draft.people == ["老王"])
        #expect(draft.model == "m1" && !draft.isFallback)
    }

    /// 多级目录: 栏目 → 子主题 → 细分要点; a block with only sub-topics is kept, empty ones are
    /// dropped, and a fourth level is folded into the third.
    @Test func readsSubsectionsUpToThreeLevels() throws {
        let reply = """
            {"scene": "meeting", "summary": "S", "sections": [
              {"heading": "讨论要点", "items": [], "subsections": [
                {"heading": " 排期 ", "items": ["周三上线"], "subsections": [
                  {"heading": "灰度", "items": ["先放三天"], "subsections": [{"heading": "范围", "items": ["内测"]}]}
                ]},
                {"heading": "空的", "items": [" "]},
                "not a section"
              ]},
              {"heading": "空栏", "items": [], "subsections": [{"heading": "也空", "items": []}]}
            ]}
            """
        let draft = try Summarizer.parse(reply, fixedScene: nil, model: "m")
        #expect(draft.sections == [
            SummarySection(heading: "讨论要点", items: [], subsections: [
                SummarySection(heading: "排期", items: ["周三上线"], subsections: [
                    SummarySection(heading: "灰度", items: ["先放三天", "范围：内测"]),
                ]),
            ]),
        ])
    }

    @Test func runawayNestingStops() throws {
        var section = #"{"heading": "底", "items": ["x"]}"#
        for n in 0..<40 { section = #"{"heading": "层\#(n)", "items": [], "subsections": [\#(section)]}"# }
        let draft = try Summarizer.parse(#"{"summary": "S", "sections": [\#(section)]}"#, fixedScene: nil, model: "m")
        // Deeper than `maxSectionNesting` is not read at all, so nothing is left with a point.
        #expect(draft.sections.isEmpty)
        let shallow = try Summarizer.parse(#"{"summary": "S", "sections": [{"heading": "一", "items": [], "subsections": [{"heading": "二", "items": [], "subsections": [{"heading": "三", "items": [], "subsections": [{"heading": "四", "items": ["d"]}]}]}]}]}"#,
                                           fixedScene: nil, model: "m")
        #expect(shallow.sections.first?.subsections.first?.subsections.first?.items == ["四：d"])
    }

    @Test func readsJSONWrappedInProseAndThinking() throws {
        let reply = "<think>这是会议吗？{\"scene\":\"call\"}</think>好的，整理如下：\n```json\n\(good)\n```\n希望有帮助。"
        let draft = try Summarizer.parse(reply, fixedScene: nil, model: "m")
        #expect(draft.scene == .meeting && draft.summary == "下周三上线。")
    }

    /// G1 大纲、金句: topics with their points in order, quotes without their quote marks, both
    /// capped; a reply without them still parses (an older prompt or a terse model).
    @Test func readsOutlineAndQuotes() throws {
        let points = (1...15).map { "\"点\($0)\"" }.joined(separator: ",")
        let topics = (1...25).map { #"{"title":"话题\#($0)","points":[\#(points)]}"# }.joined(separator: ",")
        let quotes = (1...10).map { "\"「原话\($0)」\"" }.joined(separator: ",")
        let reply = #"{"scene":"meeting","title":"t","summary":"s","outline":[{"title":"","points":["x"]},"#
            + topics + #"],"quotes":[" ",\#(quotes)]}"#
        let draft = try Summarizer.parse(reply, fixedScene: nil, model: "m")
        // Room for a detailed summary of a two-hour meeting (纪要详略).
        #expect(draft.outline.count == 20 && draft.outline.first?.title == "话题1")
        #expect(draft.outline.first?.points == (1...12).map { "点\($0)" })
        #expect(draft.quotes == (1...8).map { "原话\($0)" })
        let longTopic = String(repeating: "题", count: 70)
        let long = try Summarizer.parse(#"{"summary":"s","outline":[{"title":"\#(longTopic)","points":[]}]}"#,
                                        fixedScene: nil, model: "m")
        #expect(long.outline.first?.title.count == 60)
        let row = draft.record(recordingId: UUID())
        #expect(row.outline == draft.outline && row.quotes == draft.quotes)

        let plain = try Summarizer.parse(#"{"scene":"memo","title":"t","summary":"s"}"#, fixedScene: nil, model: "m")
        #expect(plain.outline.isEmpty && plain.quotes.isEmpty)
        #expect(Summarizer.systemPrompt(fixedScene: nil).contains("\"outline\""))
    }

    /// G1 "换一个角度重起": the title of a JSON reply, or a bare line; quotes trimmed; capped.
    @Test func readsANewTitle() throws {
        #expect(try Summarizer.parseTitle(#"{"title": " 周四发外部测试 "}"#) == "周四发外部测试")
        #expect(try Summarizer.parseTitle("<think>想一想</think>\n「定下发布日」\n多余的话") == "定下发布日")
        #expect(try Summarizer.parseTitle(String(repeating: "长", count: 40)).count == 30)
        #expect(throws: AssistantError.badReply("没有标题")) { try Summarizer.parseTitle(#"{"title": ""}"#) }
        #expect(Summarizer.retitlePrompt.contains("不要和「现在的标题」相同"))
    }

    @Test func missingSummaryIsBadReply() {
        for reply in [#"{"scene": "meeting", "title": "t"}"#, #"{"summary": "   "}"#, "没有 JSON", "} 反了 {"] {
            #expect(throws: AssistantError.self) { try Summarizer.parse(reply, fixedScene: nil, model: "m") }
        }
        do {
            _ = try Summarizer.parse(#"{"title": "t"}"#, fixedScene: nil, model: "m")
            Issue.record("expected badReply")
        } catch let error as AssistantError {
            #expect(error == .badReply("没有摘要"))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test func sceneIsReadTolerantly() throws {
        #expect(try Summarizer.parse(#"{"scene": "podcast", "summary": "s"}"#, fixedScene: nil, model: "m").scene == .other)
        #expect(try Summarizer.parse(#"{"summary": "s"}"#, fixedScene: nil, model: "m").scene == .other)
        #expect(try Summarizer.parse(#"{"scene": " Sales ", "summary": "s"}"#, fixedScene: nil, model: "m").scene == .sales)
        #expect(try Summarizer.parse(#"{"scene": "课程", "summary": "s"}"#, fixedScene: nil, model: "m").scene == .lesson)
        // The scene the user picked wins over the model's.
        #expect(try Summarizer.parse(#"{"scene": "sales", "summary": "s"}"#, fixedScene: .call, model: "m").scene == .call)
    }

    @Test func capsTitleTagsAndPeople() throws {
        let title = String(repeating: "长", count: 40)
        let tags = (1...10).map { "\"#标签\($0)\"" }.joined(separator: ",")
        let people = (1...30).map { "\"人\($0)\"" }.joined(separator: ",")
        // Two #s: the text holds "# and "#" ends a one-# raw string.
        let reply = ##"{"summary": "s", "title": "\##(title)", "tags": [\##(tags), "#"], "people": [\##(people)]}"##
        let draft = try Summarizer.parse(reply, fixedScene: nil, model: "m")
        #expect(draft.title.count == 30)
        #expect(draft.tags == (1...8).map { "标签\($0)" })
        #expect(draft.people == (1...24).map { "人\($0)" })
    }

    @Test func draftBecomesALibraryRow() throws {
        let draft = try Summarizer.parse(good, fixedScene: nil, model: "m1")
        let id = UUID()
        let created = Date(timeIntervalSince1970: 1_800_000_000)
        let row = draft.record(recordingId: id, createdAt: created)
        #expect(row.recordingId == id && row.createdAt == created)
        #expect(row.scene == "meeting" && row.title == draft.title && row.summary == draft.summary)
        #expect(row.todos == [SummaryTodo(text: "老王周二前测完", done: false)])
        #expect(row.sections == draft.sections && row.tags == draft.tags && row.people == draft.people)
        #expect(row.model == "m1")
    }
}

struct SummaryTextTests {
    @Test func splitPrefersSentenceEnds() {
        let text = String(repeating: "字", count: 35) + "。" + String(repeating: "字", count: 20)
        let pieces = Summarizer.split(text, size: 40)
        #expect(pieces.count == 2)
        #expect(pieces[0].count == 36 && pieces[0].hasSuffix("。"))
        #expect(pieces.joined() == text)
    }

    @Test func splitCutsAtSizeWithoutASentenceEnd() {
        let text = String(repeating: "字", count: 100)
        let pieces = Summarizer.split(text, size: 40)
        #expect(pieces.map(\.count) == [40, 40, 20])
        #expect(pieces.joined() == text)
    }

    @Test func splitLeavesShortTextWhole() {
        #expect(Summarizer.split("一句话。", size: 6000) == ["一句话。"])
        #expect(Summarizer.split("", size: 6000).isEmpty)
    }

    @Test func fallbackGuessesTheSceneFromKeywords() {
        let draft = Summarizer.fallback(transcript: "各位，今天周会对齐一下排期。下周三上线。", durationMs: 600_000)
        #expect(draft.scene == .meeting)
        #expect(draft.title == "各位，今天周会对齐一下排期")
        #expect(draft.summary == "各位，今天周会对齐一下排期。下周三上线。")
        #expect(draft.sections.isEmpty && draft.todos.isEmpty && draft.tags.isEmpty && draft.people.isEmpty)
        #expect(draft.isFallback && draft.model == Summarizer.fallbackModel)
    }

    @Test func fallbackWithoutKeywords() {
        #expect(Summarizer.fallback(transcript: "嗯好的明天再说吧", durationMs: 30_000).scene == .memo)
        #expect(Summarizer.fallback(transcript: "嗯好的明天再说吧", durationMs: 600_000).scene == .other)
        #expect(Summarizer.fallback(transcript: "嗯好的明天再说吧", durationMs: 600_000, fixedScene: .call).scene == .call)
        let empty = Summarizer.fallback(transcript: "", durationMs: 0)
        #expect(empty.title.isEmpty && empty.summary.isEmpty)
    }

    @Test func promptDurationReadsLikeSpeech() {
        #expect(Summarizer.promptDuration(ms: 45_000) == "45 秒")
        #expect(Summarizer.promptDuration(ms: 125_000) == "2 分钟")
        #expect(Summarizer.promptDuration(ms: 3_600_000) == "1 小时")
        #expect(Summarizer.promptDuration(ms: 3_900_000) == "1 小时 5 分")
    }

    @Test func materialJoinsSegmentsByLine() {
        let transcript = Transcript(recordingId: UUID(), engine: "on-device", language: "zh-CN",
                                    segments: [TranscriptSegment(startMs: 0, text: "第一句。"),
                                               TranscriptSegment(startMs: 900, text: "第二句。")],
                                    createdAt: Date())
        #expect(Summarizer.material(from: transcript) == "第一句。\n第二句。")
    }

    @Test func promptKeepsTheRules() {
        let open = Summarizer.systemPrompt(fixedScene: nil)
        #expect(open.contains("只写录音里真有的内容"))
        #expect(open.contains("听不清的不要猜"))
        #expect(open.contains("全部用简体中文"))
        #expect(open.contains("先判断场景"))
        for scene in RecordingScene.allCases {
            #expect(open.contains("- \(scene.rawValue)（\(scene.name)）"))
        }
        #expect(Summarizer.systemPrompt(fixedScene: .sales).contains("场景已经确定是 sales"))
    }

    /// Long meetings are split into chapters by topic, not torn into 结论 / 讨论 / 风险; short
    /// ones keep the scene's headings. The outline is left out once chapters carry the map.
    @Test func longSummariesAreSplitByTopic() {
        let concise = Summarizer.systemPrompt(fixedScene: .meeting, depth: .concise)
        #expect(concise.contains("- sections 使用所选场景的栏目名"))
        #expect(!concise.contains("分章：") && !concise.contains("outline 给空数组"))
        for depth in [SummaryDepth.standard, .detailed] {
            let prompt = Summarizer.systemPrompt(fixedScene: .meeting, depth: depth)
            #expect(prompt.contains("分章：场景是 meeting、talk、interview、conference、lesson、sales 时，sections 不用场景栏目名"))
            #expect(prompt.contains("不要按「结论 / 讨论 / 风险」拆散"))
            #expect(prompt.contains("场景是其他代号时，sections 使用所选场景的栏目名"))
            #expect(prompt.contains("首章概括会议要点与后续安排"))
            #expect(prompt.contains("区分已决定、仅建议和待确认"))
            #expect(prompt.contains("未明确的负责人、期限和预算不得补写"))
            #expect(prompt.contains("outline 给空数组 []"))
            #expect(!prompt.contains("sections 必须使用所选场景的栏目名"))
        }
        for code in Summarizer.topicChapterScenes {
            #expect(RecordingScene(rawValue: code) != nil)
        }
    }

    /// Written business prose with a bold lead per point; to-dos with task, owner and purpose.
    @Test func promptAsksForWrittenProseAndStructuredTodos() {
        for depth in SummaryDepth.allCases {
            let prompt = Summarizer.systemPrompt(fixedScene: nil, depth: depth)
            #expect(prompt.contains("「**核心概念**：完整阐述」"))
            #expect(prompt.contains("去掉口语填充词") && prompt.contains("「对方提到……」"))
            #expect(prompt.contains("书面：**价格与账期**"))
            #expect(prompt.contains(#""todos": ["事项 — 责任方或涉及方：目标与说明"#))
            #expect(prompt.hasSuffix("再评估扩张。\n  口语：价格的话对方说能接受，但是那个账期他们想要九十天。\n  书面：**价格与账期**：对方接受现有报价，但希望账期延长至 90 天。"))
        }
    }

    @Test func boldLeadsAndStructuredTodosAreKeptAsWritten() throws {
        let reply = #"{"scene": "meeting", "summary": "S", "sections": [{"heading": "市场定位与商业合作模式", "items": ["**渠道节奏**：先在华东跑通。"]}], "todos": ["整理试点名单 — 市场部：周一前提交"], "outline": []}"#
        let draft = try Summarizer.parse(reply, fixedScene: nil, model: "m")
        #expect(draft.sections == [SummarySection(heading: "市场定位与商业合作模式", items: ["**渠道节奏**：先在华东跑通。"])])
        #expect(draft.todos == ["整理试点名单 — 市场部：周一前提交"])
        #expect(draft.outline.isEmpty)
        #expect(draft.record(recordingId: UUID()).mindMapTopics
            == [OutlineItem(title: "市场定位与商业合作模式", points: ["渠道节奏"])])
    }

    /// 纪要详略: the setting, or the length for 按时长自动 (an imported text file by its characters).
    @Test func detailFollowsTheSettingOrTheLength() {
        let minute = 60_000
        #expect(SummaryDetailLevel.auto.depth(durationMs: 14 * minute, characters: 99_999) == .concise)
        #expect(SummaryDetailLevel.auto.depth(durationMs: 15 * minute, characters: 0) == .standard)
        #expect(SummaryDetailLevel.auto.depth(durationMs: 44 * minute, characters: 0) == .standard)
        #expect(SummaryDetailLevel.auto.depth(durationMs: 45 * minute, characters: 0) == .detailed)
        #expect(SummaryDetailLevel.auto.depth(durationMs: 110 * minute, characters: 0) == .detailed)
        #expect(SummaryDetailLevel.auto.depth(durationMs: 0, characters: 2_999) == .concise)
        #expect(SummaryDetailLevel.auto.depth(durationMs: 0, characters: 3_000) == .standard)
        #expect(SummaryDetailLevel.auto.depth(durationMs: 0, characters: 9_000) == .detailed)
        #expect(SummaryDetailLevel.concise.depth(durationMs: 110 * minute, characters: 25_000) == .concise)
        #expect(SummaryDetailLevel.detailed.depth(durationMs: minute, characters: 10) == .detailed)
        #expect(ServiceConfig(baseURL: "u", model: "m", apiKey: "").summaryDetail == .auto)
    }

    /// No fixed "two to four sentences" outside 精简; 详尽 asks for the whole discussion.
    @Test func promptAsksForTheDepth() {
        let concise = Summarizer.systemPrompt(fixedScene: nil, depth: .concise)
        let standard = Summarizer.systemPrompt(fixedScene: nil)
        let detailed = Summarizer.systemPrompt(fixedScene: nil, depth: .detailed)
        #expect(concise.contains("详略要求（精简）") && concise.contains("summary 两到四句话"))
        #expect(standard.contains("详略要求（标准）") && !standard.contains("两到四句话"))
        #expect(detailed.contains("详略要求（详尽）") && !detailed.contains("两到四句话"))
        #expect(detailed.contains("不要过度压缩") && detailed.contains("各方观点和理由"))
        #expect(detailed.contains("每条可以写二到四句") && detailed.contains("不要省略议题"))
        for prompt in [concise, standard, detailed] {
            #expect(!prompt.contains("每条一句完整的话\"") && prompt.contains("quotes 最多 8 句"))
        }
        #expect(Summarizer.chunkPrompt(index: 1).contains("不要过度压缩"))
        #expect(!Summarizer.chunkPrompt(index: 1).contains("每条一行"))
    }

    /// G1 职业设定: a line about the user's job, capped; none when it is blank.
    @Test func promptMentionsTheProfession() {
        let base = Summarizer.systemPrompt(fixedScene: nil)
        #expect(Summarizer.systemPrompt(fixedScene: nil, profession: "  ") == base)
        let lawyer = Summarizer.systemPrompt(fixedScene: nil, profession: " 律师 ")
        #expect(lawyer.hasPrefix(base) && lawyer.contains("用户的职业是「律师」"))
        // v105 device acceptance: the job reorders and rewords only; no inferred stances.
        #expect(lawyer.contains("职业不改变内容"))
        #expect(lawyer.contains("不要写「没有异议」"))
        #expect(lawyer.contains("每一条都必须能在文字稿里找到出处"))
        // ...in written prose: "对应的原话" had models copy the spoken sentences.
        #expect(!lawyer.contains("对应的原话") && lawyer.contains("可以改写成书面语"))
        let long = Summarizer.systemPrompt(fixedScene: nil, profession: String(repeating: "长", count: 60))
        let capped = String(repeating: "长", count: ServiceConfig.professionLimit)
        #expect(long.contains("「\(capped)」"))
    }
}

struct SummarizerRequestTests {
    private let reply = #"{"scene": "meeting", "title": "周会", "summary": "下周三上线。", "todos": ["测试"]}"#

    @Test func shortTranscriptIsOneRequest() async throws {
        let log = RequestLog()
        let answer = reply
        let base = StubURLProtocol.register { request, body in
            log.append(request, body)
            return (200, chatReply(answer))
        }
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        let config = ServiceConfig(baseURL: base, model: "m1", apiKey: "", profession: "项目经理")
        let draft = try await summarizer.summarize(transcript: "各位，下周三上线。", durationMs: 125_000,
                                                   config: config, fixedScene: .meeting)
        #expect(draft.scene == .meeting && draft.summary == "下周三上线。" && draft.todos == ["测试"])
        #expect(draft.model == "m1")

        let entries = log.entries
        #expect(entries.count == 1)
        let json = try #require(entries.first?.json)
        #expect((json["response_format"] as? [String: Any])?["type"] as? String == "json_object")
        let messages = try #require(json["messages"] as? [[String: Any]])
        let system = try #require(messages.first?["content"] as? String)
        let user = try #require(messages.last?["content"] as? String)
        #expect(system.contains("场景已经确定是 meeting"))
        #expect(system.contains("用户的职业是「项目经理」"))
        #expect(system.contains("详略要求（精简）"))  // 按时长自动, 2 minutes
        #expect(user.hasPrefix("录音时长：2 分钟"))
        #expect(user.contains("各位，下周三上线。"))
    }

    @Test func longTranscriptIsCompressedChunkByChunkFirst() async throws {
        let transcript = String(repeating: "这是一句用来测试长录音分段的话，没有别的意思。", count: 1_400)
        #expect(transcript.count > Summarizer.longTranscriptThreshold)
        let chunks = Summarizer.split(transcript, size: Summarizer.chunkSize).count
        #expect(chunks >= 2)

        let log = RequestLog()
        let answer = reply
        let base = StubURLProtocol.register { request, body in
            log.append(request, body)
            let wantsJSON = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["response_format"] != nil
            return (200, chatReply(wantsJSON ? answer : "要点：下周三上线"))
        }
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        let config = ServiceConfig(baseURL: base, model: "m1", apiKey: "")
        let draft = try await summarizer.summarize(transcript: transcript, durationMs: 6_600_000, config: config)
        #expect(draft.summary == "下周三上线。")

        let entries = log.entries
        #expect(entries.count == chunks + 1)
        for (i, entry) in entries.dropLast().enumerated() {
            let json = entry.json
            #expect(!json.keys.contains("response_format"))
            let messages = try #require(json["messages"] as? [[String: Any]])
            #expect((messages.first?["content"] as? String)?.contains("这是其中第 \(i + 1) 段") == true)
        }
        let last = try #require(entries.last?.json)
        #expect(last.keys.contains("response_format"))
        let messages = try #require(last["messages"] as? [[String: Any]])
        let user = try #require(messages.last?["content"] as? String)
        for i in 1...chunks {
            #expect(user.contains("【第 \(i) 段】\n要点：下周三上线"))
        }
        // The final request carries the notes, not the raw transcript.
        #expect(!user.contains(transcript))
        // 按时长自动: 1 hour 50 minutes asks for the detailed summary.
        #expect((messages.first?["content"] as? String)?.contains("详略要求（详尽）") == true)
    }

    /// A 1 h 50 min meeting of about 25,000 characters goes in one request: no compression round.
    @Test func twoHourMeetingIsOneRequest() async throws {
        let transcript = String(repeating: "这是两小时会议里的一句话，讨论了方案和数字。", count: 1_100)
        #expect(transcript.count > 20_000 && transcript.count <= Summarizer.longTranscriptThreshold)
        let log = RequestLog()
        let answer = reply
        let base = StubURLProtocol.register { request, body in
            log.append(request, body)
            return (200, chatReply(answer))
        }
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        let config = ServiceConfig(baseURL: base, model: "m1", apiKey: "", summaryDetail: .concise)
        _ = try await summarizer.summarize(transcript: transcript, durationMs: 6_600_000, config: config)
        let entries = log.entries
        #expect(entries.count == 1)
        let messages = try #require(entries.first?.json["messages"] as? [[String: Any]])
        // The user's 精简 wins over the length.
        #expect((messages.first?["content"] as? String)?.contains("详略要求（精简）") == true)
        #expect((messages.last?["content"] as? String)?.contains(transcript) == true)
    }

    @Test func incompleteConfigSendsNothing() async throws {
        let summarizer = Summarizer(client: ChatClient(session: StubURLProtocol.session()))
        await #expect(throws: AssistantError.notConfigured) {
            try await summarizer.summarize(transcript: "t", durationMs: 1000,
                                           config: ServiceConfig(baseURL: "", model: "", apiKey: ""))
        }
    }
}

struct KeyStoreTests {
    #if canImport(Security)
    /// #85: the key stays on this phone, out of backups, readable after first unlock.
    @Test func keychainKeyStaysOnThisDevice() {
        let expected = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
        #expect((KeychainKeyStore.accessibility as String) == expected)
    }
    #endif

    @Test func inMemoryStoreSavesReadsAndDeletes() throws {
        let store: any ServiceKeyStoring = InMemoryKeyStore()
        #expect(try store.read() == nil)
        try store.save("test-key-not-real")
        #expect(try store.read() == "test-key-not-real")
        try store.save("")
        #expect(try store.read() == nil)
        try store.save("again")
        try store.delete()
        #expect(try store.read() == nil)
        try store.delete()
    }
}

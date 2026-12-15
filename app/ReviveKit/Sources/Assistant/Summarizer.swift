// Transcript -> scene, title, summary, sections, todos, tags, people, outline, quotes
// (features.md G1, G2a).
//
// The prompts, the long-transcript chunking and the reply rules are adapted from
// andyhuo520/beanpod, commit 0d00fab, Shared/Analyzer.swift (`analyze`, `parse`, `fallback`,
// `split`), MIT License, Copyright (c) 2026 berryxia. See NOTICE at the repository root.
// Changes: no notes-language setting (always Simplified Chinese), durations in milliseconds,
// todos become `SummaryTodo` rows. The profession line (`professionRule`) was written later for
// this project, not adapted.

import Foundation
import Library

/// A summary as the model (or the keyword fallback) produced it, before it is tied to a recording.
public struct SummaryDraft: Equatable, Sendable {
    public var scene: RecordingScene
    public var title: String
    public var summary: String
    public var sections: [SummarySection]
    public var todos: [String]
    public var tags: [String]
    public var people: [String]
    /// Topics in the order discussed (G1 大纲).
    public var outline: [OutlineItem]
    /// Sentences quoted as said (G1 金句).
    public var quotes: [String]
    /// The model name, or `Summarizer.fallbackModel` for the keyword fallback.
    public var model: String
    /// The user's template the summary followed (features.md X26), picked by the user or by the
    /// model; nil for a built-in scene.
    public var templateId: UUID?

    public init(scene: RecordingScene, title: String, summary: String, sections: [SummarySection],
                todos: [String], tags: [String], people: [String], outline: [OutlineItem] = [],
                quotes: [String] = [], model: String, templateId: UUID? = nil) {
        self.scene = scene
        self.title = title
        self.summary = summary
        self.sections = sections
        self.todos = todos
        self.tags = tags
        self.people = people
        self.outline = outline
        self.quotes = quotes
        self.model = model
        self.templateId = templateId
    }

    /// The row to store with `RecordingLibrary.saveSummary`. Todos start unticked.
    public func record(recordingId: UUID, createdAt: Date = Date()) -> Summary {
        Summary(recordingId: recordingId, scene: scene.rawValue, title: title, summary: self.summary,
                sections: sections, todos: todos.map { SummaryTodo(text: $0) }, tags: tags, people: people,
                outline: outline, quotes: quotes, model: model, createdAt: createdAt)
    }

    /// True when it came from the keyword fallback; the UI says the result is rough.
    public var isFallback: Bool { model == Summarizer.fallbackModel }
}

public struct Summarizer: Sendable {
    /// `Summary.model` of a keyword-fallback summary.
    public static let fallbackModel = "keywords"
    /// Longer transcripts are first compressed chunk by chunk, to stay inside the model's context.
    /// High enough that a meeting of about two hours (some 25,000 characters) goes in one request:
    /// every compression round loses detail.
    public static let longTranscriptThreshold = 28_000
    public static let chunkSize = 15_000
    /// The most material a new-title request sends; a title needs no more.
    public static let retitleMaterialLimit = 9000

    public let client: ChatClient

    public init(client: ChatClient = ChatClient()) {
        self.client = client
    }

    /// The most often `progress` hears about a reply that is still arriving.
    public static let progressInterval: Duration = .milliseconds(250)

    /// Asks the configured service for a summary: one request, or one per chunk plus one for a
    /// transcript longer than `longTranscriptThreshold` characters. `fixedScene` is the scene the
    /// user picked; nil lets the model choose. `config.summaryDetail` sets how much it keeps.
    /// With `progress`, the requests are streamed and it hears each step and the reply so far
    /// (纪要实时预览); without, they are plain requests, as for 录完自动整理.
    /// `template` is a template of 我的模板 the user picked (it wins over `fixedScene`);
    /// `candidates` are the templates the model may pick on its own when nothing is fixed
    /// (features.md X26). With neither, the prompt is the one the backend also sends.
    public func summarize(transcript: String, durationMs: Int, config: ServiceConfig,
                          fixedScene: RecordingScene? = nil,
                          template: SummaryTemplate? = nil, candidates: [SummaryTemplate] = [],
                          notes: [String] = [],
                          progress: (@Sendable (SummaryProgress) -> Void)? = nil) async throws -> SummaryDraft {
        guard config.isComplete else { throw AssistantError.notConfigured }
        let depth = config.summaryDetail.depth(durationMs: durationMs, characters: transcript.count)
        var material = transcript
        if transcript.count > Self.longTranscriptThreshold {
            var notes: [String] = []
            let chunks = Self.split(transcript, size: Self.chunkSize)
            for (i, chunk) in chunks.enumerated() {
                try Task.checkCancellation()
                let note = try await ask(config, system: Self.chunkPrompt(index: i + 1), user: chunk, json: false,
                                         step: .chunk(index: i + 1, of: chunks.count), progress: progress)
                notes.append(note)
            }
            material = Self.chunkNotes(notes)
        }
        let user = Self.userMessage(material: material, durationMs: durationMs, notes: notes)
        if let template = template?.cleaned(), template.isUsable {
            let system = Self.systemPrompt(template: template, profession: config.profession, depth: depth)
            let reply = try await ask(config, system: system, user: user, json: true, step: .writing, progress: progress)
            var draft = try Self.parse(reply, fixedScene: template.scene, model: config.model)
            draft.templateId = template.id
            return draft
        }
        let picks = fixedScene == nil ? Self.usableCandidates(candidates) : []
        let system = Self.systemPrompt(fixedScene: fixedScene, profession: config.profession, depth: depth,
                                       candidates: picks)
        let reply = try await ask(config, system: system, user: user, json: true, step: .writing, progress: progress)
        return try Self.parse(reply, fixedScene: fixedScene, candidates: picks, model: config.model)
    }

    /// One request of a summary: streamed and reported when someone watches, plain otherwise.
    private func ask(_ config: ServiceConfig, system: String, user: String, json: Bool,
                     step: SummaryProgress.Step, progress: (@Sendable (SummaryProgress) -> Void)?) async throws -> String {
        guard let progress else { return try await client.complete(config, system: system, user: user, json: json) }
        progress(SummaryProgress(step: step))
        let clock = ContinuousClock()
        var last = clock.now
        let reply = try await client.complete(config, system: system, user: user, json: json) { raw in
            let now = clock.now
            guard now - last >= Self.progressInterval else { return }
            last = now
            progress(.of(step, raw: raw, json: json))
        }
        progress(.of(step, raw: reply, json: json))
        return reply
    }

    /// A new title from another angle (features.md G1 "换一个角度重起"): one request, answered
    /// in the same JSON shape as a summary's title. `avoiding` is the title to move away from.
    public func retitle(material: String, avoiding current: String, config: ServiceConfig) async throws -> String {
        guard config.isComplete else { throw AssistantError.notConfigured }
        let reply = try await client.complete(config, system: Self.retitlePrompt,
                                              user: Self.retitleMessage(material: material, current: current), json: true)
        return try Self.parseTitle(reply)
    }

    /// The user message of the new-title request: the title to move away from and the material,
    /// cut to `retitleMaterialLimit` characters.
    public static func retitleMessage(material: String, current: String) -> String {
        "现在的标题：\(current)\n\n内容：\n\(String(material.prefix(retitleMaterialLimit)))"
    }

    static let retitlePrompt = """
        你在给一段录音起标题。换一个角度重新起一个：可以突出结论、人物、数字或要做的事，但不要和「现在的标题」相同或只改几个字。不超过 18 个字，简体中文，只写录音里真有的内容。
        只输出一个 JSON 对象，不要任何别的文字：{"title": "新标题"}
        """

    /// The `title` of a JSON reply; a reply that is just a line of text is taken as the title.
    public static func parseTitle(_ reply: String) throws -> String {
        let text = ChatClient.stripThinking(reply)
        var title = ""
        if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
           let object = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any] {
            title = trimmed(object["title"])
        } else {
            title = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            title = title.trimmingCharacters(in: CharacterSet(charactersIn: " \"'“”「」《》").union(.whitespaces))
        }
        guard !title.isEmpty else { throw AssistantError.badReply("没有标题") }
        return String(title.prefix(30))
    }

    /// The text of a stored transcript, one segment per line, as `summarize` expects it.
    public static func material(from transcript: Transcript) -> String {
        transcript.segments.map(\.text).joined(separator: "\n")
    }

    // MARK: Prompts
    //
    // The backend sends the same prompts (ADR-009: one source). `PromptFixtureTests` pins them to
    // Tests/AssistantTests/Fixtures/prompts, which the backend's tests check too; change the
    // prompts and the fixtures together.

    /// The user message of the summary request. `notes` are the user's own text notes, each
    /// already led by its time (features.md I1): they come after the transcript as the outline
    /// to follow. Without notes the message is the one the backend also sends.
    public static func userMessage(material: String, durationMs: Int, notes: [String] = []) -> String {
        let base = "录音时长：\(promptDuration(ms: durationMs))\n\n文字稿：\n\(material)"
        let lines = notes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return base }
        return base + "\n\n" + notesHeading + "\n" + lines.joined(separator: "\n")
    }

    /// Introduces the user's notes in the user message.
    public static let notesHeading = "我在录音时记的笔记（按时间排列）。整理时以这些笔记为提纲，笔记提到的要点都要覆盖，"
        + "内容仍以文字稿为准；笔记是我自己写的，不是录音里任何人说的话，不要当作原话引用："


    /// The material of a long transcript: each chunk's notes under its number.
    public static func chunkNotes(_ notes: [String]) -> String {
        notes.enumerated().map { "【第 \($0.offset + 1) 段】\n" + $0.element }.joined(separator: "\n\n")
    }

    /// The notes of one chunk are all the final request sees of it: they keep the discussion,
    /// not a list of one-liners.
    static func chunkPrompt(index: Int) -> String {
        "你在帮人整理一段长录音的文字稿。这是其中第 \(index) 段，整理结果会和其他段一起汇总成纪要。"
            + "用简体中文按讨论的先后写成详细笔记：每个议题的背景、各方的观点和理由、提到的数字、人名、方案对比、分歧、结论、约定和待办都要写进去。"
            + "保留细节和上下文，不要过度压缩，不要评论，不要编造。"
    }

    /// The prompt with a line about the user's job (features.md G1 职业设定) when one is set.
    public static func systemPrompt(fixedScene: RecordingScene?, profession: String,
                                    depth: SummaryDepth = .standard) -> String {
        let job = String(profession.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(ServiceConfig.professionLimit))
        let base = systemPrompt(fixedScene: fixedScene, depth: depth)
        guard !job.isEmpty else { return base }
        // Device acceptance (v105): with a job set, a model added "没有提出异议" that nobody said.
        // The job may only reorder and reword; every point must be in the transcript.
        return base + "\n\n" + professionRule(job)
    }

    /// The prompt line for the user's job: it changes order and wording only, never content.
    static func professionRule(_ job: String) -> String {
        """
        用户的职业是「\(job)」。职业只影响先写哪些要点、用什么说法：把这个职业会关心的结论、数字、风险和后续动作排在前面，用这个行业惯用的叫法。
        职业不改变内容：每一条都必须能在文字稿里找到出处（可以改写成书面语，意思不能变）。不要推断态度、立场或共识，不要写「没有异议」「已达成一致」「已确认」「无反对意见」这类原文没有明说的结论；原文没说的就不写，不要因为职业补充录音里没有的东西。
        """
    }

    // MARK: 我的模板 (features.md X26)

    /// The prompt for a template the user picked: the scene it stands for, then a rule that its
    /// headings and instructions win over the scene's. Appended last, so without a template the
    /// prompt stays byte for byte the one the backend sends (PromptFixtureTests).
    public static func systemPrompt(template: SummaryTemplate, profession: String,
                                    depth: SummaryDepth = .standard) -> String {
        let clean = template.cleaned()
        return systemPrompt(fixedScene: clean.scene, profession: profession, depth: depth)
            + "\n\n" + templateRule(clean)
    }

    /// The auto-scene prompt, plus the user's templates the model may pick instead, each under a
    /// code t1, t2... in the order given. With no candidates it is the plain prompt.
    public static func systemPrompt(fixedScene: RecordingScene?, profession: String, depth: SummaryDepth,
                                    candidates: [SummaryTemplate]) -> String {
        let base = systemPrompt(fixedScene: fixedScene, profession: profession, depth: depth)
        let picks = fixedScene == nil ? usableCandidates(candidates) : []
        guard !picks.isEmpty else { return base }
        return base + "\n\n" + candidatesRule(picks)
    }

    /// Most templates offered to the model at once, so they cannot swamp the prompt.
    public static let maxCandidates = 10

    /// The candidates actually offered: cleaned, usable, saying when to use them, capped.
    /// Public with the three below so the Mac app (mac-beanpod/Shared/SummaryTemplatesMac.swift)
    /// writes the same template rules into its own prompt.
    public static func usableCandidates(_ templates: [SummaryTemplate]) -> [SummaryTemplate] {
        Array(templates.map { $0.cleaned() }.filter { $0.isUsable && !$0.useWhen.isEmpty }.prefix(maxCandidates))
    }

    /// The code the model answers with for the candidate at `index` (0-based).
    public static func candidateCode(_ index: Int) -> String { "t\(index + 1)" }

    public static func templateRule(_ template: SummaryTemplate) -> String {
        var lines = [
            "用户指定了自己的模板「\(template.name)」，以它为准，覆盖上面关于栏目和分章的要求：",
            "- sections 只用这些栏目，按这个顺序：\(template.headings.joined(separator: "、"))。某一栏没有内容就不要输出这一栏，不要另加栏目；栏目下可以按子议题分 subsections。",
            "- outline 照常写，它同时用作思维导图：按议题归并重复讨论，按首次提及的顺序排列，只列原文要点。",
        ]
        if !template.instructions.isEmpty {
            lines.append("- 用户的补充要求：\(template.instructions)")
            lines.append("- 补充要求只影响写什么、先写什么、怎么写；每一条仍必须能在文字稿里找到出处，原文没说的不写。")
        }
        return lines.joined(separator: "\n")
    }

    public static func candidatesRule(_ templates: [SummaryTemplate]) -> String {
        let entries = templates.enumerated().map { i, t in
            var line = "- \(candidateCode(i))（\(t.name)）：适用于\(t.useWhen)。栏目：\(t.headings.joined(separator: "、"))"
            if !t.instructions.isEmpty { line += "。补充要求：\(t.instructions)" }
            return line
        }
        return (["用户还有自己的模板。录音明显符合某个模板的适用场合时改用这个模板：scene 写它的编号，sections 只用它的栏目、按它的顺序，某一栏没有内容就不输出，outline 照常写；补充要求只影响写什么、怎么写，每一条仍必须能在文字稿里找到出处。拿不准时仍从上面的场景代号里选。"]
            + entries).joined(separator: "\n")
    }

    /// Scenes whose standard and detailed summaries are split into chapters by the topics
    /// discussed instead of the scene's fixed headings: a long meeting covers several business
    /// topics, and 结论 / 讨论 / 风险 columns tear each of them apart. Codes, so the Mac app,
    /// whose scenes are its own type, can name them too.
    public static let topicChapterScenes = ["meeting", "talk", "interview", "conference", "lesson", "sales"]

    /// The `sections`, `todos` and `outline` lines of the JSON shape. Shared with the Mac app
    /// (mac-beanpod/Shared/Analyzer.swift).
    public static let sectionsSchema = """
          "sections": [{"heading": "章节名，见下面的分章要求", "items": ["**核心概念**：完整的书面阐述"], "subsections": [{"heading": "这一章下的子议题", "items": ["**核心概念**：子议题下的要点"], "subsections": []}]}],
        """
    public static let todosSchema = """
          "todos": ["事项 — 责任方或涉及方：目标与说明，原文说了时间就写上；没有就给空数组"],
        """
    public static let outlineSchema = """
          "outline": [{"title": "话题，按录音里谈到的先后", "points": ["这个话题下的要点"]}],
        """

    /// How `sections` is split into chapters and when `outline` is written, for this depth.
    /// Concise summaries keep the scene's headings and an outline; standard and detailed ones of
    /// the `topicChapterScenes` are split by topic and leave the outline out: the mind map is
    /// drawn from the chapters (`Summary.mindMapTopics`), so the model does not write it all twice.
    public static func structureRules(depth: SummaryDepth) -> String {
        let defaultHeadings = "- sections 使用所选场景的栏目名，某一栏没有内容就不要输出这一栏。"
        let subsections = "- subsections 可以省略；要分时最多三级（章节 → 子议题 → 细分要点），子议题的 heading 写成简短的名词短语，同一条要点只写在一处。"
        let outline = "- outline 同时用作思维导图：按议题归并重复讨论，按首次提及的顺序排列，只列原文要点。"
        guard depth != .concise else { return [defaultHeadings, subsections, outline].joined(separator: "\n") }
        let scenes = topicChapterScenes.joined(separator: "、")
        return """
            - 分章：场景是 \(scenes) 时，sections 不用场景栏目名，而是按这次交流实际谈到的核心议题分章，heading 写成凝练的议题名（例如「产品架构与技术方向」「市场定位与商业合作模式」「行业洞察与市场观察」）；同一议题的背景、观点、结论、分歧和风险都写在这一章里，不要按「结论 / 讨论 / 风险」拆散；除下述会议场景外，章节按首次谈到的先后排列，每章下按子议题分 subsections。
            - meeting 或以合作洽谈为主的 talk：先在 summary 交代进展与尚待确认的事项。有明确结论或拟跟进事项时，首章概括会议要点与后续安排，区分已决定、仅建议和待确认；随后按实际议题展开依据和案例，不套用固定行业标题。
            - 同一议题下的不同问题用二级标题，多个独立案例或方案需要对照时才分三级，内容少时不凑层级。标题不要手写序号。区分样例、在研和已交付；估算冲突须分别说明语境，口述效果不写成实测。未明确的负责人、期限和预算不得补写，建议不列为已承诺的待办。
            - 场景是其他代号时，\(defaultHeadings.dropFirst(2))
            \(subsections)
            - sections 按议题分章时，outline 给空数组 []：思维导图会从章节和子议题生成，不要把内容再写一遍。sections 使用场景栏目名时才写 outline，它同时用作思维导图：按议题归并重复讨论，按首次提及的顺序排列，只列原文要点。
            """
    }

    /// How points are written: true to the transcript, but in written business prose, each
    /// point led by its key phrase in bold. Shared with the Mac app.
    public static let styleRules = """
        写法：
        - 忠于原文：只写录音里真有的内容。数字、金额、日期、人名、专有名词照原样写，听不清的不要猜；区分提议、已作出的决定和待确认的问题，保留条件与分歧。
        - 表达书面化：去掉口语填充词（嗯、呃、然后、就是说、那个、搞一下、挺好的）、重复和寒暄，不写「某某说我觉得……」「对方提到……」这样的转述，提炼成专业、凝练、客观的书面语。
        - sections 里的每条要点写成「**核心概念**：完整阐述」：开头用 ** 包住 4 到 12 个字的关键词或小标题，冒号后写完整的话；heading、summary 和 todos 不加 **。
        - 示范（只示范写法，不是这次的内容）：
          口语：嗯那个我们觉得吧，就是渠道这块先别铺太开，先把华东这几个城市跑通再说。
          书面：**渠道节奏**：渠道暂不全面铺开，先在华东重点城市跑通模式，再评估扩张。
          口语：价格的话对方说能接受，但是那个账期他们想要九十天。
          书面：**价格与账期**：对方接受现有报价，但希望账期延长至 90 天。
        """

    /// `depth` says how long the summary, its points and its outline are (纪要详略).
    public static func systemPrompt(fixedScene: RecordingScene?, depth: SummaryDepth = .standard) -> String {
        let sceneGuide = RecordingScene.allCases
            .map { "- \($0.rawValue)（\($0.name)）：\($0.definition)。默认栏目：\($0.headings.joined(separator: "、"))" }
            .joined(separator: "\n")
        let sceneRule = fixedScene.map { "场景已经确定是 \($0.rawValue)，不要改。" }
            ?? "先判断场景，从下面的英文代号里选一个。"
        return """
        你是录音整理助手。整理时抓住结论、事实和后续要做的事。

        \(sceneRule)
        \(sceneGuide)

        然后只输出一个 JSON 对象，不要任何别的文字：
        {
          "scene": "场景的英文代号",
          "title": "一句话标题，不超过 18 个字，说清这段录音是什么事",
          "summary": "摘要，先说结论，长短见下面的详略要求",
        \(sectionsSchema)
        \(todosSchema)
          "tags": ["2 到 5 个主题标签，名词，不带 #"],
          "people": ["出现的人名或称呼；没有就给空数组"],
        \(outlineSchema)
          "quotes": ["录音里值得记住的原话，一字不改地摘出来；没有就给空数组"]
        }

        详略要求（\(depth.name)）：
        \(depth.rules)

        要求：
        \(structureRules(depth: depth))
        - quotes 最多 8 句，必须是文字稿里的原话，不改写。
        - 全部用简体中文。

        \(styleRules)
        """
    }

    /// "45 秒", "12 分钟", "1 小时 5 分".
    static func promptDuration(ms: Int) -> String {
        let seconds = max(0, ms) / 1000
        let minutes = seconds / 60
        if minutes >= 60 {
            return minutes % 60 == 0 ? "\(minutes / 60) 小时" : "\(minutes / 60) 小时 \(minutes % 60) 分"
        }
        return minutes >= 1 ? "\(minutes) 分钟" : "\(seconds) 秒"
    }

    // MARK: Reply

    /// Reads the model's JSON tolerantly: the text from the first `{` to the last `}`, trimmed
    /// fields, empty entries dropped, title at most 30 characters, at most 8 tags and 24 people,
    /// at most 20 outline topics (titles of 60 characters) of 12 points and 8 quotes (quote marks
    /// dropped), sections of at most three levels (deeper sub-topics folded into the third): room for a detailed summary of a long meeting, not for a runaway reply. An unknown scene
    /// read as `other`. A reply without a summary is `badReply`; one without outline or quotes
    /// (an older prompt, a terse model) still parses.
    public static func parse(_ reply: String, fixedScene: RecordingScene?, model: String) throws -> SummaryDraft {
        try parse(reply, fixedScene: fixedScene, candidates: [], model: model)
    }

    /// As above; a scene code t1, t2... picks that template of `candidates` (in the order the
    /// prompt listed them): the draft takes its scene and id. An unknown code reads as `other`.
    public static func parse(_ reply: String, fixedScene: RecordingScene?, candidates: [SummaryTemplate],
                             model: String) throws -> SummaryDraft {
        let text = ChatClient.stripThinking(reply)
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any]
        else {
            throw AssistantError.badReply("不是 JSON")
        }
        let summaryText = trimmed(object["summary"])
        guard !summaryText.isEmpty else { throw AssistantError.badReply("没有摘要") }

        let sceneText = trimmed(object["scene"]).lowercased()
        let picked = fixedScene == nil
            ? candidates.indices.first { candidateCode($0) == sceneText }.map { candidates[$0] }
            : nil
        let scene = fixedScene
            ?? picked?.scene
            ?? RecordingScene(rawValue: sceneText)
            ?? RecordingScene.allCases.first { $0.name == sceneText }
            ?? .other
        let sections = (object["sections"] as? [Any] ?? []).compactMap { section($0)?.limited() }
        let tags = strings(object["tags"])
            .map { $0.replacingOccurrences(of: "#", with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let outline = (object["outline"] as? [Any] ?? []).compactMap { entry -> OutlineItem? in
            guard let item = entry as? [String: Any] else { return nil }
            let title = trimmed(item["title"])
            guard !title.isEmpty else { return nil }
            return OutlineItem(title: String(title.prefix(60)), points: Array(strings(item["points"]).prefix(12)))
        }
        let quotes = strings(object["quotes"])
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "“”\"「」『』")) }
            .filter { !$0.isEmpty }
        return SummaryDraft(scene: scene, title: String(trimmed(object["title"]).prefix(30)), summary: summaryText,
                            sections: sections, todos: strings(object["todos"]), tags: Array(tags.prefix(8)),
                            people: Array(strings(object["people"]).prefix(24)),
                            outline: Array(outline.prefix(20)), quotes: Array(quotes.prefix(8)), model: model,
                            templateId: picked?.id)
    }

    /// Nesting read from a reply at all, before `SummarySection.limited` folds what is deeper
    /// than `SummarySection.maxDepth` into the third level.
    static let maxSectionNesting = 16

    /// One section of a reply with its sub-topics; nil when it has no heading, or no point at
    /// any level. The backend's `summaries._section`.
    static func section(_ entry: Any, level: Int = 1) -> SummarySection? {
        guard level <= maxSectionNesting, let section = entry as? [String: Any] else { return nil }
        let heading = trimmed(section["heading"])
        let items = strings(section["items"])
        let children = (section["subsections"] as? [Any] ?? []).compactMap { Self.section($0, level: level + 1) }
        guard !heading.isEmpty, !items.isEmpty || !children.isEmpty else { return nil }
        return SummarySection(heading: heading, items: items, subsections: children)
    }

    private static func trimmed(_ value: Any?) -> String {
        (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func strings(_ value: Any?) -> [String] {
        (value as? [Any] ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: Without a model

    /// A rough summary when no service is configured: the scene from keyword counts (a short
    /// recording with no match is a memo), the first sentence as the title and the first two as
    /// the summary. No sections, todos, tags or people.
    public static func fallback(transcript: String, durationMs: Int, fixedScene: RecordingScene? = nil) -> SummaryDraft {
        var best: (scene: RecordingScene, hits: Int) = (.other, 0)
        for scene in RecordingScene.allCases {
            let hits = scene.keywords.reduce(0) { $0 + transcript.components(separatedBy: $1).count - 1 }
            if hits > best.hits { best = (scene, hits) }
        }
        var scene = best.scene
        if scene == .other, durationMs < 90_000 { scene = .memo }
        let sentences = transcript
            .split(whereSeparator: { "。！？!?\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count > 3 }
        let summaryText = sentences.isEmpty ? "" : sentences.prefix(2).joined(separator: "。") + "。"
        return SummaryDraft(scene: fixedScene ?? scene, title: String((sentences.first ?? "").prefix(16)),
                            summary: summaryText, sections: [], todos: [], tags: [], people: [], model: fallbackModel)
    }

    // MARK: Chunks

    /// Cuts `text` into pieces of at most `size` characters, each ending at the last sentence end
    /// (。！？!? or a newline) within the final quarter of the piece (at most 400 characters back);
    /// a piece with no sentence end there is cut at `size`.
    public static func split(_ text: String, size: Int) -> [String] {
        let size = max(1, size)
        var pieces: [String] = []
        var rest = Substring(text)
        while rest.count > size {
            let cut = rest.index(rest.startIndex, offsetBy: size)
            let window = rest[rest.index(cut, offsetBy: -min(400, size / 4))..<cut]
            let end = window.lastIndex(where: { "。！？!?\n".contains($0) }).map { rest.index(after: $0) } ?? cut
            pieces.append(String(rest[..<end]))
            rest = rest[end...]
        }
        if !rest.isEmpty { pieces.append(String(rest)) }
        return pieces
    }
}

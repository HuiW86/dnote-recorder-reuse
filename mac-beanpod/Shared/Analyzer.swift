import Assistant
import Foundation
import MeetingDocuments

/// 整理纪要时的进度（纪要实时预览）：哪一步、已经写了多少字、能读出来的标题/摘要/栏目。
/// 和闻笺 iPhone 版用同一个类型（app/ReviveKit/Sources/Assistant/SummaryProgress.swift）。
typealias AnalysisProgress = SummaryProgress

nonisolated struct Analysis: Sendable {
    var scene: Scene
    var title: String
    var summary: String
    var outline: [OutlineItem] = []
    var sections: [NoteSection]
    var todos: [String]
    var tags: [String]
    var people: [String]
    var source: String
}

nonisolated enum AnalyzerError: LocalizedError {
    case notConfigured, http(Int, String), badReply(String), unreachable(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: String(localized: "还没有设置分析模型。")
        case .http(let code, let body): String(localized: "分析模型返回错误 \(code)：\(String(body.prefix(200)))")
        case .badReply(let why): String(localized: "分析模型的回答看不懂：\(why)")
        case .unreachable(let why): String(localized: "连不上分析模型：\(why)")
        }
    }
}

nonisolated struct LLMConfig: Sendable {
    var baseURL: String
    var model: String
    var key: String
    /// 豆仓自己起的本机模型。
    var builtIn = false
}

/// 把文字稿整理成：场景、标题、摘要、分栏要点、待办、标签、人物。
nonisolated enum Analyzer {
    // MARK: 调模型

    /// `onText` 给了就流式请求（`stream: true`，SSE），每收到一段就把到目前为止的原文（可能带 <think>）交给它，
    /// 最多每 `textInterval` 一次，结束时再交一次全文。不支持流式、直接回整段 JSON 的服务照样能用；
    /// 带 stream 被拒（400、422）的再按普通请求问一次。
    static func chat(_ config: LLMConfig, system: String, user: String, json: Bool,
                     onText: (@Sendable (String) -> Void)? = nil) async throws -> String {
        if let onText {
            do {
                return try await streamChat(config, system: system, user: user, json: json, onText: onText)
            } catch AnalyzerError.http(let code, _) where code == 400 || code == 422 {
                let reply = try await chat(config, system: system, user: user, json: json)
                onText(reply)
                return reply
            }
        }
        let request = try makeRequest(config, system: system, user: user, json: json, stream: false)
        let data: Data, response: URLResponse
        do { (data, response) = try await URLSession.shared.data(for: request) }
        catch { throw AnalyzerError.unreachable(error.localizedDescription) }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw AnalyzerError.http(code, String(decoding: data, as: UTF8.self)) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw AnalyzerError.badReply(String(localized: "没有 choices"))
        }
        return stripThinking(content)
    }

    /// 流式回答多久报一次进度
    static let textInterval: TimeInterval = 0.25

    private static func makeRequest(_ config: LLMConfig, system: String, user: String, json: Bool, stream: Bool) throws -> URLRequest {
        guard let url = URL(string: config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) + "/chat/completions") else {
            throw AnalyzerError.notConfigured
        }
        // 流式时这是两段数据之间最多等多久：长会议整段要写几分钟，但一直在出字
        var request = URLRequest(url: url, timeoutInterval: 300)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if stream { request.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        if !config.key.isEmpty { request.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization") }
        var body: [String: Any] = [
            "model": config.model,
            "temperature": 0.2,
            "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
        ]
        if json { body["response_format"] = ["type": "json_object"] }
        if stream { body["stream"] = true }
        if config.builtIn { body["chat_template_kwargs"] = ["enable_thinking": false]; body["model"] = "local" }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    private static func streamChat(_ config: LLMConfig, system: String, user: String, json: Bool,
                                   onText: @Sendable (String) -> Void) async throws -> String {
        let request = try makeRequest(config, system: system, user: user, json: json, stream: true)
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do { (bytes, response) = try await URLSession.shared.bytes(for: request) }
        catch { throw AnalyzerError.unreachable(error.localizedDescription) }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 2000 { break }
            }
            throw AnalyzerError.http(code, String(decoding: body, as: UTF8.self))
        }
        var reader = SSEReader()
        var lastReport = Date.distantPast
        do {
            for try await line in bytes.lines {
                let changed = try reader.feed(line)
                if reader.isDone { break }
                if changed, Date.now.timeIntervalSince(lastReport) >= textInterval {
                    lastReport = .now
                    onText(reader.text)
                }
            }
        } catch let error as AnalyzerError {
            throw error
        } catch {
            throw AnalyzerError.unreachable(error.localizedDescription)
        }
        let whole = try reader.finish()
        onText(whole)
        return stripThinking(whole)
    }

    /// 有些模型会把思考过程包在 <think> 里一起吐出来，去掉。
    static func stripThinking(_ text: String) -> String {
        var s = text
        while let a = s.range(of: "<think>"), let b = s.range(of: "</think>", range: a.upperBound..<s.endIndex) {
            s.removeSubrange(a.lowerBound..<b.upperBound)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func listModels(baseURL: String, key: String) async -> [String] {
        guard let url = URL(string: baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) + "/models") else { return [] }
        var request = URLRequest(url: url, timeoutInterval: 6)
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else { return [] }
        return list.compactMap { $0["id"] as? String }.sorted()
    }

    // MARK: 整理

    /// 超过这么多字先分块整理。两小时左右的会（两万五千字上下）一次发完：每压一轮都会丢细节。
    static let longTranscriptThreshold = 28_000
    static let chunkSize = 15_000

    /// `progress` 给了就流式请求，每一步开始和写的过程中都报一次（纪要实时预览）。
    static func analyze(transcript: String, duration: TimeInterval, profession: Profession, fixedScene: Scene?,
                        detail: SummaryDetail = .auto, config: LLMConfig,
                        progress: (@Sendable (AnalysisProgress) -> Void)? = nil) async throws -> Analysis {
        let depth = detail.depth(duration: duration, characters: transcript.count)
        // 长录音先分块整理成详细笔记，再整体整理，避免超出模型的上下文
        var material = transcript
        if transcript.count > longTranscriptThreshold {
            var notes: [String] = []
            let chunks = split(transcript, size: chunkSize)
            for (i, chunk) in chunks.enumerated() {
                let step = AnalysisProgress.Step.chunk(index: i + 1, of: chunks.count)
                progress?(AnalysisProgress(step: step))
                let note = try await chat(config,
                    system: "你在帮人整理一段长录音的文字稿。这是其中第 \(i + 1) 段，整理结果会和其他段一起汇总成纪要。用\(NotesLanguage.promptName)按讨论的先后写成详细笔记：每个议题的背景、各方的观点和理由、提到的数字、人名、方案对比、分歧、结论、约定和待办都要写进去。保留细节和上下文，不要过度压缩，不要评论，不要编造。",
                    user: chunk, json: false,
                    onText: reporter(progress, step, json: false))
                notes.append("【第 \(i + 1) 段】\n" + note)
            }
            material = notes.joined(separator: "\n\n")
        }

        let sceneGuide = Scene.allCases.map { "- \($0.rawValue)（\($0.promptName)）：\($0.definition)。栏目：\($0.headings.joined(separator: "、"))" }
            .joined(separator: "\n")
        let sceneRule = fixedScene.map { "场景已经确定是 \($0.rawValue)，不要改。" }
            ?? "先判断场景，从下面的英文代号里选一个。"
        let system = """
        你是录音整理助手。使用者的职业是「\(profession.promptName)」，\(profession.promptFocus)

        \(sceneRule)
        \(sceneGuide)

        然后只输出一个 JSON 对象，不要任何别的文字：
        {
          "scene": "场景的英文代号",
          "title": "\(NotesLanguage.isEnglish ? "一句话英文标题，不超过 10 个单词" : "一句话标题，不超过 18 个字")，说清这段录音是什么事",
          "summary": "摘要，先说结论，长短见下面的详略要求",
          "sections": [{"heading": "所选场景的栏目名", "items": ["这一栏下的要点，写成完整的话"], "subsections": [{"heading": "这一栏下的子主题", "items": ["子主题下的要点"], "subsections": []}]}],
          "outline": [{"title": "录音中的具体话题", "points": ["该话题的要点"]}],
          "todos": ["后续要做的事，写清谁、做什么、什么时候；没有就给空数组"],
          "tags": ["2 到 5 个主题标签，名词，不带 #"],
          "people": ["出现的人名或称呼；没有就给空数组"]
        }

        详略要求（\(depth.promptName)）：
        \(depth.rules)

        要求：
        - outline 用作思维导图：把分散讨论的同一议题归并到一个分支，按首次提及排序；最多 20 个话题，每个最多 12 条要点。只写原文事实，区分提议、已作出的决定和待确认的问题，保留条件与分歧。
        - sections 必须使用所选场景的栏目名，某一栏没有内容就不要输出这一栏。
        - subsections 可以省略；要分时最多三级（栏目 → 子主题 → 细分要点），子主题的 heading 写成简短的名词短语，同一条要点只写在一处。
        - 只写录音里真有的内容。数字、金额、日期、人名照原样写，听不清的不要猜。
        - \(NotesLanguage.rule)
        """
        let user = "录音时长：\(promptDuration(duration))\n\n文字稿：\n\(material)"
        progress?(AnalysisProgress(step: .writing))
        let reply = try await chat(config, system: system, user: user, json: true,
                                   onText: reporter(progress, .writing, json: true))
        return try parse(reply, fixedScene: fixedScene, source: config.model)
    }

    /// 把流式回答的原文换成进度报给 `progress`
    private static func reporter(_ progress: (@Sendable (AnalysisProgress) -> Void)?, _ step: AnalysisProgress.Step,
                                 json: Bool) -> (@Sendable (String) -> Void)? {
        guard let progress else { return nil }
        return { raw in progress(.of(step, raw: raw, json: json)) }
    }

    static func parse(_ reply: String, fixedScene: Scene?, source: String) throws -> Analysis {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"),
              let obj = try? JSONSerialization.jsonObject(with: Data(reply[start...end].utf8)) as? [String: Any] else {
            throw AnalyzerError.badReply(String(localized: "不是 JSON"))
        }
        func strings(_ any: Any?) -> [String] {
            (any as? [Any] ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let sceneText = (obj["scene"] as? String ?? "").lowercased()
        let scene = fixedScene ?? Scene(rawValue: sceneText) ?? Scene.allCases.first { $0.promptName == sceneText || $0.name == sceneText } ?? .other
        let summary = (obj["summary"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { throw AnalyzerError.badReply(String(localized: "没有摘要")) }
        let sections = (obj["sections"] as? [Any] ?? []).compactMap { section($0)?.limited() }
        let outline = (obj["outline"] as? [Any] ?? []).compactMap { value -> OutlineItem? in
            guard let item = value as? [String: Any],
                  let title = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            return OutlineItem(title: String(title.prefix(60)), points: Array(strings(item["points"]).prefix(12)))
        }.prefix(20)
        return Analysis(scene: scene,
                        title: String((obj["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(30)),
                        summary: summary, outline: Array(outline), sections: sections, todos: strings(obj["todos"]),
                        tags: Array(strings(obj["tags"]).map { $0.replacingOccurrences(of: "#", with: "") }.prefix(8)),
                        people: Array(strings(obj["people"]).prefix(24)), source: source)
    }

    /// 模型回答里最多读几层，再深的整个不要；读到的超过三级的部分由 `NoteSection.limited` 并进第三级
    static let maxSectionNesting = 16

    /// 回答里的一栏和它的子主题；没有标题、或者哪一级都没有要点的不要。
    static func section(_ entry: Any, level: Int = 1) -> NoteSection? {
        guard level <= maxSectionNesting, let s = entry as? [String: Any] else { return nil }
        let heading = (s["heading"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let items = (s["items"] as? [Any] ?? []).compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let children = (s["subsections"] as? [Any] ?? []).compactMap { section($0, level: level + 1) }
        guard !heading.isEmpty, !items.isEmpty || !children.isEmpty else { return nil }
        return NoteSection(heading: heading, items: items, subsections: children)
    }

    // MARK: 没有模型时的粗整理

    /// 只靠关键词猜场景、截取开头当摘要。结果很粗，界面上会标明。
    static func fallback(transcript: String, duration: TimeInterval, fixedScene: Scene?) -> Analysis {
        let scored = Scene.allCases.map { s in (s, s.keywords.reduce(0) { $0 + transcript.components(separatedBy: $1).count - 1 }) }
        var scene = scored.max { $0.1 < $1.1 }.flatMap { $0.1 > 0 ? $0.0 : nil } ?? .other
        if scene == .other, duration < 90 { scene = .memo }
        let sentences = transcript.split(whereSeparator: { "。！？!?\n".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count > 3 }
        return Analysis(scene: fixedScene ?? scene,
                        title: String((sentences.first ?? "").prefix(16)),
                        summary: sentences.prefix(2).joined(separator: "。") + (sentences.isEmpty ? "" : "。"),
                        sections: [], todos: [], tags: [], people: [], source: "关键词规则")
    }

    static func split(_ text: String, size: Int) -> [String] {
        var out: [String] = []
        var rest = Substring(text)
        while rest.count > size {
            let cut = rest.index(rest.startIndex, offsetBy: size)
            // 尽量在句号处断开
            let window = rest[rest.index(cut, offsetBy: -min(400, size / 4))..<cut]
            let at = window.lastIndex(where: { "。！？\n".contains($0) }).map { rest.index(after: $0) } ?? cut
            out.append(String(rest[..<at]))
            rest = rest[at...]
        }
        if !rest.isEmpty { out.append(String(rest)) }
        return out
    }

    // MARK: 润色

    /// 每批多少句
    static let polishBatchSize = 30

    /// 同时发几批：云端 3 路；本机模型一次只跑一路，并发只会排队抢内存。
    static func polishWidth(_ config: LLMConfig) -> Int { config.builtIn ? 1 : 3 }

    /// 一共要分几批
    static func polishBatches(_ count: Int) -> Int { (count + polishBatchSize - 1) / polishBatchSize }

    /// 把一句句口语理顺：去语气词和重复、补标点，意思和信息不动。句数和顺序保持不变，这样每句还能对上时间。
    /// 每批 30 句，最多 `polishWidth` 批同时发，按批的位置拼回去；每做完一批报一次 (做完几批, 一共几批)。
    /// 个别批失败的那几句给 nil（原文照旧能看）；全部失败才算失败。
    static func polish(_ lines: [String], config: LLMConfig,
                       progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> [String?] {
        let batches = stride(from: 0, to: lines.count, by: polishBatchSize).map { Array(lines[$0..<min($0 + polishBatchSize, lines.count)]) }
        guard !batches.isEmpty else { return [] }
        var results = [[String]?](repeating: nil, count: batches.count)
        var lastError: Error?
        var done = 0
        await withTaskGroup(of: PolishedBatch.self) { group in
            var next = 0
            while next < min(polishWidth(config), batches.count) {
                startPolish(&group, index: next, batch: batches[next], config: config)
                next += 1
            }
            while let finished = await group.next() {
                if let cleaned = finished.lines { results[finished.index] = cleaned } else { lastError = finished.error }
                done += 1
                progress?(done, batches.count)
                if next < batches.count {
                    startPolish(&group, index: next, batch: batches[next], config: config)
                    next += 1
                }
            }
        }
        guard results.contains(where: { $0 != nil }) else {
            throw lastError ?? AnalyzerError.badReply(String(localized: "润色结果的句数对不上"))
        }
        var out: [String?] = []
        for (batch, cleaned) in zip(batches, results) {
            if let cleaned { out += cleaned.map { Optional($0) } } else { out += Array(repeating: nil, count: batch.count) }
        }
        return out
    }

    /// 一批润色的结果：成功时是整理好的句子，失败时是原因
    nonisolated private struct PolishedBatch: Sendable {
        var index: Int
        var lines: [String]?
        var error: (any Error)?
    }

    private static func startPolish(_ group: inout TaskGroup<PolishedBatch>, index: Int, batch: [String], config: LLMConfig) {
        group.addTask {
            do { return PolishedBatch(index: index, lines: try await polishBatch(batch, config: config)) }
            catch { return PolishedBatch(index: index, error: error) }
        }
    }

    private static func polishBatch(_ batch: [String], config: LLMConfig) async throws -> [String] {
        let numbered = batch.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        let reply = try await chat(config,
            system: """
            下面是一段录音的逐句文字稿，每行一句，前面有编号。请逐句整理成通顺的书面文字：
            - 去掉语气词和口头禅：呃、嗯、啊、哎、然后呢、就是、就是说、这个、那个、对应的、的话、怎么说呢、对吧。它们只是说话时的垫词时一律删掉；「这个」「那个」确实在指代东西时保留\n                - 去掉结巴和重复（「我我我」「去去去」「减减少」），一句话里说了两遍的意思只留一遍\n                - 说到一半改口的，只留改口之后的说法
            - 补好标点，改掉明显的同音错字
            - 不要增加原话里没有的内容，不要删掉任何信息，不要合并或拆分句子
            - 一句话被上下两行截断时，各行保持各自的内容，不要挪到别的行
            只输出一个 JSON 对象：{"lines": ["第 1 句整理后", "第 2 句整理后", …]}，数组长度必须和输入的行数相同。
            """,
            user: numbered, json: true)
        guard let a = reply.firstIndex(of: "{"), let b = reply.lastIndex(of: "}"),
              let obj = try? JSONSerialization.jsonObject(with: Data(reply[a...b].utf8)) as? [String: Any],
              let cleaned = obj["lines"] as? [String], cleaned.count == batch.count else {
            throw AnalyzerError.badReply(String(localized: "润色结果的句数对不上"))
        }
        return cleaned.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // MARK: 改写

    static func rewrite(material: String, instruction: String, profession: Profession, config: LLMConfig) async throws -> String {
        try await chat(config,
            system: """
            你是一位文字编辑。使用者的职业是「\(profession.promptName)」。下面是他一段录音的内容，请按要求改写。
            要求：\(instruction)
            只用录音里有的事实、观点和例子，不要编造数据或经历。录音里的口语垫词不要带进成品。
            直接输出成品，不要解释你做了什么。
            """,
            user: material, json: false)
    }

    // MARK: 问知识库

    static func answer(question: String, context: [(title: String, text: String)], config: LLMConfig) async throws -> String {
        let material = context.enumerated().map { "[\($0.offset + 1)]《\($0.element.title)》\n\($0.element.text)" }.joined(separator: "\n\n")
        return try await chat(config,
            system: "你根据用户自己的录音记录回答问题。只用下面给出的材料，材料里没有就直说没有记录到，不要编。回答简洁，用提问所用的语言回答，在相关句子后面用 [编号] 标出依据。",
            user: "材料：\n\(material)\n\n问题：\(question)", json: false)
    }
}


/// 纪要详略（设置 → 纪要）：按时长自动（默认）、总是精简或总是详尽。和闻笺 iPhone 版同一套规则
/// （app/ReviveKit/Sources/Assistant/SummaryDetail.swift）。
nonisolated enum SummaryDetail: String, CaseIterable, Identifiable, Sendable {
    case auto, concise, detailed
    var id: String { rawValue }
    var name: String {
        switch self {
        case .auto: String(localized: "按时长自动")
        case .concise: String(localized: "精简")
        case .detailed: String(localized: "详尽")
        }
    }

    enum Depth: Sendable {
        case concise, standard, detailed

        /// 写进提示词的档位名
        var promptName: String {
            switch self {
            case .concise: "精简"
            case .standard: "标准"
            case .detailed: "详尽"
            }
        }

        var rules: String {
            switch self {
            case .concise:
                """
                - summary 两到四句话。
                - sections 每条一句完整的话，只留最要紧的结论、事实和决定。
                - outline 3 到 7 个话题，每个话题 1 到 3 条要点。
                """
            case .standard:
                """
                - summary 写一段完整的话（四到六句）：先说结论，再交代主要依据和结果。
                - sections 每条一到两句，写清是什么、为什么、结果如何；重要的数字和理由不要省。
                - outline 覆盖录音里谈到的每个话题，每个话题 2 到 5 条要点。
                """
            case .detailed:
                """
                - 纪要要让没听录音的人也能了解全貌，不要过度压缩。
                - summary 写一到两段完整的概括：先说结论，再交代背景、讨论的主要过程和最后的结果。
                - sections 充分展开：写清背景、各方观点和理由、论据与数据、方案对比、分歧与结论；每条可以写二到四句，宁可多写一条，也不要漏掉讨论过的要点。
                - outline 完整覆盖录音里谈到的每一个议题，不要省略议题，每个议题 3 到 12 条要点。
                """
            }
        }
    }

    /// 按时长自动：15 分钟以内精简，45 分钟以上详尽，中间标准。没有时长的（导入的文字）按每分钟约 200 字估。
    func depth(duration: TimeInterval, characters: Int) -> Depth {
        switch self {
        case .concise: return .concise
        case .detailed: return .detailed
        case .auto:
            let minutes = duration > 0 ? Int(duration) / 60 : characters / 200
            if minutes < 15 { return .concise }
            return minutes < 45 ? .standard : .detailed
        }
    }
}

/// 纪要用什么语言写（设置 → 通用 → 语言里的「纪要语言」）：默认跟着界面语言，也可以固定中文或英文。
/// 只管模型写的纪要、标题、摘要、待办、标签和长录音的分段要点；英语学习模式的讲解仍用中文（给中文母语者学英语用）。
nonisolated enum NotesLanguage {
    /// UserDefaults "notesLanguage"：auto（默认）/ zh-Hans / en
    static var isEnglish: Bool {
        switch UserDefaults.standard.string(forKey: "notesLanguage") ?? "auto" {
        case "en": return true
        case "zh-Hans": return false
        default: return (Bundle.main.preferredLocalizations.first ?? "zh-Hans").hasPrefix("en")
        }
    }

    static var promptName: String { isEnglish ? "英文（English）" : "简体中文" }

    /// 写进整理提示词的那一条要求
    static var rule: String {
        isEnglish
            ? "全部用英文（English）写：title、summary、sections 的 heading 和 items、outline 的 title 和 points、todos、tags 都用英文；heading 把所选场景的栏目名译成英文。人名、专有名词照原样。"
            : "全部用简体中文。"
    }
}

/// 一行行读流式回答（SSE）：`data: {...}` 里的 `choices[0].delta.content` 拼起来，`data: [DONE]` 结束。
/// 注释行和别的字段跳过。一个事件都没有的回答（服务不支持流式）留着，最后按普通回答读。
/// 和闻笺 iPhone 版的 StreamReader（app/ReviveKit/Sources/Assistant/ChatClient.swift）同一套规则。
nonisolated struct SSEReader {
    /// 到目前为止的回答原文（可能带 <think>）
    private(set) var text = ""
    private(set) var isDone = false
    private var sawEvent = false
    /// 有的服务最后只发一个带 finish_reason 的块，不发 [DONE]
    private var sawFinish = false
    private var plain = ""

    /// 读一行；这一行让 `text` 变了就返回 true。事件里带着服务的错误时抛出。
    mutating func feed(_ line: String) throws -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else {
            if !sawEvent { plain += line + "\n" }
            return false
        }
        sawEvent = true
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { isDone = true; return false }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any] else { return false }
        if let error = obj["error"] as? [String: Any], let message = error["message"] as? String {
            throw AnalyzerError.badReply(message)
        }
        guard let choice = (obj["choices"] as? [[String: Any]])?.first else { return false }
        if choice["finish_reason"] is String { sawFinish = true }
        guard let piece = (choice["delta"] as? [String: Any])?["content"] as? String, !piece.isEmpty else { return false }
        text += piece
        return true
    }

    /// 整段回答。流式的没等到 [DONE] 或 finish_reason 就断了，算没收完（网络断了），不能当完整的纪要用。
    func finish() throws -> String {
        if sawEvent {
            guard isDone || sawFinish else { throw AnalyzerError.unreachable(String(localized: "回答在中途断开了")) }
            return text
        }
        guard let root = try? JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any],
              let choices = root["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw AnalyzerError.badReply(String(localized: "没有 choices"))
        }
        return content
    }
}

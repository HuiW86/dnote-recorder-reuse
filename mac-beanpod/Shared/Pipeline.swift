import struct Assistant.SummaryTemplate
import UserNotifications
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BeanKit
import Foundation
import Glossary
import MeetingDocuments

/// The inputs of one formal summary (`BeanStore.summaryInput`).
nonisolated struct SummaryInput {
    var transcript: String
    var fixedScene: Scene?
    var template: SummaryTemplate?
    var candidates: [SummaryTemplate]
    var profession: Profession
    var detail: SummaryDetail
}

/// Which engine a (re)transcription asks for. `.automatic` follows the engine chosen in Settings;
/// `.local` never sends audio anywhere, whatever Settings says; `.cloud` uses the cloud service.
nonisolated enum TranscriptionRoute: Equatable {
    case automatic, local, cloud
}

/// The engine that actually runs for one transcription.
nonisolated enum TranscriptionEngine: Equatable {
    case cloud, qwen, system
}

/// 录音下载之后的流水线：转写 → 判场景、出纪要。再加上知识库的检索、问答和导出。
extension BeanStore {
    // MARK: 流水线

    func refreshASRAvailability() {
        asrAvailable = QwenASR.locateServer(custom: settings.llamaServerPath) != nil && QwenASR.locateModel() != nil
        localLLMReady = QwenASR.locateServer(custom: settings.llamaServerPath) != nil && LocalLLM.modelURL != nil
    }

    /// 云端（或用户自己填的任何服务）的配置。
    var cloudConfig: LLMConfig? {
        settings.llmConfigured ? LLMConfig(baseURL: settings.llmBaseURL, model: settings.llmModel, key: settings.llmKey) : nil
    }

    /// 现在有没有能用的分析模型（云端配好了，或者本机模型下好了）。
    var analysisAvailable: Bool {
        switch settings.analysisMode {
        case .cloud: cloudConfig != nil
        case .local: localLLMReady
        case .auto: cloudConfig != nil || localLLMReady
        }
    }

    /// 按设置的先后顺序，挨个试能用的模型，直到有一个成功。
    func withLLM<T: Sendable>(_ work: @Sendable (LLMConfig) async throws -> T) async throws -> T {
        var lastError: Error = AnalyzerError.notConfigured
        if settings.analysisMode != .local, let cloud = cloudConfig {
            do { return try await work(cloud) } catch {
                lastError = error
                addLog("云端分析模型失败：\(error.localizedDescription)")
            }
        }
        if settings.analysisMode != .cloud, localLLMReady {
            do {
                let local = try await LocalLLM.shared.ensureRunning(serverPath: settings.llamaServerPath)
                return try await work(local)
            } catch {
                lastError = error
                addLog("本机分析模型失败：\(error.localizedDescription)")
            }
        }
        throw lastError
    }

    /// Picks the engine for one transcription.
    /// - `.local` stays on this Mac: Qwen when it is ready (unless Settings chose system recognition), else system recognition.
    /// - `.cloud` / `.automatic` with Settings on cloud use the cloud service when it is configured, else fall back like before.
    static func transcriptionEngine(route: TranscriptionRoute, preferred: AppSettings.Engine,
                                    cloudConfigured: Bool, qwenReady: Bool) -> TranscriptionEngine {
        switch route {
        case .local:
            return preferred != .apple && qwenReady ? .qwen : .system
        case .cloud, .automatic:
            if (route == .cloud || preferred == .cloud), cloudConfigured { return .cloud }
            return preferred == .qwen && qwenReady ? .qwen : .system
        }
    }

    /// 转写并整理一条录音。已有文字稿时只重新整理。
    /// `route` only matters when it transcribes: `.local` / `.cloud` override the engine chosen in Settings.
    func process(_ id: UInt32, retranscribe: Bool = false, route: TranscriptionRoute = .automatic) {
        guard recordings.contains(where: { $0.id == id && $0.downloaded }), stages[id] == nil else { return }
        // 重新转写：旧文字稿先留着，新的转出来了再换；转失败了旧的还在
        if retranscribe { retranscribing.insert(id) }
        transcriptionRoutes[id] = route == .automatic ? nil : route
        stages[id] = .queued
        workQueue.append(id)
        guard launchWorker, worker == nil else { return }
        worker = Task { [weak self] in
            while let self {
                while !self.workQueue.isEmpty {
                    let next = self.workQueue.removeFirst()
                    // Speakers are worked out again only for a transcript made in this pass (`run`
                    // replaces the sentences, so they carry no speakers yet); a re-summary leaves them.
                    let transcribes = self.retranscribing.contains(next)
                        || (self.recordings.first { $0.id == next }?.transcript ?? "").isEmpty
                    let completed = await self.run(next)
                    self.analysisLive[next] = nil
                    if completed {
                        // 纪要已经存好：先告诉用户，再单独润色文字稿（不再挂在「整理中」底下）
                        self.announceDone(next)
                        await self.polishTranscript(next)
                        // 长录音（10 分钟以上）接着分章节，和 iPhone 一样；失败了不打扰，纪要页上可以再点
                        if let r = self.recordings.first(where: { $0.id == next }), Chapters.makesAutomatically(r),
                           let by = r.analyzedBy, by != "关键词规则", by != "—" {
                            await self.chapterRecording(next, quietly: true)
                        }
                        // 录完重算发言人（X30）：开关开着、本机有模型才做；失败只记日志
                        if transcribes { await self.relabelSpeakers(next) }
                    }
                    self.retranscribing.remove(next)
                    self.transcriptionRoutes[next] = nil
                    self.stages[next] = nil
                    guard completed else { continue }
                    // 外语素材：整理完顺手译成目标语言
                    if self.settings.autoTranslate, let r = self.recordings.first(where: { $0.id == next }),
                       r.isMaterial, self.needsTranslation(r) {
                        self.translate(next)
                    }
                }
                await QwenASR.shared.stop()   // 干完活就把模型从内存里放掉
                await LocalLLM.shared.stop()
                // 停模型要等一会儿，这期间新排进来的录音看到 worker 还在就不会另起一个；
                // 所以停完再看一眼队列，空了才放手，免得把它晾在「排队中」
                if self.workQueue.isEmpty { self.worker = nil; return }
            }
        }
    }

    /// 豆仓现在是不是在前台。
    static var appIsActive: Bool {
        #if os(macOS)
        NSApp.isActive
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    /// 一条录音整理好了。豆仓不在前台时发一条系统通知，点一下就打开那条录音。
    /// 窗口顶上滑出一句；豆仓不在最前面时（比如窗口关着、在用别的软件），同时发一条系统通知，免得错过。
    func announce(_ icon: String, _ text: String, body: String = "", seconds: Double = 5) {
        toast(icon, text, seconds: seconds)
        addLog("提示：\(text)")
        guard !Self.appIsActive else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationRouter.shared
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = text
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: "bean-connect", content: content, trigger: nil))
        }
    }

    private func announceDone(_ id: UInt32) {
        guard !Self.appIsActive, let r = recordings.first(where: { $0.id == id }), r.isAnalyzed else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationRouter.shared
        let title = r.displayTitle, summary = r.summary ?? "", todos = r.todos.count
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = String(localized: "整理好了：\(title)")
            content.body = (todos > 0 ? String(localized: "\(todos) 件待办。") : "") + summary
            content.sound = .default
            content.userInfo = ["recording": Int(id)]
            try? await center.add(UNNotificationRequest(identifier: "done-\(id)", content: content, trigger: nil))
        }
    }

    /// Recordings eligible for one-click batch transcription & analysis.
    /// Excludes D·NOTE card recordings (copy-only; never auto-processed or uploaded) and dictation.
    var pendingBatchRecordings: [Recording] {
        recordings.filter { $0.downloaded && !$0.isAnalyzed && !$0.isDictation && !$0.isDNoteCard && stages[$0.id] == nil }
    }

    func processAllPending() {
        // Respect D·NOTE copy-only boundary: never batch-process card recordings automatically.
        pendingBatchRecordings.forEach { process($0.id) }
    }

    private func index(_ id: UInt32) -> Int? { recordings.firstIndex { $0.id == id } }

    var qwenFallbackReason: String {
        QwenASR.locateServer(custom: settings.llamaServerPath) == nil
            ? String(localized: "缺少 llama-server，暂用系统语音识别。请在本机运行环境中安装或指定程序位置。")
            : String(localized: "缺少 Qwen 模型，暂用系统语音识别。请先下载模型。")
    }

    private func transcribeSystemRecording(_ rec: Recording) async throws -> [Segment] {
        let audio = wavURL(rec.id)
        let modified = try audio.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let language = settings.language
        var draft = rec.systemSpeechDraft ?? SystemSpeechDraft(language: language, modified: modified)
        if draft.language != language || draft.modified != modified {
            draft = SystemSpeechDraft(language: language, modified: modified)
        }
        try await Transcriber.transcribe(audio, language: language, startingAtMs: draft.endMs,
                                         hotwords: settings.hotwords) { end, total, segments in
            guard let i = self.index(rec.id) else { throw CancellationError() }
            draft.endMs = end
            draft.segments.append(contentsOf: segments)
            let previous = self.recordings[i].systemSpeechDraft
            self.recordings[i].systemSpeechDraft = draft
            guard self.saveLibrary() else {
                self.recordings[i].systemSpeechDraft = previous
                throw CocoaError(.fileWriteUnknown)
            }
            self.stages[rec.id] = .transcribing(Double(end) / Double(total))
        }
        guard !draft.segments.isEmpty || (rec.transcript ?? "").isEmpty else {
            if let i = index(rec.id) {
                recordings[i].systemSpeechDraft = nil
                saveLibrary()
            }
            throw TranscribeError.failed(String(localized: "没有识别到语音。"))
        }
        return draft.segments
    }

    private func run(_ id: UInt32) async -> Bool {
        guard let rec = recordings.first(where: { $0.id == id }) else { return false }

        // 1. 转写
        if (rec.transcript ?? "").isEmpty || retranscribing.contains(id) {
            stages[id] = .transcribing(0)
            do {
                let segments: [Segment], engine: String
                refreshASRAvailability()
                let route = transcriptionRoutes[id] ?? .automatic
                let choice = Self.transcriptionEngine(route: route, preferred: settings.engine,
                                                      cloudConfigured: settings.asrConfig != nil, qwenReady: asrAvailable)
                if choice == .cloud, let asr = settings.asrConfig {
                    // 云端转写：录音会发给用户自己填的那家服务商
                    segments = try await CloudASR.transcribe(wavURL(id), config: asr, language: settings.language,
                                                             hotwords: settings.hotwords) { fraction in
                        Task { @MainActor [weak self] in
                            if case .transcribing = self?.stages[id] { self?.stages[id] = .transcribing(fraction) }
                        }
                    }
                    engine = "云端 · \(asr.model)"
                } else if choice == .qwen {
                    segments = try await QwenASR.shared.transcribe(wavURL(id), serverPath: settings.llamaServerPath,
                                                                   context: settings.qwenContext) { fraction in
                        Task { @MainActor [weak self] in
                            if case .transcribing = self?.stages[id] { self?.stages[id] = .transcribing(fraction) }
                        }
                    }
                    engine = QwenASR.displayName
                } else {
                    // Qwen was wanted (Settings, or a forced local run) but is not ready
                    if settings.engine == .qwen || (route == .local && settings.engine == .cloud) {
                        toast("waveform", qwenFallbackReason, seconds: 8)
                        addLog(qwenFallbackReason)
                    }
                    segments = try await transcribeSystemRecording(rec)
                    engine = "系统语音识别"
                }
                guard let i = index(id) else { return false }
                let previous = recordings[i]
                recordings[i].systemSpeechDraft = nil
                recordings[i].segments = segments.map { Segment(start: $0.start, text: applyVocabulary($0.text)) }
                recordings[i].transcript = recordings[i].segments.map(\.text).joined(separator: "\n")
                recordings[i].transcribedBy = engine
                guard saveLibrary() else {
                    recordings[i] = previous
                    throw CocoaError(.fileWriteUnknown)
                }
            } catch {
                var detail = error.localizedDescription
                if let draft = recordings.first(where: { $0.id == id })?.systemSpeechDraft {
                    detail += String(localized: "\n已保存到 \(spokenDuration(Double(draft.endMs) / 1000))，可以继续转写。")
                }
                let kept = !(rec.transcript ?? "").isEmpty
                problem = Problem(title: String(localized: "「\(rec.displayTitle)」没转写出来"),
                                  detail: detail + (kept ? String(localized: "\n原来的文字稿和纪要都留着没动，可以再试一次。") : String(localized: "\n录音本身没问题，可以再试一次。")),
                                  action: .retryTranscription(id, route: transcriptionRoutes[id] ?? .automatic))
                return false
            }
        }

        // 2. 整理
        guard let i = index(id), let spoken = recordings[i].transcript else { return false }
        // 我的模板（SummaryTemplatesMac.swift）：刚选的模板用掉一次；否则默认模板，或让模型按适用场合挑
        let templates = MacSummaryTemplates.shared.take(for: id, sceneLocked: recordings[i].sceneLocked)
        let input = summaryInput(recordings[i], template: templates.template, candidates: templates.candidates)
        let transcript = input.transcript
        guard transcript.count >= 8 else {
            recordings[i].outline = []
            recordings[i].sections = []
            recordings[i].summary = spoken.isEmpty ? String(localized: "这条录音里没有识别到说话内容。") : spoken
            recordings[i].scene = recordings[i].scene ?? .other
            recordings[i].analyzedBy = "—"
            saveLibrary()
            return true
        }
        stages[id] = .analyzing
        analysisLive[id] = nil
        let chosen = input.template, candidates = input.candidates, fixed = input.fixedScene
        var result: Analysis
        refreshASRAvailability()
        if analysisAvailable {
            // 转写模型和分析模型不同时占内存
            await QwenASR.shared.stop()
            let profession = input.profession, detail = input.detail, duration = rec.duration
            do {
                // 纪要实时预览：每一步、写了多少字、能读出来的标题和栏目，交给详情页和列表
                let report: @Sendable (AnalysisProgress) -> Void = { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.stages[id] == .analyzing else { return }
                        self.analysisLive[id] = progress
                    }
                }
                result = try await withLLM { config in
                    try await Analyzer.analyze(transcript: transcript, duration: duration, profession: profession, fixedScene: fixed,
                                               template: chosen, candidates: candidates,
                                               detail: detail, config: config, progress: report)
                }
            } catch {
                problem = Problem(title: String(localized: "「\(rec.displayTitle)」没出完整纪要"), detail: String(localized: "分析模型这次没接通，先按关键词粗略分了类。\n原因：\(error.localizedDescription)\n检查一下设置里的分析模型，然后在这条录音上点「重新整理纪要」。"), action: .settings)
                result = Analyzer.fallback(transcript: spoken, duration: rec.duration, fixedScene: fixed)
            }
        } else {
            result = Analyzer.fallback(transcript: spoken, duration: rec.duration, fixedScene: fixed)
        }
        guard let j = index(id) else { return false }
        // 已经有模型出的纪要，这次模型没接通只能按关键词粗分：别用粗分把好的纪要、待办盖掉
        if result.source == "关键词规则", recordings[j].summary != nil,
           let before = recordings[j].analyzedBy, before != "关键词规则", before != "—" {
            problem = Problem(title: String(localized: "「\(rec.displayTitle)」这次没重新整理"),
                              detail: String(localized: "分析模型没接通，原来的纪要和待办都留着没动。检查一下设置里的分析模型，再点「重新整理纪要」。"),
                              action: .settings)
            return false
        }
        recordings[j].scene = result.scene
        // 设置里关了「生成纪要时自动更新名称」就不动名字；自己改过的名字也不动
        if settings.autoTitleOnSummary, !recordings[j].titleEdited, !result.title.isEmpty { recordings[j].title = result.title }
        recordings[j].summary = result.summary
        recordings[j].outline = result.outline
        recordings[j].sections = result.sections
        // 重新整理时保留已经勾掉的待办
        let done = Set(recordings[j].todos.filter(\.done).map(\.text))
        recordings[j].todos = result.todos.map { Todo(text: $0, done: done.contains($0)) }
        if !recordings[j].tagsEdited { recordings[j].tags = result.tags }   // 自己改过的标签不覆盖
        recordings[j].people = result.people
        recordings[j].analyzedBy = result.source
        saveLibrary()
        // 纪要存好了，「整理纪要」这一步到此为止；润色文字稿是下一步（polishTranscript）
        return true
    }

    /// 3. 润色：每句出一个去掉语气词、理顺了的版本，原文照旧留着。纪要这时已经存好、能看能改能导出，
    /// 所以单独算一步（`.polishing(done:total:)`，列表和详情页显示「润色 4/20」），不再显示成「整理中」。
    func polishTranscript(_ id: UInt32) async {
        guard let j = index(id), let by = recordings[j].analyzedBy, by != "—" else { return }
        let raw = recordings[j].segments
        guard !raw.isEmpty, raw.contains(where: { $0.clean == nil }) else { return }
        guard by != "关键词规则" else {
            // 没有分析模型时，至少用规则把语气词去掉
            for n in recordings[j].segments.indices { recordings[j].segments[n].clean = stripFillers(recordings[j].segments[n].text) }
            saveLibrary()
            return
        }
        let texts = raw.map(\.text)
        stages[id] = .polishing(done: 0, total: Analyzer.polishBatches(texts.count))
        let report: @Sendable (Int, Int) -> Void = { [weak self] done, total in
            Task { @MainActor in
                guard let self, case .polishing? = self.stages[id] else { return }
                self.stages[id] = .polishing(done: done, total: total)
            }
        }
        guard let cleaned = try? await withLLM({ config in try await Analyzer.polish(texts, config: config, progress: report) }),
              let k = index(id), recordings[k].segments.count == cleaned.count else { return }
        for n in cleaned.indices {
            // 润色期间用户自己改过的句子不盖掉
            guard let line = cleaned[n], !line.isEmpty,
                  recordings[k].segments[n].text == raw[n].text, recordings[k].segments[n].clean == raw[n].clean else { continue }
            recordings[k].segments[n].clean = applyVocabulary(line)
        }
        saveLibrary()
    }

    // MARK: 文字稿的修改

    /// 转写落库前的强制替换（X23，prd.md §5.15）：只换开着「强制替换」的错写，按 `position` 依次换。
    /// 迁来的旧纠错词库都开着，顺序照原来的列表，结果和以前逐字相同；改一句新学到的不在其中。
    func applyVocabulary(_ text: String) -> String {
        settings.glossary.applyForced(to: text)
    }

    /// 用户手动改了一句。如果只是把一个词换成了另一个词，就问他要不要全部替换并记住。
    func editSegment(_ id: UInt32, start: TimeInterval, to newText: String, clean: Bool) {
        guard let i = index(id), let n = recordings[i].segments.firstIndex(where: { $0.start == start }) else { return }
        let old = clean ? (recordings[i].segments[n].clean ?? recordings[i].segments[n].text) : recordings[i].segments[n].text
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != old, !text.isEmpty else { return }
        if clean { recordings[i].segments[n].clean = text } else { recordings[i].segments[n].text = text }
        recordings[i].transcript = recordings[i].segments.map(\.text).joined(separator: "\n")
        saveLibrary()
        if let (wrong, right) = Self.changedSpan(from: old, to: text) {
            pendingFix = PendingFix(recording: id, wrong: wrong, right: right)
        }
    }

    /// 找出改动的那一小段：去掉两头相同的部分，剩下的就是「错的 → 对的」。改动太大或只是删字加字就不算。
    nonisolated static func changedSpan(from old: String, to new: String) -> (String, String)? {
        let a = Array(old), b = Array(new)
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        var wrong = String(a[head..<(a.count - tail)]), right = String(b[head..<(b.count - tail)])
        // 只改了一个字时，把前后各一个字带上，免得替换时误伤别的地方
        if wrong.count == 1, right.count >= 1, head > 0 {
            wrong = String(a[head - 1]) + wrong; right = String(a[head - 1]) + right
        }
        guard wrong.count >= 2, wrong.count <= 12, right.count >= 1, right.count <= 16, wrong != right else { return nil }
        return (wrong, right)
    }

    /// `replaceWord` 的结果：改了几处，以及「记进词库」有没有真的存下来。
    struct WordReplacement {
        var count: Int
        /// 要求记住、且记进词库并写盘成功（或词库里本来就有这一条）。
        var remembered = false
        /// 要求记住但没存下来（写盘失败、词库文件不可写）。界面据此说「词库保存失败」。
        var glossaryError: (any Error)?
    }

    /// 「应该是」为空（把词删掉）时不能记进词库：标准写法不能为空（prd.md §5.15），界面也不给勾「记住」。
    nonisolated static func canRemember(right: String) -> Bool {
        !right.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 把一个词全部换掉。remember：记进词库（学到的，只作提示，不自动替换），`right` 为空时不记。
    /// everywhere：所有录音都改，否则只改这一条。文字稿照改，词库存不下来时在结果里说。
    @discardableResult
    func replaceWord(_ wrong: String, with right: String, in id: UInt32?, everywhere: Bool, remember: Bool) -> WordReplacement {
        guard !wrong.isEmpty, wrong != right else { return WordReplacement(count: 0) }
        var count = 0
        for i in recordings.indices where everywhere || recordings[i].id == id {
            for n in recordings[i].segments.indices {
                count += recordings[i].segments[n].text.components(separatedBy: wrong).count - 1
                recordings[i].segments[n].text = recordings[i].segments[n].text.replacingOccurrences(of: wrong, with: right)
                recordings[i].segments[n].clean = recordings[i].segments[n].clean?.replacingOccurrences(of: wrong, with: right)
            }
            if !recordings[i].segments.isEmpty {
                recordings[i].transcript = recordings[i].segments.map(\.text).joined(separator: "\n")
            } else if let t = recordings[i].transcript {
                count += t.components(separatedBy: wrong).count - 1
                recordings[i].transcript = t.replacingOccurrences(of: wrong, with: right)
            }
        }
        var result = WordReplacement(count: count)
        if remember, Self.canRemember(right: right) {
            do {
                try learn(wrong: wrong, right: right)
                result.remembered = true
            } catch {
                result.glossaryError = error
            }
        }
        saveLibrary()
        return result
    }

    /// 改一句学到的「错的 → 对的」记进词库（ADR-015 第 4 条）：新错写 `source = learned`、不强制替换，
    /// 只做热词和候选；已经指向同一个写法时什么都不变；原来指向别处的移过来并关掉强制替换。
    /// 存不下来时词库不变、写日志并把错误抛给调用方。
    func learn(wrong: String, right: String, now: Date = .now) throws {
        do { try settings.changeGlossary { try $0.learn(wrong: wrong, right: right, now: now) } }
        catch {
            addLog("「\(wrong) → \(right)」没能记进词库：\(error.localizedDescription)")
            throw error
        }
    }

    // MARK: 说话人

    func setSpeaker(_ id: UInt32, start: TimeInterval, to speaker: Int?) {
        guard let i = index(id), let n = recordings[i].segments.firstIndex(where: { $0.start == start }) else { return }
        recordings[i].segments[n].speaker = speaker
        saveLibrary()
    }

    /// 新增一位说话人，并把这一句标给他。
    func addSpeaker(_ id: UInt32, start: TimeInterval) {
        guard let i = index(id) else { return }
        recordings[i].speakers.append(String(localized: "说话人 \(recordings[i].speakers.count + 1)"))
        setSpeaker(id, start: start, to: recordings[i].speakers.count - 1)
    }

    func renameSpeaker(_ id: UInt32, _ speaker: Int, to name: String) {
        guard let i = index(id), recordings[i].speakers.indices.contains(speaker) else { return }
        let n = name.trimmingCharacters(in: .whitespaces)
        if !n.isEmpty { recordings[i].speakers[speaker] = n; saveLibrary() }
    }

    // MARK: 手动修改

    func setScene(_ id: UInt32, _ scene: Scene) {
        guard let i = index(id), recordings[i].scene != scene || !recordings[i].sceneLocked else { return }
        recordings[i].scene = scene
        recordings[i].sceneLocked = true
        saveLibrary()
        // 场景换了，栏目也跟着换，重新整理一遍。Picking a scene is not asking to send a card
        // recording to a service: with the card switch off it waits for 「重新整理纪要」 (#181 review).
        if recordings[i].transcript != nil, analysisAvailable, mayProcessWithoutAsking(recordings[i]) { process(id) }
    }

    func toggleTodo(_ id: UInt32, _ todo: UUID) {
        guard let i = index(id), let t = recordings[i].todos.firstIndex(where: { $0.id == todo }) else { return }
        recordings[i].todos[t].done.toggle()
        saveLibrary()
    }

    func toggleStar(_ id: UInt32) {
        guard let i = index(id) else { return }
        recordings[i].starred.toggle()
        saveLibrary()
    }

    // MARK: 知识库

    struct KnowledgeItem: Identifiable {
        let id: String
        let text: String
        let heading: String
        let recordingID: UInt32
        let title: String
        let scene: Scene
        let date: Date?
        let tags: [String]
    }

    /// 所有整理过的录音里抽出来的要点，就是知识库的全部内容，不用手动添加。
    var knowledge: [KnowledgeItem] {
        recordings.filter(\.isAnalyzed).flatMap { r in
            var out: [KnowledgeItem] = []
            for s in r.sections {
                // 子主题、细分要点里的要点也算，标题写成「栏目 › 子主题」；扁平的一栏编号和以前一样
                var n = 0
                s.walk { part, level in
                    let heading = level == 1 ? s.heading : "\(s.heading) › \(part.heading)"
                    for item in part.items {
                        out.append(KnowledgeItem(id: "\(r.id)-\(s.heading)-\(n)", text: item, heading: heading, recordingID: r.id,
                                                 title: r.displayTitle, scene: r.scene ?? .other, date: r.date, tags: r.tags))
                        n += 1
                    }
                }
            }
            return out
        }
    }

    /// 所有标签和各自用在几条上，多的排前面（去掉井号，同一条里重复的只算一次）。
    var allTags: [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for r in recordings {
            for t in Set(r.tags.map(Self.cleanTag)) where !t.isEmpty { counts[t, default: 0] += 1 }
        }
        return counts.map { (tag: $0.key, count: $0.value) }.sorted { ($0.count, $1.tag) > ($1.count, $0.tag) }
    }

    var openTodos: [(recording: Recording, todo: Todo)] {
        recordings.flatMap { r in r.todos.filter { !$0.done }.map { (recording: r, todo: $0) } }
    }

    struct SearchHit: Identifiable {
        let id: String
        let recordingID: UInt32
        let title: String
        let scene: Scene
        let snippet: String
        let time: TimeInterval?
    }

    struct SearchFilter: Equatable {
        var scene: Scene?
        var person: String?
        /// 只看最近多少天，nil 是不限。
        var days: Int?
        var isEmpty: Bool { scene == nil && person == nil && days == nil }
    }

    var allPeople: [String] {
        Dictionary(recordings.flatMap(\.people).map { ($0, 1) }, uniquingKeysWith: +).sorted { $0.value > $1.value }.map(\.key)
    }

    /// 在标题、摘要、要点和文字稿里找，可以再按场景、人物、时间收窄。
    /// 文字稿的命中带时间，可以直接跳过去听。关键词留空时列出符合筛选条件的录音。
    func search(_ query: String, filter: SearchFilter = SearchFilter()) -> [SearchHit] {
        let words = query.split(separator: " ").map(String.init)
        guard !words.isEmpty || !filter.isEmpty else { return [] }
        let since = filter.days.map { Calendar.current.date(byAdding: .day, value: -$0, to: Calendar.current.startOfDay(for: .now))! }
        var hits: [SearchHit] = []
        for r in knowledgeRecordings {
            let scene = r.scene ?? .other
            if let s = filter.scene, s != scene { continue }
            if let p = filter.person, !(r.people.contains(p) || (r.transcript ?? "").contains(p)) { continue }
            if let since, (r.date ?? .distantPast) < since { continue }
            if words.isEmpty {
                hits.append(SearchHit(id: "\(r.id)", recordingID: r.id, title: r.displayTitle, scene: scene,
                                      snippet: r.summary ?? String((r.transcript ?? "").prefix(80)), time: nil))
                continue
            }
            // 多个词要求都在这条录音里出现，再把每处命中列出来
            let whole = [r.displayTitle, r.summary ?? "", r.sections.flatMap(\.allLines).joined(separator: " "), r.transcript ?? "",
                         r.people.joined(separator: " "), r.tags.joined(separator: " ")].joined(separator: " ")
            guard words.allSatisfy({ whole.range(of: $0, options: .caseInsensitive) != nil }) else { continue }
            func add(_ text: String, _ key: String, time: TimeInterval? = nil) {
                guard let range = words.lazy.compactMap({ text.range(of: $0, options: .caseInsensitive) }).first else { return }
                let from = text.index(range.lowerBound, offsetBy: -30, limitedBy: text.startIndex) ?? text.startIndex
                let to = text.index(range.upperBound, offsetBy: 50, limitedBy: text.endIndex) ?? text.endIndex
                hits.append(SearchHit(id: "\(r.id)-\(key)", recordingID: r.id, title: r.displayTitle, scene: scene,
                                      snippet: (from > text.startIndex ? "…" : "") + text[from..<to] + (to < text.endIndex ? "…" : ""), time: time))
            }
            let before = hits.count
            add(r.displayTitle, "title")
            if let s = r.summary { add(s, "summary") }
            for sec in r.sections {
                var n = 0
                sec.walk { part, _ in
                    for item in part.items { add(item, "\(sec.heading)\(n)"); n += 1 }
                }
            }
            for seg in r.segments { add(seg.text, "seg\(seg.start)", time: seg.start) }
            if hits.count == before, r.segments.isEmpty, let t = r.transcript { add(t, "text") }
        }
        return hits
    }

    /// 问知识库（闻笺 X32）：先在这台 Mac 上找出和问题共有字词的文字稿原话和纪要片段，只把这些交给分析模型。
    /// 用云端模型时先出发送卡片，写明会发出几条录音的几段（`pendingAsk`）；只用本机模型时不出。
    func ask(_ question: String) {
        guard analysisAvailable, !asking else { return }
        let q = question.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        let passages = AskPassages.find(q, in: knowledgeRecordings)
        guard !passages.isEmpty else {
            answer = String(localized: "记录里没有找到和这个问题相关的内容。"); answerCitations = []; return
        }
        let pending = AskPending(question: q, passages: passages)
        let leavesMac = settings.analysisMode != .local && cloudConfig != nil
        if leavesMac && askConfirmsSources {
            pendingAsk = pending
        } else {
            sendAsk(pending)
        }
    }

    /// 章节速览（闻笺 X27，#237）：纪要页上点「生成章节」「重新分章」。只发文字稿的文字，不发音频。
    func makeChapters(_ id: UInt32) {
        guard analysisAvailable, !chaptering.contains(id) else { return }
        Task {
            await chapterRecording(id, quietly: false)
            if worker == nil { await LocalLLM.shared.stop() }
        }
    }

    /// Asks the analysis model for chapters with ChapterRules (the iPhone's prompt) and keeps them
    /// with the fingerprint of the transcript they were made from. `quietly`: after the notes of a
    /// long recording, a failure only goes to the log.
    func chapterRecording(_ id: UInt32, quietly: Bool) async {
        guard !chaptering.contains(id), let r = recordings.first(where: { $0.id == id }), r.segments.count > 1 else { return }
        let segments = r.segments
        let lines = segments.map(\.text)
        guard ChapterRules.hasText(lines) else { return }
        chaptering.insert(id)
        defer { chaptering.remove(id) }
        let user = ChapterRules.userMessage(lines)
        do {
            let reply = try await withLLM { config in
                try await Analyzer.chat(config, system: ChapterRules.systemPrompt, user: user, json: true)
            }
            let chapters = Chapters.make(ChapterRules.parse(reply, lineCount: lines.count), segments: segments)
            guard !chapters.isEmpty else { throw AnalyzerError.badReply(String(localized: "没有读出章节")) }
            // The transcript may have changed while waiting: keep these only for the one they came from.
            guard let j = index(id), recordings[j].segments.map(\.text) == lines else { return }
            recordings[j].chapters = chapters
            recordings[j].chaptersFor = Chapters.fingerprint(segments)
            saveLibrary()
            if !quietly { toast("list.bullet.rectangle", String(localized: "分成了 \(chapters.count) 章")) }
        } catch {
            addLog("「\(r.displayTitle)」没分出章节：\(error.localizedDescription)")
            if !quietly { notice = String(localized: "没分出章节：\(error.localizedDescription)") }
        }
    }

    /// 每周回顾（闻笺 X34）的一段文字：只发这周录音的名称、摘要、决定和待办。
    func writeWeeklyParagraph(_ material: String) async throws -> String {
        defer { if worker == nil { Task { await LocalLLM.shared.stop() } } }
        return try await withLLM { config in
            try await Analyzer.chat(config, system: WeeklyDigest.systemPrompt, user: material, json: false)
        }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 边录边总结（闻笺 X33）：到点且新说了足够多时，让分析模型更新到目前为止的要点。
    /// 失败（没网、没模型）就留着上一次的，录音不受影响。只用云端分析模型。
    func refreshLivePointsIfDue(now: Date = .now) {
        // Cloud only: a local model would compete with live transcription for this Mac.
        guard settings.livePoints, settings.analysisMode != .local, let cloud = cloudConfig, !livePointsBusy,
              recState == .recording,
              LivePoints.isDue(now: now, last: livePointsAt, characters: LivePoints.characters(liveSegments),
                               charactersAtLast: livePointsCharacters) else { return }
        livePointsBusy = true
        let material = LivePoints.material(liveSegments, previous: livePoints)
        let characters = LivePoints.characters(liveSegments)
        let session = liveStageSession
        Task {
            let reply: Result<String, Error>
            do {
                reply = .success(try await Analyzer.chat(cloud, system: LivePoints.systemPrompt, user: material, json: false))
            } catch {
                reply = .failure(error)
            }
            finishLivePoints(reply, session: session, characters: characters, at: now)
        }
    }

    /// A new recording's stage: no text, waveform or points from the one before, and a live-points
    /// request still running for that one no longer counts or blocks this one (#240). A Mac
    /// recording's live text still finishing its last sentence is old too, also when the new
    /// recording is the card's: it must neither add that sentence here nor switch live text off.
    func resetLiveStage() {
        liveActive = false
        livePending = 0
        liveStageSession += 1
        macLiveGeneration += 1
        liveSegments = []; liveLevels = []; liveLevelTotal = 0
        livePoints = []; livePointsAt = nil; livePointsCharacters = 0
        livePointsBusy = false
    }

    /// Writes one live-points reply, but only onto the stage it was asked for (#240): a reply that
    /// arrives after that recording stopped and the next one began belongs to the old recording.
    func finishLivePoints(_ reply: Result<String, Error>, session: Int, characters: Int, at now: Date) {
        guard session == liveStageSession else { return }
        livePointsBusy = false
        switch reply {
        case .success(let text):
            livePoints = LivePoints.parse(text)
            livePointsAt = now
            livePointsCharacters = characters
        case .failure(let error):
            livePointsAt = now   // try again at the next interval, not every tick
            addLog("边录边总结没更新：\(error.localizedDescription)")
        }
    }

    /// 发送卡片上的「发送」；`dontAskAgain` 之后的提问不再出卡片。
    func sendPendingAsk(dontAskAgain: Bool) {
        guard let pending = pendingAsk else { return }
        if dontAskAgain { askConfirmsSources = false }
        sendAsk(pending)
    }

    private func sendAsk(_ pending: AskPending) {
        pendingAsk = nil
        asking = true; answer = nil; answerCitations = []
        let q = pending.question
        let passages = pending.passages
        let material = AskPassages.material(passages)
        Task {
            defer { asking = false }
            do {
                let text = try await withLLM { config in try await Analyzer.answer(question: q, material: material, config: config) }
                answer = text
                answerCitations = AskPassages.citations(in: text, count: passages.count).map { passages[$0 - 1] }
            } catch { answer = nil; notice = error.localizedDescription }
            if worker == nil { await LocalLLM.shared.stop() }
        }
    }

    // MARK: 导出

    func markdown(_ r: Recording) -> String {
        var md = "---\n"
        if let d = r.date { md += "date: \(d.formatted(.iso8601.year().month().day()))\n" }
        md += "scene: \((r.scene ?? .other).name)\n"
        md += "duration: \(clock(r.duration))\n"
        if !r.tags.isEmpty { md += "tags: [\(r.tags.joined(separator: ", "))]\n" }
        if !r.people.isEmpty { md += "people: [\(r.people.joined(separator: ", "))]\n" }
        md += "---\n\n# \(r.displayTitle)\n\n"
        if let s = r.summary { md += "\(s)\n\n" }
        // 栏目 ##，子主题 ###，细分要点 ####
        for sec in r.sections {
            sec.walk { part, level in
                md += String(repeating: "#", count: level + 1) + " \(SummaryMarkup.plain(part.heading))\n\n"
                if !part.items.isEmpty { md += part.items.map { "- \($0)" }.joined(separator: "\n") + "\n\n" }
            }
        }
        let chapters = r.currentChapters
        if !chapters.isEmpty {
            md += "## " + String(localized: "章节") + "\n\n" + chapters.map { chapter in
                let head = "- **\(clock(chapter.start))** \(chapter.title)"
                return chapter.summary.isEmpty ? head : head + "：\(chapter.summary)"
            }.joined(separator: "\n") + "\n\n"
        }
        if !r.todos.isEmpty { md += "## " + String(localized: "待办") + "\n\n" + r.todos.map { "- [\($0.done ? "x" : " ")] \(SummaryMarkup.todoMarkdown($0.text))" }.joined(separator: "\n") + "\n\n" }
        if !r.segments.isEmpty {
            md += "## " + String(localized: "文字稿") + "\n\n" + r.segments.map { "**\(clock($0.start))** \($0.text)" }.joined(separator: "\n\n") + "\n"
        }
        return md
    }

    #if os(macOS)
    /// 把整理过的录音各存成一个 Markdown 文件，可以直接放进 Obsidian 之类的笔记库。
    func exportMarkdown(_ items: [Recording]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = String(localized: "导出到这里")
        if !settings.exportFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: settings.exportFolder) }
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        settings.exportFolder = folder.path
        var written = 0
        for r in items {
            let day = r.date.map { $0.formatted(.iso8601.year().month().day()) + " " } ?? ""
            let safe = (day + r.displayTitle).map { "/:\\?%*|\"<>".contains($0) ? "-" : $0 }
            // Never over an existing note (#181 review): 「标题 (2).md」 and so on instead.
            if NewFile.write(Data(markdown(r).utf8), in: folder, name: String(safe), ext: "md") != nil { written += 1 }
        }
        toast("checkmark.circle.fill", String(localized: "已导出 \(written) 个文件到「\(folder.lastPathComponent)」"))
    }
    #endif

    /// What the formal summary of `r` is made from: its stored transcript plus its marked sentences,
    /// the scene and template, and the summary settings. Never the stage's live text or points (X33).
    /// `process` and LivePromptTests (T-M4-29) both go through here.
    func summaryInput(_ r: Recording, template: SummaryTemplate?, candidates: [SummaryTemplate]) -> SummaryInput {
        let spoken = r.transcript ?? ""
        // 录音时标过重点的句子，单独告诉分析模型：这些是说话人自己认为要紧的
        let flagged = Self.markedSentences(r)
        let transcript = flagged.isEmpty ? spoken
            : spoken + "\n\n【录音时用户特意标记为重点的句子，整理纪要时务必保留并优先体现】\n" + flagged.map { "- " + $0 }.joined(separator: "\n")
        let fixed = template.map { Scene(template: $0) } ?? (r.sceneLocked ? r.scene : nil)
        return SummaryInput(transcript: transcript, fixedScene: fixed, template: template, candidates: candidates,
                            profession: settings.profession, detail: settings.summaryDetail)
    }

    /// 重点标记落在哪几句话上。
    nonisolated static func markedSentences(_ r: Recording) -> [String] {
        guard !r.marks.isEmpty, !r.segments.isEmpty else { return [] }
        var picked: [TimeInterval] = []
        for m in r.marks {
            let seg = r.segments.last { $0.start <= m } ?? r.segments[0]
            if !picked.contains(seg.start) { picked.append(seg.start) }
        }
        return r.segments.filter { picked.contains($0.start) }.map { $0.clean ?? $0.text }
    }

    // MARK: 实时转写

    /// 开始录音时调用：让录音豆边录边把声音传过来，攒够一句就转成字。
    /// 这只是给现场看的即时字幕；录音结束后仍会下载完整音频，再整体转写、整理一遍，以那一份为准。
    func beginLiveTranscript(reset: Bool = true) {
        // A new card recording gets a clean stage even when its live text cannot start (off, no
        // model, encryption not ready, a download running): the previous recording's text, points
        // and a Mac recording's last sentence must not show on it (#240). A resumed recording
        // (`reset: false`) keeps its stage; a running live stream (`live`) is not ours to clear.
        if reset, live == nil { resetLiveStage() }
        refreshASRAvailability()
        guard settings.liveTranscribe, asrAvailable, encryptionReady, pull == nil, live == nil else {
            liveNote = settings.liveTranscribe && !asrAvailable ? String(localized: "还没有转写模型，这次不能实时出字。") : nil
            return
        }
        var capture = LiveCapture()
        capture.scratch = false
        // 暂停过的录音再开始，是接着同一条录，设备不会再报编号，直接向它要实时声音
        if currentDeviceFile != 0, !scratchFiles.contains(currentDeviceFile) {
            capture.fileID = currentDeviceFile
            send(Command.pullFile(currentDeviceFile, offset: 0, realtime: true))
        }
        live = capture
        livePending = 0
        liveNote = nil
        liveActive = true
        let server = settings.llamaServerPath
        // 音量单独算，五分之一秒一次：转写一句要好几秒，波形不能跟着停
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            var cursor: UInt32?
            while let self, self.liveActive, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                await self.meterStep(&cursor)
            }
        }
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            await QwenASR.shared.warmUp(serverPath: server)
            var cursor: UInt32?            // 下一段从哪一帧开始
            var origin: UInt32?            // 这次录音收到的第一帧，用来算时间
            while let self, self.liveActive, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700))
                let flush = self.liveFlush
                if flush { try? await Task.sleep(for: .milliseconds(500)); self.liveFlush = false }
                await self.liveStep(cursor: &cursor, origin: &origin, final: flush)
            }
            await self?.liveStep(cursor: &cursor, origin: &origin, final: true)
        }
    }

    /// 停止录音时调用：把最后没出完的那一段补上。
    func endLiveTranscript() async {
        guard liveActive else { return }
        // 等最后一点声音传到
        try? await Task.sleep(for: .milliseconds(600))
        liveActive = false
        await liveTask?.value
        liveTask = nil
        live = nil
        livePending = 0
        if worker == nil { await QwenASR.shared.stop() }
    }

    /// 把新到的声音换算成音量，接到波形后面。
    private func meterStep(_ cursor: inout UInt32?) async {
        guard let capture = live, let first = capture.firstSequence else { return }
        var start = cursor ?? first
        // 丢了的帧等一秒还不来，就跳过去，别让波形卡死在那
        if capture.frames[start] == nil, let next = capture.frames.keys.filter({ $0 > start }).min(),
           (capture.frames.keys.max() ?? 0) > start + 50 { start = next }
        var frames = Data()
        var n: UInt32 = 0
        while n < 500, let f = capture.frames[start + n] { frames.append(contentsOf: f); n += 1 }
        n -= n % 5                                   // 五帧正好 0.1 秒，一个音量值
        guard n > 0 else { cursor = start; return }
        let chunk = frames.prefix(Int(n) * 160)
        let samples = await Task.detached { Self.decodeFrames(Data(chunk)) }.value
        cursor = start + n
        guard let samples, !samples.isEmpty, liveActive else { return }
        let levels = Self.levels(samples)
        liveLevels = Array((liveLevels + levels).suffix(240))
        liveLevelTotal += levels.count
    }

    /// 看看攒下的声音够不够切一段：说话停顿了，或者已经攒了 12 秒，就转成字。
    private func liveStep(cursor: inout UInt32?, origin: inout UInt32?, final: Bool) async {
        guard let capture = live, let first = capture.firstSequence else { return }
        if cursor == nil { cursor = first; origin = first }
        guard let start = cursor, let base = origin else { return }
        var frames = Data()
        var n: UInt32 = 0
        while let f = capture.frames[start + n] { frames.append(contentsOf: f); n += 1 }
        livePending = Double(n) * 0.02
        guard n >= 10 else { return }

        let samples = await Task.detached { Self.decodeFrames(frames) }.value
        guard let samples, !samples.isEmpty else { cursor = start + n; return }
        guard n >= (final ? 15 : 100) else { return }          // 不到 2 秒先不切（收尾时 0.3 秒也算）

        // 找一个停顿来切：在停顿处断句，字幕才是一句一句的，不会把话拦腰截断。
        // 找不到停顿就继续攒；攒满 12 秒还没有，就在最后几秒里最安静的地方切。
        let cut: Int
        if final {
            cut = Int(n)
        } else if let pause = Self.lastPause(in: samples, forced: n >= 600) {
            cut = min(pause, Int(n))
        } else {
            return
        }
        guard cut > 0 else { return }
        let piece = Array(samples.prefix(cut * 320))

        cursor = start + UInt32(cut)
        if var kept = live {                                                  // 用过的声音不留着占内存
            kept.frames = kept.frames.filter { $0.key >= start + UInt32(cut) }
            live = kept
        }
        livePending = Double(Int(n) - cut) * 0.02
        guard Self.hasSpeech(piece) else { return }                         // 这一段没人说话，不送去识别
        guard let text = try? await QwenASR.shared.transcribe(samples: piece, serverPath: settings.llamaServerPath,
                                                                  context: settings.qwenContext),
              !text.isEmpty, !Self.isFiller(text) else { return }
        liveSegments.append(Segment(start: Double(start - base) * 0.02, text: applyVocabulary(text)))
        addLog("实时转写 [\(clock(Double(start - base) * 0.02))] \(cut) 帧：\(text)")
    }

    /// 在一段声音里找最后一个停顿，返回它所在的帧号（每帧 20 毫秒）；没有就返回 nil。
    /// 「停顿」的标准跟着这段声音自己的音量走：连续 0.3 秒明显比说话时安静。
    /// 房间里有底噪也能用，因为比的是相对音量，不是绝对值。
    nonisolated static func lastPause(in samples: [Float], forced: Bool) -> Int? {
        let frame = 320, span = 15                      // 20 毫秒一帧，停顿至少 15 帧
        let count = samples.count / frame
        guard count > 75 + span else { return nil }     // 至少先攒 1.5 秒
        var energy = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var e: Float = 0
            for j in (i * frame)..<((i + 1) * frame) { e += samples[j] * samples[j] }
            energy[i] = (e / Float(frame)).squareRoot()
        }
        let speech = energy.sorted()[count * 8 / 10]    // 这段里「说话时」的音量
        guard speech > 0.002 else { return forced ? count : nil }
        // 滑动窗口算每 0.3 秒的平均音量
        var window = energy[0..<span].reduce(0, +)
        var smooth = [Float](repeating: 0, count: count - span + 1)
        smooth[0] = window / Float(span)
        for i in 1..<smooth.count {
            window += energy[i + span - 1] - energy[i - 1]
            smooth[i] = window / Float(span)
        }
        let from = 75
        // 留出最后 0.2 秒不看：那里可能只是还没说完的换气
        let to = smooth.count - 10
        guard to > from else { return nil }
        if let i = (from..<to).last(where: { smooth[$0] < speech * 0.3 }) { return i + span / 2 }
        guard forced else { return nil }
        // 没有明显停顿：在后三分之一里挑最安静的地方
        let begin = max(from, count * 2 / 3)
        guard begin < to else { return count }
        let quietest = (begin..<to).min { smooth[$0] < smooth[$1] } ?? to
        return quietest + span / 2
    }

    /// 这一段里有没有人说话。安静的房间也有底噪，模型在纯底噪上会凭空编出「啊」「嗯」。
    /// 判断方法：最响的那部分要明显比最安静的那部分响，而且绝对音量够大。
    nonisolated static func hasSpeech(_ samples: [Float]) -> Bool {
        let frame = 320, count = samples.count / frame
        guard count >= 10 else { return false }
        var energy = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var e: Float = 0
            for j in (i * frame)..<((i + 1) * frame) { e += samples[j] * samples[j] }
            energy[i] = (e / Float(frame)).squareRoot()
        }
        energy.sort()
        let loud = energy[count * 9 / 10], quiet = energy[count / 5]
        // 比例放得宽一点：商场这种吵的地方，人声和底噪的差距没那么大。纯语气词的结果后面还会再滤一次
        return loud > 0.005 && loud > quiet * 1.8
    }

    /// 只有一两个语气词的结果不要。
    nonisolated static func isFiller(_ text: String) -> Bool {
        let core = text.filter { !$0.isPunctuation && !$0.isWhitespace }
        return core.count <= 2 && core.allSatisfy { "啊嗯呃哦唉哎嘿噢额".contains($0) }
    }

    // MARK: 调试

    /// 试探设备有没有「结束录音」的指令。官方客户端只用到 1（继续）和 2（暂停）。
    /// 设备上报的状态里有 0 代表「已停止」，所以先试 0，再试 3。每试一个就看设备的回应和当前文件有没有变。
    func probeStopCommand() {
        guard link == .ready else { return }
        Task {
            for op in [UInt8(0), 3] {
                addLog("试探：发送录音控制参数 \(op)")
                send(Frame.encode(type: 0x18, id: 0x82, payload: [op]))
                try? await Task.sleep(for: .seconds(2))
                send(Command.deviceInfo())
                try? await Task.sleep(for: .seconds(1))
                refreshFiles()
                try? await Task.sleep(for: .seconds(2))
                addLog("试探：参数 \(op) 之后，设备的当前文件 = \(currentDeviceFile)，录音中 = \(info?.recording == true)")
                if currentDeviceFile == 0 { addLog("试探：当前文件已清空，参数 \(op) 看起来能结束录音"); break }
            }
        }
    }

    /// 每 0.1 秒一个音量值（0…1 之间，做过压缩，小声也看得见起伏）。
    nonisolated static func levels(_ samples: [Float]) -> [Float] {
        let step = 1600
        return stride(from: 0, to: samples.count - step + 1, by: step).map { i in
            var e: Float = 0
            for j in i..<(i + step) { e += samples[j] * samples[j] }
            return min(1, (e / Float(step)).squareRoot().squareRoot() * 2.2)
        }
    }

    /// 给已经录好的录音算一条波形，用在播放条上。
    nonisolated static func waveform(of url: URL, bars: Int = 160) -> [Float] {
        guard let samples = try? QwenASR.loadMono16k(url), samples.count > bars else { return [] }
        let step = samples.count / bars
        return (0..<bars).map { b in
            var peak: Float = 0
            for j in stride(from: b * step, to: (b + 1) * step, by: 8) { peak = max(peak, abs(samples[j])) }
            return min(1, peak.squareRoot() * 1.4)
        }
    }

    // MARK: 改写

    /// 把一条录音改写成口播稿、文章等。素材优先用润色过的文字稿。
    func rewrite(_ id: UInt32, template: RewriteTemplate, extra: String) {
        guard let rec = recordings.first(where: { $0.id == id }), !rewriting.contains(id), analysisAvailable else { return }
        let body = rec.segments.isEmpty ? (rec.transcript ?? "") : rec.segments.map { $0.clean ?? $0.text }.joined(separator: "\n")
        guard !body.isEmpty else { return }
        let material = "标题：\(rec.displayTitle)\n" + (rec.summary.map { "摘要：\($0)\n" } ?? "") + "\n内容：\n" + body
        var instruction = template.prompt
        let more = extra.trimmingCharacters(in: .whitespacesAndNewlines)
        if !more.isEmpty { instruction += (instruction.isEmpty ? "" : "\n另外：") + more }
        guard !instruction.isEmpty else { toast("pencil", String(localized: "先写下你想把它改成什么样")); return }
        rewriting.insert(id)
        let profession = settings.profession
        let finalInstruction = instruction
        Task {
            defer { rewriting.remove(id) }
            do {
                let text = try await withLLM { config in
                    try await Analyzer.rewrite(material: material, instruction: finalInstruction, profession: profession, config: config)
                }
                if let i = recordings.firstIndex(where: { $0.id == id }) {
                    recordings[i].rewrites.insert(Rewrite(name: template == .custom ? String(localized: "自定义") : template.name, text: text), at: 0)
                    saveLibrary()
                }
                if worker == nil { await LocalLLM.shared.stop() }
            } catch {
                problem = Problem(title: String(localized: "这次改写没成功"), detail: error.localizedDescription + String(localized: "\n检查一下设置里的分析模型。"), action: .settings)
            }
        }
    }

    func addVideo(_ id: UInt32, _ clip: VideoClip) {
        guard let i = index(id) else { return }
        recordings[i].videos.insert(clip, at: 0)
        saveLibrary()
    }

    /// 旧版交付的成片没有封面：打开时补一张。
    func setVideoCover(_ id: UInt32, _ video: UUID, cover: String) {
        guard let i = index(id), let n = recordings[i].videos.firstIndex(where: { $0.id == video }) else { return }
        recordings[i].videos[n].cover = cover
        saveLibrary()
    }

    func deleteVideo(_ id: UInt32, _ video: UUID) {
        guard let i = index(id), let n = recordings[i].videos.firstIndex(where: { $0.id == video }) else { return }
        let clip = recordings[i].videos[n]
        if !clip.file.isEmpty { try? FileManager.default.trashItem(at: folder.appendingPathComponent(clip.file), resultingItemURL: nil) }
        if let cover = clip.cover { try? FileManager.default.removeItem(at: folder.appendingPathComponent(cover)) }
        recordings[i].videos.remove(at: n)
        saveLibrary()
    }

    func deleteRewrite(_ id: UInt32, _ rewrite: UUID) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].rewrites.removeAll { $0.id == rewrite }
        saveLibrary()
    }

    nonisolated static func decodeFrames(_ raw: Data) -> [Float]? {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("beanpod-live-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        guard (try? OpusDecoder.writeWAV(packets: OggOpus.frames(fromRaw: raw), to: wav)) != nil else { return nil }
        return try? QwenASR.loadMono16k(wav)
    }

    // MARK: 对外接口

    // Not 8791: the original 豆仓 may run on the same Mac (docs/adr/014).
    static let mcpPort = 8792
    static var mcpAddress: String { "http://127.0.0.1:\(mcpPort)/mcp" }
    #if os(macOS)
    static var cliPath: String { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/revivepod").path }
    /// App 包里带的那份（Contents/Helpers/revivepod）。
    static var bundledCLI: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/revivepod")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// 把 App 自带的命令行工具装到 ~/.local/bin/revivepod（AI 助手的 MCP 配置指向这里）。
    /// 没装或和自带的不一样（App 升级了）才复制。要先删再拷：原地覆盖会让新文件一启动就被系统杀掉。
    @discardableResult
    func installCLI() -> Bool {
        guard let src = Self.bundledCLI else { return FileManager.default.isExecutableFile(atPath: Self.cliPath) }
        let fm = FileManager.default
        let dst = URL(fileURLWithPath: Self.cliPath)
        if fm.contentsEqual(atPath: src.path, andPath: dst.path) { return true }
        do {
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: src, to: dst)
            addLog("命令行工具已装到 \(Self.cliPath)")
            return true
        } catch {
            addLog("命令行工具没装上：\(error.localizedDescription)")
            return false
        }
    }

    /// 豆仓开着的时候，顺带把 MCP 的网址入口也开着，给只认网址的工具（比如 Grok Bot）用。只监听本机。
    func startMCPServer() {
        guard FileManager.default.isExecutableFile(atPath: Self.cliPath) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", #"parent=$1; shift; "$@" & child=$!; while kill -0 "$parent" 2>/dev/null && kill -0 "$child" 2>/dev/null; do sleep 1; done; kill "$child" 2>/dev/null"#,
                       "beanpod-mcp", String(ProcessInfo.processInfo.processIdentifier), Self.cliPath, "serve", "--port", String(Self.mcpPort)]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil { addLog("MCP 网址入口：\(Self.mcpAddress)") }
    }
    #endif

    // MARK: 导入

    enum FileImportError: Error {
        case unreadableText, emptyText, invalidAudio, audioWrite, indexWrite

        var reason: String {
            switch self {
            case .unreadableText: String(localized: "读不出文字")
            case .emptyText: String(localized: "内容是空的")
            case .invalidAudio: String(localized: "不是能识别的音频")
            case .audioWrite: String(localized: "音频写不进磁盘")
            case .indexWrite: String(localized: "录音库索引写不进磁盘")
            }
        }
    }

    #if os(macOS)
    /// 让用户挑音频或文字文件导进来。原文件不动。（手机上用系统的文件选择器，在界面那边。）
    func chooseFilesToImport() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .plainText, .text]
        panel.prompt = String(localized: "导入")
        panel.message = String(localized: "选择音频、视频或文字文件。导入后可在录音列表找到。")
        guard panel.runModal() == .OK else { return }
        importFilesPreservingSources(panel.urls)
    }

    @discardableResult
    func importFilesPreservingSources(_ files: [URL]) -> Bool {
        guard !files.isEmpty else { return false }
        var saved = 0
        var failures: [String] = []
        for file in files {
            switch importFile(file, consume: false) {
            case .success:
                saved += 1
            case .failure(let error):
                failures.append(String(localized: "「\(file.lastPathComponent)」没能导入：\(error.reason)。"))
            }
        }
        if failures.isEmpty {
            toast("checkmark.circle", String(localized: "已导入 \(saved) 条。"))
        } else {
            let title = saved == 0
                ? String(localized: "未能导入文件")
                : String(localized: "已导入 \(saved) 条，\(failures.count) 条未导入")
            let recovery = String(localized: "原文件仍在原位置。请检查文件格式或磁盘空间。重试时，只重新选择未导入的文件。")
            problem = Problem(title: title, detail: (failures + [recovery]).joined(separator: "\n"))
        }
        return saved > 0
    }
    #endif

    /// 有了分析模型之后，把之前只按关键词粗分过类的录音补上完整纪要。
    /// Run by itself (at launch, after a model test) it skips D·NOTE card recordings (#181 review);
    /// the dashboard's 「全部整理」 is the user asking.
    func upgradeRoughNotes(userAsked: Bool = false) {
        guard analysisAvailable else { return }
        recordings.filter { $0.transcript != nil && ($0.analyzedBy == nil || $0.analyzedBy == "关键词规则") && stages[$0.id] == nil && !$0.isDictation }
            .filter { userAsked || mayProcessWithoutAsking($0) }
            .forEach { process($0.id) }
    }

    /// D·NOTE card recordings never go to a service on their own, in any build: they are only
    /// copied, and wait for the user's 「转写并整理」 (docs/adr/014). Everything else as before.
    func mayProcessWithoutAsking(_ r: Recording) -> Bool {
        !r.isDNoteCard
    }

    var roughCount: Int { recordings.filter { $0.transcript != nil && $0.analyzedBy == "关键词规则" && !$0.isDictation }.count }

    // MARK: 收件箱

    /// 别的工具（命令行、MCP、微信机器人）往这个文件夹里放音频或文字，豆仓自动收进来整理。
    var inboxFolder: URL { folder.deletingLastPathComponent().appendingPathComponent("Inbox", isDirectory: true) }

    func watchInbox() {
        try? FileManager.default.createDirectory(at: inboxFolder, withIntermediateDirectories: true)
        Task { [weak self] in
            while let self {
                self.drainInbox()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func drainInbox() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: inboxFolder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where !file.lastPathComponent.hasPrefix(".") {
            // 还在写入的文件先不碰：两秒内改过的等下一轮
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard Date.now.timeIntervalSince(modified) > 2, !file.hasDirectoryPath else { continue }
            importFile(file)
        }
    }

    /// Returns a recording ID only once audio and metadata are on disk.
    /// prepare sets metadata before that write. Only managed inputs may be consumed.
    @discardableResult
    func importFile(_ file: URL, consume: Bool = true, processNow: Bool = true,
                    prepare: ((inout Recording) -> Void)? = nil) -> Result<UInt32, FileImportError> {
        let fm = FileManager.default
        let id = newRecordingID(near: .now)
        let ext = file.pathExtension.lowercased()
        // 文件名前面的「时间戳-」是命令行加的防重名前缀，标题里不要
        var name = file.deletingPathExtension().lastPathComponent
        if let dash = name.firstIndex(of: "-"), name[..<dash].allSatisfy(\.isNumber) { name = String(name[name.index(after: dash)...]) }

        func fail(_ error: FileImportError) -> Result<UInt32, FileImportError> {
            if consume { reject(file, error.reason) }
            return .failure(error)
        }

        var rec: Recording
        if ["md", "txt"].contains(ext) {
            guard var text = try? String(contentsOf: file, encoding: .utf8) else { return fail(.unreadableText) }
            var title: String?
            if text.hasPrefix("# "), let end = text.firstIndex(of: "\n") {
                title = String(text[text.index(text.startIndex, offsetBy: 2)..<end]).trimmingCharacters(in: .whitespaces)
                text = String(text[end...])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return fail(.emptyText) }
            rec = Recording(id: id, size: UInt32(text.utf8.count), date: .now, duration: 0)
            rec.textOnly = true; rec.origin = "文字笔记"
            rec.title = title; rec.transcript = text; rec.transcribedBy = "外部文字"
        } else {
            guard let samples = Self.decodeAnyAudio(file), samples.count > 1600 else { return fail(.invalidAudio) }
            do { try QwenASR.wav(samples).write(to: wavURL(id), options: .atomic) }
            catch { return fail(.audioWrite) }
            rec = Recording(id: id, size: UInt32(samples.count * 2), date: .now, duration: Double(samples.count) / 16000)
            rec.origin = "导入的音频"; rec.title = name
        }
        rec.downloaded = true
        prepare?(&rec)
        recordings.insert(rec, at: 0)
        // The source goes, and processing starts, only once library.json holds the new recording
        // (#181 review). Otherwise undo: the source stays (the inbox tries it again), no stray WAV.
        guard saveLibrary() else {
            recordings.removeAll { $0.id == id }
            if !rec.textOnly { try? fm.removeItem(at: wavURL(id)) }
            addLog("导入 \(file.lastPathComponent) 时录音库索引没能写盘，原文件留着")
            return .failure(.indexWrite)
        }
        if consume { try? fm.removeItem(at: file) }
        addLog("导入 \(file.lastPathComponent) → \(id)")
        if processNow, settings.autoProcess || rec.textOnly { process(id) }
        return .success(id)
    }

    /// 处理不了的文件挪到「没能导入」里，不删，也不反复重试。
    private func reject(_ file: URL, _ why: String) {
        let dir = inboxFolder.appendingPathComponent("没能导入", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.moveItem(at: file, to: dir.appendingPathComponent(file.lastPathComponent))
        addLog("收件箱：\(file.lastPathComponent) 没能导入（\(why)）")
        notice = String(localized: "「\(file.lastPathComponent)」没能导入：\(why)。文件已挪到收件箱的「没能导入」文件夹。")
    }

    /// 系统能直接解的格式自己解；解不了的（ogg、amr、微信的 silk 等）交给 ffmpeg，没装 ffmpeg 就放弃。
    nonisolated static func decodeAnyAudio(_ url: URL) -> [Float]? {
        if let s = try? QwenASR.loadMono16k(url) { return s }
        #if os(macOS)
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-y", "-i", url.path, "-ar", "16000", "-ac", "1", tmp.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? try? QwenASR.loadMono16k(tmp) : nil
        #else
        return nil      // 手机上没有 ffmpeg，系统解不了的格式就放弃
        #endif
    }

    // MARK: 模型下载

    /// 转写模型：Qwen3‑ASR 0.6B（约 1 GB），固定版本，SHA‑256 校验。
    static let asrFiles = [
        ModelFile(name: QwenASR.projectorName, repo: "ggml-org/Qwen3-ASR-0.6B-GGUF", revision: "928ab958557df9aa2ef1c93e0e83c7ad0933fae2",
                  size: 214_392_480, sha256: "41a342b5e4c514e968cb756de6cd1b7be39eff43c44c57a2ef5fc6522e36603d"),
        ModelFile(name: QwenASR.modelName, repo: "ggml-org/Qwen3-ASR-0.6B-GGUF", revision: "928ab958557df9aa2ef1c93e0e83c7ad0933fae2",
                  size: 804_749_248, sha256: "bca259818b50ca7c4c05e9bdb35a5dc04fa039653a6d6f3f0f331f96f6aa1971"),
    ]
    /// 本机整理模型：Qwen3‑4B Q4_K_M（约 2.5 GB）。
    static let llmFiles = [
        ModelFile(name: LocalLLM.fileName, repo: "Qwen/Qwen3-4B-GGUF", revision: "bc640142c66e1fdd12af0bd68f40445458f3869b",
                  size: 2_497_280_256, sha256: "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5"),
    ]

    /// 下载（或接着下载）转写模型。断了从断点接着下，HuggingFace 慢就换国内镜像。
    func downloadASRModel() {
        if let job = asrJob { job.start(); return }
        let job = DownloadJob(files: Self.asrFiles, folder: QwenASR.modelFolder)
        job.onFinish = { [weak self] ok in self?.asrJob = nil; self?.refreshASRAvailability(); if ok { self?.addLog("转写模型下载好了") } }
        asrJob = job
        job.start()
    }

    /// 下载（或接着下载）本机整理模型。
    func downloadLocalLLM() {
        if let job = llmJob { job.start(); return }
        let job = DownloadJob(files: Self.llmFiles, folder: LocalLLM.folder)
        job.onFinish = { [weak self] ok in self?.llmJob = nil; self?.refreshASRAvailability(); if ok { self?.addLog("本机整理模型下载好了") } }
        llmJob = job
        job.start()
    }

    /// 上次没下完的（模型文件夹里有 .part），打开设置时显示成「已暂停」，点继续就接着下。
    func restorePausedDownloads() {
        func paused(_ files: [ModelFile], _ folder: URL) -> DownloadJob? {
            guard files.contains(where: { FileManager.default.fileExists(atPath: DownloadJob.part($0, in: folder).path) }) else { return nil }
            let job = DownloadJob(files: files, folder: folder)
            job.state = .paused
            return job
        }
        if asrJob == nil, let j = paused(Self.asrFiles, QwenASR.modelFolder) {
            j.onFinish = { [weak self] _ in self?.asrJob = nil; self?.refreshASRAvailability() }
            asrJob = j
        }
        if llmJob == nil, let j = paused(Self.llmFiles, LocalLLM.folder) {
            j.onFinish = { [weak self] _ in self?.llmJob = nil; self?.refreshASRAvailability() }
            llmJob = j
        }
    }

    #if os(macOS)
    static var brewPath: String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 用 Homebrew 装 llama.cpp（本机转写和本机整理模型都靠它）。用户在设置里点「安装」才会跑。
    func installLlamaServer() {
        guard serverInstall == nil, let brew = Self.brewPath else { return }
        serverInstall = String(localized: "正在安装…")
        addLog("开始用 Homebrew 安装 llama.cpp")
        Task {
            let r = await VideoMaker.shell("'\(brew)' install llama.cpp 2>&1 | tail -20")
            serverInstall = nil
            refreshASRAvailability()
            if QwenASR.locateServer(custom: settings.llamaServerPath) != nil {
                addLog("llama.cpp 装好了")
            } else {
                addLog("llama.cpp 没装上：\(VideoMaker.tail(r.output))")
                problem = Problem(title: String(localized: "llama.cpp 没装上"), detail: String(localized: "可以在终端里运行 brew install llama.cpp 看看报什么错。\n") + VideoMaker.tail(r.output), action: .settings)
            }
        }
    }
    #endif
}

/// 点系统通知时，把人带到那条录音。
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()
    static let open = Notification.Name("BeanPodOpenRecording")

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.content.userInfo["recording"] as? Int
        await MainActor.run {
            #if os(macOS)
            NSApp.activate(ignoringOtherApps: true)
            #endif
            if let id { NotificationCenter.default.post(name: Self.open, object: UInt32(id)) }
        }
    }
}

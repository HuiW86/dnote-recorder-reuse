import Account
import AIRoute
import Assistant
import Diarization
import Foundation
import Glossary
import Library
import Observation
import os
import Player
import Transcription

/// Recording detail: player, file info, export and delete (product-spec.md P06).
@MainActor
@Observable
public final class RecordingDetailModel {
    public let recordingId: UUID
    public let player: RecordingPlayer
    /// Nil when the recording is not in the library (deleted elsewhere).
    public private(set) var recording: Recording?
    /// The system cannot open the OGG directly and the decode is running ("正在准备播放").
    public private(set) var isPreparing = false
    /// The OGG file is gone; the page offers to delete the row.
    public private(set) var audioMissing = false
    /// An M4A or WAV export is being made; the share button shows progress meanwhile.
    public private(set) var isExporting = false
    /// Points marked while recording, in playback order (features.md X7).
    public private(set) var marks: [PlaybackMark] = []
    /// The stored text of this recording, if it has been transcribed (features.md X9).
    public private(set) var transcript: Transcript?
    /// A transcription of this recording is running, started from this page or an earlier one.
    public var isTranscribing: Bool { jobs.running.contains(recordingId) }
    /// "预计还要 3 分钟" while this recording is being transcribed (#75); nil otherwise.
    public var transcriptionRemainingText: String? { jobs.remainingText(recordingId) }
    /// The stored summary (features.md G1), if one was made.
    public private(set) var summary: Summary?
    /// A summary of this recording is being made, from this page or by 录完自动整理.
    public var isSummarizing: Bool { jobs.summarizing.contains(recordingId) }
    /// The summary this page started, while it is written (纪要实时预览): the step, characters so
    /// far and what can be read of it. Nil otherwise, and for a summary made by the 闻笺 account,
    /// which does not stream; `summaryStartedAt` still times it.
    public private(set) var summaryProgress: SummaryProgress?
    /// When the summary this page started was asked for; nil when none is running from here.
    public private(set) var summaryStartedAt: Date?
    /// Tells this run's late progress apart from a later run's.
    @ObservationIgnored private var summaryRun = 0
    /// Result of the last rewrite or question (features.md X15, G3); shown in a sheet while it
    /// is still arriving. Closing the sheet (setting nil) stops the request.
    public var assistantOutput: AssistantOutput? {
        didSet { if assistantOutput == nil { askTask?.cancel() } }
    }
    public private(set) var isAsking = false
    /// Set after a delete; the page closes.
    public private(set) var isDeleted = false
    public var toast: Toast?

    @ObservationIgnored private let library: RecordingLibrary
    @ObservationIgnored private let deviceNames: [UUID: String]
    @ObservationIgnored private var playTask: Task<Void, Never>?
    @ObservationIgnored private var askTask: Task<Void, Never>?
    /// Read on every use, so turning transcription on or off in settings applies to a page that
    /// is already open (#85). Nil while transcription is switched off.
    @ObservationIgnored private let transcriberSource: @MainActor () -> (any SpeechTranscribing)?
    private var transcriber: (any SpeechTranscribing)? { transcriberSource() }
    /// The user's AI service; nil when the app has none (features.md X11).
    @ObservationIgnored private let assistant: AssistantConfigSource?
    /// The three AI paths (product-spec.md §7.3b); nil keeps the single transcriber and the
    /// user's service, as before (tests, the Mac app).
    @ObservationIgnored private let paths: AIPaths?
    /// The app's settings when there are no `paths` (the Mac app); read for 生成纪要时自动更新名称.
    @ObservationIgnored private let preferences: Preferences?
    /// The way picked for this recording in 「选择转写方式」; for this page only (§7.3b).
    private var transcriptionOverride: AIPath?
    /// The path the running transcription takes, for its progress line.
    public private(set) var transcriptionPath: AIPath?
    /// The list, confirmation or pointer to settings the page shows before AI work goes ahead.
    public var aiPrompt: AIPrompt?
    @ObservationIgnored private let jobs: TranscriptionJobs
    @ObservationIgnored private let diagnostics: DiagnosticLog?
    @ObservationIgnored private let summarizer: Summarizer
    @ObservationIgnored private let polisher: Polisher
    @ObservationIgnored private let termCorrector: TermCorrector
    @ObservationIgnored private let chapterMaker: ChapterMaker
    @ObservationIgnored private let grader: WordGrader
    @ObservationIgnored private let log = Logger(subsystem: "revive", category: "Detail")

    public init(recordingId: UUID, library: RecordingLibrary, player: RecordingPlayer,
                transcriber: (any SpeechTranscribing)? = nil,
                transcriberSource: (@MainActor () -> (any SpeechTranscribing)?)? = nil,
                assistant: AssistantConfigSource? = nil, paths: AIPaths? = nil, preferences: Preferences? = nil,
                summarizer: Summarizer = Summarizer(), polisher: Polisher? = nil,
                termCorrector: TermCorrector? = nil,
                jobs: TranscriptionJobs = .shared, diagnostics: DiagnosticLog? = nil) {
        self.paths = paths
        self.preferences = preferences ?? paths?.preferences
        self.recordingId = recordingId
        self.library = library
        self.player = player
        self.transcriberSource = transcriberSource ?? { transcriber }
        self.assistant = assistant
        self.summarizer = summarizer
        self.polisher = polisher ?? Polisher(client: summarizer.client)
        self.termCorrector = termCorrector ?? TermCorrector(client: summarizer.client)
        grader = WordGrader(client: summarizer.client)
        chapterMaker = ChapterMaker(client: summarizer.client)
        self.jobs = jobs
        self.diagnostics = diagnostics
        transcript = try? library.transcript(recordingId: recordingId)
        speakerRows = (try? library.recordingSpeakers(recordingId: recordingId)) ?? []
        summary = try? library.summary(recordingId: recordingId)
        wordList = try? library.wordList(recordingId: recordingId)
        chapterList = try? library.chapterList(recordingId: recordingId)
        recording = try? library.recording(id: recordingId)
        reviewFlags = (try? library.reviewFlags(recordingId: recordingId)) ?? []
        deviceNames = Dictionary(((try? library.pairedDevices()) ?? []).map { ($0.id, $0.name) },
                                 uniquingKeysWith: { a, _ in a })
        if let recording {
            marks = (try? library.playbackMarks(for: recording)) ?? []
            notes = (try? library.notes(for: recording)) ?? []
            // A text-only recording (features.md E2) has no audio to miss.
            audioMissing = recording.hasAudio
                && !FileManager.default.fileExists(atPath: library.store.url(forAudioPath: recording.audioPath).path)
        }
    }

    // MARK: - 笔记 (features.md I1)

    /// Text and photo notes of this recording, by position.
    public private(set) var notes: [RecordingNote] = []
    /// The note deleted last, for 「撤销」.
    @ObservationIgnored private var trashedNote: RecordingNote?

    /// 「记一笔」 while listening: at `atMs`, the playback position when the user tapped 记一笔
    /// (the current one when nil; the start when nothing plays).
    @discardableResult
    public func addNote(text: String, photo: Data? = nil, atMs: Int? = nil) -> Bool {
        guard let recording else { return false }
        let offset = atMs ?? Int((currentTime * 1000).rounded())
        do {
            guard try library.addNote(sourceKey: NoteSource.recording(recording.id), offsetMs: offset, text: text,
                                      photo: photo) != nil else { return false }
            notes = try library.notes(for: recording)
            return true
        } catch {
            toast = Toast("笔记没有存上，请重试")
            return false
        }
    }

    /// Deletes a note; the toast offers 「撤销」 (`undoNoteDeletion`). Gone for good after 30 days.
    public func deleteNote(_ note: RecordingNote) {
        guard let recording else { return }
        do {
            try library.trashNote(id: note.id)
            trashedNote = note
            notes = try library.notes(for: recording)
            toast = Toast("已删除笔记", action: "撤销")
        } catch {
            toast = Toast("删除失败，请重试")
        }
    }

    /// Brings back the note deleted last.
    public func undoNoteDeletion() {
        guard let note = trashedNote, let recording else { return }
        trashedNote = nil
        try? library.restoreNote(id: note.id)
        notes = (try? library.notes(for: recording)) ?? notes
    }

    public func play(note: RecordingNote) {
        stopLoop()
        play(fromMs: note.offsetMs)
    }

    public func photoURL(of note: RecordingNote) -> URL? { library.photoURL(of: note) }

    /// Text notes for the summary request, each led by its time (features.md I1); a photo
    /// counts by its caption only, as 「（照片）」 when it has none. Photos are not sent.
    var notesForSummary: [String] {
        notes.map { note in
            let text = note.text.isEmpty ? "（照片）" : (note.photoFile == nil ? note.text : note.text + "（照片）")
            return "[\(RecordingText.clock(seconds: note.offsetMs / 1000))] \(text)"
        }
    }

    // MARK: - Player

    private var isLoaded: Bool { player.recordingId == recordingId }

    public var isPlaying: Bool { isLoaded && player.state == .playing }

    /// Player duration once loaded; before that, the duration stored at sync.
    public var duration: TimeInterval {
        isLoaded ? player.duration : Double(recording?.durationMs ?? 0) / 1000
    }

    /// Read from a TimelineView; the player's position is not observed.
    public var currentTime: TimeInterval { isLoaded ? player.currentTime : 0 }

    public func togglePlay() {
        guard hasAudio else { return }
        if isPlaying {
            player.pause()
            return
        }
        guard let recording, playTask == nil else { return }
        playTask = Task {
            // Only a decode takes noticeable time; show the spinner if loading is not instant.
            let spinner = Task {
                try await Task.sleep(for: .milliseconds(150))
                isPreparing = true
            }
            defer {
                spinner.cancel()
                isPreparing = false
                playTask = nil
            }
            do {
                try await player.play(recording)
            } catch is CancellationError {
                // Left the page or played another recording: silent (product-spec.md P06).
            } catch PlayerError.audioMissing {
                audioMissing = true
            } catch {
                log.error("cannot play \(recording.id, privacy: .public): \(String(describing: error), privacy: .public)")
                toast = Toast(Self.playFailureText(error))
            }
        }
    }

    /// The toast for a play that failed: a phone recording in progress has the microphone.
    nonisolated static func playFailureText(_ error: any Error) -> String {
        (error as? PlayerError) == .microphoneBusy ? "正在用这部手机录音，录完再播放" : "无法播放这条录音"
    }

    /// Jumps by `seconds` (negative goes back), within the recording.
    /// Before the first play, forward starts playing from there; back has nowhere to go.
    public func skip(by seconds: TimeInterval) {
        guard isLoaded else {
            if seconds > 0 { play(fromMs: Int(seconds * 1000)) }
            return
        }
        stopLoop()
        player.seek(to: player.currentTime + seconds)
    }

    /// Before the first play, dragging the bar starts playing where it was let go.
    public func seek(to time: TimeInterval) {
        stopLoop()
        guard isLoaded else {
            play(fromMs: Int(max(0, time) * 1000))
            return
        }
        player.seek(to: time)
    }

    // MARK: - Speed and marks on the player bar (design-spec.md §3)

    public static let speeds: [Float] = [1, 1.25, 1.5, 2, 0.75]

    /// "1.25×" on the speed button.
    public var speedText: String {
        let rate = player.rate
        return (rate == rate.rounded() ? String(Int(rate)) : String(format: "%g", rate)) + "×"
    }

    /// Next speed in `speeds`.
    public func cycleSpeed() {
        let index = Self.speeds.firstIndex(of: player.rate) ?? 0
        player.setRate(Self.speeds[(index + 1) % Self.speeds.count])
    }

    /// Where the marks sit on the progress bar, 0…1.
    public var markPositions: [Double] {
        let total = Double(recording?.durationMs ?? 0)
        guard total > 0 else { return [] }
        return marks.map { min(1, Double($0.offsetMs) / total) }
    }

    // MARK: - Transcript (features.md X9)

    /// The audio is uploaded to the user's service to transcribe it (ADR-009); the page says so.
    public var transcriptionUsesNetwork: Bool {
        if let transcriptionPath { return transcriptionPath != .onDevice }
        return transcriber?.usesNetwork ?? false
    }

    /// "转成文字" is offered when there is audio and a way to transcribe it. With the three paths
    /// there always is one to try: this phone first, else the list says what else works (§7.3b).
    public var canTranscribe: Bool { (paths != nil || transcriber != nil) && hasAudio && !audioMissing }

    /// The three paths are in use: the page offers 「选择转写方式」.
    public var choosesPaths: Bool { paths != nil }

    /// The way 转成文字 takes now: the one running, else the pick for this page, the default, or
    /// this phone (§7.3b); without the three paths, what the single transcriber does.
    private var shownTranscriptionPath: AIPath {
        if let transcriptionPath { return transcriptionPath }
        if let paths { return transcriptionOverride ?? paths.preferences.defaultTranscriptionPath ?? .onDevice }
        return transcriptionUsesNetwork ? .ownService : .onDevice
    }

    /// The line beside the spinner while transcribing.
    public var transcriptionProgressText: String {
        switch shownTranscriptionPath {
        case .onDevice: "正在这部手机上转成文字"
        case .ownService: "正在用你的 AI 服务转成文字"
        case .account: "正在用闻笺账号转成文字"
        }
    }

    /// Under the transcript: where the audio goes with the way 转成文字 takes.
    public var transcriptionFootnote: String {
        let base: String = switch shownTranscriptionPath {
        case .onDevice: "在这部手机上离线转写，不联网，不区分说话人。"
        case .ownService: "转文字时，录音会上传到你设置的 AI 服务。"
        case .account: "转文字时，录音会上传到闻笺服务器。"
        }
        return choosesPaths && !isTranscribing ? base + "点右上角「⋯」可换方式。" : base
    }

    /// Under the summary: where the transcript goes with the way 生成纪要 takes (§7.3b).
    public var summaryFootnote: String {
        guard let paths else { return "生成纪要时，只发送文字稿给你设置的 AI 服务，不传录音。" }
        switch paths.preferences.defaultSummaryPath {
        case .account?: return "生成纪要时，只发送文字稿到闻笺服务器，不传录音。"
        case .ownService?: return "生成纪要时，只发送文字稿给你设置的 AI 服务，不传录音。"
        default: return "点「生成纪要」时会先让你选方式，选好后才发送文字稿。"
        }
    }

    /// Under the transcript: what tapping and holding a line does, as the menu offers it.
    public var lineHint: String {
        var held: [String] = hasAudio ? ["单句循环", "修改"] : ["修改"]
        if canRewrite { held.append("解释") }
        let actions = held.joined(separator: "、")
        return hasAudio ? "点一句可从此处播放，长按可\(actions)。" : "长按句子可\(actions)。"
    }

    /// 「⋯ → 选择转写方式」, or 「用其他方式重新转写」 once there is a transcript (§7.3b).
    public var choosePathTitle: String { transcript == nil ? "选择转写方式" : "用其他方式重新转写" }

    /// False for an imported text file (features.md E2): no player, no audio exports, no times.
    public var hasAudio: Bool { recording?.hasAudio ?? false }
    /// Recorded on another device and synced through iCloud; its audio has not arrived yet
    /// (features.md X31). Nothing to play until it does.
    public var isAudioPending: Bool { recording?.isAudioPending ?? false }

    /// Recognizes the recording on this phone and stores the text. Replaces an earlier transcript.
    public func transcribe(language: String = "zh-CN") {
        transcriptAsked = .some(try? library.transcript(recordingId: recordingId))
        guard let paths else {
            if let transcriber { transcribe(with: transcriber, path: nil, language: language) }
            return
        }
        _ = paths
        route(.transcribe) { situation in
            AIRoute.decide(.transcribe, in: situation, override: self.transcriptionOverride)
        }
    }

    // MARK: - 整理最新一条 (features.md X24)

    /// Set by `organize()` while the transcript it asked for is being made.
    public private(set) var organizing = false

    /// 「整理最新一条」 from Shortcuts or Siri: transcribe if there is no transcript, then make
    /// the summary, through the same paths and prompts as the buttons (§7.3b), so anything that
    /// needs the user's yes is asked on this page, never sent quietly.
    public func organize() {
        if transcript == nil {
            organizing = true
            transcribe()
        } else if summary == nil {
            summarize()
        } else {
            toast = Toast(ShortcutPlan.alreadySummarizedText)
        }
    }

    /// The page calls this when the transcript changes: the summary `organize()` waits for.
    public func transcriptChanged() {
        guard organizing, transcript != nil else { return }
        organizing = false
        if summary == nil, canSummarize { summarize() }
    }

    // MARK: - Doing it again (#153)

    /// Something done again that would replace work of the user's: asked about first.
    public enum Replacement: Equatable, Sendable {
        /// Transcribe again: the default way, or the list of ways (「用其他方式重新转写」).
        case transcript(choosing: Bool)
        /// Make the summary again, with this scene or the one the model picks.
        case summary(RecordingScene?)
        /// Make the summary again with a template of 我的模板 (features.md X26).
        case summaryWithTemplate(Assistant.SummaryTemplate)
    }

    /// Waiting for the user's yes in a confirmation; nil when nothing is.
    public var replacementToConfirm: Replacement?

    /// 「重新转写」, 「用其他方式重新转写」: asks first when lines were fixed by hand or polished,
    /// and goes ahead at once otherwise (nothing of the user's is lost).
    public func transcribeAgain(choosing: Bool = false) {
        // As stored now: another page (总览, another tab) may have fixed a line since this one loaded.
        transcript = try? library.transcript(recordingId: recordingId)
        if transcript?.hasUserWork == true {
            replacementToConfirm = .transcript(choosing: choosing)
        } else if choosing {
            chooseTranscriptionPath()
        } else {
            transcribe()
        }
    }

    /// 「重新生成纪要」: asks first when a todo has been ticked.
    public func summarizeAgain(scene: RecordingScene? = nil) {
        reloadSummary()  // as stored now: a todo may have been ticked on another page
        if summary?.todos.contains(where: \.done) == true {
            replacementToConfirm = .summary(scene)
        } else {
            summarize(scene: scene)
        }
    }

    /// 「用模板重新生成纪要」 (features.md X26): as above, with a template of 我的模板.
    public func summarizeAgain(template: Assistant.SummaryTemplate) {
        reloadSummary()
        if summary?.todos.contains(where: \.done) == true {
            replacementToConfirm = .summaryWithTemplate(template)
        } else {
            summarize(template: template)
        }
    }

    /// The confirmation's wording for `replacementToConfirm`.
    public var replacementText: (title: String, message: String, button: String)? {
        switch replacementToConfirm {
        case .transcript?:
            ("重新转写？", "你改过的句子和润色过的文字会被新文字稿替换，录音本身不受影响。", "重新转写")
        case .summary?, .summaryWithTemplate?:
            ("重新生成纪要？", "当前纪要会被新纪要替换，勾掉的待办会重新出现。录音和文字稿不受影响。", "重新生成")
        case nil:
            nil
        }
    }

    /// The yes in the confirmation.
    public func confirmReplacement() {
        guard let replacement = replacementToConfirm else { return }
        replacementToConfirm = nil
        switch replacement {
        case .transcript(let choosing): choosing ? chooseTranscriptionPath() : transcribe()
        case .summary(let scene): summarize(scene: scene)
        case .summaryWithTemplate(let template): summarize(template: template)
        }
    }

    /// P06 ⋯ → 「选择转写方式」 (「用其他方式重新转写」 once there is a transcript): the list of
    /// ways; the pick is for this recording only.
    public func chooseTranscriptionPath() {
        transcriptAsked = .some(try? library.transcript(recordingId: recordingId))
        route(.transcribe) { situation in
            .choose(situation.options, because: nil)
        }
    }

    /// A way picked from the list in `aiPrompt`.
    public func pick(_ path: AIPath) {
        guard case let .choose(work, _, _, remember) = aiPrompt else { return }
        aiPrompt = nil
        if work == .transcribe {
            transcriptionOverride = path
        } else if remember {
            paths?.preferences.defaultSummaryPath = path
        }
        route(work) { situation in AIRoute.pick(path, for: work, in: situation) }
    }

    /// 「同意并上传」 / 「同意并发送」 on the confirmation in `aiPrompt`: kept, then the work runs.
    public func agree() {
        guard case let .confirm(work, path, consent) = aiPrompt, let paths else { return }
        aiPrompt = nil
        paths.preferences.grant(consent)
        run(work, path)
    }

    /// Works out what to do for `work` now and either does it or shows the prompt. `onlyIfReady`
    /// (the settings sheet just closed): go ahead or confirm, but never open a prompt the user
    /// has just closed again.
    private func route(_ work: AIWork, onlyIfReady: Bool = false,
                       _ decide: @escaping @MainActor (AISituation) -> AIRouteDecision) {
        guard let paths else { return }
        let hasTranscript = transcript != nil
        Task {
            let situation = await paths.situation(work, hasTranscript)
            let decision = decide(situation)
            // Sign-in and service setup open settings in the sheet; closing it resumes this work.
            switch decision {
            case .signIn, .setUp:
                if onlyIfReady { return }
                waiting = (work, decide)
            case .choose(let options, _):
                if onlyIfReady { return }
                if options.isEmpty { waiting = (work, decide) }  // shown as the service setup
            case .run, .confirm:
                break
            }
            show(decision, for: work, remember: work == .summarize && situation.defaultPath == nil)
        }
    }

    /// The work a sign-in or a service setup in `aiPrompt` was opened for, with the rule that
    /// sent the user there (#153).
    @ObservationIgnored private var waiting: (work: AIWork, decide: @MainActor (AISituation) -> AIRouteDecision)?

    /// The user signed in, or stored the service with 保存 or a passing 测试连接, in the sheet.
    /// Only this lets the waiting work go ahead: closing the sheet (where leaving the page may
    /// keep a half-checked service) never sends anything by itself.
    public func setupDone() { setupDoneInSheet = true }
    @ObservationIgnored private var setupDoneInSheet = false

    /// The AI sheet closed. After `setupDone`, work that was waiting for a sign-in or a service
    /// goes ahead if it now can, asking only what it would ask anyway; otherwise it is dropped.
    public func promptClosed() {
        guard aiPrompt == nil else { return }
        let done = setupDoneInSheet
        setupDoneInSheet = false
        guard let waiting else { return }
        self.waiting = nil
        if done { route(waiting.work, onlyIfReady: true, waiting.decide) }
    }

    private func show(_ decision: AIRouteDecision, for work: AIWork, remember: Bool) {
        switch decision {
        case let .run(path): run(work, path)
        case let .confirm(path, consent): aiPrompt = .confirm(work, path, consent)
        case .signIn: aiPrompt = .signIn
        case .setUp: aiPrompt = .setUp
        case let .choose(options, because):
            if options.isEmpty {
                // Nothing on this phone can do it: point at the settings that would.
                aiPrompt = .setUp
            } else {
                aiPrompt = .choose(work, options, because: because, remember: remember)
            }
        }
    }

    private func run(_ work: AIWork, _ path: AIPath) {
        switch work {
        case .transcribe:
            guard let transcriber = paths?.transcriber(path) else {
                waiting = (work, { AIRoute.pick(path, for: work, in: $0) })
                aiPrompt = .setUp
                return
            }
            transcribe(with: transcriber, path: path, language: "zh-CN")
        case .summarize:
            summarize(scene: pendingScene, template: pendingTemplate, path: path)
        }
    }

    /// The scene asked for when the summary had to wait for a prompt (「按场景重新生成」).
    @ObservationIgnored private var pendingScene: RecordingScene?
    /// The template asked for when the summary had to wait for a prompt (features.md X26).
    @ObservationIgnored private var pendingTemplate: Assistant.SummaryTemplate?
    /// The stored transcript when the user asked to transcribe (#153); the result replaces only it.
    @ObservationIgnored private var transcriptAsked: Transcript??
    /// The stored summary when the user asked for one (#153); the result replaces only it.
    @ObservationIgnored private var summaryAsked: Summary??

    private func transcribe(with transcriber: any SpeechTranscribing, path: AIPath?, language: String) {
        guard let recording,
              jobs.begin(recording.id, audioMs: recording.durationMs, usesNetwork: transcriber.usesNetwork)
        else { return }
        transcriptionPath = path
        // What was stored when the user asked (through any prompt or sign-in since), read from the
        // database so the dates compare; a fix made since, on any page, then wins.
        let startedOn = transcriptAsked ?? (try? library.transcript(recordingId: recording.id))
        transcriptAsked = nil
        Task { [jobs] in
            var succeeded = false
            defer {
                jobs.end(recording.id, succeeded: succeeded)
                // The footnote reads the current pick or default again.
                transcriptionPath = nil
            }
            do {
                // 纠错词库 (#75): words the user corrected before are fixed in the new text; each
                // such change is recorded and can be undone (prd.md §5.16).
                let corrected = library.correctedTracked(try await transcriber.transcribe(recording, language: language))
                let result = Transcript(recordingId: recording.id, engine: transcriber.engineName,
                                        language: language, segments: corrected.segments, createdAt: Date())
                guard let stored = try library.storeTranscript(result, ifStill: startedOn,
                                                               automatic: corrected.automatic) else {
                    // A line was fixed (or the text polished) while this ran: the user's text wins.
                    transcript = try library.transcript(recordingId: recording.id)
                    toast = Toast("转写期间文字稿有改动，没有替换。要换成新的，请再点一次「重新转写」")
                    return
                }
                transcript = stored
                reloadReviewFlags()
                // The old speaker names went with the old transcript.
                reloadSpeakers()
                succeeded = true
                autoCheckTerms(stored)
                autoLabelSpeakers()
            } catch let error as TranscriptionError where path == .onDevice && error.offersOtherPaths {
                // 本机转写失败 (§7.3b): say why and offer the other ways; the user picks one.
                if case .failed(let failure) = error { diagnostics?.add("asr", failure) }
                toast = Self.toast(for: error)
                if let paths {
                    let situation = await paths.situation(.transcribe, transcript != nil)
                    let other = AIRoute.alternatives(to: .onDevice, for: .transcribe, in: situation)
                    if case let .choose(options, _) = other, !options.isEmpty {
                        // The way picked next replaces only what this attempt started on: a line
                        // fixed while it ran stays (#169 review).
                        transcriptAsked = .some(startedOn)
                        aiPrompt = .choose(.transcribe, options, because: error.problem, remember: false)
                    }
                }
            } catch let error as TranscriptionError {
                if !transcriber.usesNetwork, case .failed(let failure) = error {
                    diagnostics?.add("asr", failure)
                }
                toast = Self.toast(for: error)
            } catch let error as AccountError {
                // Transcribing with the 闻笺 account: its message says what to do (额度用完, 没网…).
                toast = Toast(error.userText)
            } catch AssistantError.offline {
                // Transcribing with the user's service, and the phone has no connection.
                toast = Toast(AssistantError.offlineAdvice)
            } catch {
                toast = Toast("转写失败，请重试")
            }
        }
    }

    /// The toast for a failed transcription; a refused permission comes with 去设置 (#153).
    static func toast(for error: TranscriptionError) -> Toast {
        error == .permissionDenied ? Toast.permission(text(for: error)) : Toast(text(for: error))
    }

    private static func text(for error: TranscriptionError) -> String {
        switch error {
        case .permissionDenied: "没有语音识别权限，打开后才能在这部手机上转写"
        case .unsupportedLanguage: "这部手机不支持离线识别这种语言"
        case .noSpeech: "没有识别到说话声"
        case .audioMissing: "找不到这条录音的音频文件"
        case .failed: "转写失败，请重试"
        }
    }

    // MARK: - 发言人 (features.md X30, ADR-016)

    /// Speakers are being told apart on this device.
    public private(set) var isLabellingSpeakers = false

    /// 「区分发言人」: there is audio and a transcript, and the models are on this device.
    public var canLabelSpeakers: Bool {
        hasAudio && transcript != nil && !isTranscribing && SpeakerDiarizer.isSupportedSystem && SpeakerModels.arePresent()
    }

    /// The transcript has speakers on it.
    public var hasSpeakers: Bool { transcript?.segments.contains { $0.speaker != nil } ?? false }

    /// Who the numbered speakers are (features.md X38, ADR-018): names typed, chosen or matched
    /// by voiceprint.
    public private(set) var speakerRows: [RecordingSpeaker] = []

    /// The speaker's name, or 「发言人 N」 (N = speaker + 1) while there is none.
    public func speakerName(_ speaker: Int) -> String {
        speakerRows.first { $0.speaker == speaker }?.shownName ?? "发言人 \(speaker + 1)"
    }

    /// How the name was found, for 「自动认出」 and 「可能是 X？」; nil for none or a typed name.
    public func speakerMatch(_ speaker: Int) -> RecordingSpeaker? {
        speakerRows.first { $0.speaker == speaker && $0.voiceprintId != nil }
    }

    /// Everyone in 「说话人管理」, for choosing who a speaker is.
    public var voiceprintPeople: [Voiceprint] { (try? library.voiceprints()) ?? [] }

    /// 「声纹认人」 is on (features.md X38).
    public var voiceprintsEnabled: Bool { preferences?.voiceprintsEnabled == true }

    private func reloadSpeakers() {
        speakerRows = (try? library.recordingSpeakers(recordingId: recordingId)) ?? []
    }

    /// 「是 X」, or keeping 「自动认出」.
    public func confirmSpeaker(_ speaker: Int) {
        perform("确认发言人") { try library.confirmSpeaker(recordingId: recordingId, speaker: speaker) }
    }

    /// 「不是 X」, or undoing 「自动认出」: back to 「发言人 N」.
    public func rejectSpeaker(_ speaker: Int) {
        perform("撤销认人") { try library.rejectSpeakerMatch(recordingId: recordingId, speaker: speaker) }
    }

    /// 「改名」 in this recording only; an empty name goes back to 「发言人 N」.
    public func renameSpeaker(_ speaker: Int, to name: String) {
        perform("发言人改名") { try library.nameSpeaker(recordingId: recordingId, speaker: speaker, name: name) }
    }

    /// What 「其他录音里同一个人也改」 may offer for this speaker (X30): only a person the user
    /// confirmed, or a name the user typed in other recordings too; never the number or a guess.
    public func renameScope(_ speaker: Int) -> SpeakerRenameScope {
        (try? library.speakerRenameScope(recordingId: recordingId, speaker: speaker)) ?? .thisRecordingOnly
    }

    /// 「11月7日 14:02 · 发言人 2」 for one ticked candidate of `.sameTypedName`.
    public func renameCandidateLabel(_ ref: SpeakerRef) -> String {
        let title = (try? library.recording(id: ref.recordingId)).map { RecordingText.title($0) } ?? "录音"
        return "\(title) · 发言人 \(ref.speaker + 1)"
    }

    /// Renames the person this speaker was confirmed as, in every recording tied to them; only
    /// while the speaker is still confirmed as `person`.
    public func renamePerson(of speaker: Int, person: UUID, to name: String) {
        guard case .person(let id, _, _, _) = renameScope(speaker), id == person else {
            toast = Toast("发言人刚刚变了，请重新改名")
            reloadSpeakers()
            return
        }
        do {
            try library.renameVoiceprint(id: person, to: name)
            toast = Toast("已改名，其他录音里的这个人也改了")
        } catch VoiceprintError.emptyName {
            toast = Toast("先填名字")
        } catch {
            diagnostics?.add("voice", "发言人改名: \(error)")
            toast = Toast("没能保存，请重试")
        }
        reloadSpeakers()
    }

    /// Renames a typed name here and in the other recordings the user ticked, in one write.
    public func renameSpeaker(_ speaker: Int, from expectedName: String, to name: String, alsoIn others: [SpeakerRef]) {
        do {
            let changed = try library.renameSpeaker(recordingId: recordingId, speaker: speaker, to: name,
                                                    expectedName: expectedName, alsoIn: others)
            toast = Toast(changed == 0 ? "已改名" : "已改名，另改了 \(changed) 条录音")
        } catch VoiceprintError.emptyName {
            toast = Toast("先填名字")
        } catch VoiceprintError.changedMeanwhile {
            toast = Toast("发言人刚刚变了，请重新改名")
        } catch {
            diagnostics?.add("voice", "发言人改名: \(error)")
            toast = Toast("没能保存，请重试")
        }
        reloadSpeakers()
    }

    /// The other speakers `speaker` may be merged into, by number (合并发言人, X30).
    public func mergeTargets(for speaker: Int) -> [Int] {
        Set(transcript?.segments.compactMap(\.speaker) ?? []).subtracting([speaker]).sorted()
    }

    /// What merging `source` into `target` would do, for the confirmation; nil with a Toast when
    /// they cannot be merged.
    public func speakerMergePlan(from source: Int, into target: Int) -> SpeakerMergePlan? {
        guard !isLabellingSpeakers, !isKeepingVoice else { return nil }
        do {
            return try library.speakerMergePlan(recordingId: recordingId, from: source, into: target)
        } catch VoiceprintError.differentPeople {
            toast = Toast("「\(speakerName(source))」和「\(speakerName(target))」已经是不同的人，不能合并。确实是同一个人的话，先把名字改成一样")
        } catch {
            toast = Toast("发言人刚刚变了，请重新合并")
        }
        reloadTranscript()
        reloadSpeakers()
        return nil
    }

    /// 「合并」 after the confirmation: only while the recording is as the plan saw it.
    public func mergeSpeakers(_ plan: SpeakerMergePlan) {
        guard plan.recordingId == recordingId, !isLabellingSpeakers, !isKeepingVoice else {
            toast = Toast("发言人刚刚变了，请重新合并")
            return
        }
        do {
            try library.mergeSpeakers(plan)
            toast = Toast("已合并到「\(plan.resultName)」")
        } catch VoiceprintError.changedMeanwhile {
            toast = Toast("发言人刚刚变了，请重新合并")
        } catch {
            diagnostics?.add("voice", "合并发言人: \(error)")
            toast = Toast("没能保存，请重试")
        }
        reloadTranscript()
        reloadSpeakers()
    }

    /// Picks someone from 「说话人管理」 for this speaker, without keeping a new sample.
    public func chooseSpeaker(_ speaker: Int, person: UUID) {
        perform("选择说话人") {
            try library.nameSpeaker(recordingId: recordingId, speaker: speaker, name: "", voiceprintId: person)
        }
    }

    private func perform(_ what: String, _ change: () throws -> Void) {
        do {
            try change()
        } catch {
            diagnostics?.add("voice", "\(what): \(error)")
            toast = Toast("没能保存，请重试")
        }
        reloadSpeakers()
    }

    /// A voiceprint is being kept from this recording.
    public private(set) var isKeepingVoice = false

    /// 「保存为说话人」 (features.md X38, like 讯飞听见): keeps this speaker's voice in this recording
    /// as a sample of `person`, or of a new person named `newName` (someone other than the user
    /// needs `consented`). Nothing leaves the device.
    public func keepVoice(of speaker: Int, person: UUID?, newName: String = "", isMe: Bool = false,
                          consented: Bool = false) {
        guard let recording, !isKeepingVoice else { return }
        let target: UUID
        do {
            target = try person ?? library.addVoiceprint(name: newName, isMe: isMe, consented: consented).id
        } catch VoiceprintError.consentRequired {
            toast = Toast("要先确认对方同意保存声纹")
            return
        } catch VoiceprintError.meExists {
            toast = Toast("已经有「我」的声纹，可以选它再补一份")
            return
        } catch VoiceprintError.emptyName {
            toast = Toast("先填名字")
            return
        } catch {
            toast = Toast("没能保存，请重试")
            return
        }
        isKeepingVoice = true
        Task {
            defer { isKeepingVoice = false }
            do {
                let speechMs = try await SpeakerRecognizer.keep(speaker: speaker, of: recording, as: target, library: library)
                toast = Toast(speechMs < SpeakerAligner.steadySpeechMs
                    ? "已保存。这段发言不到 30 秒，可能认不准，以后可以再补几段"
                    : "已保存声纹，以后的录音会自动认出")
            } catch {
                diagnostics?.add("voice", String(describing: error))
                toast = Toast(Self.text(for: error as? DiarizationError))
            }
            reloadSpeakers()
        }
    }

    /// Speakers with too little speech for a steady label (「待确认」, ADR-016 decision 5).
    public var tentativeSpeakers: Set<Int> {
        guard let transcript, let recording else { return [] }
        let spoken = SpeakerAligner.speakingMs(transcript.segments, durationMs: recording.durationMs)
        return Set(spoken.indices.filter { spoken[$0] < SpeakerAligner.steadySpeechMs })
    }

    /// 「发言占比」: each speaker's name and whole percent, by speaker number.
    public var speakerShares: [(name: String, percent: Int)] {
        guard let transcript, let recording else { return [] }
        let shares = SpeakerAligner.shares(SpeakerAligner.speakingMs(transcript.segments, durationMs: recording.durationMs))
        // A number merged away (合并发言人) leaves a gap: it is not listed.
        let present = Set(transcript.segments.compactMap(\.speaker))
        return shares.enumerated().filter { present.contains($0.offset) }
            .map { (name: speakerName($0.offset), percent: $0.element) }
    }

    /// After a transcription, when 「转写后区分发言人」 is on and the models are here, unless the
    /// engine (the 闻笺 account's cloud) already told the voices apart; 「区分发言人」 by hand still
    /// redoes them on this device. Silent.
    private func autoLabelSpeakers() {
        guard preferences?.speakerLabelsEnabled == true, canLabelSpeakers, !hasSpeakers else { return }
        labelSpeakers(byHand: false)
    }

    /// Tells the speakers apart on this device and puts them on the transcript (nothing leaves
    /// the device). `byHand` says so in a toast when it fails or finds nobody.
    public func labelSpeakers(byHand: Bool = true) {
        guard let recording, !isLabellingSpeakers, canLabelSpeakers else { return }
        isLabellingSpeakers = true
        Task {
            defer { isLabellingSpeakers = false }
            do {
                let diagnostics = diagnostics
                let result = try await SpeakerDiarizer.label(recording, library: library,
                                                             recognizeVoices: voiceprintsEnabled,
                                                             log: { line in Task { @MainActor in diagnostics?.add("voice", line) } })
                transcript = try library.transcript(recordingId: recordingId)
                reloadSpeakers()
                if byHand {
                    if result == nil {
                        toast = Toast("区分期间文字稿有改动，请再点一次「区分发言人」")
                    } else if result?.speakingMs.isEmpty == true {
                        toast = Toast("没有分出发言人")
                    }
                }
            } catch {
                diagnostics?.add("diar", String(describing: error))
                if byHand { toast = Toast(Self.text(for: error as? DiarizationError)) }
            }
        }
    }

    private static func text(for error: DiarizationError?) -> String {
        switch error {
        case .unsupportedSystem: "这台 Mac 要升级到 macOS 15 以上才能区分发言人"
        case .modelsMissing: "先在「设置」里下载发言人模型"
        case .audioMissing: "找不到这条录音的音频文件"
        case .failed, nil: "区分发言人失败，请重试"
        }
    }

    // MARK: - Summary (features.md G1, X11)

    /// "生成纪要" needs a transcript and a configured service; with the three paths, only a
    /// transcript (the list says what is missing, §7.3b).
    public var canSummarize: Bool { transcript != nil && (paths != nil || assistant?.current() != nil) }

    /// Why "生成纪要" is not offered, when there is a transcript; nil otherwise.
    public var summaryHint: String? {
        guard paths == nil, transcript != nil, summary == nil, assistant?.current() == nil else { return nil }
        return "在「设置 → AI 服务」里填上你的服务后，可以把文字稿整理成纪要"
    }

    /// Sends the transcript to the user's service and stores the summary. The text leaves the
    /// phone here, to the service the user chose (ADR-009); nothing else does.
    /// `scene` is the template the user picked ("按场景重新生成", features.md G2a); nil lets the
    /// model choose. The summary's title becomes the recording's unless the user renamed it or
    /// turned 生成纪要时自动更新名称 off (G1).
    public func summarize(scene: RecordingScene? = nil) {
        summarize(scene: scene, template: nil)
    }

    /// 生成纪要 with a template of 我的模板 (features.md X26).
    public func summarize(template: Assistant.SummaryTemplate) {
        summarize(scene: nil, template: template)
    }

    private func summarize(scene: RecordingScene?, template: Assistant.SummaryTemplate?) {
        guard paths != nil else {
            summarize(scene: scene, template: template, path: .ownService)
            return
        }
        pendingScene = scene
        pendingTemplate = template
        summaryAsked = .some(try? library.summary(recordingId: recordingId))
        route(.summarize) { situation in AIRoute.decide(.summarize, in: situation) }
    }

    /// 我的模板 on this device; nil leaves summaries to the built-in scenes (features.md X26).
    @ObservationIgnored public var templates: SummaryTemplates?

    /// The templates 「用模板生成纪要」 offers.
    public var userTemplates: [Assistant.SummaryTemplate] { templates?.templates ?? [] }

    private func summarize(scene: RecordingScene?, template: Assistant.SummaryTemplate?, path: AIPath) {
        pendingScene = nil
        pendingTemplate = nil
        // Nothing picked: the default template, or the ones the model may pick on its own.
        let automatic = scene == nil && template == nil ? templates?.automatic : nil
        let chosen = template ?? automatic?.template
        let candidates = automatic?.candidates ?? []
        if path == .account {
            // The server knows only the built-in scenes for now: the template's scene goes.
            summarizeWithAccount(scene: chosen?.scene ?? scene)
            return
        }
        guard let transcript, let recording, let config = assistant?.current(),
              jobs.beginSummary(recording.id) else { return }
        let material = Summarizer.material(from: transcript)
        let asked = summaryAsked ?? (try? library.summary(recordingId: recording.id))
        summaryAsked = nil
        let run = beginSummaryProgress()
        Task { [jobs] in
            defer {
                jobs.endSummary(recording.id)
                endSummaryProgress(run)
            }
            do {
                let draft = try await summarizer.summarize(
                    transcript: material, durationMs: recording.durationMs, config: config, fixedScene: scene,
                    template: chosen, candidates: candidates, notes: notesForSummary,
                    progress: { [weak self] progress in
                        Task { @MainActor in
                            guard let self, self.summaryRun == run, self.summaryStartedAt != nil else { return }
                            self.summaryProgress = progress
                        }
                    })
                // What was stored, with the user's tag rules applied (a deleted tag stays gone).
                guard let stored = try library.saveSummary(draft.record(recordingId: recording.id), ifStill: asked,
                                                           flaggingNames: true) else {
                    keptChangedSummary()
                    return
                }
                summary = stored
                reloadReviewFlags()
                applySummaryTitle(stored)
                makeChaptersAfterSummary()
            } catch let error as AssistantError {
                toast = Toast(AssistantSettingsModel.text(for: error))
            } catch is CancellationError {
                // Left the page.
            } catch {
                toast = Toast("生成纪要失败，请重试")
            }
        }
    }

    /// 生成纪要 with the 闻笺 account: only the transcript's text goes (§7.3b).
    private func summarizeWithAccount(scene: RecordingScene?) {
        guard let transcript, let recording, let make = paths?.accountSummary,
              jobs.beginSummary(recording.id) else { return }
        let asked = summaryAsked ?? (try? library.summary(recordingId: recording.id))
        summaryAsked = nil
        let run = beginSummaryProgress()
        Task { [jobs] in
            defer {
                jobs.endSummary(recording.id)
                endSummaryProgress(run)
            }
            do {
                guard let stored = try library.saveSummary(try await make(recording, transcript, scene), ifStill: asked,
                                                           flaggingNames: true) else {
                    keptChangedSummary()
                    return
                }
                summary = stored
                reloadReviewFlags()
                applySummaryTitle(stored)
            } catch is CancellationError {
                // Left the page.
            } catch {
                toast = Toast((error as? AccountError)?.userText ?? "生成纪要失败，请重试")
            }
        }
    }

    private func beginSummaryProgress() -> Int {
        summaryRun += 1
        summaryProgress = nil
        summaryStartedAt = Date()
        return summaryRun
    }

    private func endSummaryProgress(_ run: Int) {
        guard summaryRun == run else { return }
        summaryProgress = nil
        summaryStartedAt = nil
    }

    /// The summary's title becomes the recording's (G1): unless the user renamed it, or turned
    /// 生成纪要时自动更新名称 off (read now, so a change in settings applies to an open page). The
    /// summary is stored either way; a failed title write only leaves the old title.
    private func applySummaryTitle(_ stored: Summary) {
        guard preferences?.autoTitleOnSummary ?? true else { return }
        if let titled = try? library.applyAITitle(id: stored.recordingId, stored.title) { recording = titled }
    }

    /// The new summary was not stored: a todo was ticked, or another summary stored, while it was
    /// being made (#153). The page shows what is stored.
    private func keptChangedSummary() {
        reloadSummary()
        toast = Toast("生成期间纪要有变动，没有替换。要换成新的，请再点一次「重新生成纪要」")
    }

    /// The scenes "按场景重新生成" offers (features.md G2a).
    public var scenes: [RecordingScene] { RecordingScene.allCases }

    /// "让 AI 重新起标题" needs some text and a configured service.
    public var canRetitle: Bool { canRewrite && !isRetitling }
    public private(set) var isRetitling = false

    /// Asks the user's service for a title from another angle and uses it, replacing even a
    /// title the user typed: they asked for a new one (features.md G1).
    public func retitle() {
        guard let recording, let config = assistant?.current(), !isRetitling else { return }
        let material = summary.map { "\($0.title)\n\($0.summary)" } ?? transcript.map(Summarizer.material(from:)) ?? ""
        guard !material.isEmpty else { return }
        isRetitling = true
        let current = title
        Task {
            defer { isRetitling = false }
            do {
                let new = try await summarizer.retitle(material: material, avoiding: current, config: config)
                // The title it actually replaces, read right before the write: the user may have
                // renamed it while the reply was on its way.
                let replaced = try library.recording(id: recording.id).map { (title: $0.title, source: $0.titleSource) }
                if let titled = try library.applyAITitle(id: recording.id, new, replacingUserTitle: true),
                   let replaced {
                    self.recording = titled
                    // It may have replaced a title the user typed: one tap puts it back.
                    titleBeforeRetitle = (replaced.title, replaced.source, titled.title)
                    trashedNote = nil
                    toast = Toast("已换成「\(titled.title)」", action: "撤销")
                }
            } catch let error as AssistantError {
                toast = Toast(AssistantSettingsModel.text(for: error))
            } catch is CancellationError {
                // Left the page.
            } catch {
                toast = Toast("起标题失败，请重试")
            }
        }
    }

    /// The title 让 AI 重新起标题 replaced, until "撤销" puts it back.
    @ObservationIgnored private var titleBeforeRetitle: (title: String, source: Recording.TitleSource?, aiTitle: String)?

    /// 「撤销」 on this page's toast: the note deleted last, unless 让 AI 重新起标题 came after it;
    /// then the title it replaced.
    public func undoLastToast() {
        if trashedNote != nil {
            undoNoteDeletion()
        } else {
            undoRetitle()
        }
    }

    /// "撤销" on the toast after 让 AI 重新起标题: the earlier title comes back as it was.
    public func undoRetitle() {
        guard let previous = titleBeforeRetitle else { return }
        titleBeforeRetitle = nil
        do {
            // Only while the AI's title is still there: a newer one is the user's to keep.
            guard let now = try library.recording(id: recordingId), now.titleSource == .ai,
                  now.title == previous.aiTitle else {
                toast = Toast("标题已经又改过，没有恢复")
                return
            }
            if let restored = try library.restoreTitle(id: recordingId, previous.title, source: previous.source) {
                recording = restored
                toast = Toast("已恢复「\(RecordingText.title(restored))」")
            }
        } catch {
            toast = Toast("恢复失败，请重试")
        }
    }

    // MARK: - Rewrite and ask (features.md X15, G3)

    /// Rewriting and asking need some text and a configured service.
    public var canRewrite: Bool { (transcript != nil || summary != nil) && assistant?.current() != nil }

    public func rewrite(_ style: RewriteStyle, extra: String = "") {
        run(title: style.name) { config, material, rewriter in
            rewriter.rewriteStream(material: material, style: style, extra: extra, config: config)
        }
    }

    public func ask(_ question: String) {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        run(title: trimmed) { config, material, rewriter in
            rewriter.answerStream(question: trimmed, material: material, config: config)
        }
    }

    /// 「解释这一句」(features.md X20 难句解析): the line, with its neighbours as context, explained
    /// by the user's service in the same sheet as a rewrite. Only those lines are sent.
    public func explainLine(_ index: Int) {
        guard let segments = transcript?.segments, segments.indices.contains(index) else { return }
        let line = segments[index].text
        let before = index > 0 ? segments[index - 1].text : nil
        let after = index + 1 < segments.count ? segments[index + 1].text : nil
        run(title: "解释这一句") { config, _, rewriter in
            rewriter.explainStream(line: line, before: before, after: after, config: config)
        }
    }

    /// Opens the sheet at once and fills it as the reply arrives (features.md G3 "SSE 流式").
    /// A reply cut off part way keeps what arrived and says so; one with nothing closes the sheet.
    private func run(title: String,
                     _ stream: @escaping (ServiceConfig, String, Rewriter) -> AsyncThrowingStream<String, Error>) {
        guard let config = assistant?.current(), !isAsking else { return }
        let material = Rewriter.material(summary: summary, transcript: transcript)
        guard !material.isEmpty else { return }
        isAsking = true
        let rewriter = Rewriter(client: summarizer.client)
        let output = AssistantOutput(title: title, text: "", isStreaming: true)
        assistantOutput = output
        let pieces = stream(config, material, rewriter)
        askTask = Task {
            defer { isAsking = false }
            var raw = ""
            /// Still the sheet this request fills (not closed, not replaced).
            var shown: Bool { assistantOutput?.id == output.id }
            do {
                for try await piece in pieces {
                    raw += piece
                    guard shown else { return }
                    assistantOutput?.text = ChatClient.visibleText(raw)
                }
                guard shown else { return }
                if ChatClient.visibleText(raw).isEmpty {
                    assistantOutput = nil
                    toast = Toast(AssistantSettingsModel.text(for: .badReply("回复是空的")))
                } else {
                    assistantOutput?.isStreaming = false
                }
            } catch is CancellationError {
                // The sheet was closed.
            } catch {
                guard shown else { return }
                let why = (error as? AssistantError).map(AssistantSettingsModel.text(for:)) ?? "请求失败，请重试"
                if ChatClient.visibleText(raw).isEmpty {
                    assistantOutput = nil
                    toast = Toast(why)
                } else {
                    assistantOutput?.isStreaming = false
                    assistantOutput?.isCutOff = true
                    toast = Toast("回答没有收完整：" + why)
                }
            }
        }
    }

    /// Ticks or unticks a to-do of the summary shown. A summary made again meanwhile (录完自动整理)
    /// is shown instead, with nothing ticked.
    public func setTodo(_ index: Int, done: Bool) {
        guard let todos = summary?.todos, todos.indices.contains(index) else { return }
        do {
            if let updated = try library.setTodoDone(recordingId: recordingId, index: index,
                                                     text: todos[index].text, done: done) {
                summary = updated
            } else {
                reloadSummary()
                toast = Toast(OverviewModel.summaryChangedText)
            }
        } catch {
            toast = Toast("保存失败，请重试")
        }
    }

    /// "会议", "访谈"… for the stored scene code.
    public var sceneName: String? {
        summary.flatMap { RecordingScene(rawValue: $0.scene)?.name }
    }

    /// Re-reads the summary and the title, after one was made elsewhere (录完自动整理).
    public func reloadSummary() {
        summary = try? library.summary(recordingId: recordingId)
        if let fresh = try? library.recording(id: recordingId) { recording = fresh }
        reloadReviewFlags()
    }

    /// Reads the stored transcript again: a transcription started from an earlier page may
    /// have finished while this one was open.
    public func reloadTranscript() {
        transcript = try? library.transcript(recordingId: recordingId)
        reloadReviewFlags()
    }

    /// Fixes the text of one transcript line; a short word swap is learned into the glossary
    /// (X23): a hint and a candidate for later transcripts, not replaced on its own (prd.md
    /// §5.15). Empty text changes nothing.
    public func editLine(_ index: Int, to text: String) {
        do {
            let before = try library.glossary()
            guard let updated = try library.editTranscriptLine(recordingId: recordingId, index: index, to: text) else {
                return
            }
            transcript = updated
            reloadReviewFlags()
            let learned = try library.glossary() != before
            toast = Toast(learned ? "已修改，已记进词库" : "已修改")
        } catch {
            toast = Toast("保存失败，请重试")
        }
    }

    // MARK: - 核对 (X23, prd.md §5.16; the screens come with PR E2)

    /// Every review item of this recording in reading order (`RecordingLibrary.reviewFlags`),
    /// open ones whose text changed already marked stale.
    public private(set) var reviewFlags: [ReviewFlag] = []
    /// The AI adjudication is running for this page (after a transcription or 「检查术语」).
    public private(set) var isCheckingTerms = false
    /// A transcript stored while a check was running, to check once that one ends: the running
    /// check is for the version before and will not store anything over this one.
    @ObservationIgnored private var pendingTermCheck: (transcript: Transcript, config: ServiceConfig, byHand: Bool)?

    /// The items waiting for a person: the 核对单 and the yellow marks.
    public var openReviewFlags: [ReviewFlag] { reviewFlags.filter { $0.status == .open } }

    /// Changes made without asking that can still be undone.
    public var automaticChanges: [ReviewFlag] { reviewFlags.filter(\.isUndoable) }

    /// 外发软关卡 (ADR-015 item 2, T-M2-57): sharing, exporting or copying shows the review
    /// list first while this is true; 「直接导出」 goes ahead as before.
    public var hasOpenReviewFlags: Bool { reviewFlags.contains { $0.status == .open } }

    /// 「检查术语」 needs some transcript and the user's service.
    public var canCheckTerms: Bool {
        transcript.map { !$0.segments.isEmpty } == true && assistant?.current() != nil && !isCheckingTerms
    }

    /// Reads the items again, marking stale those whose text changed.
    public func reloadReviewFlags() {
        reviewFlags = (try? library.reviewFlags(recordingId: recordingId)) ?? []
    }

    /// 「检查术语」: recall against the glossary, then the user's service decides each place in
    /// context (`TermCorrector`). Only lines with a candidate and their neighbours are sent; with
    /// no candidate nothing is sent.
    public func checkTerms() {
        guard let transcript = try? library.transcript(recordingId: recordingId), let config = assistant?.current(),
              !isCheckingTerms else { return }
        runTermCheck(transcript, config: config, byHand: true)
    }

    /// 转写后自动检查术语, unless turned off in settings (`Preferences.autoTermCheck`; on when
    /// the page has no settings) or there is no service. Silent: nobody asked on screen.
    private func autoCheckTerms(_ transcript: Transcript) {
        guard preferences?.autoTermCheck ?? true, let config = assistant?.current() else { return }
        runTermCheck(transcript, config: config, byHand: false)
    }

    /// Runs one check at a time; a newer transcript arriving meanwhile is checked right after
    /// (the newest only).
    private func runTermCheck(_ transcript: Transcript, config: ServiceConfig, byHand: Bool) {
        guard !isCheckingTerms else {
            pendingTermCheck = (transcript, config, byHand)
            return
        }
        isCheckingTerms = true
        Task {
            defer {
                isCheckingTerms = false
                if let next = pendingTermCheck {
                    pendingTermCheck = nil
                    runTermCheck(next.transcript, config: next.config, byHand: next.byHand)
                }
            }
            do {
                let outcome = try await TermCheck.run(transcript, library: library, corrector: termCorrector,
                                                      config: config)
                if let stored = outcome.transcript { self.transcript = stored } else { reloadTranscript() }
                reloadReviewFlags()
                guard byHand else { return }
                toast = Toast(Self.termCheckText(outcome))
            } catch is CancellationError {
                // Left the page.
            } catch {
                log.error("term check failed: \(String(describing: type(of: error)), privacy: .public)")
                guard byHand else { return }
                toast = Toast((error as? AssistantError).map(AssistantSettingsModel.text(for:)) ?? "检查术语失败，请重试")
            }
        }
    }

    /// The toast after 「检查术语」.
    nonisolated static func termCheckText(_ outcome: TermCheck.Outcome) -> String {
        guard outcome.requests > 0 else { return "没有找到可能写错的术语或人名" }
        guard outcome.transcript != nil else { return "检查期间文字稿有改动，没有保存结果，请再检查一次" }
        if outcome.applied == 0 && outcome.suggestions == 0 {
            return outcome.unreadReplies > 0 ? "AI 的回复没能读懂，文字稿没有改动" : "没有发现写错的术语或人名"
        }
        var parts: [String] = []
        if outcome.applied > 0 { parts.append("已自动改 \(outcome.applied) 处，可撤销") }
        if outcome.suggestions > 0 { parts.append("\(outcome.suggestions) 处待核对") }
        return parts.joined(separator: "，")
    }

    /// Other places in this recording with the item's text, each with context; those that are
    /// open items too are ticked by default (prd.md §5.16).
    public func reviewPlaces(for flag: ReviewFlag) -> [ReviewPlace] {
        (try? library.reviewPlaces(flagId: flag.id)) ?? []
    }

    /// Writes `spelling` at the item's place only, and at the ticked `places`; by default the
    /// spelling goes into the glossary too. The summary is not made again.
    public func acceptReview(_ flag: ReviewFlag, spelling: String, alsoAt places: [ReviewPlace] = [],
                             writeBack: Bool = true) {
        let trimmed = spelling.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        decide {
            try library.acceptReview(flagId: flag.id, spelling: trimmed, alsoAt: places.map(\.pointer),
                                     writeBack: writeBack)
        } done: { outcome in
            var text = outcome.changedPlaces > 1 ? "已改 \(outcome.changedPlaces) 处" : "已改"
            if outcome.skippedPlaces > 0 { text += "，\(outcome.skippedPlaces) 处文字已经变了，没有改" }
            if outcome.glossaryChanged { text += "，已记进词库" }
            return text
        }
    }

    /// 「原词无误」: the item is closed and the same place is not flagged again; a name is
    /// added to the glossary as a person by default.
    public func keepReview(_ flag: ReviewFlag, writeBack: Bool = true) {
        decide {
            try library.keepReview(flagId: flag.id, writeBack: writeBack)
        } done: { outcome in
            outcome.glossaryChanged ? "已保留原词，已记进词库" : "已保留原词"
        }
    }

    /// 「这次不管」.
    public func dismissReview(_ flag: ReviewFlag) {
        decide {
            try library.dismissReview(flagId: flag.id)
        } done: { _ in
            nil
        }
    }

    /// Puts back what an automatic change replaced; the misheard form counts a rejection, and
    /// after two it is no longer replaced on its own (the toast then says so).
    public func undoAutomaticChange(_ flag: ReviewFlag) {
        let forms = ReviewText.undoForms(of: flag)
        let before = try? library.glossary()
        decide {
            try library.undoAutomaticChange(flagId: flag.id)
        } done: { _ in
            ReviewText.undone(stoppedForcing: ReviewText.stoppedForcing(forms: forms, before: before,
                                                                        after: try? library.glossary()))
        }
    }

    /// The item as stored now (stale once its text changed); nil when it is gone.
    public func reviewFlag(id: UUID) -> ReviewFlag? {
        reviewFlags.first { $0.id == id }
    }

    /// The item with a little of its line or field around it, for the review sheet and list.
    public func reviewSnippet(for flag: ReviewFlag) -> ReviewSnippet? {
        guard let document = try? library.reviewDocument(recordingId: recordingId) else { return nil }
        return ReviewSnippet.make(for: flag, in: document)
    }

    /// 外发软关卡 (T-M2-57): the list to show before sharing, exporting or copying text; nil when
    /// nothing is open, and the action goes ahead. Audio exports never ask.
    public func outgoingGate(_ kind: OutgoingKind) -> ReviewGate? {
        // Read again first: an item whose text changed since is stale and does not count.
        reloadReviewFlags()
        return ReviewGate(kind: kind, openCount: openReviewFlags.count)
    }

    private func decide(_ action: () throws -> ReviewOutcome, done: (ReviewOutcome) -> String?) {
        do {
            let outcome = try action()
            transcript = try library.transcript(recordingId: recordingId)
            summary = try library.summary(recordingId: recordingId)
            reloadReviewFlags()
            switch outcome.result {
            case .done:
                if let text = done(outcome) { toast = Toast(text) }
            case .stale:
                toast = Toast("这处文字已经变了，没有改动")
            case .unavailable:
                break
            }
        } catch {
            toast = Toast("保存失败，请重试")
        }
    }

    /// 「听原声」 is offered for an item with a time in a recording with audio (T-M2-57).
    public func canPlaySnippet(_ flag: ReviewFlag) -> Bool {
        hasAudio && !audioMissing && flag.audioMs != nil
    }

    /// The item whose 「听原声」 was started last; the button reads 「停止播放」 while it plays.
    public private(set) var snippetFlagId: UUID?

    /// The snippet of `flag` is playing now.
    public func isPlayingSnippet(of flag: ReviewFlag) -> Bool {
        snippetFlagId == flag.id && isPlaying && player.snippetEnd != nil
    }

    /// 「停止播放」: pauses where it is.
    public func stopSnippet() {
        snippetFlagId = nil
        player.pause()
    }

    /// 「听原声」: 3 s before to 3 s after the item's time, cut at the ends of the recording.
    public func playSnippet(for flag: ReviewFlag) {
        guard canPlaySnippet(flag), let centerMs = flag.audioMs, let recording, playTask == nil else { return }
        stopLoop()
        snippetFlagId = flag.id
        playTask = Task {
            defer { playTask = nil }
            do {
                try await player.playSnippet(recording, centerMs: centerMs)
            } catch is CancellationError {
                // Left the page, or played something else.
            } catch PlayerError.audioMissing {
                audioMissing = true
            } catch {
                toast = Toast(Self.playFailureText(error))
            }
        }
    }

    // MARK: - 章节速览 (features.md X27)

    /// The chapters stored for this recording, current or not.
    public private(set) var chapterList: ChapterList?
    public private(set) var isMakingChapters = false

    /// Recordings at least this long get chapters right after their summary (own service only).
    public static let autoChapterMinimumMs = 10 * 60 * 1000

    /// The chapters made from the transcript as it is now; nil when there are none or they were
    /// made from an earlier version (transcribed again, polished, restored).
    public var chapters: [RecordingChapter]? {
        guard let chapterList, let transcript, chapterList.isCurrent(for: transcript),
              !chapterList.chapters.isEmpty else { return nil }
        return chapterList.chapters
    }

    /// Chapters exist but the transcript changed since: 「重新分章」 instead of 「生成章节」.
    public var chaptersAreStale: Bool {
        guard let chapterList, let transcript else { return false }
        return !chapterList.isCurrent(for: transcript)
    }

    /// 「生成章节」 needs a transcript of more than one line and the user's service.
    public var canMakeChapters: Bool {
        (transcript?.segments.count ?? 0) > 1 && assistant?.current() != nil && !isMakingChapters
    }

    /// Sends the transcript's lines (text only) to the user's service and keeps the chapters,
    /// replacing earlier ones. The summary is not touched (「只补章节」).
    public func makeChapters(quietly: Bool = false) {
        guard let transcript, transcript.segments.count > 1, let config = assistant?.current(),
              !isMakingChapters else { return }
        isMakingChapters = true
        Task {
            defer { isMakingChapters = false }
            do {
                let made = try await chapterMaker.chapters(of: transcript.segments, config: config)
                // The text may have changed while the request ran: keep the version it was made from.
                let list = ChapterList(recordingId: recordingId, chapters: made,
                                       transcriptGeneration: transcript.generation, model: config.model)
                try library.saveChapterList(list)
                chapterList = list
                if !quietly { toast = Toast("分成了 \(made.count) 章") }
            } catch let error as AssistantError {
                if !quietly { toast = Toast(AssistantSettingsModel.text(for: error)) }
            } catch is CancellationError {
                // Left the page.
            } catch {
                if !quietly { toast = Toast("生成章节失败，请重试") }
            }
        }
    }

    /// Plays from where a chapter starts.
    public func play(chapter: RecordingChapter) {
        stopLoop()
        play(fromMs: chapter.startMs)
    }

    /// After a summary from the user's service: a long recording without current chapters gets
    /// them too, without a toast either way.
    private func makeChaptersAfterSummary() {
        guard let recording, recording.durationMs >= Self.autoChapterMinimumMs, chapters == nil else { return }
        makeChapters(quietly: true)
    }

    // MARK: - 单词分级 (features.md X20)

    /// The graded words of this recording, once made.
    public private(set) var wordList: WordList?
    public private(set) var isListingWords = false

    /// The transcript is mostly in a foreign language, so 「生词」 is offered.
    public var transcriptIsForeign: Bool {
        transcript.map { WordGrader.isForeign($0.segments.map(\.text)) } ?? false
    }

    /// 「列出生词」 needs a foreign-language transcript and a configured service.
    public var canListWords: Bool { transcriptIsForeign && assistant?.current() != nil && !isListingWords }

    /// Sends the transcript lines with Latin letters (text only) to the user's service and keeps
    /// the words it picks, replacing an earlier list.
    public func listWords() {
        guard let transcript, let config = assistant?.current(), !isListingWords else { return }
        isListingWords = true
        let lines = transcript.segments.map(\.text)
        Task {
            defer { isListingWords = false }
            do {
                let words = try await grader.grade(lines, config: config)
                let list = WordList(recordingId: recordingId, words: words, model: config.model)
                try library.saveWordList(list)
                wordList = list
                toast = Toast(words.isEmpty ? "没有找到值得学的词" : "找到 \(words.count) 个生词")
            } catch let error as AssistantError {
                toast = Toast(AssistantSettingsModel.text(for: error))
            } catch is CancellationError {
                // Left the page.
            } catch {
                toast = Toast("列出生词失败，请重试")
            }
        }
    }

    /// The words at `minimum` or above, grouped by level from the hardest down.
    public func words(atLeast minimum: WordLevel) -> [(level: WordLevel, words: [StudyWord])] {
        let words = (wordList?.words ?? []).filter { $0.level >= minimum }
        return WordLevel.allCases.reversed().compactMap { level -> (level: WordLevel, words: [StudyWord])? in
            let group = words.filter { $0.level == level }
            if group.isEmpty { return nil }
            return (level: level, words: group)
        }
    }

    /// Plays the line a word was heard in.
    public func play(word: StudyWord) {
        guard let segments = transcript?.segments, segments.indices.contains(word.segmentIndex) else { return }
        play(from: segments[word.segmentIndex])
    }

    // MARK: - 逐句润色 (#75)

    public private(set) var isPolishing = false

    /// "润色文字稿" needs a transcript with text and a configured service.
    public var canPolish: Bool {
        transcript.map { !$0.segments.isEmpty } == true && assistant?.current() != nil && !isPolishing
    }

    /// Sends the transcript's lines (text only) to the user's service and puts the polished text
    /// on each line, keeping times; the lines as transcribed are kept for `restoreOriginal`.
    public func polish() {
        guard let transcript, let config = assistant?.current(), !isPolishing else { return }
        isPolishing = true
        let lines = transcript.segments.map(\.text)
        Task {
            defer { isPolishing = false }
            do {
                let result = try await polisher.polish(lines, config: config)
                guard let stored = try library.savePolishedTranscript(recordingId: recordingId, texts: result.texts),
                      stored.segments.count == lines.count else {
                    toast = Toast("文字稿已经变了，请再润色一次")
                    reloadTranscript()
                    return
                }
                self.transcript = stored
                reloadReviewFlags()
                toast = Toast(result.unchangedLines > 0
                              ? "已润色，有 \(result.unchangedLines) 句没能润色，保留了原文"
                              : "已润色，可以随时恢复原文")
            } catch let error as AssistantError {
                toast = Toast(AssistantSettingsModel.text(for: error))
            } catch is CancellationError {
                // Left the page.
            } catch {
                toast = Toast("润色失败，请重试")
            }
        }
    }

    /// Goes back to the text as transcribed.
    public func restoreOriginal() {
        do {
            if let restored = try library.restoreOriginalTranscript(recordingId: recordingId) {
                transcript = restored
                reloadReviewFlags()
                toast = Toast("已恢复原文")
            }
        } catch {
            toast = Toast("保存失败，请重试")
        }
    }

    /// "00:18:06" for a transcript line.
    public func timeText(_ segment: TranscriptSegment) -> String {
        RecordingText.clock(seconds: segment.startMs / 1000)
    }

    /// The transcript line being played (#89): the last one that starts at or before the
    /// playback position. Nil while this recording is not in the player.
    public var currentSegmentIndex: Int? {
        guard isLoaded, let segments = transcript?.segments else { return nil }
        return Self.segmentIndex(segments.map(\.startMs), atMs: Int(currentTime * 1000))
    }

    /// Index of the last start at or before `atMs` in ascending `starts`; nil before the first.
    public nonisolated static func segmentIndex(_ starts: [Int], atMs: Int) -> Int? {
        var low = 0, high = starts.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid] <= atMs { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }

    /// Plays from a transcript line; a line on loop stops looping.
    public func play(from segment: TranscriptSegment) {
        stopLoop()
        play(fromMs: segment.startMs)
    }

    /// Plays from a mark; loads the recording first when it is not the one in the player.
    public func play(from mark: PlaybackMark) {
        play(fromMs: mark.offsetMs)
    }

    private func play(fromMs offsetMs: Int) {
        guard hasAudio else { return }  // text only (features.md E2): nothing to play
        let target = Double(offsetMs) / 1000
        if isLoaded, isPlaying {
            player.seek(to: target)
            return
        }
        guard let recording, playTask == nil else { return }
        playTask = Task {
            let spinner = Task {
                try await Task.sleep(for: .milliseconds(150))
                isPreparing = true
            }
            defer {
                spinner.cancel()
                isPreparing = false
                playTask = nil
            }
            do {
                try await player.play(recording, from: target)
            } catch is CancellationError {
                // Left the page: silent, as in `togglePlay`.
            } catch PlayerError.audioMissing {
                audioMissing = true
            } catch {
                toast = Toast(Self.playFailureText(error))
            }
        }
    }

    // MARK: - 单句循环 (features.md X20)

    /// The transcript line being played over and over; nil when no line is on loop.
    public private(set) var loopingIndex: Int?
    @ObservationIgnored private var loopTask: Task<Void, Never>?

    /// Plays line `index` over and over until `stopLoop`, another line is played, the user seeks
    /// or skips, or the player moves to another recording. Pausing keeps the loop; playing on
    /// resumes it. Calling it for the line already on loop stops it.
    public func toggleLoop(lineAt index: Int) {
        if loopingIndex == index {
            stopLoop()
            return
        }
        guard let recording, let segments = transcript?.segments,
              let range = Self.loopRange(segments.map(\.startMs), index: index,
                                         durationMs: Int(duration * 1000)) else { return }
        stopLoop()
        loopingIndex = index
        loopTask = Task {
            do {
                if !isLoaded || !isPlaying { try await player.play(recording) }
            } catch is CancellationError {
                return
            } catch PlayerError.audioMissing {
                audioMissing = true
                loopingIndex = nil
                return
            } catch {
                toast = Toast(Self.playFailureText(error))
                loopingIndex = nil
                return
            }
            player.seek(to: Double(range.lowerBound) / 1000)
            while !Task.isCancelled, loopingIndex == index {
                guard isLoaded else { break }  // stopped, or another recording is playing
                let finished = player.state == .idle
                if player.state != .paused {
                    switch Self.loopStep(positionMs: Int(player.currentTime * 1000), range: range, finished: finished) {
                    case .wait:
                        break
                    case .restart:
                        player.seek(to: Double(range.lowerBound) / 1000)
                        if finished { try? await player.play(recording) }
                    case .stop:
                        loopingIndex = nil
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            if loopingIndex == index { loopingIndex = nil }
        }
    }

    public func stopLoop() {
        loopTask?.cancel()
        loopTask = nil
        loopingIndex = nil
    }

    /// Line `index` in ms: from its start to the next line's start, or to the end of the
    /// recording for the last line. Nil out of range or for a line with no length.
    public nonisolated static func loopRange(_ starts: [Int], index: Int, durationMs: Int) -> Range<Int>? {
        guard starts.indices.contains(index) else { return nil }
        let end = index + 1 < starts.count ? starts[index + 1] : durationMs
        return starts[index] < end ? starts[index]..<end : nil
    }

    public enum LoopStep: Equatable, Sendable {
        case wait, restart, stop
    }

    /// What the loop does at `positionMs`: start the line again once playback reaches its end
    /// (or the recording finished); stop when the position is well outside the line, which only
    /// happens when something else moved it.
    public nonisolated static func loopStep(positionMs: Int, range: Range<Int>, finished: Bool) -> LoopStep {
        let slack = 1500
        if finished { return .restart }
        if positionMs >= range.upperBound { return positionMs < range.upperBound + slack ? .restart : .stop }
        if positionMs < range.lowerBound - slack { return .stop }
        return .wait
    }

    /// "00:18:06" for a mark row.
    public func markText(_ mark: PlaybackMark) -> String {
        RecordingText.clock(seconds: mark.offsetMs / 1000)
    }

    /// Leaving the page while a decode runs cancels it; playback that already started goes on.
    public func leave() {
        stopLoop()
        if playTask != nil, !isPlaying { player.stop() }
    }

    // MARK: - Info

    public var title: String { recording.map { RecordingText.title($0) } ?? "" }

    /// "2026-11-07 14:02:11" on the player card.
    /// "2026年11月7日 14:02:11": the info card's 开始时间, with seconds, so two recordings made in
    /// the same minute can be told apart.
    public var startedAtFullText: String {
        guard let recording else { return "" }
        // A card file name that could not be read: startedAt is only when it was synced.
        guard RecordingText.hasKnownTime(recording) else { return "时间未知" }
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: recording.startedAt)
        return String(format: "%d年%d月%d日 %02d:%02d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// "11月7日 14:02", as in the list; "2025年11月7日 14:02" for another year.
    public var startedAtText: String {
        guard let recording else { return "" }
        guard RecordingText.hasKnownTime(recording) else { return "时间未知" }
        let calendar = Calendar.current
        let text = RecordingText.dateTime(recording.startedAt, calendar: calendar)
        let year = calendar.component(.year, from: recording.startedAt)
        return year == calendar.component(.year, from: Date()) ? text : "\(year)年" + text
    }

    public var durationText: String {
        guard let recording else { return "" }
        return recording.hasAudio || recording.isAudioPending ? RecordingText.longDuration(ms: recording.durationMs) : "文字"
    }

    /// The card's name for a card recording; "手机录音" or "导入" otherwise (features.md D1c).
    public var sourceText: String? {
        guard let recording else { return nil }
        if recording.source == .card { return recording.deviceId.flatMap { deviceNames[$0] } ?? "录音卡" }
        return RecordingText.sourceName(recording.source)
    }

    public var sizeText: String {
        guard let recording, recording.hasAudio else { return "" }
        let url = library.store.url(forAudioPath: recording.audioPath)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    // MARK: - Export and delete

    /// A temporary `<title>.ogg` for the share sheet (features.md E1a), named as the page shows
    /// the recording ("11月7日 14.02.ogg", #85); nil with a toast on failure.
    public func exportFile() -> URL? {
        guard let recording, recording.hasAudio else { return nil }
        do {
            return try RecordingExporter.exportFile(for: recording, library: library, title: title)
        } catch PlayerError.audioMissing {
            audioMissing = true
        } catch {
            toast = Toast("导出失败，请重试")
        }
        return nil
    }

    /// A temporary `<title>.m4a` for the share sheet (features.md E1b); nil with a toast on failure.
    public func exportM4A() async -> URL? {
        guard let recording, recording.hasAudio, !isExporting else { return nil }
        isExporting = true
        defer { isExporting = false }
        do {
            return try await RecordingExporter.exportM4A(for: recording, library: library, title: title)
        } catch PlayerError.audioMissing {
            audioMissing = true
        } catch {
            log.error("cannot export m4a: \(String(describing: error), privacy: .public)")
            toast = Toast("导出失败，请重试")
        }
        return nil
    }

    // MARK: - 片段与字幕 (features.md X29)

    /// Lines `first...last` as a clip; nil without audio or a transcript.
    public func clip(first: Int, last: Int) -> TranscriptClip? {
        guard let recording, recording.hasAudio, let segments = transcript?.segments else { return nil }
        return TranscriptClip.make(segments: segments, first: first, last: last, durationMs: recording.durationMs)
    }

    /// The clip's lines with their times, for the picture and the clipboard.
    public func clipText(_ clip: TranscriptClip) -> String {
        clip.text(of: transcript?.segments ?? [])
    }

    /// 「标题 · 00:12:05」: the clip's file and picture title.
    public func clipTitle(_ clip: TranscriptClip) -> String {
        "\(title) · \(RecordingText.clock(seconds: clip.startMs / 1000))"
    }

    /// A temporary `.m4a` of the clip for the share sheet; nil with a toast on failure.
    public func exportClip(_ clip: TranscriptClip) async -> URL? {
        guard let recording, recording.hasAudio, !isExporting else { return nil }
        isExporting = true
        defer { isExporting = false }
        do {
            return try await RecordingExporter.exportClip(for: recording, library: library,
                                                          rangeMs: clip.startMs..<clip.endMs, title: "\(title) 片段")
        } catch PlayerError.audioMissing {
            audioMissing = true
        } catch {
            log.error("cannot export clip: \(String(describing: error), privacy: .public)")
            toast = Toast("导出失败，请重试")
        }
        return nil
    }

    /// Subtitles need times: a transcript of a recording with audio.
    public var canExportSubtitles: Bool { hasAudio && !(transcript?.segments.isEmpty ?? true) }

    /// Some line says who spoke (features.md X30), so 「带发言人」 is offered.
    public var transcriptHasSpeakers: Bool { Subtitles.hasSpeakers(transcript?.segments ?? []) }

    /// A temporary `.srt` or `.vtt` of the whole transcript for the share sheet.
    public func exportSubtitles(vtt: Bool, speakers: Bool) -> URL? {
        guard let recording, let segments = transcript?.segments, !segments.isEmpty else { return nil }
        let text = vtt ? Subtitles.vtt(segments, durationMs: recording.durationMs, speakers: speakers)
            : Subtitles.srt(segments, durationMs: recording.durationMs, speakers: speakers)
        return writeExport(Data(text.utf8), fileExtension: vtt ? "vtt" : "srt")
    }

    /// "OGG" for a card recording, "M4A" for a phone one: what 「原始文件」 shares as it is
    /// stored (an imported OGG Opus stays OGG, anything else became M4A).
    public var originalFormat: String {
        let ext = recording.map { URL(fileURLWithPath: $0.audioPath).pathExtension.uppercased() } ?? ""
        return ext.isEmpty ? "OGG" : ext
    }

    /// A temporary `<title>.wav` for the share sheet (features.md E1c); nil with a toast on failure.
    public func exportWAV() async -> URL? {
        guard let recording, recording.hasAudio, !isExporting else { return nil }
        isExporting = true
        defer { isExporting = false }
        do {
            return try await RecordingExporter.exportWAV(for: recording, library: library, title: title)
        } catch PlayerError.audioMissing {
            audioMissing = true
        } catch {
            log.error("cannot export wav: \(String(describing: error), privacy: .public)")
            toast = Toast("导出失败，请重试")
        }
        return nil
    }

    /// 「加到提醒事项和日历」 (features.md X28): the summary's to-dos, one reminder each.
    public var reminderDrafts: [ReminderDraft] {
        guard let summary, let recording else { return [] }
        return TodoHandoff.reminders(summary: summary, recording: recording, title: title)
    }

    /// The dates the summary mentions, one calendar event each.
    public var eventDrafts: [EventDraft] {
        guard let summary, let recording else { return [] }
        return TodoHandoff.events(summary: summary, recording: recording, title: title)
    }

    /// There is a to-do or a dated line to hand over.
    public var canHandOffTodos: Bool { !(summary?.todos.isEmpty ?? true) || !eventDrafts.isEmpty }

    /// Summary and transcript can be shared as Markdown (features.md J1).
    public var canExportMarkdown: Bool { summary != nil || transcript != nil }

    /// A temporary `<title>.md` for the share sheet; nil with a toast on failure.
    public func exportMarkdown() -> URL? {
        guard let recording else { return nil }
        let text = MarkdownExport.markdown(title: title, recording: recording, sceneName: sceneName,
                                           summary: summary, transcript: transcript, chapters: chapters ?? [])
        return writeExport(Data(text.utf8), fileExtension: "md")
    }

    #if canImport(CoreText)
    /// The same content as the Markdown export, as a PDF (features.md J1).
    public func exportPDF() -> URL? {
        guard let recording else { return nil }
        let data = PDFExport.pdf(title: title, recording: recording, sceneName: sceneName,
                                 summary: summary, transcript: transcript, chapters: chapters ?? [])
        guard !data.isEmpty else {
            toast = Toast("导出失败，请重试")
            return nil
        }
        return writeExport(data, fileExtension: "pdf")
    }
    #endif

    /// The same content as the PDF, as a Word document to keep editing (features.md J1).
    public func exportDOCX() -> URL? {
        guard let recording else { return nil }
        let data = DOCXExport.docx(title: title, recording: recording, sceneName: sceneName,
                                   summary: summary, transcript: transcript, chapters: chapters ?? [])
        return writeExport(data, fileExtension: "docx")
    }

    /// The summary has an outline to export as a mind map (features.md J1).
    public var canExportMindMap: Bool { !(summary?.meetingTree.roots.isEmpty ?? true) }

    public func exportInteractiveMap() -> URL? {
        guard let summary, !summary.meetingTree.roots.isEmpty else { return nil }
        let heading = summary.title.isEmpty ? title : summary.title
        return writeExport(Data(MindMapExport.html(title: heading, tree: summary.meetingTree).utf8),
                           fileExtension: "html")
    }

    /// The outline as `<title>.opml` for XMind, 幕布 and other outliners (features.md J1 思维导图).
    public func exportMindMap() -> URL? {
        guard let summary, !summary.meetingTree.roots.isEmpty else { return nil }
        let heading = summary.title.isEmpty ? title : summary.title
        return writeExport(Data(MindMapExport.opml(title: heading, tree: summary.meetingTree).utf8),
                           fileExtension: "opml")
    }

    /// `<title>.<ext>` in its own directory under the export folder `RecordingExporter.cleanUp`
    /// empties; nil with a toast on failure.
    private func writeExport(_ data: Data, fileExtension: String) -> URL? {
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("export", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(RecordingExporter.fileName(for: title, fileExtension: fileExtension))
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            toast = Toast("导出失败，请重试")
            return nil
        }
    }

    /// The title to start a rename from: the one shown, or empty for the default one.
    public var editableTitle: String {
        guard let recording, recording.hasGivenTitle else { return "" }
        return recording.title
    }

    // MARK: - Folder (features.md D1c)

    /// Folders to offer in "移到文件夹", by name.
    public var folders: [Folder] { (try? library.folders()) ?? [] }

    /// The folder this recording is in, if any.
    public var folderName: String? {
        guard let id = recording?.folderId else { return nil }
        return folders.first { $0.id == id }?.name
    }

    /// Puts the recording in a folder, or takes it out with nil.
    public func move(toFolder folderId: UUID?) {
        do {
            try library.moveRecording(id: recordingId, toFolder: folderId)
            recording = try library.recording(id: recordingId)
            toast = Toast(folderId == nil ? "已移出文件夹" : "已移到「\(folderName ?? "")」")
        } catch {
            toast = Toast("移动失败，请重试")
        }
    }

    /// "新建文件夹…" in the menu: creates it and moves the recording in.
    public func moveToNewFolder(named name: String) {
        do {
            guard let folder = try library.createFolder(named: name) else { return }
            move(toFolder: folder.id)
        } catch {
            toast = Toast("新建文件夹失败，请重试")
        }
    }

    public var isStarred: Bool { recording?.isStarred ?? false }

    /// "标星" / "取消星标" in the page's menu (features.md X21).
    public func toggleStar() {
        do {
            if let updated = try library.setStarred(id: recordingId, !isStarred) {
                recording = updated
                toast = Toast(updated.isStarred ? "已标星" : "已取消星标")
            }
        } catch {
            toast = Toast("保存失败，请重试")
        }
    }

    /// Renames the recording; an empty title puts the default back (features.md X6).
    public func rename(to title: String) {
        do {
            if let renamed = try library.renameRecording(id: recordingId, to: title) { recording = renamed }
        } catch {
            toast = Toast("重命名失败，请重试")
        }
    }

    /// Moves the local recording to 最近删除 (features.md D1b); nothing is sent to the card
    /// (product-spec.md §3.3).
    public func delete() {
        if isLoaded { player.stop() }
        do {
            try library.trashRecording(id: recordingId)
            isDeleted = true
        } catch {
            toast = Toast("删除失败，请重试")
        }
    }
}

/// Text the user's service wrote for this recording: a rewrite or an answer.
public struct AssistantOutput: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let title: String
    /// What has arrived so far, without the model's `<think>` part.
    public var text: String
    /// More is still coming.
    public var isStreaming: Bool
    /// The reply stopped part way (lost connection, service error); `text` is what arrived.
    public var isCutOff = false

    public init(id: UUID = UUID(), title: String, text: String, isStreaming: Bool = false) {
        self.id = id
        self.title = title
        self.text = text
        self.isStreaming = isStreaming
    }
}

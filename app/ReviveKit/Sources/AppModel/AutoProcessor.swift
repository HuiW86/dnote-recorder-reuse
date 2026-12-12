import AIRoute
import Assistant
import Diarization
import Foundation
import Glossary
import Library
import Observation
import os
import Transcription

/// How 录完自动整理 makes a summary now (product-spec.md §7.3b): with the user's service, or with
/// the 闻笺 account from the stored transcript. Nil from `summaryWay` leaves it for the page.
public enum AutoSummaryWay {
    case ownService(ServiceConfig)
    /// Makes the summary on the server from the transcript (`AIPaths.accountSummary`).
    case account(@MainActor (Recording, Transcript) async throws -> Summary)

    /// For the diagnostic log: which way, nothing of the service's address.
    var logName: String {
        switch self {
        case .ownService: "own service"
        case .account: "account"
        }
    }
}

/// "录完自动整理" (features.md X22): a recording that reaches the phone gets its transcript and
/// summary without a tap, through the same transcriber and service the recording page uses.
///
/// - Off unless the user turned it on; only recordings stored since then are processed, so
///   turning it on never sends the whole library (`Preferences.autoProcessSince`).
/// - One recording at a time, oldest first. A step already done (a transcript, a summary) is
///   skipped; a step without what it needs (no transcriber, no service) is left for the page.
/// - Each recording is tried once per app run. A failure leaves the page's own buttons and is
///   tried again on later launches for 3 days; it shows no Toast, as nobody asked for it on screen.
/// - Runs only while the app runs. It is not a device function: the card, sync and playback
///   never wait for it (CLAUDE.md rule 3).
@MainActor
@Observable
public final class AutoProcessor {
    /// The recording being processed now, if any.
    public private(set) var current: UUID?

    @ObservationIgnored private let library: RecordingLibrary
    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let transcriberSource: @MainActor () async -> (any SpeechTranscribing)?
    @ObservationIgnored private let summaryWay: @MainActor () async -> AutoSummaryWay?
    @ObservationIgnored private let assistant: AssistantConfigSource?
    @ObservationIgnored private let summarizer: Summarizer
    /// 我的模板: the default template, or the ones the model may pick (features.md X26).
    @ObservationIgnored private let templates: SummaryTemplates?
    @ObservationIgnored private let termCorrector: TermCorrector
    @ObservationIgnored private let jobs: TranscriptionJobs
    @ObservationIgnored private let diagnostics: DiagnosticLog?
    @ObservationIgnored private let log = Logger(subsystem: "revive", category: "AutoProcess")
    @ObservationIgnored private var observation: LibraryObservation?
    @ObservationIgnored private var queue: [UUID] = []
    /// Tried in this run, whatever came of it.
    @ObservationIgnored private var tried: Set<UUID> = []
    @ObservationIgnored private var worker: Task<Void, Never>?

    /// `transcriberSource` and `summaryWay` are read before each step, so a way that became
    /// usable (or stopped being) since launch is followed. Without `summaryWay`, summaries go to
    /// the user's service when it is the 默认纪要方式, and never to the account.
    public init(library: RecordingLibrary, preferences: Preferences,
                transcriberSource: @escaping @MainActor () async -> (any SpeechTranscribing)?,
                assistant: AssistantConfigSource?,
                summaryWay: (@MainActor () async -> AutoSummaryWay?)? = nil,
                summarizer: Summarizer = Summarizer(),
                termCorrector: TermCorrector? = nil, jobs: TranscriptionJobs = .shared,
                diagnostics: DiagnosticLog? = nil, templates: SummaryTemplates? = nil) {
        self.templates = templates
        self.library = library
        self.preferences = preferences
        self.transcriberSource = transcriberSource
        if let summaryWay {
            self.summaryWay = summaryWay
        } else {
            self.summaryWay = { @MainActor [assistant, preferences] () async -> AutoSummaryWay? in
                guard let config = assistant?.current(), Self.summarizesWithOwnService(preferences: preferences) else {
                    return nil
                }
                return .ownService(config)
            }
        }
        self.assistant = assistant
        self.summarizer = summarizer
        self.termCorrector = termCorrector ?? TermCorrector(client: summarizer.client)
        self.jobs = jobs
        self.diagnostics = diagnostics
    }

    /// Watches the library from now on. The first value arrives at once, so recordings stored
    /// while the app was not running (since the switch was turned on) are picked up too.
    public func start() {
        guard observation == nil else { return }
        observation = library.observeRecordings(
            onError: { [weak self] in self?.log.error("observe failed: \(String(describing: $0), privacy: .public)") },
            onChange: { [weak self] in self?.consider($0) })
    }

    public func stop() {
        observation?.cancel()
        observation = nil
        worker?.cancel()
        worker = nil
        queue = []
    }

    /// How long a recording that failed stays due on later launches.
    nonisolated static let retryWindow: TimeInterval = 3 * 24 * 3600

    /// Recordings that are due: stored since the switch went on and within `retryWindow` of
    /// `now`, not tried in this run.
    nonisolated static func due(_ recordings: [Recording], since: Date?, tried: Set<UUID>,
                                now: Date = Date()) -> [Recording] {
        guard let since else { return [] }
        let start = max(since, now.addingTimeInterval(-retryWindow))
        return recordings
            .filter { $0.trashedAt == nil && $0.createdAt >= start && !tried.contains($0.id) }
            .sorted { $0.createdAt < $1.createdAt }
    }

    private func consider(_ recordings: [Recording]) {
        let due = Self.due(recordings, since: preferences.autoProcessSince, tried: tried.union(queue))
        guard !due.isEmpty else { return }
        queue += due.map(\.id)
        guard worker == nil else { return }
        worker = Task { [weak self] in
            while let self, let id = self.next() {
                await self.process(id)
            }
            self?.worker = nil
            self?.current = nil
        }
    }

    private func next() -> UUID? {
        guard preferences.autoProcessEnabled, !queue.isEmpty else {
            queue = []
            return nil
        }
        let id = queue.removeFirst()
        tried.insert(id)
        current = id
        return id
    }

    private func process(_ id: UUID) async {
        // Deleted, or moved to 最近删除, while it waited.
        guard var recording = try? library.recording(id: id), recording.trashedAt == nil else { return }
        if (try? library.transcript(recordingId: id)) == nil, recording.hasAudio {
            guard await transcribe(recording) else { return }
            if let stored = try? library.transcript(recordingId: id) { await checkTerms(stored) }
            await labelSpeakers(recording)
        }
        guard (try? library.summary(recordingId: id)) == nil,
              let transcript = try? library.transcript(recordingId: id),
              let way = await summaryWay() else { return }
        recording = (try? library.recording(id: id)) ?? recording
        await summarize(recording, transcript: transcript, way: way)
    }

    /// The default `summaryWay`'s rule: the user's service when it is the way chosen for
    /// summaries (§7.3b). Never chosen yet leaves it for the recording page.
    private static func summarizesWithOwnService(preferences: Preferences) -> Bool {
        let situation = AccountAI.situation(for: .summarize, preferences: preferences, onDeviceSupported: false,
                                            ownTranscription: false, ownService: true, accountSignedIn: nil,
                                            hasTranscript: true)
        return AIRoute.automatic(.summarize, in: situation) == .ownService
    }

    /// True when a transcript is stored afterwards.
    private func transcribe(_ recording: Recording) async -> Bool {
        guard let transcriber = await transcriberSource(),
              jobs.begin(recording.id, audioMs: recording.durationMs, usesNetwork: transcriber.usesNetwork)
        else { return false }
        var succeeded = false
        defer { jobs.end(recording.id, succeeded: succeeded) }
        do {
            // Same language and 纠错词库 as the recording page's "转成文字"; each forced
            // replacement is recorded so it can be undone (prd.md §5.16).
            let corrected = library.correctedTracked(try await transcriber.transcribe(recording, language: "zh-CN"))
            let stored = try library.saveTranscript(
                Transcript(recordingId: recording.id, engine: transcriber.engineName, language: "zh-CN",
                           segments: corrected.segments, createdAt: Date()),
                automatic: corrected.automatic)
            succeeded = true
            diagnostics?.add("auto", "transcribed, \(stored.segments.count) lines, \(transcriber.engineName)")
        } catch {
            diagnostics?.add("auto", "transcription failed: \(Self.describe(error))")
        }
        return succeeded
    }

    /// 转写后自动检查术语 (X23), when the user left it on and has a service. A failure is logged
    /// only: the transcript is stored either way.
    private func checkTerms(_ transcript: Transcript) async {
        guard preferences.autoTermCheck, let config = assistant?.current() else { return }
        do {
            let outcome = try await TermCheck.run(transcript, library: library, corrector: termCorrector, config: config)
            if outcome.requests > 0 {
                diagnostics?.add("auto", "terms checked, \(outcome.applied) changed, \(outcome.suggestions) to review")
            }
        } catch {
            diagnostics?.add("auto", "term check failed: \(Self.describe(error))")
        }
    }

    /// 转写后区分发言人 (X30), when turned on and the models are on this device, and the engine
    /// (the 闻笺 account's cloud) did not already tell the voices apart. Logged only.
    private func labelSpeakers(_ recording: Recording) async {
        guard preferences.speakerLabelsEnabled, recording.hasAudio, SpeakerDiarizer.isSupportedSystem,
              SpeakerModels.arePresent(),
              (try? library.transcript(recordingId: recording.id))?.segments.contains(where: { $0.speaker != nil }) != true
        else { return }
        do {
            let diagnostics = diagnostics
            let result = try await SpeakerDiarizer.label(recording, library: library,
                                                         recognizeVoices: preferences.voiceprintsEnabled,
                                                         log: { line in Task { @MainActor in diagnostics?.add("voice", line) } })
            diagnostics?.add("auto", "speakers: \(result?.speakingMs.count ?? 0)")
        } catch {
            diagnostics?.add("auto", "speakers failed: \(Self.describe(error))")
        }
    }

    private func summarize(_ recording: Recording, transcript: Transcript, way: AutoSummaryWay) async {
        guard jobs.beginSummary(recording.id) else { return }
        defer { jobs.endSummary(recording.id) }
        do {
            let made: Summary
            switch way {
            case let .ownService(config):
                let automatic = templates?.automatic
                let draft = try await summarizer.summarize(transcript: Summarizer.material(from: transcript),
                                                           durationMs: recording.durationMs, config: config,
                                                           fixedScene: nil, template: automatic?.template,
                                                           candidates: automatic?.candidates ?? [])
                made = draft.record(recordingId: recording.id)
            case let .account(make):
                made = try await make(recording, transcript)
            }
            // T-M2-57: names in it that the glossary does not have wait for a person, stored
            // with the summary in one transaction.
            let stored = try library.saveSummary(made, flaggingNames: true)
            // The summary's title becomes the recording's unless the user renamed it (G1, X6) or
            // turned 生成纪要时自动更新名称 off.
            if preferences.autoTitleOnSummary { _ = try library.applyAITitle(id: recording.id, stored.title) }
            diagnostics?.add("auto", "summarized, \(way.logName)")
        } catch {
            diagnostics?.add("auto", "summary failed: \(Self.describe(error))")
        }
    }

    /// The error's kind only: no text of the recording, no address or key goes into the log.
    private static func describe(_ error: Error) -> String {
        switch error {
        case AssistantError.notConfigured: "not configured"
        case AssistantError.http(let code, _): "http \(code)"
        case AssistantError.badReply: "bad reply"
        case AssistantError.unreachable: "unreachable"
        case AssistantError.offline: "offline"
        case TranscriptionError.permissionDenied: "permission denied"
        case TranscriptionError.unsupportedLanguage: "unsupported language"
        case TranscriptionError.noSpeech: "no speech"
        case TranscriptionError.audioMissing: "audio missing"
        case TranscriptionError.failed: "failed"
        case is CancellationError: "cancelled"
        default: String(describing: type(of: error))
        }
    }
}

import AIRoute
import AppModel
import CardProtocol
import CardTestSupport
import Foundation
import Library
import Player
import SyncEngine
import Testing
import Transcription

// P06 with the three AI paths (product-spec.md §7.3b, test-spec.md T-M2-52): the main buttons go
// the way AIRoute decides, ask first where it says so, and the phone's failure offers the others.

@MainActor
private final class PathFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("paths-\(UUID().uuidString)")
    let library: RecordingLibrary
    let player: RecordingPlayer
    let recording: Recording
    let preferences = Preferences(defaults: UserDefaults(suiteName: "paths-\(UUID().uuidString)")!)
    /// Which paths were asked to transcribe.
    var used: [AIPath] = []
    var onDevice: Result<[TranscriptSegment], TranscriptionError> = .success([TranscriptSegment(startMs: 0, text: "本机")])
    var signedIn: Bool? = true
    var supported = true
    var ownTranscription = false
    /// Runs as a path starts transcribing, before its result (an edit made meanwhile).
    var whileTranscribing: (@MainActor (AIPath) -> Void)?

    init() async throws {
        library = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        player = RecordingPlayer(library: library)
        let frames = try SyntheticOpus.sine(seconds: 1)
        let data = OggOpus.wrap(frames)
        let id = UUID()
        let path = try library.store.storeAudio(data, id: id)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let r = Recording(id: id, deviceId: nil, source: .card, cardFileName: "20261107140211.opus",
                          cardFileSize: data.count, startedAt: start, durationMs: frames.count * 20,
                          audioPath: path, audioSha256: "", title: "t", createdAt: start, updatedAt: start)
        try await library.database.writer.write { try r.insert($0) }
        recording = r
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func model() -> RecordingDetailModel {
        let paths = AIPaths(
            situation: { [unowned self] work, hasTranscript in
                AccountAI.situation(for: work, preferences: preferences, onDeviceSupported: supported,
                                    ownTranscription: ownTranscription, ownService: false, accountSignedIn: signedIn,
                                    hasTranscript: hasTranscript)
            },
            transcriber: { [unowned self] path in
                PathTranscriber(path: path, result: path == .onDevice ? onDevice
                                    : .success([TranscriptSegment(startMs: 0, text: path.rawValue)])) { [unowned self] in
                    used.append($0)
                    whileTranscribing?($0)
                }
            },
            preferences: preferences)
        return RecordingDetailModel(recordingId: recording.id, library: library, player: player, paths: paths)
    }
}

private struct PathTranscriber: SpeechTranscribing {
    let path: AIPath
    let result: Result<[TranscriptSegment], TranscriptionError>
    let called: @Sendable @MainActor (AIPath) -> Void
    var engineName: String { path.rawValue }
    var usesNetwork: Bool { path != .onDevice }

    func transcribe(_ recording: Recording, language: String) async throws -> [TranscriptSegment] {
        await called(path)
        return try result.get()
    }
}

@MainActor
struct AIPathPageTests {
    @Test func firstTranscriptionUsesThePhoneWithoutASwitch() async throws {
        let f = try await PathFixture()
        let model = f.model()
        #expect(model.canTranscribe && model.choosesPaths)
        model.transcribe()
        await waitUntil("transcribed") { model.transcript != nil && !model.isTranscribing }
        #expect(f.used == [.onDevice] && model.aiPrompt == nil)
    }

    @Test func thePhonesFailureOffersTheOtherWays() async throws {
        let f = try await PathFixture()
        f.onDevice = .failure(.unsupportedLanguage)
        let model = f.model()
        model.transcribe()
        await waitUntil("prompt") { model.aiPrompt != nil }
        #expect(model.aiPrompt == .choose(.transcribe, [
            AIPathOption(.ownService, problem: .notConfigured),
            AIPathOption(.account),
        ], because: .unsupported, remember: false))

        // The account asks before the audio goes up; agreeing keeps it and goes ahead.
        model.pick(.account)
        await waitUntil("confirm") { model.aiPrompt != nil }
        #expect(model.aiPrompt == .confirm(.transcribe, .account, .uploadAudio))
        model.agree()
        await waitUntil("transcribed") { model.transcript != nil && !model.isTranscribing }
        #expect(f.used == [.onDevice, .account] && f.preferences.aiConsents == [.uploadAudio])
        #expect(model.transcript?.segments.first?.text == "account")
    }

    /// #169 review: a line fixed while the phone tried survives the way picked after it failed.
    @Test func aFixMadeWhileThePhoneTriedSurvivesTheNextWay() async throws {
        let f = try await PathFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "原来的")],
                                                createdAt: Date()))
        f.onDevice = .failure(.unsupportedLanguage)
        f.whileTranscribing = { [unowned f] path in
            guard path == .onDevice else { return }
            _ = try? f.library.editTranscriptLine(recordingId: f.recording.id, index: 0, to: "这一整句是我补上的")
        }
        let model = f.model()
        model.transcribeAgain()  // as transcribed: no confirmation
        await waitUntil("list") { model.aiPrompt != nil }
        model.pick(.account)
        await waitUntil("confirm") { model.aiPrompt != nil }
        model.agree()
        await waitUntil("done") { f.used == [.onDevice, .account] && !model.isTranscribing }
        #expect(try f.library.transcript(recordingId: f.recording.id)?.segments.first?.text == "这一整句是我补上的")
        #expect(model.toast?.text.contains("没有替换") == true)
    }

    @Test func aPickForOneRecordingIsNotTheDefault() async throws {
        let f = try await PathFixture()
        f.preferences.grant(.uploadAudio)
        let model = f.model()
        model.chooseTranscriptionPath()
        await waitUntil("list") { model.aiPrompt != nil }
        model.pick(.account)
        await waitUntil("transcribed") { model.transcript != nil && !model.isTranscribing }
        #expect(f.used == [.account] && f.preferences.defaultTranscriptionPath == nil)
        // The main button on this page keeps the pick.
        model.transcribe()
        await waitUntil("again") { f.used.count == 2 && !model.isTranscribing }
        #expect(f.used == [.account, .account])
    }

    @Test func signedOutAccountPointsToSignIn() async throws {
        let f = try await PathFixture()
        f.signedIn = false
        f.preferences.defaultTranscriptionPath = .account
        let model = f.model()
        model.transcribe()
        await waitUntil("prompt") { model.aiPrompt != nil }
        // The default cannot be used now: the list says why.
        #expect(model.aiPrompt == .choose(.transcribe, [
            AIPathOption(.onDevice),
            AIPathOption(.ownService, problem: .notConfigured),
            AIPathOption(.account, problem: .signedOut),
        ], because: .signedOut, remember: false))
        model.pick(.account)
        await waitUntil("sign in") { model.aiPrompt == .signIn }
        #expect(f.used.isEmpty)
    }

    /// #153: signing in from the sheet resumes the transcription that sent the user there; it
    /// asks only what it would ask anyway (the upload consent), not the list again.
    @Test func signingInResumesTheTask() async throws {
        let f = try await PathFixture()
        f.signedIn = false
        f.preferences.defaultTranscriptionPath = .account
        let model = f.model()
        model.transcribe()
        await waitUntil("list") { model.aiPrompt != nil }
        model.pick(.account)
        await waitUntil("sign in") { model.aiPrompt == .signIn }
        f.signedIn = true
        model.setupDone()     // signed in, in the sheet
        model.aiPrompt = nil  // which then closes
        model.promptClosed()
        // It asks the upload consent it would ask anyway, and sends nothing before the yes.
        await waitUntil("resumed") { model.aiPrompt != nil }
        #expect(model.aiPrompt == .confirm(.transcribe, .account, .uploadAudio))
        #expect(f.used.isEmpty)
        model.agree()
        await waitUntil("transcribed") { !f.used.isEmpty && !model.isTranscribing }
        #expect(f.used == [.account])
    }

    /// Closing the sheet is not a setup, even if what it needed is there by now (leaving the
    /// service page may keep a half-checked service): nothing is sent (#169 review).
    @Test func closingTheSheetIsNotASetup() async throws {
        let f = try await PathFixture()
        f.signedIn = false
        f.preferences.defaultTranscriptionPath = .account
        let model = f.model()
        model.transcribe()
        await waitUntil("list") { model.aiPrompt != nil }
        model.pick(.account)
        await waitUntil("sign in") { model.aiPrompt == .signIn }
        f.signedIn = true
        model.aiPrompt = nil
        model.promptClosed()
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.aiPrompt == nil && f.used.isEmpty && !model.isTranscribing)
    }

    /// Closing the sheet without signing in asks nothing more and runs nothing.
    @Test func closingTheSheetWithoutSigningInStaysQuiet() async throws {
        let f = try await PathFixture()
        f.signedIn = false
        f.preferences.defaultTranscriptionPath = .account
        let model = f.model()
        model.transcribe()
        await waitUntil("list") { model.aiPrompt != nil }
        model.pick(.account)
        await waitUntil("sign in") { model.aiPrompt == .signIn }
        model.aiPrompt = nil
        model.promptClosed()
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.aiPrompt == nil && f.used.isEmpty && !model.isTranscribing)
        model.promptClosed()  // closing again is nothing to resume
        #expect(model.aiPrompt == nil)
    }

    @Test func firstSummaryAsksAndRemembersTheWay() async throws {
        let f = try await PathFixture()
        let model = f.model()
        model.transcribe()
        await waitUntil("transcribed") { model.transcript != nil && !model.isTranscribing }
        #expect(model.canSummarize && model.summaryHint == nil)
        model.summarize()
        await waitUntil("list") { model.aiPrompt != nil }
        #expect(model.aiPrompt == .choose(.summarize, [AIPathOption(.ownService, problem: .notConfigured), AIPathOption(.account)],
                                          because: nil, remember: true))
        model.pick(.account)
        #expect(f.preferences.defaultSummaryPath == .account)
        // Only text goes: the text confirmation, not the upload one.
        await waitUntil("confirm") { model.aiPrompt != nil }
        #expect(model.aiPrompt == .confirm(.summarize, .account, .sendText))
    }

    /// Without a backend server, an unsupported on-device recognizer must still offer setting up the
    /// user's own AI service instead of trapping the user in a one-option dead loop.
    @Test func noServerAndUnsupportedPhoneOffersOwnServiceSetupAndResumes() async throws {
        let f = try await PathFixture()
        f.signedIn = nil
        f.supported = false
        let model = f.model()
        model.transcribe()
        await waitUntil("choose list") { model.aiPrompt != nil }
        #expect(model.aiPrompt == .choose(.transcribe, [
            AIPathOption(.onDevice, problem: .unsupported),
            AIPathOption(.ownService, problem: .notConfigured),
        ], because: .unsupported, remember: false))

        model.pick(.ownService)
        await waitUntil("setup sheet") { model.aiPrompt == .setUp }
        f.ownTranscription = true
        model.setupDone()
        model.aiPrompt = nil
        model.promptClosed()
        await waitUntil("transcribed via ownService") { model.transcript != nil && !model.isTranscribing }
        #expect(f.used == [.ownService])
    }

    /// When on-device transcription fails at runtime in a no-server build, the user's own AI
    /// service is still offered as a recovery path to configure.
    @Test func noServerRuntimeFailureStillOffersOwnService() async throws {
        let f = try await PathFixture()
        f.signedIn = nil
        f.onDevice = .failure(.failed("mock"))
        let model = f.model()
        model.transcribe()
        await waitUntil("recovery list") { model.aiPrompt != nil }
        #expect(model.aiPrompt == .choose(.transcribe, [
            AIPathOption(.ownService, problem: .notConfigured),
        ], because: nil, remember: false))
    }
}

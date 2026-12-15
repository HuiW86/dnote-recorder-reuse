import AppModel
import CardProtocol
import CardTestSupport
import Foundation
import Glossary
import Library
import Player
import SyncEngine
import Assistant
import Testing
import Transcription

// Recording detail (product-spec.md P06) on a synthetic recording.

@MainActor
private final class DetailFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("detail-\(UUID().uuidString)")
    let library: RecordingLibrary
    let player: RecordingPlayer
    let recording: Recording

    init(audio: Data? = nil) async throws {
        library = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        player = RecordingPlayer(library: library)
        let frames = try SyntheticOpus.sine(seconds: 2)
        let data = audio ?? OggOpus.wrap(frames)
        let id = UUID()
        let path = try library.store.storeAudio(data, id: id)
        let start = try #require(CardFile.startDate(fileName: "20261107140211.opus"))
        let r = Recording(id: id, deviceId: nil, source: .card, cardFileName: "20261107140211.opus",
                          cardFileSize: data.count, startedAt: start, durationMs: frames.count * 20,
                          audioPath: path, audioSha256: "", title: "2026-11-07 14:02", createdAt: start, updatedAt: start)
        try await library.database.writer.write { try r.insert($0) }
        recording = r
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

@MainActor
struct RecordingDetailModelTests {
    @Test func playSkipPauseThenDelete() async throws {
        let f = try await DetailFixture()
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(model.title == "11月7日 14:02")
        // "11月7日 14:02", with the year in front once it is not this year.
        #expect(model.startedAtText.hasSuffix("11月7日 14:02"))
        #expect(model.startedAtFullText == "2026年11月7日 14:02:11")
        #expect(model.durationText == "2 秒")
        #expect(!model.audioMissing)

        // Dragging the bar before the first play starts playing there; back 15 s does nothing.
        model.skip(by: -15)
        #expect(!model.isPlaying)
        model.seek(to: 1)
        await waitUntil("playing from the bar") { model.isPlaying }
        f.player.stop()
        await waitUntil("stopped") { !model.isPlaying }

        model.togglePlay()
        await waitUntil("playing") { model.isPlaying }
        f.player.volume = 0
        #expect(abs(model.duration - 2) < 0.05)
        model.skip(by: 15)
        #expect(model.currentTime <= model.duration)
        model.skip(by: -15)
        #expect(model.currentTime < 0.1)
        model.togglePlay()
        #expect(!model.isPlaying && f.player.state == .paused)

        // X6: a custom title is shown as it is; an empty one puts the recording time back.
        #expect(model.editableTitle == "")
        model.rename(to: "  周会  ")
        #expect(model.title == "周会" && model.editableTitle == "周会")
        model.rename(to: "")
        #expect(model.title == "11月7日 14:02")

        // X21: 标星 from the page's menu is stored and survives a trash round trip.
        #expect(!model.isStarred)
        model.toggleStar()
        #expect(model.isStarred && model.toast?.text == "已标星")
        #expect(try f.library.recording(id: f.recording.id)?.isStarred == true)
        model.toggleStar()
        #expect(!model.isStarred && model.toast?.text == "已取消星标")
        model.toggleStar()

        // D1b: delete moves it to 最近删除; the row and the audio stay until it is purged.
        model.delete()
        #expect(model.isDeleted)
        #expect(f.player.state == .idle)
        #expect(try f.library.recording(id: f.recording.id)?.trashedAt != nil)
        #expect(FileManager.default.fileExists(atPath: f.library.store.url(forAudioPath: f.recording.audioPath).path))
        try f.library.restoreRecording(id: f.recording.id)
        #expect(try f.library.recording(id: f.recording.id)?.isStarred == true)
    }

    /// X9: the transcript is stored, survives a reload, and failures become a toast.
    @Test func transcribesStoresAndReportsFailures() async throws {
        let f = try await DetailFixture()
        let off = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(!off.canTranscribe && off.transcript == nil)

        let segments = [TranscriptSegment(startMs: 0, text: "那就下周三。"), TranscriptSegment(startMs: 1200, text: "好的")]
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         transcriber: FakeTranscriber(result: .success(segments)))
        #expect(model.canTranscribe)
        model.transcribe()
        await waitUntil("transcribed") { model.transcript != nil && !model.isTranscribing }
        #expect(model.transcript?.segments == segments)
        #expect(model.timeText(segments[1]) == "00:00:01")
        let reloaded = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(reloaded.transcript?.segments == segments)

        // #89: the line being played is known once this recording is in the player.
        #expect(model.currentSegmentIndex == nil)
        model.play(from: segments[1])
        await waitUntil("second line") { model.currentSegmentIndex == 1 }
        f.player.stop()

        let failing = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                           transcriber: FakeTranscriber(result: .failure(.unsupportedLanguage)))
        failing.transcribe()
        await waitUntil("toast") { failing.toast != nil }
        #expect(failing.toast?.text == "这部手机不支持离线识别这种语言")
        #expect(failing.transcript?.segments == segments)  // the earlier text stays

        // X11: the user's service with no connection gives the advice, not "转写失败，请重试".
        let offline = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                           transcriber: OfflineTranscriber())
        offline.transcribe()
        await waitUntil("offline toast") { offline.toast != nil }
        #expect(offline.toast?.text == AssistantError.offlineAdvice)
        #expect(offline.transcript?.segments == segments)

        // Removed with the recording.
        try f.library.deleteRecording(id: f.recording.id)
        #expect(try f.library.transcript(recordingId: f.recording.id) == nil)
    }

    /// G1 and X11: no service means no button and a hint; with one, the summary is stored and
    /// its to-dos can be ticked. The service is a stub that never touches the network.
    @Test func summarizesWithTheUsersServiceAndTicksTodos() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "test", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "周三发布。")],
                                                createdAt: Date()))
        let none = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(!none.canSummarize)
        let unset = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { nil })
        #expect(!unset.canSummarize && unset.summaryHint != nil)

        let reply = #"{"scene":"meeting","title":"定发布日","summary":"周三发布。","sections":[],"todos":["发通知"],"tags":[],"people":[]}"#
        let config = ServiceConfig(baseURL: "https://example.invalid/v1", model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: CannedReply.session(reply))))
        #expect(model.canSummarize && model.summaryHint == nil)
        model.summarize()
        await waitUntil("summarized") { model.summary != nil && !model.isSummarizing }
        #expect(model.summary?.title == "定发布日")
        #expect(model.sceneName == "会议")
        // G1: the summary's title becomes the recording's, as the default title was not the user's.
        #expect(model.title == "定发布日" && model.editableTitle == "定发布日")
        #expect(model.summary?.todos.map(\.text) == ["发通知"])
        model.setTodo(0, done: true)
        #expect(model.summary?.todos.first?.done == true)
        let reloaded = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(reloaded.summary?.todos.first?.done == true)

        // Made again elsewhere (录完自动整理) while this page still shows the old one: the tick is
        // not moved onto the new todo at that place; the page shows the new summary instead.
        var again = try #require(try f.library.summary(recordingId: f.recording.id))
        again.todos = [SummaryTodo(text: "订会议室")]
        try f.library.saveSummary(again)
        model.setTodo(0, done: false)
        #expect(try f.library.summary(recordingId: f.recording.id)?.todos == [SummaryTodo(text: "订会议室")])
        #expect(model.summary?.todos.map(\.text) == ["订会议室"])
        #expect(model.toast?.text == OverviewModel.summaryChangedText)
    }

    /// G1 生成纪要时自动更新名称, read from settings at the time: off keeps the title (the Mac
    /// passes its settings, the iPhone has them through `paths`); on, an imported file's name
    /// (E2) gives way to the summary's title like the default one.
    @Test func summaryTitleFollowsTheSetting() async throws {
        let f = try await DetailFixture()
        let preferences = Preferences(defaults: UserDefaults(suiteName: "detail-\(UUID().uuidString)")!)
        #expect(preferences.autoTitleOnSummary)
        preferences.autoTitleOnSummary = false
        let imported = try #require(try f.library.addTextRecording(text: "周三发布。", title: "周会.txt",
                                                                   startedAt: Date()))
        let reply = #"{"scene":"meeting","title":"定发布日","summary":"周三发布。","sections":[],"todos":["发通知"],"tags":[],"people":[]}"#
        let config = ServiceConfig(baseURL: "https://example.invalid/v1", model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: imported.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config }, preferences: preferences,
                                         summarizer: Summarizer(client: ChatClient(session: CannedReply.session(reply))))
        #expect(model.title == "周会.txt" && model.editableTitle == "周会.txt")
        model.summarize()
        await waitUntil("summarized") { model.summary != nil && !model.isSummarizing }
        #expect(model.title == "周会.txt")
        #expect(try f.library.recording(id: imported.id)?.titleSource == .imported)

        preferences.autoTitleOnSummary = true
        model.summarize()
        await waitUntil("titled") { model.title == "定发布日" && !model.isSummarizing }
        #expect(try f.library.recording(id: imported.id)?.titleSource == .ai)
    }

    @Test func missingAudioIsShownNotPlayed() async throws {
        let f = try await DetailFixture()
        try FileManager.default.removeItem(at: f.library.store.url(forAudioPath: f.recording.audioPath))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(model.audioMissing)
        #expect(model.exportFile() == nil)
    }

    @Test func unplayableFileToasts() async throws {
        let f = try await DetailFixture(audio: Data(repeating: 0x5A, count: 4000))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        model.togglePlay()
        await waitUntil("toast") { model.toast != nil }
        #expect(model.toast?.text == "无法播放这条录音")
        #expect(!model.isPlaying && !model.isPreparing)
    }

    @Test func exportsUnderTitle() async throws {
        let f = try await DetailFixture()
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        // #85: named as the page shows the recording, not by the stored "2026-11-07 14:02".
        let url = try #require(model.exportFile())
        #expect(url.lastPathComponent == "11月7日 14.02.ogg")
        model.rename(to: "周会")
        #expect(try #require(model.exportFile()).lastPathComponent == "周会.ogg")
        #expect(model.originalFormat == "OGG")
        #if canImport(CoreText)
        // J1: the PDF is named like the other exports and is a PDF.
        let pdf = try #require(model.exportPDF())
        #expect(pdf.lastPathComponent == "周会.pdf")
        #expect(try Data(contentsOf: pdf).prefix(5) == Data("%PDF-".utf8))
        #endif
        // J1: the Word document is a ZIP package named the same way.
        let docx = try #require(model.exportDOCX())
        #expect(docx.lastPathComponent == "周会.docx")
        #expect(try Data(contentsOf: docx).prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]))
        RecordingExporter.cleanUp()
    }

    /// G1 and X6: a summary keeps a title the user typed; "让 AI 重新起标题" replaces it when
    /// asked; "按场景重新生成" keeps the chosen scene. Same canned reply as the summary test, so
    /// tests running side by side see the same content.
    @Test func aiTitleKeepsTheUsersTitleUnlessAsked() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "test", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "周三发布。")],
                                                createdAt: Date()))
        let reply = #"{"scene":"meeting","title":"定发布日","summary":"周三发布。","sections":[],"todos":["发通知"],"tags":[],"people":[]}"#
        let config = ServiceConfig(baseURL: "https://example.invalid/v1", model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: CannedReply.session(reply))))
        model.rename(to: "我的标题")
        model.summarize(scene: .interview)
        await waitUntil("summarized") { model.summary != nil && !model.isSummarizing }
        #expect(model.title == "我的标题")
        #expect(model.sceneName == "访谈")  // the scene the user picked, not the model's
        #expect(model.scenes.count == RecordingScene.allCases.count)

        #expect(model.canRetitle)
        model.retitle()
        await waitUntil("retitled") { !model.isRetitling && model.title != "我的标题" }
        #expect(model.title == "定发布日")
        #expect(model.toast?.text == "已换成「定发布日」")
        #expect(try f.library.recording(id: f.recording.id)?.hasAITitle == true)

        // It replaced the user's title: 撤销 puts that back as the user's.
        #expect(model.toast?.action == "撤销")
        model.undoRetitle()
        #expect(model.title == "我的标题")
        #expect(model.toast?.text == "已恢复「我的标题」")
        #expect(try f.library.recording(id: f.recording.id)?.titleSource == .user)

        // Renamed again after the AI title: 撤销 leaves the newer title alone.
        model.retitle()
        await waitUntil("retitled again") { !model.isRetitling && model.title == "定发布日" }
        model.rename(to: "后来改的")
        model.undoRetitle()
        #expect(model.title == "后来改的")
        #expect(model.toast?.text == "标题已经又改过，没有恢复")
    }

    /// 纠错词库 (#75) on the glossary (X23, prd.md §5.15): fixing a word in a line is learned and
    /// listed, but only as a hint: the next transcript is not changed by it. A force-replaced form
    /// (a migrated row, or one switched on) is; the settings list shows and deletes it.
    @Test func correctedWordsAreLearnedAsHints() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "汇款率还在排查")],
                                                createdAt: Date()))
        let fake = FakeTranscriber(result: .success([TranscriptSegment(startMs: 0, text: "汇款要加快")]))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         transcriber: fake)
        model.editLine(0, to: "回款率还在排查")
        #expect(model.transcript?.segments.first?.text == "回款率还在排查")
        #expect(model.toast?.text == "已修改，已记进词库")

        let corrections = CorrectionsModel(library: f.library)
        #expect(corrections.terms.map(\.canonical) == ["回款"])
        let alias = try #require(try f.library.glossary().term(canonical: "回款")?.aliases.first)
        #expect(alias.source == .learned && !alias.forceReplace)

        model.transcribe()
        await waitUntil("transcribed again") { model.transcript?.segments.first?.text == "汇款要加快" && !model.isTranscribing }

        try f.library.updateGlossary { try $0.setForceReplace(true, alias: "汇款", now: Date()) }
        model.transcribe()
        await waitUntil("force-replaced") { model.transcript?.segments.first?.text == "回款要加快" && !model.isTranscribing }

        corrections.reload()
        // Deleting a misheard form keeps its term; deleting the term removes it.
        corrections.deleteAlias("汇款")
        #expect(corrections.terms.first?.aliases.isEmpty == true)
        #expect(try f.library.glossary().terms.map(\.canonical) == ["回款"])
        corrections.deleteTerm(try #require(corrections.terms.first))
        #expect(corrections.terms.isEmpty)
        #expect(try f.library.glossary().terms.isEmpty)
    }

    /// #153: doing it again asks first only when it would replace the user's own work.
    @Test func doingItAgainAsksOnlyWhenTheUsersWorkWouldGo() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "汇款率还在排查")],
                                                createdAt: Date()))
        let fake = FakeTranscriber(result: .success([TranscriptSegment(startMs: 0, text: "新的")]))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         transcriber: fake)
        // As transcribed: nothing of the user's to lose, so it just runs.
        model.transcribeAgain()
        #expect(model.replacementToConfirm == nil)
        await waitUntil("transcribed") { model.transcript?.segments.first?.text == "新的" && !model.isTranscribing }

        // Fixed on another page (总览, another tab): this page still holds the old text, yet asks.
        let other = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        other.editLine(0, to: "我改过的")
        // The fix taught the glossary 「新的」→「我改过的」, only as a hint: the next 「新的」 stays.
        model.transcribeAgain()
        #expect(model.replacementToConfirm == .transcript(choosing: false))
        #expect(model.replacementText?.button == "重新转写")
        #expect(!model.isTranscribing && model.transcript?.segments.first?.text == "我改过的")
        model.replacementToConfirm = nil  // 取消
        #expect(model.transcript?.segments.first?.text == "我改过的")
        model.transcribeAgain()
        model.confirmReplacement()
        await waitUntil("replaced") { model.transcript?.segments.first?.text == "新的" && !model.isTranscribing }

        // A summary with a ticked todo asks before it is made again.
        try f.library.saveSummary(Summary(recordingId: f.recording.id, scene: "meeting", title: "T", summary: "S",
                                          sections: [], todos: [SummaryTodo(text: "发通知", done: true)],
                                          tags: [], people: [], model: "m", createdAt: Date()))
        let reopened = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        // A page that loaded before the tick still asks: it reads what is stored now (#169 review).
        try f.library.setTodoDone(recordingId: f.recording.id, index: 0, text: "发通知", done: false)
        let stale = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        try f.library.setTodoDone(recordingId: f.recording.id, index: 0, text: "发通知", done: true)
        stale.summarizeAgain()
        #expect(stale.replacementToConfirm == .summary(nil))
        reopened.summarizeAgain()
        #expect(reopened.replacementToConfirm == .summary(nil))
        #expect(reopened.replacementText?.message.contains("待办") == true)
    }

    /// D1c: "移到文件夹" puts the recording in a folder, a new one or none.
    @Test func movesBetweenFolders() async throws {
        let f = try await DetailFixture()
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(model.folderName == nil && model.folders.isEmpty)
        model.moveToNewFolder(named: "   ")
        #expect(model.folders.isEmpty)
        model.moveToNewFolder(named: "客户")
        #expect(model.folderName == "客户")
        #expect(model.toast?.text == "已移到「客户」")
        let other = try #require(try f.library.createFolder(named: "家里"))
        model.move(toFolder: other.id)
        #expect(model.folderName == "家里")
        #expect(try f.library.recording(id: f.recording.id)?.folderId == other.id)
        model.move(toFolder: nil)
        #expect(model.folderName == nil && model.toast?.text == "已移出文件夹")
    }

    /// #85: turning transcription on or off in settings applies to a page that is already open.
    @Test func transcriptionSwitchAppliesToAnOpenPage() async throws {
        let f = try await DetailFixture()
        let setting = SwitchSetting()
        let fake = FakeTranscriber(result: .success([TranscriptSegment(startMs: 0, text: "好")]))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         transcriberSource: { setting.on ? fake as any SpeechTranscribing : nil })
        #expect(!model.canTranscribe)
        setting.on = true
        #expect(model.canTranscribe)
        model.transcribe()
        await waitUntil("transcribed") { model.transcript != nil && !model.isTranscribing }
        setting.on = false
        #expect(!model.canTranscribe)
        #expect(model.transcript?.segments.first?.text == "好")
    }
}

/// The settings switch as the page reads it.
@MainActor
private final class SwitchSetting {
    var on = false
}

private struct FakeTranscriber: SpeechTranscribing {
    let result: Result<[TranscriptSegment], TranscriptionError>

    func transcribe(_ recording: Recording, language: String) async throws -> [TranscriptSegment] {
        try result.get()
    }
}

/// The user's own service on a phone with no connection.
private struct OfflineTranscriber: SpeechTranscribing {
    var engineName: String { "cloud" }
    var usesNetwork: Bool { true }

    func transcribe(_ recording: Recording, language: String) async throws -> [TranscriptSegment] {
        throw AssistantError.offline
    }
}

/// Answers every request with one chat completion carrying `content`; no network.
private final class CannedReply: URLProtocol {
    nonisolated(unsafe) static var content = ""

    static func session(_ content: String) -> URLSession {
        Self.content = content
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CannedReply.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = try? JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["role": "assistant", "content": Self.content]]],
        ])
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// 核对 on the detail page (X23, prd.md §5.16; test-spec.md T-M2-57, T-M2-58): the state and
/// actions the review screens use. The service is a stub on its own host, never the network.
@MainActor
struct ReviewOnDetailTests {
    private func segments(_ lines: [String]) -> [TranscriptSegment] {
        lines.enumerated().map { TranscriptSegment(startMs: $0.offset * 1_000, text: $0.element) }
    }

    /// 「检查术语」: a suggestion becomes an open item; accepting it changes that place only and
    /// writes the spelling into the glossary.
    @Test func checkingTermsFlagsAndAcceptingChangesOnePlace() async throws {
        let f = try await DetailFixture()
        try f.library.updateGlossary { try $0.addTerm(canonical: "李彬", kind: .person, now: Date()) }
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: segments(["我问了李斌", "李斌本人也同意"]), createdAt: Date()))
        let base = HostReply.register(
            #"{"patches": [{"line": 0, "start": 3, "original": "李斌", "suggested": "李彬", "confidence": "medium"}]}"#)
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: HostReply.session())))
        #expect(model.canCheckTerms && !model.hasOpenReviewFlags)
        model.checkTerms()
        await waitUntil("checked") { !model.isCheckingTerms && model.hasOpenReviewFlags }
        #expect(model.toast?.text == "1 处待核对")
        let flag = try #require(model.openReviewFlags.first)
        #expect(flag.location == .line(0, start: 3, length: 2) && flag.candidates == ["李彬"] && flag.audioMs == 0)
        #expect(model.canPlaySnippet(flag))

        let places = model.reviewPlaces(for: flag)
        #expect(places.map(\.pointer.location) == [.line(1, start: 0, length: 2)])
        #expect(places.allSatisfy { !$0.isSelectedByDefault })
        model.acceptReview(flag, spelling: " 李彬 ", alsoAt: places.filter(\.isSelectedByDefault))
        #expect(model.transcript?.segments.map(\.text) == ["我问了李彬", "李斌本人也同意"])
        #expect(!model.hasOpenReviewFlags && model.reviewFlags.map(\.status) == [.accepted])
        #expect(model.toast?.text == "已改，已记进词库")
        #expect(try f.library.glossary().term(canonical: "李彬")?.aliases.map(\.text) == ["李斌"])
    }

    /// 转写后自动检查术语 follows the setting; a change made without asking can be undone.
    @Test func autoCheckFollowsTheSettingAndChangesCanBeUndone() async throws {
        let f = try await DetailFixture()
        try f.library.updateGlossary { try $0.addTerm(canonical: "李彬", kind: .person, now: Date()) }
        let base = HostReply.register(
            #"{"patches": [{"line": 0, "start": 3, "original": "李斌", "suggested": "李彬", "confidence": "high"}]}"#)
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let preferences = Preferences(defaults: UserDefaults(suiteName: "review-\(UUID().uuidString)")!)
        #expect(preferences.autoTermCheck)
        preferences.autoTermCheck = false
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         transcriber: FakeTranscriber(result: .success(segments(["我问了李斌"]))),
                                         assistant: AssistantConfigSource { config }, preferences: preferences,
                                         summarizer: Summarizer(client: ChatClient(session: HostReply.session())))
        model.transcribe()
        await waitUntil("transcribed") { model.transcript != nil && !model.isTranscribing }
        #expect(!model.isCheckingTerms && model.reviewFlags.isEmpty)
        #expect(model.transcript?.segments.map(\.text) == ["我问了李斌"])

        preferences.autoTermCheck = true
        model.transcribe()
        await waitUntil("checked") { model.automaticChanges.count == 1 && !model.isCheckingTerms }
        #expect(model.transcript?.segments.map(\.text) == ["我问了李彬"])
        #expect(model.transcript?.generation == 2)
        let change = model.automaticChanges[0]
        #expect(change.original == "李斌" && change.text == "李彬" && !model.hasOpenReviewFlags)
        model.undoAutomaticChange(change)
        #expect(model.transcript?.segments.map(\.text) == ["我问了李斌"])
        #expect(model.automaticChanges.isEmpty && model.toast?.text == "已撤销自动改正")
    }

    /// T-M2-57: names in a new summary that the glossary lacks are open items and gate sharing;
    /// 「听原声」 only where the name is said and the recording has audio.
    @Test func unverifiedNamesAfterASummaryGateSharing() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: segments(["开场", "李斌提出"]), createdAt: Date()))
        let base = HostReply.register(
            #"{"scene":"meeting","title":"定发布日","summary":"周三发布。","sections":[],"todos":[],"tags":[],"people":["李斌","赵六"]}"#)
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: HostReply.session())))
        model.summarize()
        await waitUntil("summarized") { model.summary != nil && !model.isSummarizing }
        #expect(model.hasOpenReviewFlags)
        let flags = model.openReviewFlags
        #expect(flags.map(\.text) == ["李斌", "赵六"] && flags.allSatisfy { $0.kind == .unverifiedName })
        #expect(flags.map(\.audioMs) == [1_000, nil])
        #expect(model.canPlaySnippet(flags[0]) && !model.canPlaySnippet(flags[1]))

        model.playSnippet(for: flags[0])
        await waitUntil("playing the snippet") { model.isPlaying }
        f.player.volume = 0
        #expect(f.player.snippetEnd != nil)
        f.player.stop()

        model.keepReview(flags[0])
        #expect(model.toast?.text == "已保留原词，已记进词库")
        #expect(try f.library.glossary().term(canonical: "李斌")?.kind == .person)
        model.dismissReview(flags[1])
        #expect(!model.hasOpenReviewFlags)

        // A recording without audio has no 「听原声」; the list works the same.
        let text = try #require(try f.library.addTextRecording(text: "李斌提出", title: "笔记", startedAt: Date()))
        let textModel = RecordingDetailModel(recordingId: text.id, library: f.library, player: f.player)
        #expect(!textModel.canPlaySnippet(flags[0]))
    }
}

/// The review screens' flow on the detail page (X23 PR E2; test-spec.md T-M2-57, T-M2-58): the
/// soft gate, the sheet for one item, and the undo toast. The service is a stub on its own host.
@MainActor
struct ReviewScreenFlowTests {
    private func segments(_ lines: [String]) -> [TranscriptSegment] {
        lines.enumerated().map { TranscriptSegment(startMs: $0.offset * 1_000, text: $0.element) }
    }

    /// A page whose line 0 「李斌」 is an open suggestion of 「李彬」; line 2 says 「李斌」 too.
    private func checkedPage(_ f: DetailFixture) async throws -> RecordingDetailModel {
        try f.library.updateGlossary { try $0.addTerm(canonical: "李彬", kind: .person, now: Date()) }
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: segments(["我问了李斌", "然后", "李斌本人也同意"]),
                                                createdAt: Date()))
        let base = HostReply.register(
            #"{"patches": [{"line": 0, "start": 3, "original": "李斌", "suggested": "李彬", "confidence": "medium"}]}"#)
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: HostReply.session())))
        model.checkTerms()
        await waitUntil("checked") { !model.isCheckingTerms && model.hasOpenReviewFlags }
        return model
    }

    /// T-M2-57: sharing or copying asks only while items are open; the exported file has no marks.
    @Test func gateAsksWhileOpenAndExportsCarryNoMarks() async throws {
        let f = try await DetailFixture()
        let model = try await checkedPage(f)
        #expect(model.outgoingGate(.export)?.title == "导出前有 1 处待核对")
        #expect(model.outgoingGate(.copy)?.title == "拷贝前有 1 处待核对")

        // 「直接导出」: the file is the text as it is, with nothing of the marks in it.
        let url = try #require(model.exportMarkdown())
        let markdown = try String(contentsOf: url, encoding: .utf8)
        #expect(markdown.contains("我问了李斌"))
        for marker in [ReviewLink.scheme, "<mark", "==李斌==", "**李斌**"] { #expect(!markdown.contains(marker)) }

        model.dismissReview(try #require(model.openReviewFlags.first))
        #expect(model.outgoingGate(.export) == nil && model.outgoingGate(.copy) == nil)
    }

    /// T-M2-58: the sheet changes the flagged place only (the other 「李斌」 is listed, not ticked),
    /// writes back by default, and an item whose text changed changes nothing.
    @Test func sheetChangesOnlyTheFlaggedPlace() async throws {
        let f = try await DetailFixture()
        let model = try await checkedPage(f)
        let sheet = ReviewSheetModel(flag: try #require(model.openReviewFlags.first), detail: model)
        #expect(sheet.title == "核对这个词" && sheet.remember && !sheet.isStale && !sheet.isClosed)
        #expect(sheet.candidates == ["李彬"])
        #expect(sheet.snippet?.text == "李斌" && sheet.snippet?.location == "文字稿第 1 句")
        #expect(sheet.places.map(\.pointer.location) == [.line(2, start: 0, length: 2)])
        #expect(sheet.ticked == [false])
        #expect(sheet.placesTitle == "这条录音里还有 1 处相同文字")
        #expect(sheet.canListen && sheet.listenTitle == "听原声（前后 3 秒）")

        sheet.accept("李彬")
        #expect(model.transcript?.segments.map(\.text) == ["我问了李彬", "然后", "李斌本人也同意"])
        #expect(sheet.isClosed && !model.hasOpenReviewFlags)
        #expect(try f.library.glossary().term(canonical: "李彬")?.aliases.map(\.text) == ["李斌"])
    }

    /// 「记住这个词」 off: nothing goes into the glossary. A changed line makes the item stale.
    @Test func sheetWithoutWriteBackAndStale() async throws {
        let f = try await DetailFixture()
        let model = try await checkedPage(f)
        let flag = try #require(model.openReviewFlags.first)
        let sheet = ReviewSheetModel(flag: flag, detail: model)
        model.editLine(0, to: "我问了别人")
        sheet.reload()
        #expect(sheet.isStale && !sheet.isClosed && sheet.places.isEmpty)
        sheet.accept("李彬")
        #expect(model.transcript?.segments.first?.text == "我问了别人")

        let f2 = try await DetailFixture()
        let other = try await checkedPage(f2)
        let quiet = ReviewSheetModel(flag: try #require(other.openReviewFlags.first), detail: other)
        quiet.remember = false
        quiet.accept("李彬")
        #expect(quiet.isClosed && other.reviewFlags.first?.status == .accepted)
        #expect(other.transcript?.segments.first?.text == "我问了李彬")
        let term = try #require(try f2.library.glossary().term(canonical: "李彬"))
        #expect(term.aliases.isEmpty && term.confirmedCount == 0)
    }

    /// 听原声 then 停止播放.
    @Test func snippetStartsAndStops() async throws {
        let f = try await DetailFixture()
        let model = try await checkedPage(f)
        let sheet = ReviewSheetModel(flag: try #require(model.openReviewFlags.first), detail: model)
        sheet.toggleListening()
        await waitUntil("playing the snippet") { sheet.isListening }
        f.player.volume = 0
        #expect(sheet.listenTitle == "停止播放")
        sheet.toggleListening()
        #expect(!sheet.isListening && !model.isPlaying)
    }

    /// The second undo of a force-replacement turns it off, and the toast says so (prd.md §5.15).
    @Test func secondUndoSaysForcingStops() async throws {
        let f = try await DetailFixture()
        try f.library.updateGlossary { glossary in
            try glossary.addTerm(canonical: "回款", kind: .term, aliases: [(text: "汇款", forceReplace: true)],
                                 now: Date())
            try glossary.recordRejection(alias: "汇款", now: Date())
        }
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         transcriber: FakeTranscriber(result: .success(segments(["汇款要加快"]))))
        model.transcribe()
        await waitUntil("transcribed") { model.automaticChanges.count == 1 && !model.isTranscribing }
        model.undoAutomaticChange(model.automaticChanges[0])
        #expect(model.toast?.text == "已撤销自动改正，以后不再自动替换这个词")
        #expect(try f.library.glossary().term(canonical: "回款")?.aliases.first?.forceReplace == false)
    }
}

/// 逐句润色 (#75) and 单句循环 (X20) on the detail page.
@MainActor
struct PolishAndLoopTests {
    /// The polished text replaces each line's and keeps its time; 恢复原文 brings the
    /// transcribed text back. The service is a stub on its own host, never the network.
    @Test func polishesAndRestores() async throws {
        let f = try await DetailFixture()
        let raw = [TranscriptSegment(startMs: 0, text: "嗯那个周三发布"), TranscriptSegment(startMs: 900, text: "嗯")]
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: raw, createdAt: Date()))
        let none = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(!none.canPolish)

        let base = HostReply.register(#"{"lines": ["周三发布。", ""]}"#)
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         polisher: Polisher(client: ChatClient(session: HostReply.session())))
        #expect(model.canPolish && model.transcript?.isPolished == false)
        model.polish()
        await waitUntil("polished") { model.transcript?.isPolished == true && !model.isPolishing }
        #expect(model.transcript?.segments == [TranscriptSegment(startMs: 0, text: "周三发布。"),
                                               TranscriptSegment(startMs: 900, text: "嗯")])
        #expect(model.toast?.text == "已润色，可以随时恢复原文")
        model.restoreOriginal()
        #expect(model.transcript?.segments == raw && model.transcript?.isPolished == false)
        #expect(model.toast?.text == "已恢复原文")
        #expect(try f.library.transcript(recordingId: f.recording.id)?.segments == raw)
    }

    /// G3 "SSE 流式": the sheet opens at once, empty and streaming, and ends with the reply
    /// (here from a service that does not stream); closing it clears it.
    @Test func rewriteOpensTheSheetAndFillsIt() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "周三发布。")],
                                                createdAt: Date()))
        let base = HostReply.register("<think>想想</think>**周三**发布")
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: HostReply.session())))
        model.rewrite(.email)
        let opened = try #require(model.assistantOutput)
        #expect(opened.title == "会后邮件" && opened.text.isEmpty && opened.isStreaming)
        #expect(model.isAsking)
        await waitUntil("answered") { model.assistantOutput?.isStreaming == false && !model.isAsking }
        #expect(model.assistantOutput?.text == "**周三**发布")
        #expect(model.assistantOutput?.id == opened.id && model.assistantOutput?.isCutOff == false)
        model.assistantOutput = nil
        #expect(model.assistantOutput == nil)
    }

    /// v105 device acceptance: after a tag was deleted, regenerating the summary showed it again
    /// on the page until it was reopened. The page now shows the summary as stored.
    @Test func regeneratedSummaryKeepsADeletedTagOut() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "周四发外部测试。")],
                                                createdAt: Date()))
        try f.library.deleteTag("外部测试")
        let reply = #"{"scene":"meeting","title":"发布","summary":"周四发外部测试。","tags":["外部测试","发布"]}"#
        let base = HostReply.register(reply)
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: HostReply.session())))
        model.summarize()
        await waitUntil("summarized") { model.summary != nil && !model.isSummarizing }
        #expect(model.summary?.tags == ["发布"])
        #expect(try f.library.summary(recordingId: f.recording.id)?.tags == ["发布"])
    }

    /// E2 文字文件: a text-only recording shows its text, has nothing to play, transcribe or
    /// export as audio, and never counts as missing its audio.
    @Test func textOnlyRecordingHasNoAudio() async throws {
        let f = try await DetailFixture()
        let text = try #require(try f.library.addTextRecording(text: "周三发布。\n测试通过以后上线。", title: "会议记录",
                                                               startedAt: Date()))
        let fake = FakeTranscriber(result: .success([]))
        let model = RecordingDetailModel(recordingId: text.id, library: f.library, player: f.player, transcriber: fake)
        #expect(!model.hasAudio && !model.audioMissing && !model.canTranscribe)
        #expect(model.transcript?.segments.count == 2)
        #expect(model.durationText == "文字" && model.sizeText == "")
        #expect(RecordingText.subtitle(text, deviceName: nil).hasSuffix("文字 · 导入"))
        model.togglePlay()
        model.play(from: try #require(model.transcript?.segments.first))
        model.toggleLoop(lineAt: 0)
        #expect(!model.isPlaying && !model.audioMissing && model.loopingIndex == nil)
        #expect(model.exportFile() == nil && model.audioMissing == false)
        #expect(model.exportMarkdown() != nil)
        RecordingExporter.cleanUp()
    }

    /// X20 单词分级: offered for a foreign transcript with a service; the list is kept, grouped
    /// from the hardest level down, and a word plays its line.
    @Test func listsWordsByLevel() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "en-US",
                                                segments: [TranscriptSegment(startMs: 0, text: "The rollout is next week."),
                                                           TranscriptSegment(startMs: 900, text: "We must mitigate the risk.")],
                                                createdAt: Date()))
        let none = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(none.transcriptIsForeign && !none.canListWords)
        let reply = #"{"words":[{"word":"rollout","level":"B2","meaning":"上线","line":1},{"word":"mitigate","level":"C1","meaning":"缓解","line":2}]}"#
        let base = HostReply.register(reply)
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: HostReply.session())))
        #expect(model.canListWords && model.wordList == nil)
        model.listWords()
        await waitUntil("listed") { model.wordList != nil && !model.isListingWords }
        #expect(model.toast?.text == "找到 2 个生词")
        #expect(model.words(atLeast: .a1).map(\.level) == [.c1, .b2])
        #expect(model.words(atLeast: .c1).flatMap { $0.words.map(\.word) } == ["mitigate"])
        let reopened = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(reopened.wordList?.words.count == 2)
        model.play(word: try #require(model.wordList?.words.last))
        await waitUntil("playing") { model.isPlaying }
        f.player.volume = 0
        model.leave()
        f.player.stop()
    }

    /// X20 难句解析: 「解释这一句」 opens the same sheet, titled for it; out of range does nothing.
    @Test func explainsALine() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "en-US",
                                                segments: [TranscriptSegment(startMs: 0, text: "Let's ship it.")],
                                                createdAt: Date()))
        let base = HostReply.register("我们发布吧。")
        let config = ServiceConfig(baseURL: base, model: "m", apiKey: "")
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player,
                                         assistant: AssistantConfigSource { config },
                                         summarizer: Summarizer(client: ChatClient(session: HostReply.session())))
        model.explainLine(3)
        #expect(model.assistantOutput == nil && !model.isAsking)
        model.explainLine(0)
        #expect(model.assistantOutput?.title == "解释这一句")
        await waitUntil("explained") { model.assistantOutput?.isStreaming == false && !model.isAsking }
        #expect(model.assistantOutput?.text == "我们发布吧。")
    }

    /// J1 思维导图: offered only with an outline; named like the other exports, after the page title.
    @Test func exportsTheMindMap() async throws {
        let f = try await DetailFixture()
        let none = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(!none.canExportMindMap && none.exportMindMap() == nil)
        try f.library.saveSummary(Summary(recordingId: f.recording.id, scene: "meeting", title: "定发布日", summary: "s",
                                          sections: [], todos: [], tags: [], people: [],
                                          outline: [OutlineItem(title: "排期", points: ["周三"])], model: "m",
                                          createdAt: Date()))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(model.canExportMindMap)
        let url = try #require(model.exportMindMap())
        #expect(url.lastPathComponent == "11月7日 14.02.opml")
        #expect(try String(contentsOf: url, encoding: .utf8).contains(#"<outline text="周三"/>"#))
    }

    @Test func exportsChapterMapWithoutAnIndependentOutline() async throws {
        let f = try await DetailFixture()
        let sections = [SummarySection(heading: "讨论", items: [], subsections: [
            SummarySection(heading: "候选", items: ["尚待确认"]),
        ])]
        try f.library.saveSummary(Summary(recordingId: f.recording.id, scene: "meeting", title: "周会", summary: "s",
                                          sections: sections, todos: [], tags: [], people: [], model: "m", createdAt: Date()))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(model.canExportMindMap)
        let opml = try #require(model.exportMindMap())
        let html = try #require(model.exportInteractiveMap())
        #expect(try String(contentsOf: opml, encoding: .utf8).contains("1.1  候选"))
        #expect(html.pathExtension == "html")
        #expect(try String(contentsOf: html, encoding: .utf8).contains("尚待确认"))
    }

    @Test func loopRangeAndSteps() {
        let starts = [0, 1_000, 2_500]
        #expect(RecordingDetailModel.loopRange(starts, index: 0, durationMs: 4_000) == 0..<1_000)
        #expect(RecordingDetailModel.loopRange(starts, index: 2, durationMs: 4_000) == 2_500..<4_000)
        #expect(RecordingDetailModel.loopRange(starts, index: 3, durationMs: 4_000) == nil)
        #expect(RecordingDetailModel.loopRange([0, 0], index: 0, durationMs: 4_000) == nil)
        let line = 1_000..<2_500
        #expect(RecordingDetailModel.loopStep(positionMs: 1_200, range: line, finished: false) == .wait)
        #expect(RecordingDetailModel.loopStep(positionMs: 2_500, range: line, finished: false) == .restart)
        #expect(RecordingDetailModel.loopStep(positionMs: 2_700, range: line, finished: false) == .restart)
        #expect(RecordingDetailModel.loopStep(positionMs: 0, range: line, finished: true) == .restart)
        // Far outside the line: something else moved the playhead.
        #expect(RecordingDetailModel.loopStep(positionMs: 9_000, range: line, finished: false) == .stop)
        #expect(RecordingDetailModel.loopStep(positionMs: 0, range: 3_000..<4_000, finished: false) == .stop)
    }

    /// The first line plays again from its start after reaching the second; playing another line
    /// or toggling the same one ends the loop.
    @Test func loopsALine() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "一"),
                                                           TranscriptSegment(startMs: 800, text: "二")],
                                                createdAt: Date()))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        model.toggleLoop(lineAt: 0)
        #expect(model.loopingIndex == 0)
        await waitUntil("playing") { model.isPlaying }
        f.player.volume = 0
        await waitUntil("near the end of the line") { model.currentTime > 0.5 }
        await waitUntil("back at the start") { model.currentTime < 0.3 }
        #expect(model.loopingIndex == 0 && model.isPlaying)

        model.toggleLoop(lineAt: 0)
        #expect(model.loopingIndex == nil)
        model.toggleLoop(lineAt: 1)
        #expect(model.loopingIndex == 1)
        model.play(from: TranscriptSegment(startMs: 0, text: "一"))
        #expect(model.loopingIndex == nil)
        model.leave()
        f.player.stop()
    }

    /// Tapping a transcript line or mark while already loaded and paused must resume playback at
    /// that position, not silently move the scrubber while staying paused.
    @Test func tappingTranscriptLineWhilePausedResumesPlayback() async throws {
        let f = try await DetailFixture()
        let segments = [
            TranscriptSegment(startMs: 0, text: "第一句"),
            TranscriptSegment(startMs: 600, text: "第二句"),
        ]
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "t", language: "zh-CN",
                                                segments: segments, createdAt: Date()))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        model.togglePlay()
        await waitUntil("playing") { model.isPlaying }
        model.togglePlay()
        #expect(!model.isPlaying && f.player.state == .paused)

        model.play(from: segments[1])
        await waitUntil("resumed at second line") { model.isPlaying && model.currentSegmentIndex == 1 }
        #expect(f.player.currentTime >= 0.5)
        f.player.stop()
    }
}

/// Answers each request with one chat completion, per host so parallel tests do not share it.
private final class HostReply: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: String] = [:]

    /// Registers `content` under a new host and returns a base URL on it.
    static func register(_ content: String) -> String {
        let host = "\(UUID().uuidString.lowercased()).stub.test"
        lock.lock()
        replies[host] = content
        lock.unlock()
        return "https://\(host)/v1"
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HostReply.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let content = request.url?.host.flatMap { Self.replies[$0] }
        Self.lock.unlock()
        guard let content, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let body = try? JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["role": "assistant", "content": content]]],
        ])
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// X30 (ADR-016): speakers stored on the lines are named, shared out and, with under 30 s of
/// speech each, 「待确认」. Telling them apart needs the models, which tests do not download.
@MainActor
struct SpeakerLabelsTests {
    @Test func namesSharesAndTentativeSpeakers() async throws {
        let f = try await DetailFixture()
        let plain = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(!plain.hasSpeakers && plain.speakerShares.isEmpty && plain.tentativeSpeakers.isEmpty)

        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "test", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "开始吧。", speaker: 0),
                                                           TranscriptSegment(startMs: 500, text: "好的。", speaker: 1),
                                                           TranscriptSegment(startMs: 1_500, text: "那就这样。", speaker: 0)],
                                                createdAt: Date()))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(model.hasSpeakers)
        #expect(model.speakerName(0) == "发言人 1")
        #expect(model.speakerShares.map(\.name) == ["发言人 1", "发言人 2"])
        #expect(model.speakerShares.map(\.percent) == [50, 50])
        #expect(model.tentativeSpeakers == [0, 1])
    }
}

/// X38 (ADR-018): names from 「说话人管理」 on a recording's speakers, and the settings list.
@MainActor
struct VoiceprintNamesTests {
    @Test func namesSuggestionsAndUndo() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "test", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "开始吧。", speaker: 0),
                                                           TranscriptSegment(startMs: 500, text: "好的。", speaker: 1)],
                                                createdAt: Date()))
        let ana = try f.library.addVoiceprint(name: "安娜", isMe: false, consented: true)
        try f.library.replaceRecordingSpeakers(recordingId: f.recording.id, with: [
            RecordingSpeaker(recordingId: f.recording.id, speaker: 0, name: "安娜", voiceprintId: ana.id, match: .auto,
                             similarity: 0.9),
            RecordingSpeaker(recordingId: f.recording.id, speaker: 1, name: "安娜", voiceprintId: ana.id, match: .suggested,
                             similarity: 0.6),
        ])
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(model.speakerName(0) == "安娜")
        #expect(model.speakerName(1) == "发言人 2")  // a suggestion is not a name yet
        #expect(model.speakerMatch(1)?.matchKind == .suggested)
        #expect(model.speakerShares.map(\.name) == ["安娜", "发言人 2"])

        model.rejectSpeaker(0)
        #expect(model.speakerName(0) == "发言人 1")
        model.confirmSpeaker(1)
        #expect(model.speakerName(1) == "安娜")
        model.renameSpeaker(0, to: "客户")
        #expect(model.speakerName(0) == "客户")
        #expect(model.speakerMatch(0) == nil)
        model.chooseSpeaker(0, person: ana.id)
        #expect(model.speakerMatch(0)?.matchKind == .confirmed)

        // 「其他录音里同一个人也改」: the person, once confirmed here.
        #expect(model.renameScope(0) == .person(id: ana.id, name: "安娜", confirmedRecordings: 0, autoRecordings: 0))
        model.renamePerson(of: 0, person: ana.id, to: "Anna")
        #expect(model.speakerName(0) == "Anna" && model.speakerName(1) == "Anna")
        #expect(try f.library.voiceprints().map(\.name) == ["Anna"])
        model.renamePerson(of: 0, person: UUID(), to: "x")  // not who it is now: nothing changes
        #expect(model.speakerName(0) == "Anna")
        #expect(model.toast?.text == "发言人刚刚变了，请重新改名")
        // A typed name with no other recording using it: this recording only.
        model.renameSpeaker(1, to: "客户")
        #expect(model.renameScope(1) == .thisRecordingOnly)
        model.renameSpeaker(1, from: "客户", to: "王总", alsoIn: [])
        #expect(model.speakerName(1) == "王总")
        #expect(model.toast?.text == "已改名")
    }

    /// 合并发言人 (X30): asked first, then one recording only; two people are not merged.
    @Test func mergeSpeakers() async throws {
        let f = try await DetailFixture()
        try f.library.saveTranscript(Transcript(recordingId: f.recording.id, engine: "test", language: "zh-CN",
                                                segments: [TranscriptSegment(startMs: 0, text: "开始吧。", speaker: 0),
                                                           TranscriptSegment(startMs: 500, text: "好的。", speaker: 1),
                                                           TranscriptSegment(startMs: 1_000, text: "那就这样。", speaker: 2)],
                                                createdAt: Date()))
        let model = RecordingDetailModel(recordingId: f.recording.id, library: f.library, player: f.player)
        #expect(model.mergeTargets(for: 1) == [0, 2])
        let plan = try #require(model.speakerMergePlan(from: 1, into: 0))
        #expect(model.transcript?.segments.map(\.speaker) == [0, 1, 2])  // nothing yet
        model.mergeSpeakers(plan)
        #expect(model.toast?.text == "已合并到「发言人 1」")
        #expect(model.transcript?.segments.map(\.speaker) == [0, 0, 2])
        #expect(model.transcript?.segments.map(\.text) == ["开始吧。", "好的。", "那就这样。"])
        #expect(model.mergeTargets(for: 0) == [2])
        #expect(model.speakerShares.map(\.name) == ["发言人 1", "发言人 3"])  // no 「发言人 2」 at 0%
        model.mergeSpeakers(plan)  // stale
        #expect(model.toast?.text == "发言人刚刚变了，请重新合并")

        model.renameSpeaker(0, to: "客户")
        model.renameSpeaker(2, to: "王总")
        #expect(model.speakerMergePlan(from: 2, into: 0) == nil)
        #expect(model.toast?.text.contains("已经是不同的人") == true)
        #expect(model.transcript?.segments.map(\.speaker) == [0, 0, 2])
    }

    @Test func settingsList() async throws {
        let f = try await DetailFixture()
        let settings = VoiceprintSettings(library: f.library)
        #expect(settings.people.isEmpty && settings.canAddMe)
        #expect(settings.add(name: "王总", isMe: false, consented: false) == nil)
        #expect(settings.problem == "要先确认对方同意保存声纹")
        let me = try #require(settings.add(name: "我", isMe: true, consented: false))
        #expect(settings.problem == nil && !settings.canAddMe)
        settings.add(name: "王总", isMe: false, consented: true)
        #expect(settings.people.map(\.name) == ["我", "王总"])
        settings.rename(me.id, to: "  ")
        #expect(settings.problem == "先填名字")
        settings.delete(me.id)
        #expect(settings.people.map(\.name) == ["王总"])
        settings.deleteAll()
        #expect(settings.people.isEmpty)
    }
}

/// X38: 朗读录入 needs the speaker models; without them it says so and records nothing.
@MainActor
struct VoiceReadingTests {
    @Test func needsTheModels() async throws {
        let f = try await DetailFixture()
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let reading = VoiceReading(library: f.library, modelsDirectory: empty)
        #expect(!reading.canRead)
        await reading.start()
        #expect(reading.state == .idle)
        #expect(reading.problem == "先在「设置」里下载发言人模型")
        #expect(VoiceReading.passage.count > 60)
    }
}

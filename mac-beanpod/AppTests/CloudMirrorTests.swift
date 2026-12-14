import Foundation
import Library
import Testing
@testable import RevivePodApp

/// iCloud sync on the Mac (features.md X31, ADR-017): beanpod's library and the ReviveKit mirror
/// that `LibraryCloudSync` sends to iCloud stay in step both ways, and settle.
@MainActor
struct CloudMirrorTests {
    let store: BeanStore
    let mirror: RecordingLibrary
    let sync: MirrorSync

    init() throws {
        store = BeanStore(forTesting: true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-mirror-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        mirror = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        sync = MirrorSync(store: store, mirror: mirror, stateURL: root.appendingPathComponent("bridge.json"))
    }

    /// A second of tone in beanpod's 16 kHz WAV.
    private func tone(to url: URL) throws {
        let samples = (0..<16_000).map { Float(sin(Double($0) * 2 * .pi * 440 / 16_000) * 0.3) }
        try QwenASR.wav(samples).write(to: url)
    }

    @discardableResult
    private func addBean(_ id: UInt32, title: String? = nil) throws -> RevivePodApp.Recording {
        try tone(to: store.wavURL(id))
        var r = RevivePodApp.Recording(id: id, size: 32_000, date: Date(timeIntervalSince1970: TimeInterval(id)), duration: 1)
        r.downloaded = true
        r.title = title
        r.titleEdited = title != nil
        store.recordings.append(r)
        return r
    }

    @Test func sendsARecordingWithItsTextAndThenSettles() async throws {
        let project = try #require(store.createProject("周会"))
        try addBean(1_700_000_000, title: "产品评审")
        store.recordings[0].starred = true
        store.recordings[0].project = project
        store.recordings[0].marks = [12.5]
        store.recordings[0].segments = [Segment(start: 0, text: "嗯我们开始吧", clean: "我们开始吧", speaker: 0),
                                        Segment(start: 2.4, text: "好的", speaker: 1)]
        store.recordings[0].transcript = "嗯我们开始吧\n好的"
        store.recordings[0].transcribedBy = "本机"
        store.recordings[0].summary = "定了发布时间"
        store.recordings[0].todos = [Todo(text: "发邮件")]
        store.recordings[0].scene = .meeting

        let first = try await sync.reconcile()
        #expect(first.uploaded == 1)

        let row = try #require(try mirror.recordings().first)
        #expect(row.title == "产品评审")
        #expect(row.titleSource == .user)
        #expect(row.starredAt != nil)
        #expect(row.folderId == project)
        #expect(row.hasAudio)
        #expect(row.audioPath.hasSuffix(".m4a"))
        #expect(try mirror.folders().map(\.name) == ["周会"])
        let transcript = try #require(try mirror.transcript(recordingId: row.id))
        #expect(transcript.segments.map(\.text) == ["我们开始吧", "好的"])
        #expect(transcript.originalSegments?.map(\.text) == ["嗯我们开始吧", "好的"])
        #expect(transcript.segments.map(\.speaker) == [0, 1])
        let summary = try #require(try mirror.summary(recordingId: row.id))
        #expect(summary.summary == "定了发布时间")
        #expect(summary.todos == [SummaryTodo(text: "发邮件")])
        #expect(summary.scene == "meeting")
        #expect(try mirror.snapshotForSync().phoneMarks.map(\.offsetMs) == [12_500])

        // Nothing changed: nothing moves either way.
        #expect(try await sync.reconcile().isEmpty)
    }

    @Test func takesChangesMadeOnTheOtherDevice() async throws {
        try addBean(1_700_000_100)
        try await sync.reconcile()
        let row = try #require(try mirror.recordings().first)

        // As LibraryCloudSync would apply them from the iPhone.
        try mirror.applyFromOtherDevice(recordingId: row.id, title: "客户访谈", titleSource: .user, starredAt: Date(),
                                        folderId: nil, trashedAt: nil)
        try mirror.replaceSummaryFromOtherDevice(Summary(recordingId: row.id, scene: "interview", title: "客户访谈",
                                                         summary: "客户要导出", sections: [SummarySection(heading: "需求", items: ["导出 PDF"])],
                                                         todos: [SummaryTodo(text: "排期", done: true)], tags: ["客户"],
                                                         people: [], model: "qwen", createdAt: Date()))
        let report = try await sync.reconcile()
        #expect(report.pulled == 2)

        let bean = try #require(store.recordings.first)
        #expect(bean.title == "客户访谈")
        #expect(bean.titleEdited)
        #expect(bean.starred)
        #expect(bean.summary == "客户要导出")
        #expect(bean.sections.map(\.heading) == ["需求"])
        #expect(bean.todos.map(\.text) == ["排期"])
        #expect(bean.todos.first?.done == true)
        #expect(bean.scene == .interview)
        #expect(try await sync.reconcile().isEmpty)

        // Ticking the todo here goes back.
        store.recordings[0].todos[0].done = false
        #expect(try await sync.reconcile().pushed == 1)
        #expect(try mirror.summary(recordingId: row.id)?.todos.first?.done == false)
    }

    // MARK: Speaker names across a transcript from the other device (#263)

    private func named(_ segments: [Segment], _ speakers: [String]) -> RevivePodApp.Recording {
        var r = RevivePodApp.Recording(id: 1, size: 0, date: Date(timeIntervalSince1970: 0), duration: 10)
        r.segments = segments
        r.speakers = speakers
        return r
    }

    private func mirrored(_ lines: [(Int, String, Int?)]) -> MirrorTranscript {
        MirrorTranscript(lines: lines.map { MirrorLine(startMs: $0.0, text: $0.1, original: nil, speaker: $0.2) },
                         engine: "本机")
    }

    private func defaultName(_ n: Int) -> String { String(localized: "说话人 \(n)") }

    @Test func onlyWordsChangedKeepsTheNames() {
        var r = named([Segment(start: 0, text: "开始", speaker: 0), Segment(start: 2.4, text: "好", speaker: 1)], ["张三", "李四"])
        MirrorView.apply(mirrored([(0, "我们开始", 0), (2_400, "好的", 1)]), to: &r)
        #expect(r.segments.map(\.text) == ["我们开始", "好的"])
        #expect(r.speakers == ["张三", "李四"])
    }

    @Test func regroupedSpeakersDropTheOldNames() {
        var r = named([Segment(start: 0, text: "开始", speaker: 0), Segment(start: 2.4, text: "好", speaker: 1)], ["张三", "李四"])
        // The same starts, numbered afresh: 0 is now the voice that was 李四.
        MirrorView.apply(mirrored([(0, "开始", 1), (2_400, "好", 0)]), to: &r)
        #expect(r.speakers == [defaultName(1), defaultName(2)])
    }

    @Test func movedSentencesDropTheOldNames() {
        var r = named([Segment(start: 0, text: "开始", speaker: 0), Segment(start: 2.4, text: "好", speaker: 1)], ["张三", "李四"])
        MirrorView.apply(mirrored([(0, "开始", 0), (3_100, "好", 1)]), to: &r)
        #expect(r.speakers == [defaultName(1), defaultName(2)])
    }

    @Test func speakersWithoutNamesGetDefaultsForTheTranscriptAndExports() {
        var r = named([], [])
        MirrorView.apply(mirrored([(0, "开始", 0), (1_000, "好", 2)]), to: &r)
        #expect(r.speakers == [defaultName(1), defaultName(2), defaultName(3)])
        #expect(r.subtitles(.vtt, speakers: true).contains("<v \(defaultName(3))>好"))
    }

    @Test func hugeOrNegativeSpeakerNumbersAllocateNoNames() {
        var r = named([], [])
        MirrorView.apply(mirrored([(0, "开始", 0), (1_000, "好", Int.max), (2_000, "嗯", -3)]), to: &r)
        #expect(r.speakers == [defaultName(1)])
        #expect(r.segments.map(\.speaker) == [0, Int.max, -3])
        #expect(r.transcriptLines(clean: false).map(\.speaker) == [0, nil, nil])
        #expect(r.speakerStats.isEmpty)
        // The numbers go back unchanged, so the two sides still agree.
        #expect(MirrorView.transcript(r)?.lines.map(\.speaker) == [0, Int.max, -3])
    }

    @Test func anEmptyTranscriptClearsTheNames() {
        var r = named([Segment(start: 0, text: "开始", speaker: 0)], ["张三"])
        MirrorView.apply(MirrorTranscript(lines: [], engine: "本机"), to: &r)
        #expect(r.segments.isEmpty && r.transcript == nil && r.speakers.isEmpty)
        r = named([Segment(start: 0, text: "开始", speaker: 0)], ["张三"])
        MirrorView.apply(nil as MirrorTranscript?, to: &r)
        #expect(r.speakers.isEmpty)
    }

    @Test func addsARecordingFromTheOtherDevice() async throws {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        let m4a = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try tone(to: wav)
        try BridgeFiles.m4a(fromWAV: wav, to: m4a)
        let id = UUID()
        let started = Date(timeIntervalSince1970: 1_700_000_500)
        try mirror.insertFromOtherDevice(Library.Recording(id: id, deviceId: nil, source: .phone, cardFileName: nil,
                                                           cardFileSize: nil, startedAt: started, durationMs: 1000,
                                                           audioPath: "", audioSha256: try BridgeFiles.sha256Hex(file: m4a),
                                                           title: "iPhone 录的", createdAt: started, updatedAt: started),
                                         marksMs: [400])
        #expect(try mirror.attachAudio(recordingId: id, file: m4a))
        _ = try mirror.replaceTranscriptFromOtherDevice(Transcript(recordingId: id, engine: "on-device", language: "zh-CN",
                                                                   segments: [TranscriptSegment(startMs: 0, text: "你好")],
                                                                   createdAt: started))

        let report = try await sync.reconcile()
        #expect(report.imported == 1)
        let bean = try #require(store.recordings.first)
        #expect(bean.origin == "iPhone")
        #expect(bean.recordedOn == .iphone)
        #expect(bean.date == started)
        #expect(abs(bean.duration - 1) < 0.2)
        #expect(FileManager.default.fileExists(atPath: store.wavURL(bean.id).path))
        #expect(bean.title == "iPhone 录的")
        #expect(bean.transcript == "你好")
        #expect(bean.marks == [0.4])
        #expect(try await sync.reconcile().isEmpty)
    }

    @Test func deletingForGoodReachesTheMirrorButNotABadLoad() async throws {
        for i in 0..<5 { try addBean(1_700_001_000 + UInt32(i)) }
        try await sync.reconcile()
        #expect(try mirror.recordings().count == 5)

        // A library that came up empty is not the user deleting everything.
        let all = store.recordings
        store.recordings = []
        let held = try await sync.reconcile()
        #expect(held.held)
        #expect(try mirror.recordings().count == 5)

        store.recordings = Array(all.dropFirst())
        let report = try await sync.reconcile()
        #expect(report.deletedInMirror == 1)
        #expect(try mirror.recordings().count == 4)
    }

    @Test func deletedOnTheOtherDeviceGoesToRecentlyDeletedHere() async throws {
        try addBean(1_700_002_000)
        try await sync.reconcile()
        let row = try #require(try mirror.recordings().first)

        try mirror.applyFromOtherDevice(recordingId: row.id, title: row.title, titleSource: row.titleSource,
                                        starredAt: nil, folderId: nil, trashedAt: Date())
        try await sync.reconcile()
        #expect(store.recordings.isEmpty)
        #expect(store.trash.map(\.recording.id) == [1_700_002_000])

        try mirror.deleteRecording(id: row.id)
        try await sync.reconcile()
        // Still recoverable here; nothing is uploaded again.
        #expect(store.trash.count == 1)
        #expect(try mirror.recordings().isEmpty)
    }
}

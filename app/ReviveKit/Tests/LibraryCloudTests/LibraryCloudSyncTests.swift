import CloudLibrary
import Foundation
import Library
import LibraryCloud
import Testing

// X31, ADR-017: the library's side of iCloud sync, two devices talking through their records.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// One device: its library and what it last agreed with iCloud on.
private final class Peer {
    let root: URL
    let library: RecordingLibrary
    let sync: LibraryCloudSync

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-\(UUID().uuidString)")
        library = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
        sync = LibraryCloudSync(library: library, state: try CloudState(path: nil))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// Imports `bytes` as an audio file, as the phone recorder or 导入 would.
    func addAudio(_ bytes: String, source: Recording.Source = .import, at date: Date = t0) throws -> Recording {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("in-\(UUID().uuidString).m4a")
        try Data(bytes.utf8).write(to: file)
        return try library.addLocalRecording(file: file, source: source, startedAt: date, durationMs: 60_000,
                                             title: nil, now: date)
    }

    func row(_ id: UUID) throws -> Recording? { try library.recording(id: id) }
}

/// Sends what `from` has pending to `to`, as iCloud would, and returns `to`'s report.
@discardableResult
private func send(_ from: Peer, to: Peer, now: Date = t0) throws -> LibraryCloudSync.Report {
    let records = try from.sync.state.pending()
    let report = try to.sync.receive(records, now: now)
    try from.sync.state.markSent(records)
    return report
}

/// Both collect and send until neither has anything left, like two devices online together.
private func settle(_ a: Peer, _ b: Peer, now: Date = t0) throws {
    for _ in 0..<4 {
        try a.sync.collectLocalChanges(now: now)
        try b.sync.collectLocalChanges(now: now)
        if try a.sync.state.pending().isEmpty && b.sync.state.pending().isEmpty { return }
        try send(a, to: b, now: now)
        try send(b, to: a, now: now)
    }
}

struct LibraryCloudSyncTests {
    @Test func newRecordingArrivesWaitingForItsAudio() throws {
        let phone = try Peer(), mac = try Peer()
        let r = try phone.addAudio("same audio")
        _ = try phone.library.renameRecording(id: r.id, to: "周会", now: t0)
        try phone.sync.collectLocalChanges(now: t0)
        let report = try send(phone, to: mac)

        let arrived = try #require(try mac.row(r.id))
        #expect(arrived.isAudioPending && !arrived.hasAudio)
        #expect(arrived.title == "周会" && arrived.titleSource == .user)
        #expect(report.audioToFetch == [r.audioSha256])

        // The audio arrives: checked against its sha256, then stored.
        let wrong = FileManager.default.temporaryDirectory.appendingPathComponent("w-\(UUID().uuidString).m4a")
        try Data("other".utf8).write(to: wrong)
        #expect(try mac.library.attachAudio(recordingId: r.id, file: wrong) == false)
        let right = FileManager.default.temporaryDirectory.appendingPathComponent("r-\(UUID().uuidString).m4a")
        try Data("same audio".utf8).write(to: right)
        #expect(try mac.library.attachAudio(recordingId: r.id, file: right))
        #expect(try mac.row(r.id)?.hasAudio == true)
    }

    @Test func nothingChangedNothingToSend() throws {
        let phone = try Peer()
        _ = try phone.addAudio("a")
        #expect(try !phone.sync.collectLocalChanges(now: t0).changed.isEmpty)
        try phone.sync.state.markSent(phone.sync.state.pending())
        #expect(try phone.sync.collectLocalChanges(now: t0.addingTimeInterval(60)).changed.isEmpty)
        #expect(try phone.sync.state.pending().isEmpty)
    }

    @Test func editsOnBothDevicesBothSurvive() throws {
        let phone = try Peer(), mac = try Peer()
        let r = try phone.addAudio("a")
        try settle(phone, mac)

        _ = try phone.library.renameRecording(id: r.id, to: "产品评审", now: t0.addingTimeInterval(10))
        _ = try mac.library.setStarred(id: r.id, true, now: t0.addingTimeInterval(11))
        try settle(phone, mac, now: t0.addingTimeInterval(20))

        for device in [phone, mac] {
            let row = try #require(try device.row(r.id))
            #expect(row.title == "产品评审")
            #expect(row.isStarred)
        }
    }

    @Test func transcriptSummaryAndChaptersTravel() throws {
        let phone = try Peer(), mac = try Peer()
        let r = try phone.addAudio("a")
        let lines = [TranscriptSegment(startMs: 0, text: "大家好"), TranscriptSegment(startMs: 4_000, text: "开始吧")]
        let stored = try phone.library.saveTranscript(Transcript(recordingId: r.id, engine: "on-device", language: "zh-CN",
                                                                 segments: lines, createdAt: t0))
        try phone.library.saveSummary(Summary(recordingId: r.id, scene: "meeting", title: "周会", summary: "定了上线",
                                              sections: [SummarySection(heading: "结论", items: ["周五上线"])],
                                              todos: [SummaryTodo(text: "发通知")], tags: ["产品"], people: [],
                                              model: "m", createdAt: t0))
        try phone.library.saveChapterList(ChapterList(recordingId: r.id,
                                                      chapters: [RecordingChapter(segmentIndex: 0, startMs: 0, title: "开场", summary: "寒暄")],
                                                      transcriptGeneration: stored.generation, model: "m", createdAt: t0))
        try settle(phone, mac)

        #expect(try mac.library.transcript(recordingId: r.id)?.segments == lines)
        let summary = try #require(try mac.library.summary(recordingId: r.id))
        #expect(summary.title == "周会" && summary.todos == [SummaryTodo(text: "发通知")])
        let chapters = try #require(try mac.library.chapterList(recordingId: r.id))
        let macTranscript = try #require(try mac.library.transcript(recordingId: r.id))
        #expect(chapters.isCurrent(for: macTranscript))

        // A todo ticked on the Mac reaches the phone without making a new summary there.
        let before = try #require(try phone.library.summary(recordingId: r.id))
        _ = try mac.library.setTodoDone(recordingId: r.id, index: 0, text: "发通知", done: true)
        try settle(phone, mac, now: t0.addingTimeInterval(30))
        let after = try #require(try phone.library.summary(recordingId: r.id))
        #expect(after.todos.first?.done == true)
        #expect(after.id == before.id)
    }

    @Test func trashAndDeleteForGoodTravelAndStayDeleted() throws {
        let phone = try Peer(), mac = try Peer()
        let r = try phone.addAudio("a")
        try settle(phone, mac)

        try phone.library.trashRecording(id: r.id, now: t0.addingTimeInterval(5))
        try settle(phone, mac, now: t0.addingTimeInterval(6))
        #expect(try mac.row(r.id)?.trashedAt != nil)

        try mac.library.deleteRecording(id: r.id)
        try settle(phone, mac, now: t0.addingTimeInterval(7))
        #expect(try phone.row(r.id) == nil)
        #expect(try mac.row(r.id) == nil)
        // A late copy of the old record does not bring it back.
        let stale = try ExchangeRecord.make(.recording(r.id),
                                            ExchangeRecording(source: "import", startedAt: t0, durationMs: 1, title: "x",
                                                              contentKey: nil, audioSHA256: nil, createdAt: t0),
                                            stamp: Stamp(millis: 9_999_999_999_999, node: "old"))
        try mac.sync.receive([stale], now: t0.addingTimeInterval(8))
        #expect(try mac.row(r.id) == nil)
        #expect(try mac.sync.state.pending().contains { $0.name == .tombstone(for: .recording(r.id)) })
    }

    @Test func notesTravelWithTheirRecording() throws {
        let phone = try Peer(), mac = try Peer()
        let r = try phone.addAudio("a")
        let note = try #require(try phone.library.addNote(sourceKey: NoteSource.recording(r.id), offsetMs: 3_000, text: "白板"))
        try settle(phone, mac)
        let arrived = try #require(try mac.row(r.id))
        #expect(try mac.library.notes(for: arrived).map(\.text) == ["白板"])

        try mac.library.trashNote(id: note.id, now: t0.addingTimeInterval(5))
        try settle(phone, mac, now: t0.addingTimeInterval(6))
        let mine = try #require(try phone.row(r.id))
        #expect(try phone.library.notes(for: mine).isEmpty)
    }

    @Test func sameAudioOnBothDevicesBecomesOneRecording() throws {
        let phone = try Peer(), mac = try Peer()
        let p = try phone.addAudio("one meeting")
        let m = try mac.addAudio("one meeting")
        _ = try phone.library.renameRecording(id: p.id, to: "手机起的名", now: t0.addingTimeInterval(1))
        _ = try mac.library.setStarred(id: m.id, true, now: t0.addingTimeInterval(2))
        try settle(phone, mac, now: t0.addingTimeInterval(3))

        // Each device keeps its own row, one recording each, with both edits.
        for (device, own) in [(phone, p.id), (mac, m.id)] {
            let rows = try device.library.recordings()
            #expect(rows.map(\.id) == [own])
            #expect(rows.first?.title == "手机起的名")
            #expect(rows.first?.isStarred == true)
            #expect(rows.first?.hasAudio == true)
        }
        // iCloud ends with one live recording record.
        let keep = p.id.uuidString.lowercased() < m.id.uuidString.lowercased() ? p.id : m.id
        for device in [phone, mac] {
            let live = try device.sync.state.entries().map(\.record.name).filter { $0.type == .recording }
            #expect(live == [.recording(keep)])
        }
    }

    @Test func copyThatArrivedFirstFoldsIntoTheStoredOne() throws {
        let phone = try Peer(), mac = try Peer()
        let p = try phone.addAudio("card file")
        try settle(phone, mac)
        #expect(try mac.row(p.id)?.isAudioPending == true)

        // The Mac now stores the same audio itself (the same card file copied there).
        let m = try mac.addAudio("card file")
        try settle(phone, mac, now: t0.addingTimeInterval(5))
        let rows = try mac.library.recordings()
        #expect(rows.map(\.id) == [m.id])
        #expect(rows.first?.hasAudio == true)
        #expect(try phone.library.recordings().count == 1)
    }
}

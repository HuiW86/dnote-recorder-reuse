import Foundation
import Library
import Testing

// X38, ADR-018: 说话人管理, samples and the names of a recording's speakers.
struct VoiceprintsTests {
    private func makeLibrary() throws -> (RecordingLibrary, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voice-\(UUID().uuidString)")
        return (RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root)), root)
    }

    private func recording(_ lib: RecordingLibrary) throws -> Recording {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString).m4a")
        try Data("m4a".utf8).write(to: file)
        return try lib.addPhoneRecording(file: file, startedAt: Date(timeIntervalSince1970: 1_800_000_000), durationMs: 60_000)
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func sample(_ person: UUID, _ source: VoiceSource, at seconds: Double, model: String = "m",
                        recordingId: UUID? = nil) -> VoiceprintSample {
        VoiceprintSample(voiceprintId: person, model: model, source: source, embedding: [Float(seconds), -1.5, 0.25],
                         recordingId: recordingId, spans: [0...1_000, 2_000...3_500], speechMs: 2_500,
                         createdAt: now.addingTimeInterval(seconds))
    }

    @Test func othersNeedConsentAndThereIsOneMe() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: VoiceprintError.consentRequired) { try lib.addVoiceprint(name: "王总", isMe: false, consented: false) }
        #expect(throws: VoiceprintError.emptyName) { try lib.addVoiceprint(name: "  ", isMe: true, consented: false) }
        let me = try lib.addVoiceprint(name: " 我 ", isMe: true, consented: false, now: now)
        #expect(me.name == "我")
        #expect(me.consentedAt == nil)
        #expect(throws: VoiceprintError.meExists) { try lib.addVoiceprint(name: "我2", isMe: true, consented: false) }
        let boss = try lib.addVoiceprint(name: "王总", isMe: false, consented: true, now: now)
        #expect(boss.consentedAt == now)
        try lib.addVoiceprint(name: "安娜", isMe: false, consented: true, now: now)
        #expect(try lib.voiceprints().map(\.name) == ["我", "安娜", "王总"])  // 「我」 first
    }

    @Test func samplesRoundTripAndKeepFivePerModel() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let person = try lib.addVoiceprint(name: "安娜", isMe: false, consented: true, now: now).id
        try lib.addVoiceprintSample(sample(person, .card, at: 1))
        for t in 2...5 { try lib.addVoiceprintSample(sample(person, .phone, at: Double(t))) }
        try lib.addVoiceprintSample(sample(person, .card, at: 9, model: "other"))
        #expect(try lib.voiceprintSamples(model: "m").count == 5)

        // A sixth phone sample replaces the oldest phone one, not the only card one.
        try lib.addVoiceprintSample(sample(person, .phone, at: 6))
        let kept = try lib.voiceprintSamples(model: "m")
        #expect(kept.map { $0.embedding[0] } == [1, 3, 4, 5, 6])
        #expect(kept[0].embedding == [1, -1.5, 0.25])
        #expect(kept[0].voiceSource == .card)
        #expect(kept[0].spanRanges == [0...1_000, 2_000...3_500])
        #expect(try lib.voiceprintSamples(model: "other").count == 1)

        #expect(throws: VoiceprintError.notFound) { try lib.addVoiceprintSample(sample(UUID(), .card, at: 1)) }
    }

    /// Renaming a person renames their speakers everywhere; deleting them keeps the names on
    /// transcripts as typed names, drops their suggestions and their samples.
    @Test func renameAndDelete() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let rec = try recording(lib)
        let ana = try lib.addVoiceprint(name: "安娜", isMe: false, consented: true, now: now).id
        try lib.addVoiceprintSample(sample(ana, .phone, at: 1, recordingId: rec.id))
        try lib.replaceRecordingSpeakers(recordingId: rec.id, with: [
            RecordingSpeaker(recordingId: rec.id, speaker: 0, name: "安娜", voiceprintId: ana, match: .auto, similarity: 0.9),
            RecordingSpeaker(recordingId: rec.id, speaker: 1, name: "安娜", voiceprintId: ana, match: .suggested, similarity: 0.6),
        ])
        try lib.renameVoiceprint(id: ana, to: "Anna Li")
        #expect(try lib.recordingSpeakers(recordingId: rec.id).map(\.name) == ["Anna Li", "Anna Li"])
        #expect(try lib.recordingSpeakers(recordingId: rec.id).map(\.shownName) == ["Anna Li", nil])

        try lib.deleteVoiceprint(id: ana)
        let left = try lib.recordingSpeakers(recordingId: rec.id)
        #expect(left == [RecordingSpeaker(recordingId: rec.id, speaker: 0, name: "Anna Li", voiceprintId: nil, match: .named)])
        #expect(try lib.voiceprintSamples(model: "m").isEmpty)
        #expect(try lib.voiceprints().isEmpty)
    }

    @Test func deleteAllLeavesNoVoiceprintData() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["甲", "乙"] {
            let id = try lib.addVoiceprint(name: name, isMe: false, consented: true, now: now).id
            try lib.addVoiceprintSample(sample(id, .card, at: 1))
        }
        try lib.deleteAllVoiceprints()
        #expect(try lib.voiceprints().isEmpty)
        #expect(try lib.voiceprintSamples(model: "m").isEmpty)
    }

    @Test func nameConfirmAndReject() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let rec = try recording(lib)
        let ana = try lib.addVoiceprint(name: "安娜", isMe: false, consented: true, now: now).id
        try lib.replaceRecordingSpeakers(recordingId: rec.id, with: [
            RecordingSpeaker(recordingId: rec.id, speaker: 0, name: "安娜", voiceprintId: ana, match: .suggested, similarity: 0.6),
            RecordingSpeaker(recordingId: rec.id, speaker: 1, name: "安娜", voiceprintId: ana, match: .auto, similarity: 0.9),
        ])
        try lib.confirmSpeaker(recordingId: rec.id, speaker: 0)
        try lib.rejectSpeakerMatch(recordingId: rec.id, speaker: 1)
        #expect(try lib.recordingSpeakers(recordingId: rec.id).map(\.matchKind) == [.confirmed])
        try lib.rejectSpeakerMatch(recordingId: rec.id, speaker: 0)  // confirmed stays
        #expect(try lib.recordingSpeakers(recordingId: rec.id).count == 1)

        try lib.nameSpeaker(recordingId: rec.id, speaker: 2, name: " 客户 ")
        try lib.nameSpeaker(recordingId: rec.id, speaker: 0, name: "", voiceprintId: ana)
        let rows = try lib.recordingSpeakers(recordingId: rec.id)
        #expect(rows.map(\.name) == ["安娜", "客户"])
        #expect(rows.map(\.matchKind) == [.confirmed, .named])
        try lib.nameSpeaker(recordingId: rec.id, speaker: 2, name: "  ")  // back to 「发言人 3」
        #expect(try lib.recordingSpeakers(recordingId: rec.id).map(\.speaker) == [0])
        #expect(throws: VoiceprintError.notFound) {
            try lib.nameSpeaker(recordingId: rec.id, speaker: 3, name: "", voiceprintId: UUID())
        }
    }

    /// A new transcript numbers its speakers afresh (e.g. a cloud engine's labels, #223): the
    /// names given to the old numbers must not land on other voices. The first one keeps rows
    /// written before it (none in practice; the order in tests and demo data).
    @Test func newTranscriptDropsTheOldSpeakerNames() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let rec = try recording(lib)
        func transcript(_ speakers: [Int?], text: String = "句", step: Int = 1_000) -> Transcript {
            Transcript(recordingId: rec.id, engine: "account", language: "zh-CN",
                       segments: speakers.enumerated().map { TranscriptSegment(startMs: $0.offset * step, text: text,
                                                                                speaker: $0.element) },
                       createdAt: now)
        }
        try lib.nameSpeaker(recordingId: rec.id, speaker: 0, name: "客户")
        try lib.saveTranscript(transcript([0, 1]))
        #expect(try lib.recordingSpeakers(recordingId: rec.id).map(\.name) == ["客户"])
        #expect(try lib.transcript(recordingId: rec.id)?.segments.map(\.speaker) == [0, 1])

        // Stored again with the same starts and speakers, or only the words changed: same voices.
        try lib.saveTranscript(transcript([0, 1]))
        #expect(try lib.recordingSpeakers(recordingId: rec.id).map(\.name) == ["客户"])
        #expect(try lib.storeTranscript(transcript([0, 1], text: "改"),
                                        ifStill: try lib.transcript(recordingId: rec.id)) != nil)
        #expect(try lib.recordingSpeakers(recordingId: rec.id).map(\.name) == ["客户"])

        // Same speakers but other line starts, or the speakers gone: the grouping is not the same.
        try lib.saveTranscript(transcript([0, 1], step: 1_500))
        #expect(try lib.recordingSpeakers(recordingId: rec.id).isEmpty)
        try lib.nameSpeaker(recordingId: rec.id, speaker: 0, name: "客户")
        try lib.saveTranscript(transcript([nil, nil], step: 1_500))
        #expect(try lib.recordingSpeakers(recordingId: rec.id).isEmpty)

        // The same lines from another device keep the names; a regrouped text there drops them.
        try lib.saveTranscript(transcript([0, 1]))
        try lib.nameSpeaker(recordingId: rec.id, speaker: 0, name: "客户")
        try lib.replaceTranscriptFromOtherDevice(transcript([0, 1], text: "另一台"))
        #expect(try lib.recordingSpeakers(recordingId: rec.id).map(\.name) == ["客户"])
        try lib.replaceTranscriptFromOtherDevice(transcript([1, 0]))
        #expect(try lib.recordingSpeakers(recordingId: rec.id).isEmpty)
        try lib.nameSpeaker(recordingId: rec.id, speaker: 0, name: "客户")

        try lib.saveTranscript(transcript([1, 0, nil]))
        #expect(try lib.recordingSpeakers(recordingId: rec.id).isEmpty)
        #expect(try lib.transcript(recordingId: rec.id)?.segments.map(\.speaker) == [1, 0, nil])
    }

    /// 「其他录音里同一个人也改」 (X30): never by number or an unconfirmed voice match.
    @Test func renameScopeNeedsAConfirmedIdentity() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try recording(lib), b = try recording(lib), c = try recording(lib), trashed = try recording(lib)
        let ana = try lib.addVoiceprint(name: "安娜", isMe: false, consented: true, now: now).id
        try lib.replaceRecordingSpeakers(recordingId: a.id, with: [
            RecordingSpeaker(recordingId: a.id, speaker: 0, name: "安娜", voiceprintId: ana, match: .confirmed),
            RecordingSpeaker(recordingId: a.id, speaker: 1, name: "安娜", voiceprintId: ana, match: .auto, similarity: 0.9),
            RecordingSpeaker(recordingId: a.id, speaker: 2, name: "客户", voiceprintId: nil, match: .named),
        ])
        try lib.replaceRecordingSpeakers(recordingId: b.id, with: [
            RecordingSpeaker(recordingId: b.id, speaker: 0, name: "安娜", voiceprintId: ana, match: .auto, similarity: 0.8),
            RecordingSpeaker(recordingId: b.id, speaker: 1, name: "安娜", voiceprintId: ana, match: .suggested, similarity: 0.6),
        ])
        try lib.replaceRecordingSpeakers(recordingId: c.id, with: [
            RecordingSpeaker(recordingId: c.id, speaker: 0, name: "安娜", voiceprintId: ana, match: .confirmed),
            RecordingSpeaker(recordingId: c.id, speaker: 2, name: "客户", voiceprintId: nil, match: .named),
            RecordingSpeaker(recordingId: c.id, speaker: 3, name: "客户经理", voiceprintId: nil, match: .named),
        ])
        try lib.replaceRecordingSpeakers(recordingId: trashed.id, with: [
            RecordingSpeaker(recordingId: trashed.id, speaker: 2, name: "客户", voiceprintId: nil, match: .named),
        ])
        try lib.trashRecording(id: trashed.id)

        #expect(try lib.speakerRenameScope(recordingId: a.id, speaker: 0)
            == .person(id: ana, name: "安娜", confirmedRecordings: 1, autoRecordings: 1))
        #expect(try lib.speakerRenameScope(recordingId: a.id, speaker: 1) == .thisRecordingOnly)  // auto: a guess
        #expect(try lib.speakerRenameScope(recordingId: b.id, speaker: 1) == .thisRecordingOnly)  // suggested
        #expect(try lib.speakerRenameScope(recordingId: a.id, speaker: 3) == .thisRecordingOnly)  // bare 「发言人 4」
        // Same typed name only, exact; not the same number, not the trashed one.
        #expect(try lib.speakerRenameScope(recordingId: a.id, speaker: 2)
            == .sameTypedName(name: "客户", candidates: [SpeakerRef(recordingId: c.id, speaker: 2)]))
        #expect(try lib.speakerRenameScope(recordingId: c.id, speaker: 3) == .thisRecordingOnly)
    }

    @Test func renameTypedNameOnlyWhereTicked() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try recording(lib), b = try recording(lib), c = try recording(lib)
        for rec in [a, b, c] {
            try lib.replaceRecordingSpeakers(recordingId: rec.id, with: [
                RecordingSpeaker(recordingId: rec.id, speaker: 1, name: "客户", voiceprintId: nil, match: .named),
            ])
        }
        let changed = try lib.renameSpeaker(recordingId: a.id, speaker: 1, to: " 王总 ", expectedName: "客户",
                                            alsoIn: [SpeakerRef(recordingId: b.id, speaker: 1)])
        #expect(changed == 1)
        #expect(try lib.recordingSpeakers(recordingId: a.id).map(\.name) == ["王总"])
        #expect(try lib.recordingSpeakers(recordingId: b.id).map(\.name) == ["王总"])
        #expect(try lib.recordingSpeakers(recordingId: c.id).map(\.name) == ["客户"])  // not ticked

        // A stale list: the ticked speaker was renamed meanwhile, so it is left alone.
        try lib.nameSpeaker(recordingId: c.id, speaker: 1, name: "李工")
        #expect(try lib.renameSpeaker(recordingId: a.id, speaker: 1, to: "王总监", expectedName: "王总",
                                      alsoIn: [SpeakerRef(recordingId: c.id, speaker: 1)]) == 0)
        #expect(try lib.recordingSpeakers(recordingId: c.id).map(\.name) == ["李工"])
        // This speaker changed meanwhile: nothing is saved anywhere.
        #expect(throws: VoiceprintError.changedMeanwhile) {
            try lib.renameSpeaker(recordingId: a.id, speaker: 1, to: "x", expectedName: "客户",
                                  alsoIn: [SpeakerRef(recordingId: b.id, speaker: 1)])
        }
        #expect(try lib.recordingSpeakers(recordingId: b.id).map(\.name) == ["王总"])
        #expect(throws: VoiceprintError.emptyName) {
            try lib.renameSpeaker(recordingId: a.id, speaker: 1, to: " ", expectedName: "王总监", alsoIn: [])
        }
    }
}

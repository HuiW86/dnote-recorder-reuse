import CloudLibrary
import Foundation
import Testing

// X31, ADR-017: the exchange records iPhone and Mac share through iCloud.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private let rec = UUID(uuidString: "6F1C0A52-3C2B-4E0A-9B44-0D6E1A2B3C4D")!
private let sha = String(repeating: "ab", count: 32)

private func stamp(_ ms: Int64, _ node: String = "phone", _ c: UInt32 = 0) -> Stamp {
    Stamp(millis: ms, counter: c, node: node)
}

private func recording(title: String = "周会", starred: Date? = nil, folder: UUID? = nil) -> ExchangeRecording {
    ExchangeRecording(source: "card", startedAt: t0, durationMs: 60_000, title: title, titleSource: "user",
                      starredAt: starred, folderID: folder, contentKey: try! ContentKey(audioSHA256: sha),
                      audioSHA256: sha, markOffsetsMs: [1_000], createdAt: t0)
}

struct StampTests {
    @Test func ordersByTimeThenCounterThenNode() {
        #expect(stamp(1) < stamp(2))
        #expect(stamp(1, "a", 1) > stamp(1, "z", 0))
        #expect(stamp(1, "mac") < stamp(1, "phone"))
    }

    @Test func clockNeverGoesBack() {
        var clock = HybridClock(node: "phone")
        let a = clock.tick(now: t0)
        let b = clock.tick(now: t0.addingTimeInterval(-60)) // the wall clock stepped back
        let c = clock.tick(now: t0)
        #expect(a < b && b < c)
        #expect(b.millis == a.millis && b.counter == 1)
    }

    @Test func clockPassesWhatItHasSeen() {
        var clock = HybridClock(node: "phone")
        _ = clock.tick(now: t0)
        let remote = stamp(Int64(t0.timeIntervalSince1970 * 1000) + 5_000, "mac", 3) // a Mac whose clock runs ahead
        clock.observe(remote, now: t0)
        #expect(clock.tick(now: t0) > remote)
    }

    @Test func stampsTravelAsShortKeys() throws {
        let data = try JSONEncoder().encode(stamp(5, "n", 2))
        #expect(String(decoding: data, as: UTF8.self).contains("\"t\":5"))
        #expect(try JSONDecoder().decode(Stamp.self, from: data) == stamp(5, "n", 2))
    }
}

struct RecordNameTests {
    @Test func namesRoundTrip() throws {
        let names: [RecordName] = [
            .recording(rec), .transcript(rec), .summary(rec), .chapters(rec), .note(rec), .folder(rec),
            try .audio(sha256: sha), .tombstone(for: .recording(rec)),
        ]
        for name in names {
            #expect(try RecordName(parsing: name.description) == name)
        }
        #expect(RecordName.recording(rec).description == "rec-6f1c0a52-3c2b-4e0a-9b44-0d6e1a2b3c4d")
        #expect(RecordName.summary(rec).recordingID == rec)
        #expect(RecordName.tombstone(for: .note(rec)).target == .note(rec))
    }

    @Test func rejectsNamesThisVersionWouldNotWrite() {
        for bad in ["rec-6F1C0A52-3C2B-4E0A-9B44-0D6E1A2B3C4D", "rec-nope", "audio-xyz", "tomb-tomb-rec-x",
                    "weird-1", "", "tomb-"] {
            #expect(throws: ExchangeError.self) { try RecordName(parsing: bad) }
        }
    }
}

struct ContentKeyTests {
    @Test func cardKeyHoldsOnlyTheHash() throws {
        let key = try ContentKey(cardSNSHA256: sha.uppercased(), fileName: "20261212_093000.opus")
        #expect(key.description == "card:\(sha):20261212_093000.opus")
        #expect(try ContentKey(parsing: key.description) == key)
    }

    @Test func refusesARawSerialNumber() {
        // CLAUDE.md rule 4: a serial number never leaves the device unhashed.
        #expect(throws: ExchangeError.self) { try ContentKey(cardSNSHA256: "DN2208001234", fileName: "a.opus") }
        #expect(throws: ExchangeError.self) { try ContentKey(parsing: "card:DN2208001234:a.opus") }
        #expect(throws: ExchangeError.self) { try ContentKey(parsing: "sha256:\(sha):extra") }
        #expect(throws: ExchangeError.self) { try ContentKey(cardSNSHA256: sha, fileName: "a:b") }
    }
}

struct MergeTests {
    @Test func editsToDifferentFieldsBothSurvive() throws {
        let base = try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1))
        var phone = base
        try phone.write(recording(title: "产品评审"), stamp: stamp(10, "phone"))
        var mac = base
        try mac.write(recording(starred: t0), stamp: stamp(11, "mac"))

        let onPhone = ExchangeRecord.merge(local: phone, remote: mac)
        let onMac = ExchangeRecord.merge(local: mac, remote: phone)
        #expect(onPhone.record == onMac.record)
        let merged = try #require(try onPhone.record.read(ExchangeRecording.self))
        #expect(merged.title == "产品评审")
        #expect(merged.starredAt == t0)
        #expect(onPhone.changesLocal && onPhone.changesRemote)
        #expect(onPhone.overwrittenLocal.isEmpty)
    }

    @Test func laterWriteToTheSameFieldWins() throws {
        let base = try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1))
        var phone = base
        try phone.write(recording(title: "手机上的名字"), stamp: stamp(10, "phone"))
        var mac = base
        try mac.write(recording(title: "Mac 上的名字"), stamp: stamp(20, "mac"))
        let merge = ExchangeRecord.merge(local: phone, remote: mac)
        #expect(try merge.record.read(ExchangeRecording.self)?.title == "Mac 上的名字")
        #expect(merge.overwrittenLocal["title"]?.value == .string("手机上的名字"))
        #expect(merge.changesLocal && !merge.changesRemote)
    }

    @Test func clearingAFieldTravels() throws {
        var a = try ExchangeRecord.make(.recording(rec), recording(starred: t0, folder: rec), stamp: stamp(1))
        let b = a
        try a.write(recording(starred: nil, folder: nil), stamp: stamp(5))
        #expect(a.fields["starredAt"]?.value == .null)
        let merged = ExchangeRecord.merge(local: b, remote: a).record
        let r = try #require(try merged.read(ExchangeRecording.self))
        #expect(r.starredAt == nil && r.folderID == nil)
    }

    @Test func unchangedSaveWritesNothing() throws {
        var a = try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1))
        #expect(try a.write(recording(), stamp: stamp(9)) == false)
        #expect(a.lastStamp == stamp(1))
    }

    @Test func mergeIsOrderFreeAndIdempotent() throws {
        let base = try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1))
        var x = base, y = base, z = base
        try x.write(recording(title: "x"), stamp: stamp(3, "x"))
        try y.write(recording(title: "y", starred: t0), stamp: stamp(4, "y"))
        try z.write(recording(folder: rec), stamp: stamp(2, "z"))
        func m(_ a: ExchangeRecord, _ b: ExchangeRecord) -> ExchangeRecord { ExchangeRecord.merge(local: a, remote: b).record }
        let r1 = m(m(x, y), z), r2 = m(x, m(y, z)), r3 = m(m(z, y), x)
        #expect(r1 == r2 && r2 == r3)
        #expect(m(r1, r1) == r1)
        #expect(!ExchangeRecord.merge(local: r1, remote: r1).changesLocal)
    }

    @Test func unknownFieldsFromANewerVersionAreKept() throws {
        var newer = try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1))
        newer.schema = 2
        newer.write(["mood": .string("calm")], stamp: stamp(2, "mac"))
        var mine = try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1))
        mine = ExchangeRecord.merge(local: mine, remote: newer).record
        try mine.write(recording(title: "改名"), stamp: stamp(3))
        let back = try ExchangeRecord(decoding: mine.encoded())
        #expect(back.schema == 2)
        #expect(back.fields["mood"]?.value == .string("calm"))
        #expect(try back.read(ExchangeRecording.self)?.title == "改名")
    }

    @Test func halfArrivedRecordReadsAsNil() throws {
        var partial = ExchangeRecord(name: .recording(rec))
        partial.write(["title": .string("只有名字")], stamp: stamp(1))
        #expect(try partial.read(ExchangeRecording.self) == nil)
    }

    @Test func readingTheWrongTypeThrows() throws {
        let r = try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1))
        #expect(throws: ExchangeError.self) { try r.read(ExchangeSummary.self) }
        var s = ExchangeRecord(name: .summary(rec))
        #expect(throws: ExchangeError.self) { try s.write(recording(), stamp: stamp(1)) }
    }
}

struct DocumentTests {
    private func summary(_ title: String, todos: [String]) -> ExchangeSummary {
        ExchangeSummary(scene: "meeting", title: title, summary: "概要", sections: [.init(heading: "结论", items: ["上线"])],
                        todos: todos.map { ExchangeTodo(text: $0) }, model: "m", createdAt: t0)
    }

    @Test func summariesNeverMix() throws {
        // Two devices generate at the same time: one whole summary wins, never title from one and
        // todos from the other.
        let a = try ExchangeRecord.make(.summary(rec), summary("手机版", todos: ["甲"]), stamp: stamp(10, "phone"))
        let b = try ExchangeRecord.make(.summary(rec), summary("Mac 版", todos: ["乙", "丙"]), stamp: stamp(10, "mac"))
        let merged = try #require(try ExchangeRecord.merge(local: a, remote: b).record.read(ExchangeSummary.self))
        #expect(merged == summary("手机版", todos: ["甲"])) // same millisecond: "phone" > "mac"
        #expect(a.fields.keys.sorted() == ["doc"])
    }

    @Test func editedTranscriptKeepsTheLosingVersion() throws {
        let original = ExchangeTranscript(segments: [.init(startMs: 0, text: "大家好", speaker: 0)], speakerNames: ["主持人"],
                                          engine: "apple", language: "zh-CN", createdAt: t0)
        var edited = original
        edited.segments[0].text = "大家好，开始吧"
        edited.editedAt = t0
        let mine = try ExchangeRecord.make(.transcript(rec), edited, stamp: stamp(5, "phone"))
        var theirs = original
        theirs.segments[0].text = "各位好"
        let remote = try ExchangeRecord.make(.transcript(rec), theirs, stamp: stamp(6, "mac"))
        let merge = ExchangeRecord.merge(local: mine, remote: remote)
        #expect(try merge.record.read(ExchangeTranscript.self)?.segments[0].text == "各位好")
        #expect(merge.overwrittenLocal["doc"] != nil)
    }

    @Test func everyContentTypeRoundTripsThroughTheWire() throws {
        let note = ExchangeNote(recordingID: rec, offsetMs: 3_000, text: "白板", photoSHA256: sha, createdAt: t0)
        let records = [
            try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1)),
            try ExchangeRecord.make(.audio(sha256: sha), ExchangeAudio(format: "ogg", size: 12_345, durationMs: 60_000), stamp: stamp(1)),
            try ExchangeRecord.make(.summary(rec), summary("t", todos: []), stamp: stamp(1)),
            try ExchangeRecord.make(.chapters(rec), ExchangeChapters(chapters: [.init(segmentIndex: 0, startMs: 0, title: "开场", summary: "寒暄")],
                                                                     transcriptGeneration: 1, model: "m", createdAt: t0), stamp: stamp(1)),
            try ExchangeRecord.make(.note(rec), note, stamp: stamp(1)),
            try ExchangeRecord.make(.folder(rec), ExchangeFolder(name: "客户", createdAt: t0), stamp: stamp(1)),
            try ExchangeRecord.make(.tombstone(for: .recording(rec)), ExchangeTombstone(deletedAt: t0, mergedInto: rec), stamp: stamp(1)),
        ]
        for r in records {
            #expect(try ExchangeRecord(decoding: r.encoded()) == r)
        }
        #expect(try records[4].read(ExchangeNote.self) == note)
        #expect(try records[6].read(ExchangeTombstone.self)?.isExpired(now: t0.addingTimeInterval(31 * 86_400)) == true)
        #expect(try records[6].read(ExchangeTombstone.self)?.isExpired(now: t0.addingTimeInterval(29 * 86_400)) == false)
    }

    @Test func datesTravelAsMilliseconds() throws {
        let r = try ExchangeRecord.make(.recording(rec), recording(), stamp: stamp(1))
        #expect(r.fields["startedAt"]?.value == .int(1_800_000_000_000))
    }
}

struct DuplicateTests {
    private let low = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    private let high = UUID(uuidString: "FFFFFFFF-0000-4000-8000-000000000001")!

    @Test func sameCardFileCopiedTwiceFoldsIntoTheSmallestID() throws {
        let key = try ContentKey(cardSNSHA256: sha, fileName: "a.opus")
        let folds = Duplicates.folds([high: key, low: key, rec: try ContentKey(audioSHA256: sha), UUID(): nil])
        #expect(folds == [.init(keep: low, drop: [high])])
    }

    @Test func foldKeepsWritesFromBoth() throws {
        var kept = try ExchangeRecord.make(.recording(low), recording(), stamp: stamp(1, "phone"))
        try kept.write(recording(title: "手机改的名"), stamp: stamp(5, "phone"))
        var dropped = try ExchangeRecord.make(.recording(high), recording(), stamp: stamp(2, "mac"))
        try dropped.write(recording(starred: t0), stamp: stamp(6, "mac"))
        let folded = try #require(try Duplicates.fold(dropped, into: kept).read(ExchangeRecording.self))
        #expect(folded.title == "手机改的名")
        #expect(folded.starredAt == t0)
    }

    @Test func adoptsTheNewerDocument() throws {
        let tx = ExchangeTranscript(segments: [.init(startMs: 0, text: "x")], engine: "e", language: "zh", createdAt: t0)
        let fromDropped = try ExchangeRecord.make(.transcript(high), tx, stamp: stamp(9, "mac"))
        let moved = try #require(Duplicates.adopt(fromDropped, into: low, over: nil))
        #expect(moved.name == .transcript(low))
        let newer = try ExchangeRecord.make(.transcript(low), tx, stamp: stamp(20, "phone"))
        #expect(Duplicates.adopt(fromDropped, into: low, over: newer) == nil)
    }
}

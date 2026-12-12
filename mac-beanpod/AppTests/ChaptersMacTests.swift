import Foundation
import MeetingDocuments
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X27 on the Mac (#237): chapters read with the iPhone's rules, tied to times,
/// stored, marked stale after the transcript changes, and exported.
struct ChaptersMacTests {
    private func recording() -> RevivePodApp.Recording {
        var r = RevivePodApp.Recording(id: 7, size: 1, date: nil, duration: 900)
        r.title = "周会"
        r.summary = "定了排期。"
        r.segments = [Segment(start: 0, text: "开会。"), Segment(start: 65, text: "说排期。"), Segment(start: 400, text: "散会。")]
        return r
    }

    @Test func draftsBecomeChaptersAtTheirLinesTimes() {
        let r = recording()
        let reply = #"{"chapters": [{"start": 2, "title": "排期", "summary": "周三上线。"}, {"start": 1, "title": "开场"}]}"#
        let chapters = Chapters.make(ChapterRules.parse(reply, lineCount: r.segments.count), segments: r.segments)
        #expect(chapters == [Chapter(start: 0, title: "开场", summary: ""), Chapter(start: 65, title: "排期", summary: "周三上线。")])
    }

    @Test func chaptersGoStaleWhenTheTranscriptChangesAndSurviveSaving() throws {
        var r = recording()
        r.chapters = [Chapter(start: 0, title: "开场", summary: "")]
        r.chaptersFor = Chapters.fingerprint(r.segments)
        #expect(r.currentChapters.count == 1)
        #expect(!r.chaptersAreStale)

        let decoded = try JSONDecoder().decode(RevivePodApp.Recording.self, from: JSONEncoder().encode(r))
        #expect(decoded.currentChapters == r.chapters)

        r.segments[1].clean = "说排期"   // polishing keeps the chapters
        #expect(r.currentChapters.count == 1)
        r.segments[1].text = "说发布。"
        #expect(r.currentChapters.isEmpty)
        #expect(r.chaptersAreStale)
    }

    @Test func fingerprintSeesWhereLinesBreak() {
        let a = [Segment(start: 0, text: "ab"), Segment(start: 1, text: "c")]
        let b = [Segment(start: 0, text: "a"), Segment(start: 1, text: "bc")]
        #expect(Chapters.fingerprint(a) != Chapters.fingerprint(b))
        #expect(Chapters.fingerprint(a) == Chapters.fingerprint(a))
    }

    @Test func onlyLongRecordingsGetChaptersOnTheirOwn() {
        var r = recording()
        #expect(Chapters.makesAutomatically(r))
        r.duration = 300
        #expect(!Chapters.makesAutomatically(r))
    }

    @Test func exportsCarryTheChapters() {
        var r = recording()
        r.chapters = [Chapter(start: 0, title: "开场", summary: ""), Chapter(start: 65, title: "排期", summary: "周三上线。")]
        r.chaptersFor = Chapters.fingerprint(r.segments)
        #expect(r.notesExportBody.contains("章节\n0:00  开场\n1:05  排期：周三上线。"))
    }
}

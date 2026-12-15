import Foundation
import Testing
@testable import RevivePodApp

@MainActor
struct NoteSourcesTests {
    private let point = "小星确认周五交付样件。"

    private func fixture() -> Recording {
        var r = Recording(id: 277, size: 0, date: nil, duration: 90)
        r.segments = [Segment(start: 0, text: "小星确认周一检查样件。"), Segment(start: 32, text: point)]
        r.transcript = r.segments.map(\.text).joined(separator: "\n")
        r.chapters = [Chapter(start: 32, title: "交付", summary: "")]
        r.chaptersFor = Chapters.fingerprint(r.segments)
        return r
    }

    @Test func originalAndChapterAreScopedToOneRecord() throws {
        var r = fixture()
        r.sections = [NoteSection(heading: "计划", items: [], subsections: [
            NoteSection(heading: "排程", items: [], subsections: [
                NoteSection(heading: "样件", items: ["**小星**确认周五交付样件。"]),
            ]),
        ])]
        let sources = NoteSources(r)
        let item = try #require(r.sections.first?.subsections.first?.subsections.first?.items.first)
        let hit = try #require(sources.hit(for: item))
        #expect(hit.line == 1)
        #expect(sources.lines[hit.line] == point)
        #expect(hit.passage.recordingID == r.id)
        #expect(hit.passage.start == 32)
        #expect(hit.chapter == "交付")
        #expect(r.meetingTree == r.meetingNotes.sections)
        #expect(sources.hit(for: "小星") == nil)
        #expect(sources.hit(for: "确认周五交付样件。") == nil)
        #expect(sources.hit(for: "小星确认周五检查样件。") == nil)
    }

    @Test func ambiguityAndEditsFailClosed() {
        var r = fixture()
        r.segments[0].text = " " + point
        #expect(NoteSources(r).hit(for: point) == nil)
        r.transcript = r.segments.map(\.text).joined(separator: "\n")
        #expect(NoteSources(r).hit(for: point) == nil)
        r = fixture()
        r.segments[1].text = "改为下月交付样件。"
        r.transcript = r.segments.map(\.text).joined(separator: "\n")
        #expect(NoteSources(r).hit(for: point) == nil)
        #expect(NoteSources(r).hit(for: r.segments[1].text)?.chapter == nil)
    }

    @Test func oldAndTextOnlyNeverInventPlayback() throws {
        var r = fixture()
        r.textOnly = true
        let hit = try #require(NoteSources(r).hit(for: point))
        #expect(hit.passage.start == nil)
        #expect(hit.chapter == nil)
        r.segments = []
        r.textOnly = false
        #expect(NoteSources(r).hit(for: point)?.passage.start == nil)
        r.transcript = nil
        #expect(NoteSources(r).hit(for: point) == nil)
    }
}

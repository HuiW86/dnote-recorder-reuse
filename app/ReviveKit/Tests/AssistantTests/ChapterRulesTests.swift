import Foundation
import MeetingDocuments
import Testing

/// 章节速览 (features.md X27, #237): the rules the iPhone and the Mac share.
struct ChapterRulesTests {
    @Test func readsDraftsByLineWithoutTimes() {
        let reply = #"<think>先想想</think>{"chapters": [{"start": 3, "title": "排期", "summary": "周三。"}, {"start": 1, "title": "开场"}]}"#
        let drafts = ChapterRules.parse(reply, lineCount: 5)
        #expect(drafts == [ChapterRules.Draft(line: 0, title: "开场", summary: ""),
                           ChapterRules.Draft(line: 2, title: "排期", summary: "周三。")])
    }

    @Test func firstChapterMovesToTheTop() {
        let drafts = ChapterRules.parse(#"{"chapters": [{"start": 4, "title": "中段"}]}"#, lineCount: 5)
        #expect(drafts.map(\.line) == [0])
    }

    @Test func emptyTranscriptsAreNotSent() {
        #expect(!ChapterRules.hasText(["", "  \n"]))
        #expect(ChapterRules.hasText(["", "开会。"]))
        #expect(ChapterRules.parse(#"{"chapters": [{"start": 1, "title": "t"}]}"#, lineCount: 0).isEmpty)
    }
}

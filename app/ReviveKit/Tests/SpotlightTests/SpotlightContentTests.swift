import Foundation
import Testing
@testable import Spotlight

/// features.md X36 (T-M4-24): what goes into the system index for a recording.
@Suite struct SpotlightContentTests {
    let started = Date(timeIntervalSince1970: 1_765_500_000)

    private func recording(lines: [SpotlightRecording.Line] = [], synopsis: String? = "定了发布时间") -> SpotlightRecording {
        SpotlightRecording(id: "A1", title: " 产品评审 ", startedAt: started, durationSeconds: 3600, synopsis: synopsis,
                           summaryLines: ["结论", "下周三发布"], keywords: ["客户", "", "客户", "张三"], lines: lines)
    }

    @Test func recordingEntryHoldsTitleAndSummaryButNotTheTranscript() {
        let entries = SpotlightContent.entries(for: recording(lines: [.init(startMs: 0, text: "我们开始吧")]))
        let first = entries[0]
        #expect(first.identifier == "A1")
        #expect(first.domain == "A1")
        #expect(first.title == "产品评审")
        #expect(first.summary == "定了发布时间")
        #expect(first.text.contains("下周三发布"))
        #expect(!first.text.contains("我们开始吧"))
        #expect(first.keywords == ["客户", "张三"])
        #expect(first.startMs == nil)
        #expect(first.date == started)
    }

    @Test func withoutASummaryTheFirstWordsAreShown() {
        let entries = SpotlightContent.entries(for: recording(lines: [.init(startMs: 0, text: "你好"), .init(startMs: 900, text: "开始")],
                                                              synopsis: nil))
        #expect(entries[0].summary == "你好 开始")
    }

    @Test func transcriptIsCutIntoPassagesThatOpenAtTheirFirstLine() {
        let long = String(repeating: "字", count: 150)
        let lines: [SpotlightRecording.Line] = [
            .init(startMs: 0, text: long), .init(startMs: 5_000, text: long),
            .init(startMs: 10_000, text: "  "), .init(startMs: 65_000, text: "最后一句"),
        ]
        let passages = Array(SpotlightContent.entries(for: recording(lines: lines)).dropFirst())
        #expect(passages.count == 2)
        #expect(passages[0].identifier == "A1@0")
        #expect(passages[0].text == long + " " + long)
        #expect(passages[1].identifier == "A1@65000")
        #expect(passages[1].title == "产品评审 · 1:05")
        #expect(passages[1].text == "最后一句")
        #expect(passages.allSatisfy { $0.domain == "A1" })
        #expect(passages[0].summary.count == SpotlightContent.summaryCharacters)
        #expect(passages[0].summary.hasSuffix("…"))
    }

    @Test func identifiersRoundTrip() {
        let whole = SpotlightContent.parse("A1")
        #expect(whole?.recording == "A1" && whole?.startMs == nil)
        let passage = SpotlightContent.parse(SpotlightContent.identifier(recording: "A1", startMs: 65_000))
        #expect(passage?.recording == "A1" && passage?.startMs == 65_000)
        #expect(SpotlightContent.parse("1700000000@12")?.startMs == 12)
        #expect(SpotlightContent.parse("") == nil)
        #expect(SpotlightContent.parse("A1@x") == nil)
        #expect(SpotlightContent.parse("A1@-5") == nil)
        #expect(SpotlightContent.parse("A1@2@3") == nil)
    }

    @Test func digestChangesWithAnythingShownOrSearched() {
        let base = recording(lines: [.init(startMs: 0, text: "你好")])
        #expect(SpotlightContent.digest(base) == SpotlightContent.digest(base))
        var renamed = base
        renamed.title = "新名字"
        var edited = base
        edited.lines[0].text = "您好"
        var retagged = base
        retagged.keywords = ["客户"]
        for changed in [renamed, edited, retagged] {
            #expect(SpotlightContent.digest(changed) != SpotlightContent.digest(base))
        }
    }

    @Test func clockReadsHoursOnlyWhenNeeded() {
        #expect(SpotlightContent.clock(ms: 65_000) == "1:05")
        #expect(SpotlightContent.clock(ms: 3_725_000) == "1:02:05")
    }
}

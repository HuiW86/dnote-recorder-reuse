import Foundation
import Spotlight
import Testing
@testable import RevivePodApp

/// features.md X36 (T-M4-24) on the Mac: a beanpod recording as Spotlight sees it.
@Test func beanpodRecordingGoesToSpotlightWithItsText() {
    var r = RevivePodApp.Recording(id: 1_700_000_000, size: 1, date: Date(timeIntervalSince1970: 1_700_000_000), duration: 90)
    r.title = "周会"
    r.summary = "定了发布时间"
    r.sections = [NoteSection(heading: "结论", items: ["下周三发布"])]
    r.todos = [Todo(text: "发邮件")]
    r.tags = ["发布"]
    r.people = ["张三"]
    r.segments = [Segment(start: 1.5, text: "嗯我们开始", clean: "我们开始")]

    let entry = SpotlightBridge.entry(r)
    #expect(entry.id == "1700000000")
    #expect(entry.title == "周会")
    #expect(entry.synopsis == "定了发布时间")
    #expect(entry.summaryLines == ["结论", "下周三发布", "发邮件"])
    #expect(entry.keywords == ["发布", "张三"])
    #expect(entry.lines == [SpotlightRecording.Line(startMs: 1500, text: "我们开始")])
    #expect(SpotlightContent.parse(SpotlightContent.entries(for: entry)[1].identifier)?.startMs == 1500)
}

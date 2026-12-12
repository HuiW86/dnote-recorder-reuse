import Foundation
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X33 (T-M4-29): the points so far while recording.
struct LivePointsTests {
    @Test func dueOnlyAfterTheIntervalAndEnoughNewWords() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(LivePoints.isDue(now: t0, last: nil, characters: 150, charactersAtLast: 0))
        #expect(!LivePoints.isDue(now: t0, last: nil, characters: 100, charactersAtLast: 0))
        #expect(!LivePoints.isDue(now: t0.addingTimeInterval(60), last: t0, characters: 600, charactersAtLast: 150))
        #expect(LivePoints.isDue(now: t0.addingTimeInterval(200), last: t0, characters: 600, charactersAtLast: 150))
        #expect(!LivePoints.isDue(now: t0.addingTimeInterval(600), last: t0, characters: 200, charactersAtLast: 150))
    }

    @Test func materialKeepsTheNewestTextAndThePreviousPoints() {
        let segments = (0..<400).map { Segment(start: TimeInterval($0 * 10), text: "第\($0)句" + String(repeating: "话", count: 30)) }
        let text = LivePoints.material(segments, previous: ["定了预算"])
        #expect(text.hasPrefix("上一次的要点：\n- 定了预算\n\n文字稿：\n"))
        #expect(text.contains("第399句"))
        #expect(!text.contains("[00:00] 第0句"))
        #expect(text.count <= LivePoints.materialLimit + 200)
    }

    @Test func parsesTheBulletLines() {
        #expect(LivePoints.parse("好的：\n- 预算十万\n• 周三上线\n其他\n- ") == ["预算十万", "周三上线"])
        #expect(LivePoints.parse("- 还没有要点").isEmpty)
        #expect(LivePoints.parse((1...9).map { "- 第\($0)条" }.joined(separator: "\n")).count == LivePoints.maxPoints)
    }
}

import Foundation
import Testing
@testable import RevivePodApp

/// X23 hotwords in mac-beanpod's engines (test-spec.md T-M2-55; ADR-015 item 9).
struct HotwordTests {
    @Test func cloudPromptSkipsMiMoAndEmptyGlossaries() {
        #expect(CloudASR.prompt(["林晓", "聚合平台"], baseURL: "https://api.openai.com/v1") == "林晓、聚合平台")
        #expect(CloudASR.prompt(["林晓"], baseURL: "https://api.xiaomimimo.com/v1") == nil)
        #expect(CloudASR.prompt([], baseURL: "https://api.openai.com/v1") == nil)
    }

    @Test func onlyFieldRejectionsAreRetried() {
        #expect(CloudASR.rejects(400) && CloudASR.rejects(422))
        #expect(!CloudASR.rejects(401) && !CloudASR.rejects(403) && !CloudASR.rejects(429) && !CloudASR.rejects(500))
    }

    /// Off (no context): the request has only the user's audio, as before; on: a system message first.
    @Test func qwenContextGoesInASystemMessage() throws {
        let plain = QwenASR.body(Data([1]), context: nil)["messages"] as? [[String: Any]]
        #expect(plain?.count == 1 && plain?.first?["role"] as? String == "user")
        #expect((QwenASR.body(Data([1]), context: "")["messages"] as? [[String: Any]])?.count == 1)
        let hinted = try #require(QwenASR.body(Data([1]), context: "林晓、聚合平台")["messages"] as? [[String: Any]])
        #expect(hinted.map { $0["role"] as? String } == ["system", "user"])
        #expect(hinted.first?["content"] as? String == "林晓、聚合平台")
    }
}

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
        for code in [401, 403, 404, 408, 413, 429, 500] { #expect(!CloudASR.rejects(code), "\(code)") }
    }

    /// One batch against a service that answers with `codes` in turn (200 when none is left);
    /// returns every (rich, prompt) it was sent and the state left for the next batch.
    nonisolated private func upload(_ codes: [Int], prompt start: String?) async -> (tries: [String], prompt: String?, plain: Bool, failed: Bool) {
        var codes = codes, tries: [String] = [], prompt = start, plain = false, failed = false
        do {
            _ = try await CloudASR.send(prompt: &prompt, plain: &plain) { rich, prompt in
                tries.append("\(rich ? "rich" : "plain")+\(prompt ?? "-")")
                let code = codes.isEmpty ? 200 : codes.removeFirst()
                if code != 200 { throw CloudASRError.http(code, "no") }
                return 0
            }
        } catch { failed = true }
        return (tries, prompt, plain, failed)
    }

    /// A wrong address, a timeout or a file too large is not about the prompt: the batch is uploaded once.
    @Test(arguments: [401, 403, 404, 408, 413, 429, 500])
    func otherFailuresAreUploadedOnce(code: Int) async {
        let r = await upload([code], prompt: "林晓")
        #expect(r.failed && r.tries == ["rich+林晓"])
        let bare = await upload([code], prompt: nil)
        #expect(bare.failed && bare.tries == ["rich+-"])
    }

    @Test func refusedPromptIsDroppedOnceThenThePlainRequest() async {
        let dropped = await upload([400], prompt: "林晓")
        #expect(!dropped.failed && dropped.tries == ["rich+林晓", "rich+-"] && dropped.prompt == nil && !dropped.plain)
        let all = await upload([422, 422, 422], prompt: "林晓")
        #expect(all.failed && all.tries == ["rich+林晓", "rich+-", "plain+-"] && all.plain)
        let before = await upload([400], prompt: nil)   // no hotwords: the fallback of before X23
        #expect(!before.failed && before.tries == ["rich+-", "plain+-"])
    }

    /// A trailing root dot or upper case is still MiMo, which gets no hotwords and its own endpoint.
    @Test func miMoHostIsNormalized() {
        for url in ["https://api.xiaomimimo.com./v1", "https://API.XiaomiMiMo.com../v1", " https://xiaomimimo.com./v1 "] {
            #expect(CloudASR.isMiMo(url), "\(url)")
            #expect(CloudASR.prompt(["林晓"], baseURL: url) == nil, "\(url)")
        }
        #expect(!CloudASR.isMiMo("https://notxiaomimimo.com./v1"))
    }

    /// The experiment switch covers whole recordings, dictation and live captions alike: all three
    /// take `AppSettings.qwenContext`, and `QwenASR.transcribe` has no default for it.
    @Test func qwenContextFollowsTheSwitch() {
        #expect(AppSettings.qwenContext(enabled: false, hotwords: ["林晓"]) == nil)
        #expect(AppSettings.qwenContext(enabled: true, hotwords: []) == nil)
        #expect(AppSettings.qwenContext(enabled: true, hotwords: ["林晓", "聚合平台"]) == "林晓、聚合平台")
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

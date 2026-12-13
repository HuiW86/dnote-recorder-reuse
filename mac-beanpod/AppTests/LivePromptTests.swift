import Foundation
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X33 (T-M4-29): the summary made after a recording ends gets exactly the same
/// prompt, byte for byte, whether 边录边总结 ran during the recording or was off.
@MainActor
struct LivePromptTests {
    /// The formal summary prompt for one recording through the production entry points:
    /// `BeanStore.summaryInput` (what `process` summarizes from) and `Analyzer.finalPrompt`
    /// (the last request `Analyzer.analyze` sends; the transcript is under the chunking threshold).
    private func formalPrompt(_ store: BeanStore, _ r: Recording) -> (system: String, user: String) {
        let input = store.summaryInput(r, template: nil, candidates: [])
        let prompt = Analyzer.finalPrompt(transcript: input.transcript, material: input.transcript, duration: r.duration,
                                          profession: input.profession, fixedScene: input.fixedScene,
                                          template: input.template, candidates: input.candidates, detail: input.detail)
        return (prompt.plan.system, prompt.user)
    }

    private func recording() -> Recording {
        var r = Recording(id: 7, size: 4096, date: Date(timeIntervalSince1970: 1_800_000_000), duration: 612)
        r.segments = [
            Segment(start: 0, text: "我们先对一下预算。"),
            Segment(start: 4, text: "预算定在十万，周三上线。"),
            Segment(start: 9, text: "市场部周一前给试点名单。"),
        ]
        r.transcript = r.segments.map(\.text).joined(separator: "\n")
        r.marks = [5]
        return r
    }

    /// What a recording with 边录边总结 on leaves in the store: stage text, points and their clock.
    private func fillLiveState(_ store: BeanStore) {
        store.liveSegments = [
            Segment(start: 0, text: "实时识别的第一句（有错字）", speaker: LiveMix.me),
            Segment(start: 4, text: "实时识别的第二句", speaker: LiveMix.other),
        ]
        store.livePoints = LivePoints.parse("- 舞台要点：预算十万\n- 舞台要点：周三上线")
        store.livePointsAt = Date(timeIntervalSince1970: 1_800_000_300)
        store.livePointsCharacters = LivePoints.characters(store.liveSegments)
    }

    @Test func formalPromptIsByteForByteTheSameWithLivePointsOnOrOff() {
        let key = "livePoints"
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let r = recording()

        let off = BeanStore(forTesting: true)
        off.settings.livePoints = false
        off.recordings = [r]
        let without = formalPrompt(off, r)

        let on = BeanStore(forTesting: true)
        on.settings.livePoints = true
        on.recordings = [r]
        fillLiveState(on)
        let with = formalPrompt(on, r)

        #expect(Array(with.system.utf8) == Array(without.system.utf8))
        #expect(Array(with.user.utf8) == Array(without.user.utf8))
        // The prompt is the real one: the recording's own transcript and its marked sentence are in it.
        #expect(with.user.contains("文字稿：\n我们先对一下预算。"))
        #expect(with.user.contains("【录音时用户特意标记为重点的句子，整理纪要时务必保留并优先体现】\n- 预算定在十万，周三上线。"))
        // Nothing from the stage reaches the formal prompt.
        for text in [with.system, with.user] {
            #expect(!text.contains("舞台要点"))
            #expect(!text.contains("实时识别"))
            #expect(!text.contains("上一次的要点"))
            #expect(!text.contains("到目前为止的要点"))
            #expect(!text.contains(LivePoints.systemPrompt))
            #expect(!text.contains("暂定"))
        }
    }

    /// With no template the system prompt is `Analyzer.systemPrompt` itself, nothing appended,
    /// for every scene choice and level of detail.
    @Test func formalSystemPromptIsTheAnalyzerPromptUnchanged() {
        for depth in [SummaryDetail.Depth.concise, .standard, .detailed] {
            for scene in [nil, Scene.meeting] {
                let plan = Analyzer.templatePlan(profession: .general, fixedScene: scene, template: nil,
                                                 candidates: [], depth: depth)
                let base = Analyzer.systemPrompt(profession: .general, fixedScene: scene, depth: depth)
                #expect(Array(plan.system.utf8) == Array(base.utf8))
                #expect(!plan.system.contains(LivePoints.systemPrompt))
            }
        }
    }

    /// Marked sentences come from the recording's own transcript, never from the stage's live text.
    @Test func markedSentencesIgnoreTheLiveText() {
        let r = recording()
        let store = BeanStore(forTesting: true)
        let before = BeanStore.markedSentences(r)
        fillLiveState(store)
        #expect(BeanStore.markedSentences(r) == before)
        #expect(before == ["预算定在十万，周三上线。"])
    }
}

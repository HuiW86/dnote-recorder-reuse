import Foundation
import Glossary
import Testing
@testable import Assistant

/// The summary prompts, byte for byte, as Fixtures/prompts holds them. The backend sends the same
/// prompts and checks the same files (backend/tests/test_summaries.py), so the app and the server
/// cannot drift apart unnoticed (ADR-009: one source of prompts). After changing a prompt here,
/// port it to backend/revive_api/summaries.py and run backend/scripts/make_prompt_fixtures.py.
struct PromptFixtureTests {
    private static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/prompts")

    private func fixture(_ name: String) throws -> String {
        try String(contentsOf: Self.folder.appendingPathComponent(name), encoding: .utf8)
    }

    @Test func systemPromptsMatch() throws {
        #expect(Summarizer.systemPrompt(fixedScene: nil) == (try fixture("system-auto.txt")))
        #expect(Summarizer.systemPrompt(fixedScene: .meeting) == (try fixture("system-meeting.txt")))
        #expect(Summarizer.systemPrompt(fixedScene: nil, profession: " 律师 ")
            == (try fixture("system-auto-profession.txt")))
        #expect(Summarizer.systemPrompt(fixedScene: nil, depth: .concise) == (try fixture("system-concise.txt")))
        #expect(Summarizer.systemPrompt(fixedScene: nil, depth: .detailed) == (try fixture("system-detailed.txt")))
        #expect(Summarizer.systemPrompt(fixedScene: .meeting, profession: "产品经理", depth: .detailed)
            == (try fixture("system-meeting-detailed-profession.txt")))
    }

    @Test func requestPartsMatch() throws {
        #expect(Summarizer.chunkPrompt(index: 2) == (try fixture("chunk-2.txt")))
        #expect(Summarizer.chunkNotes(["第一段的要点", "第二段的要点"]) == (try fixture("chunk-notes.txt")))
        #expect(Summarizer.userMessage(material: "第一句。\n第二句。", durationMs: 3_900_000)
            == (try fixture("user-65min.txt")))
        #expect(Summarizer.retitlePrompt == (try fixture("retitle.txt")))
        #expect(Summarizer.retitleMessage(material: "周会\n下周三上线。", current: "2026-11-20 09:30")
            == (try fixture("retitle-user.txt")))
    }

    /// The term-correction prompt and a user message with every escape (TermCorrector; backend
    /// revive_api/term_correction.py). term-correct-cases.json is checked by TermCorrectorTests.
    @Test func termCorrectionMatches() throws {
        #expect(TermCorrector.systemPrompt == (try fixture("term-correct-system.txt")))
        let t0 = Date(timeIntervalSince1970: 0)
        let terms = [GlossaryTerm(canonical: "领英", kind: .term, note: "职场社交平台", source: .manual, createdAt: t0),
                     GlossaryTerm(canonical: "Claude", kind: .term, note: "AI 模型", source: .imported, createdAt: t0)]
        let lines = ["他说\"cloud\"\\很好\t用", "第二行\n换行\u{1}和 \u{E9} e\u{301} 😀", "跟 cloud 聊聊"]
        let spots = [TermSpot(line: 0, start: 3, original: "cloud", candidates: ["Claude"]),
                     TermSpot(line: 2, start: 2, original: "cloud", candidates: ["Claude", "领英"])]
        #expect(TermCorrector.userMessage(lines: lines, spots: spots, terms: terms)
            == (try fixture("term-correct-user.txt")))
    }
}

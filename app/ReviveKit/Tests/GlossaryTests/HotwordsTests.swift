import Foundation
import Testing
@testable import Glossary

// Hotwords for transcription (test-spec.md T-M2-55, the shared choice and cut; ADR-015 item 9).
// Every name is made up.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private func term(_ canonical: String, _ kind: TermKind = .term, hint: Bool = true, confirmed: Int = 0,
                  updated: TimeInterval = 0) -> GlossaryTerm {
    GlossaryTerm(canonical: canonical, kind: kind, source: .manual, asrHint: hint, confirmedCount: confirmed,
                 createdAt: t0, updatedAt: t0.addingTimeInterval(updated))
}

struct HotwordsTests {
    @Test func onlyTermsWithTheHintOn() throws {
        let glossary = try Glossary(terms: [term("聚合平台"), term("回款率", hint: false), term("林晓", .person, hint: false)])
        #expect(glossary.hotwords(.onDevice) == ["聚合平台"])
    }

    @Test func emptyGlossaryOrAllHintsOffGivesNothing() throws {
        #expect(Glossary().hotwords(.onDevice).isEmpty)
        #expect(Glossary().hotwords(.transcriptionPrompt).isEmpty)
        let off = try Glossary(terms: [term("聚合平台", hint: false), term("林晓", .person, hint: false)])
        #expect(off.hotwords(.onDevice).isEmpty)
        #expect(Hotwords.prompt(off.hotwords(.transcriptionPrompt), .transcriptionPrompt) == nil)
        #expect(Hotwords.prompt([], .transcriptionPrompt) == nil)
        #expect(Hotwords.prompt(["  ", "\n"], .transcriptionPrompt) == nil)
    }

    /// People first, then confirmed before never confirmed, then the most recently changed.
    @Test func peopleFirstThenRecentlyConfirmed() throws {
        let glossary = try Glossary(terms: [
            term("旧术语", updated: 10),
            term("新术语", updated: 50),
            term("确认过的旧术语", confirmed: 2, updated: 5),
            term("周岚", .person, updated: 1),
            term("林晓", .person, confirmed: 1, updated: 2),
            term("陈默", .person, confirmed: 3, updated: 9),
        ])
        #expect(glossary.hotwords(.onDevice) == ["陈默", "林晓", "周岚", "确认过的旧术语", "新术语", "旧术语"])
    }

    /// Ties are settled by the canonical form, so the order never depends on load order.
    @Test func orderDoesNotDependOnLoadOrder() throws {
        let terms = [term("Beta"), term("Alpha"), term("甲方"), term("乙方", .person), term("丙方", .person)]
        let one = try Glossary(terms: terms).hotwords(.onDevice)
        let other = try Glossary(terms: terms.reversed()).hotwords(.onDevice)
        #expect(one == other)
        #expect(one == ["丙方", "乙方", "Alpha", "Beta", "甲方"])
    }

    @Test func cutByCount() throws {
        let glossary = try Glossary(terms: (0..<120).map { term("词\($0)", updated: TimeInterval($0)) })
        let words = glossary.hotwords(.onDevice)
        #expect(words.count == 100)
        #expect(words.first == "词119" && words.last == "词20")
        #expect(Hotwords.fit(["a", "b", "c"], HotwordLimits(maxCount: 2)) == ["a", "b"])
        #expect(Hotwords.fit(["a", "b"], HotwordLimits(maxCount: 0)).isEmpty)
    }

    /// The character limit counts separators and never cuts a word: one that does not fit is
    /// left out whole, and shorter ones after it still go in.
    @Test func cutByLengthKeepsWholeWords() {
        let limits = HotwordLimits(maxCount: 10, maxCharacters: 10, separator: "、")
        // 聚合平台(4) + 、林晓(3) = 7; 、供应链金融(6) would be 13; 、AB(3) = 10.
        let words = Hotwords.fit(["聚合平台", "林晓", "供应链金融", "AB", "C"], limits)
        #expect(words == ["聚合平台", "林晓", "AB"])
        #expect(Hotwords.prompt(["聚合平台", "林晓", "供应链金融", "AB", "C"], limits) == "聚合平台、林晓、AB")
        #expect(Hotwords.prompt(["聚合平台", "林晓", "供应链金融", "AB", "C"], limits)!.count <= 10)
        #expect(Hotwords.fit(["一个超过十个字的很长很长的词"], limits).isEmpty)
    }

    @Test func promptStaysUnderTheEngineLimit() throws {
        let glossary = try Glossary(terms: (0..<80).map { term("供应链平台\($0)", updated: TimeInterval($0)) })
        let prompt = try #require(Hotwords.prompt(glossary.hotwords(.transcriptionPrompt), .transcriptionPrompt))
        #expect(prompt.count <= HotwordLimits.transcriptionPrompt.maxCharacters!)
        #expect(prompt.split(separator: "、").allSatisfy { $0.hasPrefix("供应链平台") && $0.count >= 6 })
    }

    @Test func blanksAndRepeatsAreDropped() {
        #expect(Hotwords.fit([" 林晓 ", "林晓", "", "Claude", "claude"], .onDevice) == ["林晓", "Claude", "claude"])
    }
}

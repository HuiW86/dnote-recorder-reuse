import Foundation
import Testing
@testable import Glossary

// Offline recall (test-spec.md T-M2-54): Swift gives the candidates client/glossary_recall.py
// wrote into Fixtures/recall.json, character for character.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

private struct Fixture: Decodable {
    struct Term: Decodable {
        let canonical: String
        let aliases: [String]
        let asrHint: Bool
    }

    struct Case: Decodable {
        let line: String
        let candidates: [RecallCandidate]
    }

    /// Terms built straight from the fixture (no `Glossary` checks): recall must take any list.
    struct Group: Decodable {
        let terms: [Term]
        let cases: [Case]

        var glossaryTerms: [GlossaryTerm] {
            terms.map { t in
                GlossaryTerm(canonical: t.canonical, kind: .term, source: .imported, asrHint: t.asrHint, createdAt: t0,
                             aliases: t.aliases.map { GlossaryAlias(text: $0, source: .imported, createdAt: t0) })
            }
        }
    }

    let groups: [Group]

    static let shared: Fixture = {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/recall.json")
        return try! JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }()
}

struct RecallTests {
    @Test func swiftAndPythonFindTheSameCandidates() {
        let groups = Fixture.shared.groups
        let cases = groups.flatMap(\.cases)
        #expect(groups.count >= 3 && groups[0].cases.count > 150)
        for reason in RecallCandidate.Reason.allCases {
            #expect(cases.contains { $0.candidates.contains { $0.reason == reason } }, "\(reason)")
        }
        for group in groups {
            let terms = group.glossaryTerms
            for c in group.cases {
                #expect(Recall.candidates(in: c.line, terms: terms) == c.candidates, "\(c.line.debugDescription)")
            }
        }
    }

    @Test func textIsComparedAsWrittenNotByCanonicalEquivalence() {
        // k and the Kelvin sign are canonically equivalent in Swift, different terms here.
        let terms = [GlossaryTerm(canonical: "k", kind: .term, source: .manual, createdAt: t0),
                     GlossaryTerm(canonical: "\u{212A}", kind: .term, source: .manual, createdAt: t0)]
        let found = Recall.candidates(in: "😀K", terms: terms)
        #expect(found == [RecallCandidate(start: 1, length: 1, original: "K", canonical: "k", reason: .letterCase,
                                          cost: 1)])
    }

    @Test func homophonesFuzzySoundsAndNearSpellingsAreFound() {
        let terms = [
            GlossaryTerm(canonical: "聚合平台", kind: .term, source: .manual, createdAt: t0),
            GlossaryTerm(canonical: "陶星野", kind: .person, source: .manual, createdAt: t0),
            GlossaryTerm(canonical: "Token", kind: .term, source: .manual, createdAt: t0),
        ]
        let found = Recall.candidates(in: "具和平台找陶新也算 taken 和 token", terms: terms)
        #expect(found.map(\.original) == ["具和平台", "陶新也", "taken", "token"])
        #expect(found.map(\.reason) == [.pinyin, .pinyin, .spelling, .letterCase])
        // The right forms are no candidates.
        #expect(Recall.candidates(in: "聚合平台找陶星野算 Token", terms: terms).isEmpty)
    }

    @Test func termsWithoutTheHintTakeNoPart() {
        let term = GlossaryTerm(canonical: "聚合平台", kind: .term, source: .manual, asrHint: false, createdAt: t0,
                                aliases: [GlossaryAlias(text: "就和平台", source: .manual, createdAt: t0)])
        #expect(Recall.candidates(in: "就和平台", terms: [term]).isEmpty)
    }

    @Test func latinAliasesDoNotMatchInsideWords() {
        let term = GlossaryTerm(canonical: "Claude", kind: .term, source: .manual, createdAt: t0,
                                aliases: [GlossaryAlias(text: "cloud", source: .manual, createdAt: t0)])
        let found = Recall.candidates(in: "cloudy，用cloud写", terms: [term])
        #expect(found.filter { $0.reason == .alias }.map(\.start) == [8])
    }

    @Test func offsetsCountUnicodeScalars() {
        let term = GlossaryTerm(canonical: "Token", kind: .term, source: .manual, createdAt: t0)
        let found = Recall.candidates(in: "👍🏽 token", terms: [term])
        #expect(found.map(\.start) == [3])
    }

    @Test func theTableCoversGB2312() {
        #expect(Pinyin.readings.count == 6763)
        #expect(Pinyin.readings(of: "行") == ["hang", "heng", "xing"])
        #expect(Pinyin.readings(of: "绿") == ["lu", "lv"])
        #expect(Pinyin.readings(of: "A").isEmpty)
    }
}

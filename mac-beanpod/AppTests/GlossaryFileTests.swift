import Foundation
import Glossary
import Testing
@testable import RevivePodApp

/// mac-beanpod's glossary.json and the migration of the old 纠错词库 (test-spec.md T-M2-53;
/// prd.md §5.15; ADR-015 item 4).
@MainActor
struct GlossaryFileTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let t1 = Date(timeIntervalSince1970: 1_700_000_100)

    private func tempURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("revivepod-glossary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(GlossaryFile.fileName)
    }

    /// `Pipeline.applyVocabulary` before X23, kept here as the reference.
    private func oldApply(_ rows: [(wrong: String, right: String)], _ text: String) -> String {
        rows.reduce(text) { $0.replacingOccurrences(of: $1.wrong, with: $1.right) }
    }

    /// One wrong inside another, the shorter listed first (list order matters), two wrongs for one
    /// right, a wrong equal to its right, a right that is another row's wrong, and case and width kept.
    private let legacy: [(wrong: String, right: String)] = [
        ("汇款", "回款"), ("汇款率", "汇款比率"), ("豆苍", "闻笺"), ("豆仓库", "闻笺"),
        ("闻笺", "闻笺"), ("cloud", "Claude"), ("ＧＰＴ", "GPT"), ("回款", "回 款"),
    ]
    private let inputs = [
        "汇款率上升，汇款到账", "豆苍和豆仓库都是闻笺", "cloud 和 Cloud 和 ＧＰＴ", "没有要改的",
        "", "汇款汇款率回款",
    ]

    @Test func migrationReplacesExactlyAsTheOldVocabulary() throws {
        let url = try tempURL()
        let (glossary, outcome) = GlossaryFile.load(at: url, legacy: legacy, now: t0)
        #expect(outcome == .migrated(count: legacy.count))
        for text in inputs { #expect(glossary.applyForced(to: text) == oldApply(legacy, text), "\(text)") }
        for term in glossary.terms {
            #expect(term.source == .legacy && term.asrHint)
            for alias in term.aliases { #expect(alias.source == .legacy && alias.forceReplace) }
        }
        #expect(glossary.forcedAliases.map(\.alias.text) == legacy.map(\.wrong))
        #expect(try GlossaryFile.read(url) == glossary)

        // The same through the store, as transcripts are written.
        let store = BeanStore(forTesting: true)
        store.settings.openGlossary(at: try tempURL(), legacy: legacy, now: t0)
        for text in inputs { #expect(store.applyVocabulary(text) == oldApply(legacy, text), "\(text)") }
    }

    @Test func legacyKeyIsKeptAndAnEmptiedGlossaryStaysEmpty() throws {
        let suite = "revivepod-glossary-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stored = [["wrong": "豆苍", "right": "闻笺"], ["wrong": "汇款", "right": "回款"]]
        defaults.set(stored, forKey: GlossaryFile.legacyKey)

        let url = try tempURL()
        let store = BeanStore(forTesting: true)
        let rows = GlossaryFile.legacyVocabulary(defaults)
        #expect(store.settings.openGlossary(at: url, legacy: rows, now: t0) == .migrated(count: 2))
        #expect(defaults.array(forKey: GlossaryFile.legacyKey) as? [[String: String]] == stored)

        try store.settings.changeGlossary { g in for c in g.terms.map(\.canonical) { g.removeTerm(canonical: c) } }
        #expect(store.settings.glossary.terms.isEmpty)
        #expect(store.settings.openGlossary(at: url, legacy: rows, now: t1) == .loaded)
        #expect(store.settings.glossary.terms.isEmpty)
        #expect(store.applyVocabulary("豆苍") == "豆苍")
        #expect(defaults.array(forKey: GlossaryFile.legacyKey) as? [[String: String]] == stored)
    }

    @Test func dirtyLegacyRowsDoNotStopTheMigration() throws {
        let suite = "revivepod-glossary-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set([
            ["wrong": "豆苍", "right": "闻笺"], ["wrong": "", "right": "空"], ["wrong": "删掉", "right": ""],
            ["wrong": "豆苍", "right": "别的"], ["wrong": 3, "right": "数"], "不是一行", ["right": "缺"],
        ] as [Any], forKey: GlossaryFile.legacyKey)
        let rows = GlossaryFile.legacyVocabulary(defaults)
        #expect(rows.map(\.wrong) == ["豆苍", "删掉", "豆苍"])
        let (glossary, outcome) = GlossaryFile.load(at: try tempURL(), legacy: rows, now: t0)
        #expect(outcome == .migrated(count: 1))
        #expect(glossary.owner(ofAlias: "豆苍")?.canonical == "闻笺")
        #expect(glossary.owner(ofAlias: "删掉") == nil)
    }

    @Test func learningFromAnEditNeverForcesAndKeepsOldSwitches() throws {
        let store = BeanStore(forTesting: true)
        let url = try tempURL()
        store.settings.openGlossary(at: url, legacy: [("汇款", "回款")], now: t0)

        store.learn(wrong: "回宽", right: "回款", now: t1)
        let term = try #require(store.settings.glossary.term(canonical: "回款"))
        #expect(term.aliases.map(\.text) == ["汇款", "回宽"])
        let learned = try #require(term.aliases.last)
        #expect(learned.source == .learned && !learned.forceReplace)
        #expect(store.applyVocabulary("汇款回宽") == "回款回宽")

        // Re-teaching a mapping that exists changes nothing.
        store.learn(wrong: "汇款", right: "回款", now: t1)
        #expect(store.settings.glossary.owner(ofAlias: "汇款")?.aliases.first?.forceReplace == true)
        #expect(store.settings.glossary.owner(ofAlias: "汇款")?.aliases.first?.source == .legacy)

        // Pointing it elsewhere by an edit turns force-replacement off.
        store.learn(wrong: "汇款", right: "会款", now: t1)
        let moved = try #require(store.settings.glossary.term(canonical: "会款")?.aliases.first)
        #expect(moved.text == "汇款" && moved.source == .learned && !moved.forceReplace)
        #expect(store.applyVocabulary("汇款") == "汇款")
        #expect(try GlossaryFile.read(url) == store.settings.glossary)
    }

    @Test func replaceWordRemembersByLearning() throws {
        let store = BeanStore(forTesting: true)
        store.settings.openGlossary(at: try tempURL(), legacy: [], now: t0)
        store.replaceWord("豆苍", with: "闻笺", in: nil, everywhere: true, remember: true)
        let alias = try #require(store.settings.glossary.term(canonical: "闻笺")?.aliases.first)
        #expect(alias.text == "豆苍" && alias.source == .learned && !alias.forceReplace)
        #expect(store.applyVocabulary("豆苍") == "豆苍")
        #expect(store.settings.hotwords == ["闻笺"])
    }

    @Test func hotwordsComeFromTheGlossary() throws {
        let store = BeanStore(forTesting: true)
        store.settings.openGlossary(at: try tempURL(), legacy: [("豆苍", "闻笺")], now: t0)
        try store.settings.changeGlossary { g in
            try g.addTerm(canonical: "林晓", kind: .person, now: t0)
            try g.addTerm(canonical: "聚合平台", kind: .term, now: t1)
            try g.addTerm(canonical: "不提示", kind: .term, now: t1)
            try g.update(canonical: "不提示", asrHint: false, now: t1)
        }
        #expect(store.settings.hotwords == store.settings.glossary.hotwordTerms.map(\.canonical))
        #expect(store.settings.hotwords == ["林晓", "聚合平台", "闻笺"])
        #expect(AppSettings.qwenContext(enabled: true, hotwords: store.settings.hotwords) == "林晓、聚合平台、闻笺")
    }

    @Test func jsonRoundTripsEveryField() throws {
        var g = Glossary()
        try g.addTerm(canonical: "王小明", kind: .person, note: "设计组同事", source: .imported, pack: "团队",
                      aliases: [("王晓明", true), ("小明", false)], now: t0)
        try g.addTerm(canonical: "Token", kind: .term, aliases: [("taken", true)], now: t1)
        try g.recordConfirmation(canonical: "王小明", now: t1)
        try g.recordRejection(alias: "taken", now: t1)
        try g.update(canonical: "Token", asrHint: false, now: t1)
        let url = try tempURL()
        try GlossaryFile.save(g, to: url)
        #expect(try GlossaryFile.read(url) == g)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"version\" : 1") && text.contains("王晓明") && text.contains("2023-11-14T22:13:20.000Z"))
        let (reloaded, outcome) = GlossaryFile.load(at: url, legacy: [("豆苍", "闻笺")], now: t1)
        #expect(reloaded == g && outcome == .loaded)
    }

    @Test func unreadableFileIsKeptAsideAndNotReplacedByTheOldVocabulary() throws {
        let url = try tempURL()
        try Data("{ not json".utf8).write(to: url)
        let (glossary, outcome) = GlossaryFile.load(at: url, legacy: [("豆苍", "闻笺")], now: t0)
        #expect(glossary.terms.isEmpty)
        guard case .unreadable(let kept) = outcome else { Issue.record("\(outcome)"); return }
        let aside = url.deletingLastPathComponent().appendingPathComponent(kept)
        #expect(try String(contentsOf: aside, encoding: .utf8) == "{ not json")
        #expect(try GlossaryFile.read(url).terms.isEmpty)

        let newer = try tempURL()
        try Data(#"{"version": 2, "terms": []}"#.utf8).write(to: newer)
        guard case .unreadable = GlossaryFile.load(at: newer, legacy: [], now: t0).1 else {
            Issue.record("a newer file was read"); return
        }
    }

    @Test func aFailedSaveLeavesTheGlossaryAsItWas() throws {
        let store = BeanStore(forTesting: true)
        let url = try tempURL()
        store.settings.openGlossary(at: url, legacy: [("豆苍", "闻笺")], now: t0)
        let before = store.settings.glossary
        // A folder where the file should be: writing fails.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("x"), withIntermediateDirectories: true)
        #expect(throws: (any Error).self) {
            try store.settings.changeGlossary { try $0.addTerm(canonical: "林晓", kind: .person, now: t1) }
        }
        #expect(store.settings.glossary == before)
    }
}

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

        try store.learn(wrong: "回宽", right: "回款", now: t1)
        let term = try #require(store.settings.glossary.term(canonical: "回款"))
        #expect(term.aliases.map(\.text) == ["汇款", "回宽"])
        let learned = try #require(term.aliases.last)
        #expect(learned.source == .learned && !learned.forceReplace)
        #expect(store.applyVocabulary("汇款回宽") == "回款回宽")

        // Re-teaching a mapping that exists changes nothing.
        try store.learn(wrong: "汇款", right: "回款", now: t1)
        #expect(store.settings.glossary.owner(ofAlias: "汇款")?.aliases.first?.forceReplace == true)
        #expect(store.settings.glossary.owner(ofAlias: "汇款")?.aliases.first?.source == .legacy)

        // Pointing it elsewhere by an edit turns force-replacement off.
        try store.learn(wrong: "汇款", right: "会款", now: t1)
        let moved = try #require(store.settings.glossary.term(canonical: "会款")?.aliases.first)
        #expect(moved.text == "汇款" && moved.source == .learned && !moved.forceReplace)
        #expect(store.applyVocabulary("汇款") == "汇款")
        #expect(try GlossaryFile.read(url) == store.settings.glossary)
    }

    @Test func replaceWordRemembersByLearning() throws {
        let store = BeanStore(forTesting: true)
        store.settings.openGlossary(at: try tempURL(), legacy: [], now: t0)
        let result = store.replaceWord("豆苍", with: "闻笺", in: nil, everywhere: true, remember: true)
        #expect(result.remembered && result.glossaryError == nil)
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

    // MARK: 第 1 轮审查的回归

    private func defaultsSuite() throws -> (UserDefaults, String) {
        let suite = "revivepod-glossary-\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    /// P0-2: emptied, then the file goes bad and is moved aside, and the empty one is never
    /// written (a crash, a full disk): the next launch has no glossary.json but must not migrate
    /// the old 纠错词库 again.
    @Test func emptiedGlossaryStaysEmptyWhenTheFileIsGoneAfterMigration() throws {
        let (defaults, suite) = try defaultsSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set([["wrong": "豆苍", "right": "闻笺"]], forKey: GlossaryFile.legacyKey)
        let url = try tempURL()
        let store = BeanStore(forTesting: true)

        #expect(store.settings.openGlossary(at: url, defaults: defaults, now: t0) == .migrated(count: 1))
        #expect(defaults.bool(forKey: GlossaryFile.migratedKey))
        try store.settings.changeGlossary { g in for c in g.terms.map(\.canonical) { g.removeTerm(canonical: c) } }

        // Moved aside, nothing written in its place.
        try Data("{ not json".utf8).write(to: url)
        guard case .unreadable(let kept) = store.settings.openGlossary(at: url, defaults: defaults, now: t1) else {
            Issue.record("not moved aside"); return
        }
        try FileManager.default.removeItem(at: url)
        #expect(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent(kept).path))

        #expect(store.settings.openGlossary(at: url, defaults: defaults, now: t1) == .missingAfterMigration)
        #expect(store.settings.glossary.terms.isEmpty)
        #expect(store.applyVocabulary("豆苍") == "豆苍")
        #expect(try GlossaryFile.read(url).terms.isEmpty)
        // The legacy key is still there, untouched.
        #expect(defaults.array(forKey: GlossaryFile.legacyKey) as? [[String: String]] == [["wrong": "豆苍", "right": "闻笺"]])
    }

    /// P0-2: a glossary.json written before the mark existed counts as migrated as soon as it is
    /// seen, before it is moved aside; a migration that could not be written does not count.
    @Test func theMigrationMarkIsSetBeforeAnExistingFileIsTouched() throws {
        let (defaults, suite) = try defaultsSuite()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set([["wrong": "豆苍", "right": "闻笺"]], forKey: GlossaryFile.legacyKey)

        let url = try tempURL()
        try Data("{ not json".utf8).write(to: url)
        guard case .unreadable = GlossaryFile.load(at: url, defaults: defaults, now: t0).1 else {
            Issue.record("not moved aside"); return
        }
        #expect(defaults.bool(forKey: GlossaryFile.migratedKey))
        try FileManager.default.removeItem(at: url)
        let (glossary, outcome) = GlossaryFile.load(at: url, defaults: defaults, now: t1)
        #expect(outcome == .missingAfterMigration && glossary.terms.isEmpty)

        // No folder for the file: the migration cannot be written and runs again next launch.
        let (fresh, freshSuite) = try defaultsSuite()
        defer { fresh.removePersistentDomain(forName: freshSuite) }
        fresh.set([["wrong": "豆苍", "right": "闻笺"]], forKey: GlossaryFile.legacyKey)
        let blocked = try tempURL().deletingLastPathComponent().appendingPathComponent("missing-dir", isDirectory: true)
            .appendingPathComponent(GlossaryFile.fileName)
        #expect(GlossaryFile.load(at: blocked, defaults: fresh, now: t0).1 == .migratedUnsaved(count: 1))
        #expect(!fresh.bool(forKey: GlossaryFile.migratedKey))
    }

    /// P0-3: with no file to write to, a change is refused and nothing changes in memory; the
    /// edit bar is told the glossary was not saved instead of 「已记进词库」.
    @Test func changesAreRefusedWhenTheFileCannotBeWritten() throws {
        let url = try tempURL()
        let dir = url.deletingLastPathComponent()
        try Data("{ not json".utf8).write(to: url)
        // A read-only folder: the unreadable file can be neither moved aside nor replaced.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        let store = BeanStore(forTesting: true)
        #expect(store.settings.openGlossary(at: url, legacy: [("豆苍", "闻笺")], now: t0) == .unreadableInPlace)
        #expect(store.settings.glossaryURL == nil)
        #expect(throws: GlossaryFileError.notWritable) {
            try store.settings.changeGlossary { try $0.addTerm(canonical: "林晓", kind: .person, now: t1) }
        }
        #expect(store.settings.glossary.terms.isEmpty)

        let result = store.replaceWord("豆苍", with: "闻笺", in: nil, everywhere: true, remember: true)
        #expect(!result.remembered)
        #expect((result.glossaryError as? GlossaryFileError) == .notWritable)
        #expect(store.settings.glossary.terms.isEmpty)
        #expect(try String(contentsOf: url, encoding: .utf8) == "{ not json")
    }

    /// P0-3: a failed write while remembering an edit leaves the glossary as it was and says so.
    @Test func aFailedSaveWhileRememberingIsReported() throws {
        let store = BeanStore(forTesting: true)
        let url = try tempURL()
        store.settings.openGlossary(at: url, legacy: [], now: t0)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("x"), withIntermediateDirectories: true)

        let result = store.replaceWord("豆苍", with: "闻笺", in: nil, everywhere: true, remember: true)
        #expect(!result.remembered && result.glossaryError != nil)
        #expect(store.settings.glossary.terms.isEmpty)
        #expect(throws: (any Error).self) { try store.learn(wrong: "豆苍", right: "闻笺", now: t1) }
        #expect(store.settings.glossary.terms.isEmpty)
    }

    /// P0-4 (T-M2-53): pointing an existing force-replaced alias at another term in Settings keeps
    /// its switch on even when the form's 「自动替换」 is off; a new alias takes the form's switch.
    @Test func retargetingInSettingsKeepsTheAliasSwitch() throws {
        var g = try Glossary.migrating(vocabulary: [("汇款", "回款")], now: t0)
        try g.addByHand(wrong: "回宽", right: "回款", person: false, forceReplace: false, now: t1)
        #expect(g.owner(ofAlias: "回宽")?.aliases.last?.forceReplace == false)
        #expect(g.owner(ofAlias: "回宽")?.aliases.last?.source == .manual)

        // The form still says off; 「汇款」 already exists, so this re-points it.
        try g.addByHand(wrong: "汇款", right: "会款", person: false, forceReplace: false, now: t1)
        let moved = try #require(g.term(canonical: "会款")?.aliases.first)
        #expect(moved.text == "汇款" && moved.forceReplace && moved.source == .legacy)
        #expect(g.term(canonical: "回款")?.aliases.map(\.text) == ["回宽"])
        #expect(g.applyForced(to: "汇款") == "会款")

        // And the other way round: a form left on does not turn an off alias on.
        try g.addByHand(wrong: "回宽", right: "会款", person: true, forceReplace: true, now: t1)
        let other = try #require(g.owner(ofAlias: "回宽"))
        #expect(other.canonical == "会款" && other.kind == .person)
        #expect(other.aliases.first(where: { $0.text == "回宽" })?.forceReplace == false)

        // Only a term: a hint, no alias.
        try g.addByHand(wrong: "", right: "林晓", person: true, forceReplace: true, now: t1)
        #expect(g.term(canonical: "林晓")?.aliases.isEmpty == true)
    }

    /// P0-1: an empty right is never remembered (a canonical form cannot be empty, prd.md §5.15):
    /// deleting a word in a transcript changes the text and leaves the glossary alone.
    @Test func anEmptyRightIsNotRemembered() throws {
        let store = BeanStore(forTesting: true)
        store.settings.openGlossary(at: try tempURL(), legacy: [], now: t0)
        #expect(!BeanStore.canRemember(right: "") && !BeanStore.canRemember(right: " \n"))
        #expect(BeanStore.canRemember(right: "闻笺"))
        let result = store.replaceWord("嗯", with: "", in: nil, everywhere: true, remember: true)
        #expect(!result.remembered && result.glossaryError == nil)
        #expect(store.settings.glossary.terms.isEmpty)
    }

    /// P1: dirty legacy rows with a leading NUL, and a precomposed é next to e + combining accent
    /// (two misheard forms by Unicode scalars), migrate and survive a JSON round trip.
    @Test func controlCharactersAndCombiningFormsSurviveMigrationAndJSON() throws {
        let rows: [(wrong: String, right: String)] = [
            ("\u{0000}豆苍", "闻笺"), ("caf\u{00E9}", "Café A"), ("cafe\u{0301}", "Café B"), ("\u{0000}", "空字符"),
        ]
        let url = try tempURL()
        let (glossary, outcome) = GlossaryFile.load(at: url, legacy: rows, alreadyMigrated: false, now: t0)
        #expect(outcome == .migrated(count: rows.count))
        // In list order, each as written (by Unicode scalars).
        let forced: [[UInt32]] = glossary.forcedAliases.map { $0.alias.text.unicodeScalars.map(\.value) }
        let given: [[UInt32]] = rows.map { $0.wrong.unicodeScalars.map(\.value) }
        #expect(forced == given)
        #expect(glossary.owner(ofAlias: "\u{0000}豆苍")?.canonical == "闻笺")
        #expect(glossary.owner(ofAlias: "\u{0000}")?.canonical == "空字符")
        for text in ["\u{0000}豆苍和豆苍", "\u{0000}", "没有"] {
            #expect(glossary.applyForced(to: text) == oldApply(GlossaryFile.migratableRows(rows), text))
        }
        let reread = try GlossaryFile.read(url)
        #expect(reread == glossary)
        #expect(reread.owner(ofAlias: "cafe\u{0301}")?.canonical == "Café B")
        #expect(reread.owner(ofAlias: "caf\u{00E9}")?.canonical == "Café A")
    }
}

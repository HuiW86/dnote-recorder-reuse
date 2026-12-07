import Foundation
import Testing
@testable import Glossary

// Model rules of prd.md §5.15 (test-spec.md T-M2-53, the part without storage). Every name is
// made up.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

/// `Correction.apply` as it is in Library (Records.swift), copied so this Foundation-only
/// module can be checked against it; the storage PR compares with the real one.
private func legacyApply(_ rows: [(wrong: String, right: String)], to text: String) -> String {
    rows.sorted { $0.wrong.count > $1.wrong.count }
        .reduce(text) { $0.replacingOccurrences(of: $1.wrong, with: $1.right) }
}

private func ids() -> () -> UUID {
    var n = 0
    return {
        n += 1
        return UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!
    }
}

struct GlossaryModelTests {
    // MARK: migration

    static let legacyRows: [(wrong: String, right: String)] = [
        ("汇款", "回款"), ("汇款率", "回款率"), ("cloud", "Claude"), ("CLOUD", "Claude"), ("供电", "供应链"),
        ("AB", "X"), ("BA", "Y"), ("ＡＢＣ", "全角"), ("就和平台", "聚合平台"), ("x", "AB"),
    ]

    @Test(arguments: [
        "这个月汇款率和汇款都要看。", "cloud 和 CLOUD 和 Cloud。", "供电局", "ABA BAB ABAB", "ＡＢＣ与ABC",
        "就和平台的 x 接口", "", "没有要换的",
    ])
    func migratedCorrectionsReplaceExactlyAsBefore(text: String) throws {
        let glossary = try Glossary.migrating(corrections: Self.legacyRows.map { ($0.wrong, $0.right, t0) }, now: t0)
        #expect(glossary.applyForced(to: text) == legacyApply(Self.legacyRows, to: text))
    }

    @Test func migratedRowsAreForcedLegacyAliasesKeptAsWritten() throws {
        let glossary = try Glossary.migrating(corrections: Self.legacyRows.map { ($0.wrong, $0.right, t0) }, now: t0,
                                              makeID: ids())
        let claude = try #require(glossary.term(canonical: "Claude"))
        #expect(claude.source == .legacy && claude.kind == .term && claude.asrHint)
        #expect(Set(claude.aliases.map(\.text)) == ["cloud", "CLOUD"])
        #expect(claude.aliases.allSatisfy { $0.source == .legacy && $0.forceReplace })
        #expect(glossary.owner(ofAlias: "ＡＢＣ")?.canonical == "全角")
        // Longest first; ties keep the order given.
        #expect(glossary.forcedAliases.map(\.alias.text)
            == ["cloud", "CLOUD", "就和平台", "汇款率", "ＡＢＣ", "汇款", "供电", "AB", "BA", "x"])
    }

    @Test func aLongLegacyAliasSurvivesAsIs() throws {
        let long = String(repeating: "很长的错写", count: 10)
        let glossary = try Glossary.migrating(corrections: [(long, "短", t0)], now: t0)
        #expect(glossary.owner(ofAlias: long)?.canonical == "短")
    }

    @Test func vocabularyKeepsListOrder() throws {
        // mac-beanpod replaces in list order: a short form first changes the longer one's text.
        let rows: [(wrong: String, right: String)] = [("汇款", "回款"), ("汇款率", "回款率"), ("回款率", "RR")]
        let glossary = try Glossary.migrating(vocabulary: rows, now: t0)
        let text = "汇款率和汇款"
        let expected = rows.reduce(text) { $0.replacingOccurrences(of: $1.wrong, with: $1.right) }
        #expect(glossary.applyForced(to: text) == expected)
        #expect(expected == "RR和回款")
    }

    @Test func formsThatDifferOnlyInUnicodeEncodingStayApartAndReplaceByteForByteAsBefore() throws {
        // x → é (composed), y → e + U+0301 (decomposed): Swift calls the two right sides equal.
        let rows: [(wrong: String, right: String)] = [("x", "\u{E9}"), ("y", "e\u{301}"), ("\u{E9}t", "a"),
                                                      ("e\u{301}t", "b")]
        let glossary = try Glossary.migrating(corrections: rows.map { ($0.wrong, $0.right, t0) }, now: t0)
        #expect(glossary.terms.count == 4)
        for text in ["xy", "\u{E9}t e\u{301}t", "yt"] {
            #expect(Array(glossary.applyForced(to: text).utf8) == Array(legacyApply(rows, to: text).utf8))
        }
        let vocab = try Glossary.migrating(vocabulary: rows, now: t0)
        let expected = rows.reduce("xy") { $0.replacingOccurrences(of: $1.wrong, with: $1.right) }
        #expect(Array(vocab.applyForced(to: "xy").utf8) == Array(expected.utf8))
    }

    @Test func valuesThatDifferOnlyInUnicodeEncodingAreNotEqual() throws {
        let id = UUID()
        func glossary(_ canonical: String) throws -> Glossary {
            try Glossary(terms: [GlossaryTerm(id: id, canonical: canonical, kind: .term, source: .manual, createdAt: t0,
                                              aliases: [GlossaryAlias(text: "x", source: .manual, forceReplace: true,
                                                                      createdAt: t0)])])
        }
        let composed = try glossary("\u{E9}"), decomposed = try glossary("e\u{301}")
        #expect(composed != decomposed)
        #expect(composed.terms[0] != decomposed.terms[0])
        #expect(try glossary("\u{E9}") == composed)
        #expect(GlossaryAlias(text: "\u{E9}", source: .manual, createdAt: t0)
            != GlossaryAlias(text: "e\u{301}", source: .manual, createdAt: t0))
        #expect(Set([GlossaryAlias(text: "\u{E9}", source: .manual, createdAt: t0),
                     GlossaryAlias(text: "e\u{301}", source: .manual, createdAt: t0)]).count == 2)
        #expect(GlossaryPack.Entry(term: "\u{E9}", kind: .term) != GlossaryPack.Entry(term: "e\u{301}", kind: .term))
        #expect(GlossaryPack(name: "\u{E9}", entries: []) != GlossaryPack(name: "e\u{301}", entries: []))
        let a = RecallCandidate(start: 0, length: 1, original: "\u{E9}", canonical: "k", reason: .alias, cost: 0)
        var b = a
        b.original = "e\u{301}"
        #expect(a != b && Set([a, b]).count == 2)
    }

    /// The hand-written `==` (ExactEquality.swift) lists every stored property: a new one must be
    /// added there, or two different values would compare equal. Change the counts with it.
    @Test func handWrittenEqualityCoversEveryStoredProperty() {
        let term = GlossaryTerm(canonical: "A", kind: .term, source: .manual, createdAt: t0)
        #expect(Mirror(reflecting: term).children.count == 11)
        #expect(Mirror(reflecting: GlossaryAlias(text: "a", source: .manual, createdAt: t0)).children.count == 6)
        #expect(Mirror(reflecting: GlossaryPack(entries: [])).children.count == 2)
        #expect(Mirror(reflecting: GlossaryPack.Entry(term: "A", kind: .term)).children.count == 4)
        #expect(Mirror(reflecting: PackImport.Conflict(alias: "a", local: "A", pack: "B")).children.count == 3)
        let candidate = RecallCandidate(start: 0, length: 1, original: "a", canonical: "A", reason: .alias, cost: 0)
        #expect(Mirror(reflecting: candidate).children.count == 6)
    }

    @Test func duplicateMisheardFormsInOldDataAreRefused() {
        #expect(throws: GlossaryError.duplicateAlias("a")) {
            try Glossary.migrating(vocabulary: [("a", "b"), ("a", "c")], now: t0)
        }
    }

    // MARK: learning and moving

    @Test func aLearnedFormIsNotForcedAndALegacyOneUnderTheSameTermStillIs() throws {
        var glossary = try Glossary.migrating(corrections: [("汇款率", "回款率", t0)], now: t0)
        try glossary.learn(wrong: "会款率", right: "回款率", now: t0)
        let term = try #require(glossary.term(canonical: "回款率"))
        #expect(term.aliases.map(\.text) == ["汇款率", "会款率"])
        #expect(term.aliases.map(\.forceReplace) == [true, false])
        #expect(term.aliases[1].source == .learned)
        #expect(glossary.applyForced(to: "汇款率和会款率") == "回款率和会款率")
    }

    @Test func learningANewWordCreatesALearnedTerm() throws {
        var glossary = Glossary()
        try glossary.learn(wrong: "柏轻岚", right: "柏青岚", now: t0)
        let term = try #require(glossary.term(canonical: "柏青岚"))
        #expect(term.source == .learned && term.asrHint && term.kind == .term)
        #expect(term.aliases == [GlossaryAlias(text: "柏轻岚", source: .learned, createdAt: t0)])
    }

    @Test func aForcedFormPointedElsewhereBySentenceEditingStopsBeingForced() throws {
        var glossary = try Glossary.migrating(corrections: [("汇款", "回款", t0)], now: t0)
        try glossary.learn(wrong: "汇款", right: "会款", now: t0)
        #expect(glossary.term(canonical: "回款")?.aliases.isEmpty == true)
        let alias = try #require(glossary.term(canonical: "会款")?.aliases.first)
        #expect(alias.text == "汇款" && alias.source == .learned && !alias.forceReplace)
        #expect(glossary.applyForced(to: "汇款") == "汇款")
    }

    @Test func pointingAFormElsewhereInSettingsKeepsItsSwitch() throws {
        var glossary = try Glossary.migrating(corrections: [("汇款", "回款", t0)], now: t0)
        try glossary.addTerm(canonical: "会款", kind: .term, now: t0)
        try glossary.retarget(alias: "汇款", to: "会款", now: t0)
        let alias = try #require(glossary.term(canonical: "会款")?.aliases.first)
        #expect(alias.forceReplace && alias.source == .legacy)
        #expect(glossary.applyForced(to: "汇款") == "会款")
        #expect(throws: GlossaryError.noSuchTerm("没有")) { try glossary.retarget(alias: "汇款", to: "没有", now: t0) }
    }

    @Test func learningTheSamePairAgainChangesNothing() throws {
        var glossary = try Glossary.migrating(corrections: [("汇款", "回款", t0)], now: t0)
        let before = glossary
        try glossary.learn(wrong: "汇款", right: "回款", now: t0.addingTimeInterval(60))
        #expect(glossary == before)
    }

    @Test func aFormBelongsToOneTerm() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "领英", kind: .term, aliases: [("李斌", false)], now: t0)
        try glossary.addTerm(canonical: "李宾", kind: .person, now: t0)
        #expect(throws: GlossaryError.duplicateAlias("李斌")) {
            try glossary.addAlias("李斌", to: "李宾", source: .manual, forceReplace: false, now: t0)
        }
        #expect(throws: GlossaryError.duplicateTerm("领英")) { try glossary.addTerm(canonical: "领英", kind: .term, now: t0) }
        let a = GlossaryTerm(canonical: "A", kind: .term, source: .manual, createdAt: t0,
                             aliases: [GlossaryAlias(text: "x", source: .manual, createdAt: t0)])
        let b = GlossaryTerm(canonical: "B", kind: .term, source: .manual, createdAt: t0,
                             aliases: [GlossaryAlias(text: "x", source: .manual, createdAt: t0)])
        #expect(throws: GlossaryError.duplicateAlias("x")) { try Glossary(terms: [a, b]) }
    }

    @Test func canonicalFormsThatDifferOnlyInCaseOrWidthAreNotMerged() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "Claude", kind: .term, now: t0)
        try glossary.addTerm(canonical: "claude", kind: .term, now: t0)
        try glossary.addTerm(canonical: "Ｃｌａｕｄｅ", kind: .term, now: t0)
        #expect(glossary.terms.count == 3)
        #expect(glossary.similar(to: "Claude").map(\.canonical) == ["claude", "Ｃｌａｕｄｅ"])
    }

    // MARK: switches

    @Test func newForcedFormsTakeTheirPlaceByLength() throws {
        var glossary = try Glossary.migrating(corrections: [("abc", "X", t0), ("a", "Y", t0)], now: t0)
        try glossary.addTerm(canonical: "Z", kind: .term, aliases: [("ab", true), ("abcd", true)], now: t0)
        #expect(glossary.forcedAliases.map(\.alias.text) == ["abcd", "abc", "ab", "a"])
        #expect(glossary.applyForced(to: "abcd abc ab a") == "Z X Z Y")
        try glossary.learn(wrong: "abcde", right: "Z", now: t0)
        try glossary.setForceReplace(true, alias: "abcde", now: t0)
        #expect(glossary.forcedAliases.first?.alias.text == "abcde")
        try glossary.setForceReplace(false, alias: "abcde", now: t0)
        #expect(glossary.forcedAliases.map(\.alias.text) == ["abcd", "abc", "ab", "a"])
    }

    @Test func twoUndoneChangesTurnForcingOff() throws {
        var glossary = try Glossary.migrating(corrections: [("供电", "供应链", t0)], now: t0)
        try glossary.recordRejection(alias: "供电", now: t0)
        #expect(glossary.forcedAliases.count == 1)
        try glossary.recordRejection(alias: "供电", now: t0)
        #expect(glossary.forcedAliases.isEmpty)
        #expect(glossary.term(canonical: "供应链")?.aliases.first?.rejectedCount == 2)
    }

    @Test func confirmationsAndSettingsUpdateTheTerm() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "闻舟", kind: .term, now: t0)
        try glossary.recordConfirmation(canonical: "闻舟", now: t0)
        try glossary.update(canonical: "闻舟", kind: .person, note: "产品经理", asrHint: false, now: t0)
        let term = try #require(glossary.term(canonical: "闻舟"))
        #expect(term.confirmedCount == 1 && term.kind == .person && term.note == "产品经理" && !term.asrHint)
    }

    @Test func idsAndForcedPositionsAreUnique() throws {
        let id = UUID()
        var glossary = Glossary()
        try glossary.addTerm(canonical: "A", kind: .term, now: t0, id: id)
        #expect(throws: GlossaryError.duplicateID(id)) { try glossary.addTerm(canonical: "B", kind: .term, now: t0, id: id) }
        let a = GlossaryTerm(id: id, canonical: "A", kind: .term, source: .manual, createdAt: t0)
        let b = GlossaryTerm(id: id, canonical: "B", kind: .term, source: .manual, createdAt: t0)
        #expect(throws: GlossaryError.duplicateID(id)) { try Glossary(terms: [a, b]) }
        // Two forced forms at the same position would make the order depend on load order.
        let ab = GlossaryTerm(canonical: "B", kind: .term, source: .manual, createdAt: t0,
                              aliases: [GlossaryAlias(text: "A", source: .manual, forceReplace: true, createdAt: t0)])
        let bc = GlossaryTerm(canonical: "C", kind: .term, source: .manual, createdAt: t0,
                              aliases: [GlossaryAlias(text: "B", source: .manual, forceReplace: true, createdAt: t0)])
        #expect(throws: GlossaryError.duplicatePosition(0)) { try Glossary(terms: [ab, bc]) }
    }

    @Test func positionsAndCountsNeverOverflow() throws {
        let x = GlossaryTerm(canonical: "X", kind: .term, source: .manual, confirmedCount: .max, createdAt: t0,
                             aliases: [GlossaryAlias(text: "x", source: .manual, forceReplace: true, position: .max,
                                                     rejectedCount: .max, createdAt: t0)])
        var glossary = try Glossary(terms: [x])
        try glossary.addTerm(canonical: "Y", kind: .term, aliases: [("y", true), ("yyy", true)], now: t0)
        #expect(glossary.forcedAliases.map(\.alias.text) == ["yyy", "x", "y"])
        #expect(glossary.forcedAliases.map(\.alias.position) == [0, 1, 2])
        try glossary.recordRejection(alias: "x", now: t0)
        try glossary.recordConfirmation(canonical: "X", now: t0)
        #expect(glossary.term(canonical: "X")?.aliases.first?.rejectedCount == .max)
        #expect(glossary.term(canonical: "X")?.confirmedCount == .max)
    }

    @Test func aFailedChangeLeavesTheGlossaryAsItWas() throws {
        var glossary = Glossary()
        try glossary.addTerm(canonical: "A", kind: .term, now: t0)
        let before = glossary
        #expect(throws: GlossaryError.emptyText) {
            try glossary.addTerm(canonical: "X", kind: .term, aliases: [("ab", true), ("", false)], now: t0)
        }
        #expect(glossary == before)
        let pack = GlossaryPack(entries: [.init(term: "B", kind: .term, misheardAs: ["b"]), .init(term: "", kind: .term)])
        #expect(throws: GlossaryError.emptyText) { try glossary.importPack(pack, now: t0) }
        #expect(glossary == before)
    }

    @Test func emptyTextIsRefused() {
        var glossary = Glossary()
        #expect(throws: GlossaryError.emptyText) { try glossary.addTerm(canonical: "", kind: .term, now: t0) }
        #expect(throws: GlossaryError.emptyText) { try glossary.learn(wrong: "", right: "x", now: t0) }
    }
}

// MARK: packs (prd.md §5.17; test-spec.md T-M2-58, the pack part)

struct GlossaryPackTests {
    static let tricky = GlossaryPack(name: "测试包", entries: [
        .init(term: "A, \"B\" | C", kind: .term, misheardAs: ["a,b", "say \"hi\"", "x|y", "两\n行"], note: "带, 逗号"),
        .init(term: "陶星野", kind: .person, misheardAs: ["陶新野"], note: "设计组同事"),
        .init(term: "只加热词", kind: .term),
    ])

    @Test func jsonRoundTripsEveryField() throws {
        let pack = try GlossaryPack.parseJSON(Self.tricky.json())
        #expect(pack == Self.tricky)
    }

    @Test func csvRoundTripsCommasQuotesBarsAndNewlines() throws {
        var expected = Self.tricky
        expected.name = nil  // CSV has no name
        let csv = Self.tricky.csv()
        #expect(csv.hasPrefix("\u{FEFF}标准词,类型,常听错成,说明\r\n"))
        #expect(try GlossaryPack.parseCSV(csv) == expected)
    }

    @Test func csvRowsOfOneTermMerge() throws {
        let csv = "标准词,类型,常听错成\nClaude,术语,cloud\nClaude,术语,克劳德\nClaude,术语,cloud\n\n闻舟,人名,\n"
        let pack = try GlossaryPack.parseCSV(csv)
        #expect(pack.entries == [.init(term: "Claude", kind: .term, misheardAs: ["cloud", "克劳德"]),
                                 .init(term: "闻舟", kind: .person)])
    }

    @Test(arguments: [
        ("term,type,alias\n", 1, "表头"),
        ("标准词,类型,常听错成\nClaude,组织,cloud\n", 2, "类型"),
        ("标准词,类型,常听错成,说明\nA,术语,\"两\n行\",x\nB,组织,b,\n", 4, "类型"),
        ("标准词,类型,常听错成\nA,术语\n", 2, "列"),
        ("标准词,类型,常听错成,说明\nA,术语,b,c,d\n", 2, "列"),
        ("标准词,类型,常听错成\n\"A,术语,b\n", 3, "引号"),
        ("标准词,类型,常听错成\nA\"x,术语,b\n", 2, "引号"),
        ("标准词,类型,常听错成\n,术语,b\n", 2, "标准词"),
    ])
    func badCSVNamesThePhysicalLine(csv: String, line: Int, words: String) {
        do {
            _ = try GlossaryPack.parseCSV(csv)
            Issue.record("parsed \(csv.debugDescription)")
        } catch let error as GlossaryPackError {
            #expect(error.line == line)
            #expect(error.message.contains(words), "\(error)")
        } catch {
            Issue.record("\(error)")
        }
    }

    @Test(arguments: [
        #"{"format":"other","terms":[]}"#,
        #"{"format":"wenjian-glossary","version":2,"terms":[]}"#,
        #"{"format":"wenjian-glossary","terms":[{"term":"A","type":"组织"}]}"#,
        #"{"format":"wenjian-glossary","terms":[{"term":"A","type":"term","misheardAs":"a"}]}"#,
        #"{"format":"wenjian-glossary","terms":[{"type":"term"}]}"#,
        #"{"format":"wenjian-glossary","terms":["A"]}"#,
        #"{"format":"wenjian-glossary","terms":{}}"#,
        #"[1]"#, "not json",
    ])
    func badJSONIsRefused(json: String) {
        #expect(throws: GlossaryPackError.self) { try GlossaryPack.parseJSON(Data(json.utf8)) }
    }

    @Test func importingMergesWithoutTouchingWhatIsThere() throws {
        var glossary = try Glossary.migrating(corrections: [("汇款", "回款", t0), ("供电", "供应链", t0)], now: t0)
        try glossary.update(canonical: "回款", asrHint: false, now: t0)
        let pack = GlossaryPack(name: "财务组", entries: [
            .init(term: "回款", kind: .person, misheardAs: ["汇款", "会款"], note: "新说明"),
            .init(term: "领英", kind: .term, misheardAs: ["供电", "李斌"]),
        ])
        let report = try glossary.importPack(pack, now: t0, makeID: ids())
        #expect(report.addedTerms == 1 && report.addedAliases == 2)
        #expect(report.conflicts == [.init(alias: "供电", local: "供应链", pack: "领英")])
        let huikuan = try #require(glossary.term(canonical: "回款"))
        // Existing term keeps its kind, note and switches; the new form is imported, not forced.
        #expect(huikuan.kind == .term && huikuan.note == nil && !huikuan.asrHint)
        #expect(huikuan.aliases.map(\.text) == ["汇款", "会款"])
        #expect(huikuan.aliases.map(\.forceReplace) == [true, false])
        #expect(huikuan.aliases[1].source == .imported)
        let lingying = try #require(glossary.term(canonical: "领英"))
        #expect(lingying.source == .imported && lingying.pack == "财务组" && lingying.asrHint)
        #expect(lingying.aliases.map(\.text) == ["李斌"])
        #expect(glossary.owner(ofAlias: "供电")?.canonical == "供应链")
        #expect(glossary.applyForced(to: "供电和汇款和会款和李斌") == "供应链和回款和会款和李斌")
    }

    @Test func aPackListingATermAsItsOwnFormStillReportsTheLocalOwner() throws {
        // B → A exists here (B → B can come from an old Mac list); the pack says B is a term
        // misheard as B.
        var glossary = try Glossary.migrating(corrections: [("B", "A", t0)], now: t0)
        let report = try glossary.importPack(GlossaryPack(entries: [.init(term: "B", kind: .term, misheardAs: ["B"])]),
                                             now: t0)
        #expect(report.conflicts == [.init(alias: "B", local: "A", pack: "B")])
        #expect(glossary.applyForced(to: "B") == "A")
        var empty = Glossary()
        let added = try empty.importPack(GlossaryPack(entries: [.init(term: "B", kind: .term, misheardAs: ["B"])]),
                                         now: t0)
        #expect(added.addedTerms == 1 && added.addedAliases == 0 && added.conflicts.isEmpty)
    }

    @Test func csvQuotesACommaFollowedByACombiningMark() throws {
        let pack = GlossaryPack(entries: [.init(term: "A", kind: .term, misheardAs: [",\u{301}x", "\"\u{301}"])])
        #expect(try GlossaryPack.parseCSV(pack.csv()) == pack)
    }

    @Test func versionMustBeTheNumberOne() throws {
        #expect(throws: GlossaryPackError.self) {
            try GlossaryPack.parseJSON(Data(#"{"format":"wenjian-glossary","version":true,"terms":[]}"#.utf8))
        }
        #expect(try GlossaryPack.parseJSON(Data(#"{"format":"wenjian-glossary","terms":[]}"#.utf8)).entries.isEmpty)
    }

    @Test func anExportedGlossaryImportsIntoAnEmptyOneUnchanged() throws {
        let long = String(repeating: "很长的错写", count: 10)
        var source = try Glossary.migrating(corrections: [(long, "短", t0), ("cloud", "Claude", t0)], now: t0)
        try source.addTerm(canonical: "陶星野", kind: .person, note: "设计组同事", aliases: [("陶新野", false)], now: t0)
        for data in [GlossaryPack(glossary: source).json(), Data(GlossaryPack(glossary: source).csv().utf8)] {
            let pack = try data.first == UInt8(ascii: "{") ? GlossaryPack.parseJSON(data)
                : GlossaryPack.parseCSV(String(decoding: data, as: UTF8.self))
            var copy = Glossary()
            try copy.importPack(pack, now: t0)
            #expect(GlossaryPack(glossary: copy).entries == GlossaryPack(glossary: source).entries)
            #expect(copy.owner(ofAlias: long)?.canonical == "短")
            // Counts, sources and switches do not travel.
            #expect(copy.forcedAliases.isEmpty)
        }
    }
}

/// 已确认词条 (ADR-015 item 8): what the AI adjudication may write in without a person looking.
struct ConfirmedTermTests {
    @Test func learnedTermsNeedAConfirmation() {
        // learned and legacy (the old 纠错词库 learned its rows the same way) wait for one confirmation.
        for source in EntrySource.allCases {
            let term = GlossaryTerm(canonical: "聚合平台", kind: .term, source: source, createdAt: t0)
            #expect(term.isConfirmed == (source == .manual || source == .imported), "\(source)")
            let once = GlossaryTerm(canonical: "聚合平台", kind: .term, source: source, confirmedCount: 1, createdAt: t0)
            #expect(once.isConfirmed, "\(source)")
        }
        // A migrated term stays unconfirmed; its old aliases still force-replace as before.
        let migrated = try? Glossary.migrating(corrections: [("张经", "章经", t0)], now: t0)
        #expect(migrated?.term(canonical: "章经")?.isConfirmed == false)
        #expect(migrated?.applyForced(to: "跟张经确认") == "跟章经确认")
        var glossary = Glossary()
        #expect(throws: Never.self) { try glossary.learn(wrong: "就和平台", right: "聚合平台", now: t0) }
        #expect(glossary.term(canonical: "聚合平台")?.isConfirmed == false)
        #expect(throws: Never.self) { try glossary.recordConfirmation(canonical: "聚合平台", now: t0) }
        #expect(glossary.term(canonical: "聚合平台")?.isConfirmed == true)
    }
}

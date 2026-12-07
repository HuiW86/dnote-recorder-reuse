import Foundation
import Glossary
import Testing
@testable import Assistant

/// AI adjudication of recalled terms (X23, ADR-015 items 3 and 8, T-M2-56).
struct TermCorrectorTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func term(_ canonical: String, _ kind: TermKind = .term, note: String? = nil,
                      source: EntrySource = .manual, confirmed: Int = 0, aliases: [String] = []) -> GlossaryTerm {
        GlossaryTerm(canonical: canonical, kind: kind, note: note, source: source, confirmedCount: confirmed,
                     createdAt: t0, aliases: aliases.map { GlossaryAlias(text: $0, source: source, createdAt: t0) })
    }

    private func patch(_ line: Int, _ start: Int, _ original: String, _ suggested: String,
                       _ confidence: String = "high") -> String {
        #"{"line": \#(line), "start": \#(start), "original": "\#(original)", "suggested": "\#(suggested)", "confidence": "\#(confidence)"}"#
    }

    private func reply(_ patches: String...) -> String {
        #"{"patches": [\#(patches.joined(separator: ", "))]}"#
    }

    /// A corrector whose service answers `replies` in turn and logs what it was sent.
    private func corrector(_ replies: [String]) -> (TermCorrector, ServiceConfig, RequestLog) {
        let log = RequestLog()
        let base = StubURLProtocol.register { request, body in
            log.append(request, body)
            let index = min(log.entries.count, replies.count) - 1
            return (200, chatReply(replies[max(0, index)]))
        }
        let corrector = TermCorrector(client: ChatClient(session: StubURLProtocol.session()))
        return (corrector, ServiceConfig(baseURL: base, model: "m", apiKey: ""), log)
    }

    private func userMessage(_ entry: RequestLog.Entry) -> String {
        let messages = entry.json["messages"] as? [[String: Any]]
        return messages?.last?["content"] as? String ?? ""
    }

    // MARK: what is sent

    /// No candidate anywhere: no request, not even without a service, and nothing changes — names
    /// nobody checked go to a person (ADR-015 item 3).
    @Test func nothingRecalledSendsNothing() async throws {
        let (corrector, config, log) = corrector([reply()])
        let lines = ["王总说下周三上线。", "小周负责测试。"]
        let terms = [term("Claude", aliases: ["cloud"]), term("章经", .person)]
        let result = try await corrector.correct(lines, terms: terms, config: config)
        #expect(result == TermCorrection(lines: lines))
        #expect(log.entries.isEmpty)
        let offline = try await corrector.correct(lines, terms: terms,
                                                  config: ServiceConfig(baseURL: "", model: "", apiKey: ""))
        #expect(offline == TermCorrection(lines: lines))
        // With something to decide, a missing service is an error, as for Polisher.
        await #expect(throws: AssistantError.notConfigured) {
            try await corrector.correct(["用 cloud 写"], terms: terms,
                                        config: ServiceConfig(baseURL: "", model: "", apiKey: ""))
        }
    }

    /// Only the lines with a place and 2 lines on each side go out, and only the terms that are
    /// candidates there, with their notes; never the whole transcript or glossary.
    @Test func sendsOnlyHitLinesWithContext() async throws {
        let (corrector, config, log) = corrector([reply()])
        var lines = (0..<20).map { "第\($0)句没有术语。" }
        lines[10] = "我们用 cloud 写方案。"
        let terms = [term("Claude", note: "AI 模型", aliases: ["cloud"]), term("聚合平台", note: "不该发出"),
                     term("章经", .person, note: "设计组同事")]
        let result = try await corrector.correct(lines, terms: terms, config: config)
        #expect(result.requests == 1 && result.lines == lines)
        let sent = try #require(log.entries.first.map(userMessage))
        for index in lines.indices {
            #expect(sent.contains(#""line": \#(index), "text""#) == (8...12).contains(index), "line \(index)")
        }
        #expect(sent.contains(#"{"line": 10, "start": 4, "original": "cloud", "candidates": ["Claude"]}"#))
        #expect(sent.contains(#"{"canonical": "Claude", "kind": "term", "note": "AI 模型"}"#))
        #expect(!sent.contains("聚合平台") && !sent.contains("章经"))
        #expect((log.entries.first?.json["response_format"] as? [String: Any])?["type"] as? String == "json_object")
    }

    /// Places come from offline recall, one per (start, length), with every term it may be.
    @Test func spotsComeFromRecall() {
        let terms = [term("领英", aliases: ["李斌"])]
        let spots = TermCorrector.spots(in: ["开会。", "李斌说要找李斌对一下。"], terms: terms)
        #expect(spots.map(\.line) == [1, 1])
        #expect(spots.map(\.start) == [0, 5])
        #expect(spots.allSatisfy { $0.original == "李斌" && $0.candidates.first == "领英" })
        // Two terms recalled at the same place are one place with two candidates.
        let both = TermCorrector.spots(in: ["找章静"], terms: [term("章经", .person), term("张静", .person)])
        #expect(both == [TermSpot(line: 0, start: 1, original: "章静", candidates: ["章经", "张静"])])
    }

    @Test func manyHitLinesAreSplitIntoRequests() {
        let spots = (0..<(TermCorrector.spotLinesPerRequest + 1)).flatMap {
            [TermSpot(line: $0, start: 0, original: "a", candidates: ["b"]),
             TermSpot(line: $0, start: 2, original: "a", candidates: ["b"])]
        }
        let batches = TermCorrector.batches(spots)
        #expect(batches.map(\.count) == [2 * TermCorrector.spotLinesPerRequest, 2])
        #expect(TermCorrector.batches([]).isEmpty)
    }

    // MARK: what comes back

    /// ADR-015 item 8: 「李斌说要找李斌对一下」 with only the first one misheard changes only the
    /// place the patch's start names.
    @Test func changesOnlyThePlaceStartNames() async throws {
        let (corrector, config, _) = corrector([reply(patch(1, 0, "李斌", "领英"))])
        let lines = ["开会。", "李斌说要找李斌对一下。"]
        let result = try await corrector.correct(lines, terms: [term("领英", aliases: ["李斌"])], config: config)
        #expect(result.lines == ["开会。", "领英说要找李斌对一下。"])
        #expect(result.applied == [TermPatch(line: 1, start: 0, original: "李斌", suggested: "领英", confidence: .high)])
        #expect(result.suggestions.isEmpty)
    }

    /// A start that does not hold the original, a name or word nobody put in the glossary, or a
    /// candidate of another place: dropped.
    @Test func dropsPatchesThatDoNotHold() async throws {
        let (corrector, config, _) = corrector([reply(
            patch(0, 3, "cloud", "Claude"), // start is 4
            patch(0, 4, "cloud", "Cloude"), // not a candidate
            patch(0, 4, "cloud", "张伟"), // a made-up name
            patch(0, 4, "clou", "Claude"), // not the place sent
            patch(1, 0, "供电", "Claude") // a line with no place
        )])
        let lines = ["我们用 cloud 写。", "供电局来电。"]
        let result = try await corrector.correct(lines, terms: [term("Claude", aliases: ["cloud"])], config: config)
        #expect(result == TermCorrection(lines: lines, requests: 1))
    }

    /// Only high confidence and a confirmed term change text; the rest become suggestions, with
    /// their start in the changed line.
    @Test func onlyHighAndConfirmedAreApplied() async throws {
        let (corrector, config, _) = corrector([reply(
            patch(0, 4, "cloud", "Claude"),
            patch(0, 12, "就和平台", "聚合平台"),
            patch(1, 0, "张经", "章经", "medium"),
            patch(2, 3, "taken", "Token", "low")
        )])
        let lines = ["我们用 cloud 写了就和平台。", "张经确认。", "花了 taken。"]
        let terms = [term("Claude", source: .imported, aliases: ["cloud"]),
                     term("聚合平台", source: .learned, aliases: ["就和平台"]),
                     term("章经", .person, source: .manual, aliases: ["张经"]),
                     term("Token", source: .learned, confirmed: 1, aliases: ["taken"])]
        let result = try await corrector.correct(lines, terms: terms, config: config)
        #expect(result.lines == ["我们用 Claude 写了就和平台。", "张经确认。", "花了 taken。"])
        #expect(result.applied.map(\.suggested) == ["Claude"])
        #expect(result.suggestions == [
            TermPatch(line: 0, start: 13, original: "就和平台", suggested: "聚合平台", confidence: .high),
            TermPatch(line: 1, start: 0, original: "张经", suggested: "章经", confidence: .medium),
            TermPatch(line: 2, start: 3, original: "taken", suggested: "Token", confidence: .low),
        ])
    }

    /// A reply that cannot be read changes nothing and is counted; it is not an error.
    @Test func unreadableReplyChangesNothing() async throws {
        let lines = ["我们用 cloud 写。"]
        let terms = [term("Claude", aliases: ["cloud"])]
        for bad in ["我改成了 Claude。", #"{"changes": []}"#, #"{"patches": "Claude"}"#, "{", #"{"patches": [1, }"#] {
            let (corrector, config, _) = corrector([bad])
            let result = try await corrector.correct(lines, terms: terms, config: config)
            #expect(result == TermCorrection(lines: lines, requests: 1, unreadReplies: 1), "\(bad)")
        }
        #expect(TermCorrector.parse(#"<think>{"patches": [1]}</think>{"patches": []}"#) == [])
        #expect(TermCorrector.parse(#"{"patches": [7, {"line": true, "start": 1.5, "original": 3}]}"#)
            == [TermCorrector.RawPatch(line: nil, start: nil, original: nil, suggested: nil, confidence: nil),
                TermCorrector.RawPatch(line: nil, start: nil, original: nil, suggested: nil, confidence: nil)])
    }

    @Test func overlapsAreDroppedAndCopiesMerge() {
        let lines = ["找章静谈"]
        let spots = [TermSpot(line: 0, start: 1, original: "章静", candidates: ["章经", "张静"]),
                     TermSpot(line: 0, start: 1, original: "章静谈", candidates: ["章经谈"])]
        let raw = TermCorrector.parse(reply(patch(0, 1, "章静", "章经"), patch(0, 1, "章静谈", "章经谈")))!
        #expect(TermCorrector.valid(raw, lines: lines, spots: spots).isEmpty)
        let copies = TermCorrector.parse(reply(patch(0, 1, "章静", "章经"), patch(0, 1, "章静", "章经", "low")))!
        #expect(TermCorrector.valid(copies, lines: lines, spots: spots)
            == [TermPatch(line: 0, start: 1, original: "章静", suggested: "章经", confidence: .low)])
        // A start far past the end does not trap.
        let far = TermCorrector.parse(#"{"patches": [{"line": 0, "start": 9223372036854775807, "original": "章静", "suggested": "章经"}]}"#)!
        #expect(TermCorrector.valid(far, lines: lines,
                                    spots: [TermSpot(line: 0, start: .max, original: "章静", candidates: ["章经"])]).isEmpty)
    }

    /// As written: a composed é and e + U+0301 are different originals (prd.md §5.15).
    @Test func originalsCompareAsWritten() {
        let lines = ["cafe\u{301} 里"]
        let spots = [TermSpot(line: 0, start: 0, original: "cafe\u{301}", candidates: ["Café"])]
        let composed = TermCorrector.parse(reply(patch(0, 0, "caf\u{E9}", "Café")))!
        #expect(TermCorrector.valid(composed, lines: lines, spots: spots).isEmpty)
        let decomposed = TermCorrector.parse(reply(patch(0, 0, "cafe\u{301}", "Café")))!
        #expect(TermCorrector.valid(decomposed, lines: lines, spots: spots).count == 1)
    }

    /// Two spellings of one place that Swift's `==` finds equal (K and the Kelvin sign U+212A are
    /// canonically equivalent) but that are different as written: both are kept as candidates,
    /// they overlap, so both are dropped. Comparing them by value once kept both and cut the line
    /// backwards (`4..<0`).
    @Test func equivalentSpellingsAtOnePlaceAreBothDropped() {
        let kelvin = "\u{212A}ilo"
        #expect(kelvin == "Kilo" && !TermCorrector.same(kelvin, "Kilo"))
        let lines = ["kilo 来了"]
        let spots = [TermSpot(line: 0, start: 0, original: "kilo", candidates: ["Kilo", kelvin])]
        let raw = TermCorrector.parse(reply(patch(0, 0, "kilo", "Kilo"), patch(0, 0, "kilo", kelvin)))!
        let valid = TermCorrector.valid(raw, lines: lines, spots: spots)
        #expect(valid.isEmpty)
        let result = TermCorrector.settle(lines, patches: valid) { _ in true }
        #expect(result.lines.map { Array($0.utf8) } == lines.map { Array($0.utf8) })
        // Patches are equal only as written.
        #expect(TermPatch(line: 0, start: 0, original: "kilo", suggested: "Kilo", confidence: .high)
            != TermPatch(line: 0, start: 0, original: "kilo", suggested: kelvin, confidence: .high))
    }

    /// `settle` is given patches from `valid`, which has no overlaps; given overlapping or
    /// out-of-line patches anyway, it skips them instead of trapping.
    @Test func settleSkipsPatchesItCannotPlace() {
        let lines = ["kilo 来了"]
        let patches = [TermPatch(line: 0, start: 0, original: "kilo", suggested: "Kilo", confidence: .high),
                       TermPatch(line: 0, start: 2, original: "lo 来", suggested: "x", confidence: .high),
                       TermPatch(line: 0, start: 6, original: "了了", suggested: "y", confidence: .high)]
        let result = TermCorrector.settle(lines, patches: patches) { _ in true }
        #expect(Array(result.lines[0].unicodeScalars) == Array("Kilo 来了".unicodeScalars))
        #expect(result.applied == [patches[0]])
        #expect(result.suggestions.isEmpty)
    }

    /// A term migrated from the old 纠错词库 was learned automatically too: the AI only suggests
    /// it until the user confirms it once (prd.md §5.15).
    @Test func legacyTermsAreSuggestedUntilConfirmed() async throws {
        let lines = ["跟张经确认。"]
        for (confirmed, applied) in [(0, false), (1, true)] {
            let (corrector, config, _) = corrector([reply(patch(0, 1, "张经", "章经"))])
            let terms = [term("章经", .person, source: .legacy, confirmed: confirmed, aliases: ["张经"])]
            let result = try await corrector.correct(lines, terms: terms, config: config)
            #expect(result.lines == [applied ? "跟章经确认。" : "跟张经确认。"], "\(confirmed)")
            #expect(result.applied.count == (applied ? 1 : 0) && result.suggestions.count == (applied ? 0 : 1))
        }
    }

    // MARK: the backend's cases (term-correct-cases.json)

    private struct Cases: Decodable {
        struct Term: Decodable {
            var canonical: String
            var kind: TermKind
            var note: String?
            var source: EntrySource
            var confirmedCount: Int
        }

        struct Spot: Decodable {
            var line, start: Int
            var original: String
            var candidates: [String]
        }

        struct Patch: Decodable {
            var line, start: Int
            var original, suggested: String
            var confidence: TermConfidence
        }

        struct Result: Decodable {
            var lines: [String]
            var applied, suggestions: [Patch]
            var unreadReplies: Int
        }

        struct Case: Decodable {
            var name: String
            var lines: [String]
            var spots: [Spot]
            var replies: [String]
            var messages: [String]
            var result: Result
        }

        struct Raw: Decodable {
            var line, start: Int?
            var original, suggested, confidence: String?
        }

        struct ParseSample: Decodable {
            var reply: String
            var patches: [Raw]?
        }

        var terms: [Term]
        var cases: [Case]
        var parse: [ParseSample]
    }

    /// The backend's term_correction.py ran these; the app must send the same messages and come
    /// out with the same lines, changes and suggestions.
    @Test func backendCasesComeOutTheSame() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/prompts/term-correct-cases.json")
        let fixture = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: url))
        let terms = fixture.terms.map {
            term($0.canonical, $0.kind, note: $0.note, source: $0.source, confirmed: $0.confirmedCount)
        }
        let confirmed = Set(terms.filter(\.isConfirmed).map(\.canonical))
        func patches(_ list: [Cases.Patch]) -> [TermPatch] {
            list.map { TermPatch(line: $0.line, start: $0.start, original: $0.original, suggested: $0.suggested,
                                 confidence: $0.confidence) }
        }
        #expect(fixture.cases.count == 7)
        for c in fixture.cases {
            let spots = c.spots.map { TermSpot(line: $0.line, start: $0.start, original: $0.original,
                                               candidates: $0.candidates) }
            let batches = TermCorrector.batches(spots)
            #expect(utf8(batches.map { TermCorrector.userMessage(lines: c.lines, spots: $0, terms: terms) })
                    == utf8(c.messages), "\(c.name)")
            var found: [TermPatch] = []
            var unread = 0
            for (batch, reply) in zip(batches, c.replies) {
                if let raw = TermCorrector.parse(reply) {
                    found += TermCorrector.valid(raw, lines: c.lines, spots: batch)
                } else {
                    unread += 1
                }
            }
            let result = TermCorrector.settle(c.lines, patches: found) { confirmed.contains($0) }
            #expect(utf8(result.lines) == utf8(c.result.lines), "\(c.name)")
            #expect(result.applied == patches(c.result.applied), "\(c.name)")
            #expect(result.suggestions == patches(c.result.suggestions), "\(c.name)")
            #expect(unread == c.result.unreadReplies, "\(c.name)")
        }
    }

    /// The backend's json.loads and the app's StrictJSON read the same replies the same way: an
    /// integer written `0.0`, a duplicate key, NaN, a lone surrogate, too deep nesting.
    @Test func backendParsesTheSame() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/prompts/term-correct-cases.json")
        let fixture = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: url))
        #expect(fixture.parse.count >= 30)
        for sample in fixture.parse {
            let expected = sample.patches?.map {
                TermCorrector.RawPatch(line: $0.line, start: $0.start, original: $0.original,
                                       suggested: $0.suggested, confidence: $0.confidence)
            }
            #expect(TermCorrector.parse(sample.reply) == expected, "\(sample.reply.debugDescription)")
        }
    }

    private func utf8(_ texts: [String]) -> [[UInt8]] {
        texts.map { Array($0.utf8) }
    }

    @Test func promptKeepsTheRules() {
        for rule in ["suggested 只能从这个位置的 candidates 里原样选一个", "不新造名字或词", "原样照抄",
                     #"{"patches": []}"#] {
            #expect(TermCorrector.systemPrompt.contains(rule))
        }
        #expect(TermCorrector.jsonString("a\"b\\c\n\u{1}\u{7F}é😀") == #""a\"b\\c\n\u0001"# + "\u{7F}é😀\"")
    }
}

// 术语与人名的 AI 裁决 (X23, ADR-015 items 3 and 8): the second step of term correction. Offline
// recall (`Glossary.Recall`) finds places that may be a glossary term written wrong; the user's
// own service (ADR-009) decides each one in context and answers with patches only. Separate from
// `Polisher`: polishing rewrites sentences, this changes nothing but the places it was shown.
//
// What is sent: only the lines with a candidate, 2 lines of context on each side, every place
// (line, start, original, candidate spellings) and the candidate terms with their notes. Never the
// whole transcript, the whole glossary or any audio. No candidate anywhere: no request at all
// (ADR-015 item 3), even when the transcript has names nobody checked; those go to a person.
//
// The backend sends the same prompt and reads replies by the same rules
// (backend/revive_api/term_correction.py; Fixtures/prompts/term-correct-*, PromptFixtureTests).

import Foundation
import Glossary

public enum TermConfidence: String, Codable, Sendable, CaseIterable {
    case high, medium, low
}

/// A place shown to the model: `original` at `start` in transcript line `line`, and the canonical
/// forms it may be, in the order recall found them. `start` counts Unicode scalars, as
/// `RecallCandidate.start` and Python's string indices do.
public struct TermSpot: Equatable, Sendable {
    public var line: Int
    public var start: Int
    public var original: String
    public var candidates: [String]

    public init(line: Int, start: Int, original: String, candidates: [String]) {
        self.line = line
        self.start = start
        self.original = original
        self.candidates = candidates
    }
}

/// `original` at `start` (Unicode scalars) in line `line` should read `suggested`. Equal only when
/// the texts are the same as written (Unicode scalars), not when Swift finds them canonically
/// equivalent: 「Kilo」 with K and with the Kelvin sign are different patches.
public struct TermPatch: Equatable, Sendable {
    public var line: Int
    public var start: Int
    public var original: String
    public var suggested: String
    public var confidence: TermConfidence

    public init(line: Int, start: Int, original: String, suggested: String, confidence: TermConfidence) {
        self.line = line
        self.start = start
        self.original = original
        self.suggested = suggested
        self.confidence = confidence
    }

    public static func == (a: TermPatch, b: TermPatch) -> Bool {
        a.line == b.line && a.start == b.start && a.confidence == b.confidence
            && TermCorrector.same(a.original, b.original) && TermCorrector.same(a.suggested, b.suggested)
    }
}

/// What the adjudication did. `applied` and `suggestions` give their `start` in `lines` as
/// returned, after the automatic changes: an applied patch's `suggested` is at `start` now (its
/// `original` is what was there, for undo), a suggestion's `original` is still at `start`.
public struct TermCorrection: Equatable, Sendable {
    /// The lines with the automatic changes made; as given when there were none.
    public var lines: [String]
    /// Changed without asking: high confidence and a confirmed term (`GlossaryTerm.isConfirmed`).
    public var applied: [TermPatch]
    /// Valid patches left for a person (the `suggestion` items of review_flag, prd.md §5.16).
    public var suggestions: [TermPatch]
    /// Requests sent; 0 when recall found nothing.
    public var requests: Int
    /// Replies that could not be read; their places are left as they were.
    public var unreadReplies: Int

    public init(lines: [String], applied: [TermPatch] = [], suggestions: [TermPatch] = [], requests: Int = 0,
                unreadReplies: Int = 0) {
        self.lines = lines
        self.applied = applied
        self.suggestions = suggestions
        self.requests = requests
        self.unreadReplies = unreadReplies
    }
}

public struct TermCorrector: Sendable {
    /// Lines of context on each side of a line with a place (ADR-015 item 8: 1 to 2).
    public static let contextLines = 2
    /// Lines with places per request, so a long transcript with many hits is split up.
    public static let spotLinesPerRequest = 30

    public let client: ChatClient

    public init(client: ChatClient = ChatClient()) {
        self.client = client
    }

    /// Recalls candidates in `lines` against `terms` and lets the service decide them. Returns
    /// without a request when nothing is recalled, even without a service. A reply that cannot
    /// be read changes nothing; network and service errors are thrown, as by `Polisher`.
    public func correct(_ lines: [String], terms: [GlossaryTerm], config: ServiceConfig) async throws
        -> TermCorrection {
        let batches = Self.batches(Self.spots(in: lines, terms: terms))
        guard !batches.isEmpty else { return TermCorrection(lines: lines) }
        guard config.isComplete else { throw AssistantError.notConfigured }
        var patches: [TermPatch] = []
        var unread = 0
        for spots in batches {
            try Task.checkCancellation()
            let reply = try await client.complete(config, system: Self.systemPrompt,
                                                  user: Self.userMessage(lines: lines, spots: spots, terms: terms),
                                                  json: true)
            if let raw = Self.parse(reply) {
                patches += Self.valid(raw, lines: lines, spots: spots)
            } else {
                unread += 1
            }
        }
        let confirmed = Set(terms.filter(\.isConfirmed).map { Array($0.canonical.unicodeScalars) })
        var result = Self.settle(lines, patches: patches) { confirmed.contains(Array($0.unicodeScalars)) }
        result.requests = batches.count
        result.unreadReplies = unread
        return result
    }

    // MARK: what is sent

    static let systemPrompt = """
        你在核对一段录音文字稿里的专有名词。语音识别常把术语、产品名、人名听成同音或近音的别的字。
        用户消息分三部分，每行一个 JSON：
        - 文字稿片段：line 是句号，text 是这一句
        - 要判断的位置：这一句里从 start 起的文字是 original（start 从 0 数起，一个字或一个字母算 1），candidates 是它可能的正确写法
        - 候选词条：canonical 是标准写法；kind 是 person（人名或称呼）或 term（术语、产品、组织）；note 是说明
        逐个位置按上下文判断 original 是不是 candidates 里的某个词被听错了：
        - 确实听错了才给补丁，suggested 只能从这个位置的 candidates 里原样选一个
        - original 本身说得通（是一个正常的词，或者就是另一个人的名字）时不给补丁
        - line、start、original 原样照抄这个位置的值；不改别的字，不给没有列出的位置补丁，不新造名字或词
        confidence：high 是上下文足以确定，medium 是很可能但不确定，low 是猜测。
        只输出一个 JSON 对象，不要任何别的文字：{"patches": [{"line": 4, "start": 5, "original": "原文", "suggested": "候选里的写法", "confidence": "high"}]}
        没有要改的位置时输出 {"patches": []}。
        """

    /// One place per (line, start, length) that recall found, with the canonical forms in recall's
    /// order; sorted by line, start, then length.
    static func spots(in lines: [String], terms: [GlossaryTerm]) -> [TermSpot] {
        var spots: [TermSpot] = []
        for (index, line) in lines.enumerated() {
            var last: (start: Int, length: Int)?
            for candidate in Recall.candidates(in: line, terms: terms) {
                if let last, last == (candidate.start, candidate.length) {
                    spots[spots.count - 1].candidates.append(candidate.canonical)
                } else {
                    spots.append(TermSpot(line: index, start: candidate.start, original: candidate.original,
                                          candidates: [candidate.canonical]))
                }
                last = (candidate.start, candidate.length)
            }
        }
        return spots
    }

    /// The places split into requests of at most `spotLinesPerRequest` lines with places.
    static func batches(_ spots: [TermSpot]) -> [[TermSpot]] {
        var batches: [[TermSpot]] = []
        var lineCount = 0
        for spot in spots {
            if batches.last?.last?.line != spot.line {
                if batches.isEmpty || lineCount == spotLinesPerRequest {
                    batches.append([])
                    lineCount = 0
                }
                lineCount += 1
            }
            batches[batches.count - 1].append(spot)
        }
        return batches
    }

    /// The lines sent with `spots`: each line with a place and `contextLines` on each side.
    static func sentLines(_ spots: [TermSpot], count: Int) -> [Int] {
        var sent = Set<Int>()
        for spot in spots {
            for index in max(0, spot.line - contextLines)...min(count - 1, spot.line + contextLines) {
                sent.insert(index)
            }
        }
        return sent.sorted()
    }

    /// The user message for one request. Each row is JSON written by hand, the way Python's
    /// `json.dumps(..., ensure_ascii=False)` writes it, so the backend sends the same bytes.
    static func userMessage(lines: [String], spots: [TermSpot], terms: [GlossaryTerm]) -> String {
        var rows = ["文字稿片段："]
        for index in sentLines(spots, count: lines.count) {
            rows.append(#"{"line": \#(index), "text": \#(jsonString(lines[index]))}"#)
        }
        rows += ["", "要判断的位置："]
        var named: [[Unicode.Scalar]] = []
        for spot in spots {
            let candidates = spot.candidates.map(jsonString).joined(separator: ", ")
            rows.append(#"{"line": \#(spot.line), "start": \#(spot.start), "original": \#(jsonString(spot.original)), "candidates": [\#(candidates)]}"#)
            for canonical in spot.candidates where !named.contains(Array(canonical.unicodeScalars)) {
                named.append(Array(canonical.unicodeScalars))
            }
        }
        rows += ["", "候选词条："]
        for canonical in named {
            guard let term = terms.first(where: { $0.canonical.unicodeScalars.elementsEqual(canonical) }) else {
                continue
            }
            var row = #"{"canonical": \#(jsonString(term.canonical)), "kind": "\#(term.kind.rawValue)""#
            if let note = term.note, !note.isEmpty { row += #", "note": \#(jsonString(note))"# }
            rows.append(row + "}")
        }
        return rows.joined(separator: "\n")
    }

    /// A JSON string literal as Python's `json.dumps(text, ensure_ascii=False)` writes it.
    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    // MARK: what comes back

    /// One entry of `patches` as the model wrote it; a field of the wrong type is nil. `line` and
    /// `start` are integers only as written without a fraction or exponent (`StrictJSON`).
    struct RawPatch: Equatable {
        var line: Int?
        var start: Int?
        var original: String?
        var suggested: String?
        var confidence: String?

        init(line: Int? = nil, start: Int? = nil, original: String? = nil, suggested: String? = nil,
             confidence: String? = nil) {
            self.line = line
            self.start = start
            self.original = original
            self.suggested = suggested
            self.confidence = confidence
        }

        init(_ entry: StrictJSON) {
            func integer(_ key: String) -> Int? {
                if case .integer(let value)? = entry[key] { return value }
                return nil
            }
            func string(_ key: String) -> String? {
                if case .string(let value)? = entry[key] { return value }
                return nil
            }
            self.init(line: integer("line"), start: integer("start"), original: string("original"),
                      suggested: string("suggested"), confidence: string("confidence"))
        }

        static func == (a: RawPatch, b: RawPatch) -> Bool {
            a.line == b.line && a.start == b.start && same(a.original, b.original)
                && same(a.suggested, b.suggested) && same(a.confidence, b.confidence)
        }
    }

    /// The `patches` of a reply: the JSON object from the first `{` to the last `}` after any
    /// `<think>` block, read by `StrictJSON` (the backend's `parse` reads it by the same rules).
    /// Nil when there is no such object, it cannot be read, or it has no `patches` array; then
    /// nothing is changed.
    static func parse(_ reply: String) -> [RawPatch]? {
        let scalars = Array(ChatClient.stripThinking(reply).unicodeScalars)
        guard let start = scalars.firstIndex(of: "{"), let end = scalars.lastIndex(of: "}"), start < end else {
            return nil
        }
        var json = String.UnicodeScalarView()
        json.append(contentsOf: scalars[start...end])
        guard case .array(let entries)? = StrictJSON.read(String(json))?["patches"] else { return nil }
        return entries.map(RawPatch.init)
    }

    /// The patches that hold, in (line, start) order. A patch is kept only when it names a place
    /// that was sent (same line, start and original), the text there is still `original` (as
    /// written: Unicode scalars), and `suggested` is one of that place's candidates — so a name
    /// or word that is not in the glossary is never written in. A missing or unknown confidence
    /// counts as low. Copies of one patch become one, with the lowest confidence; patches that
    /// overlap in a line are all dropped, so the result does not depend on their order.
    static func valid(_ raw: [RawPatch], lines: [String], spots: [TermSpot]) -> [TermPatch] {
        var kept: [TermPatch] = []
        for patch in raw {
            guard let line = patch.line, let start = patch.start, let original = patch.original,
                  let suggested = patch.suggested, line >= 0, line < lines.count, start >= 0,
                  let spot = spots.first(where: {
                      $0.line == line && $0.start == start && same($0.original, original)
                  }) else { continue }
            let text = Array(lines[line].unicodeScalars)
            let length = original.unicodeScalars.count
            guard length > 0, start <= text.count - length,
                  text[start..<start + length].elementsEqual(original.unicodeScalars),
                  !suggested.isEmpty, !same(suggested, original),
                  spot.candidates.contains(where: { same($0, suggested) }) else { continue }
            let confidence = patch.confidence.flatMap(TermConfidence.init(rawValue:)) ?? .low
            let new = TermPatch(line: line, start: start, original: original, suggested: suggested,
                                confidence: confidence)
            if let i = kept.firstIndex(where: {
                $0.line == line && $0.start == start && same($0.original, original) && same($0.suggested, suggested)
            }) {
                kept[i].confidence = lower(kept[i].confidence, confidence)
            } else {
                kept.append(new)
            }
        }
        // By position in `kept`, never by value: two patches can be equal as Swift strings
        // (canonically equivalent) and still both be kept, being different as written.
        let clear = kept.indices.filter { i in
            !kept.indices.contains { j in
                i != j && kept[j].line == kept[i].line
                    && kept[j].start < kept[i].start + kept[i].original.unicodeScalars.count
                    && kept[i].start < kept[j].start + kept[j].original.unicodeScalars.count
            }
        }.map { kept[$0] }
        return clear.sorted { ($0.line, $0.start) < ($1.line, $1.start) }
    }

    /// Makes the patches whose confidence is high and whose `suggested` is a confirmed term, each
    /// at its own `start` only (another 李斌 in the same line stays), and returns the rest as
    /// suggestions. `patches` must come from `valid`: no two overlap.
    static func settle(_ lines: [String], patches: [TermPatch], confirmed: (String) -> Bool) -> TermCorrection {
        var out = lines
        var applied: [TermPatch] = []
        var suggestions: [TermPatch] = []
        for (index, line) in lines.enumerated() {
            let here = patches.filter { $0.line == index }.sorted { $0.start < $1.start }
            guard !here.isEmpty else { continue }
            let text = Array(line.unicodeScalars)
            var result = String.UnicodeScalarView()
            var cursor = 0
            for patch in here {
                // `valid` leaves no overlaps; should one get through, skip it rather than cut
                // `text` backwards.
                let end = patch.start + patch.original.unicodeScalars.count
                guard patch.start >= cursor, end <= text.count else { continue }
                result.append(contentsOf: text[cursor..<patch.start])
                var moved = patch
                moved.start = result.count
                if patch.confidence == .high && confirmed(patch.suggested) {
                    result.append(contentsOf: patch.suggested.unicodeScalars)
                    applied.append(moved)
                } else {
                    result.append(contentsOf: patch.original.unicodeScalars)
                    suggestions.append(moved)
                }
                cursor = end
            }
            result.append(contentsOf: text[cursor...])
            out[index] = String(result)
        }
        return TermCorrection(lines: out, applied: applied, suggestions: suggestions)
    }

    static func same(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.elementsEqual(b.unicodeScalars)
    }

    static func same(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): true
        case let (a?, b?): same(a, b)
        default: false
        }
    }

    private static func lower(_ a: TermConfidence, _ b: TermConfidence) -> TermConfidence {
        let order = TermConfidence.allCases
        return order.firstIndex(of: a)! > order.firstIndex(of: b)! ? a : b
    }
}

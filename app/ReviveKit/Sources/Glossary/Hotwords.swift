import Foundation

// Hotwords given to a recogniser while it transcribes (ADR-015 item 9, prd.md §5.15): the
// glossary's terms with 「ASR 热词提示」 on, people first, then the most recently confirmed, cut
// to what each engine takes. Every transcription entry point (on-device recognition, the
// OpenAI-compatible upload, mac-beanpod's engines) picks them through here, so the order and
// the cut are the same everywhere.

/// How many hotwords an engine takes.
public struct HotwordLimits: Equatable, Sendable {
    /// At most this many words.
    public var maxCount: Int
    /// At most this many characters in all, separators between words included (`nil`: no limit).
    /// A word that does not fit is left out whole, never cut in half.
    public var maxCharacters: Int?
    /// What goes between words when they are sent as one text (`Hotwords.prompt`).
    public var separator: String

    public init(maxCount: Int, maxCharacters: Int? = nil, separator: String = "、") {
        self.maxCount = maxCount
        self.maxCharacters = maxCharacters
        self.separator = separator
    }

    /// The system recogniser's `contextualStrings`: Apple suggests no more than 100 phrases.
    public static let onDevice = HotwordLimits(maxCount: 100)
    /// The `prompt` of an OpenAI-compatible `/audio/transcriptions`: Whisper reads at most 224
    /// tokens of it, and a Chinese character can take two, so stay well under.
    public static let transcriptionPrompt = HotwordLimits(maxCount: 50, maxCharacters: 100)
    /// Qwen3-ASR's system context (an experiment, off by default).
    public static let qwenContext = HotwordLimits(maxCount: 100, maxCharacters: 500)
}

public enum Hotwords {
    /// `words` in the order given, cut to `limits`: blank words and repeats (as written) are
    /// dropped, surrounding white space is trimmed, and a word that would pass the character
    /// limit is skipped whole while shorter ones after it may still fit.
    public static func fit(_ words: [String], _ limits: HotwordLimits) -> [String] {
        var out: [String] = [], seen = Set<Exact>(), used = 0
        let separator = limits.separator.count
        for raw in words {
            guard out.count < limits.maxCount else { break }
            let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty, !seen.contains(Exact(word)) else { continue }
            let cost = word.count + (out.isEmpty ? 0 : separator)
            if let max = limits.maxCharacters, used + cost > max { continue }
            seen.insert(Exact(word))
            out.append(word)
            used += cost
        }
        return out
    }

    /// The words as one text, for an engine that takes a prompt or a context; `nil` when there
    /// are none, so the request is sent exactly as without a glossary.
    public static func prompt(_ words: [String], _ limits: HotwordLimits) -> String? {
        let fitted = fit(words, limits)
        return fitted.isEmpty ? nil : fitted.joined(separator: limits.separator)
    }
}

extension Glossary {
    /// The terms that are hotwords, in the order they are given: only those with
    /// 「ASR 热词提示」 on; people before other terms; then terms the user has confirmed before
    /// those never confirmed; then the most recently changed first (confirming one changes it);
    /// last by canonical form, so the order never depends on how the terms were loaded.
    public var hotwordTerms: [GlossaryTerm] {
        terms.filter(\.asrHint).sorted { a, b in
            if (a.kind == .person) != (b.kind == .person) { return a.kind == .person }
            if (a.confirmedCount > 0) != (b.confirmedCount > 0) { return a.confirmedCount > 0 }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.canonical.unicodeScalars.lexicographicallyPrecedes(b.canonical.unicodeScalars) { $0.value < $1.value }
        }
    }

    /// The canonical forms of `hotwordTerms`, cut to `limits`. Empty when no term has
    /// 「ASR 热词提示」 on; callers then send exactly what they sent before X23.
    public func hotwords(_ limits: HotwordLimits) -> [String] {
        Hotwords.fit(hotwordTerms.map(\.canonical), limits)
    }
}

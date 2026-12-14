import Foundation

/// 边录边总结 (闻笺 features.md X33): while recording, every few minutes the analysis model
/// reads what has been said so far and gives the points so far. Only for the stage: the
/// recording's summary after it ends is made exactly as before, from the whole transcript, and
/// never sees these points. No model or no network: the recording goes on, without points.
nonisolated enum LivePoints {
    /// How often the points are brought up to date.
    static let interval: TimeInterval = 180
    /// New words needed since the last update, so a quiet stretch does not ask again.
    static let minimumNewCharacters = 120
    /// The newest this many characters are read; older talk is summed up by the points before.
    static let materialLimit = 8_000
    static let maxPoints = 6

    static let systemPrompt = """
        用户正在录音，下面是到目前为止的文字稿（实时识别，可能有错字），可能还附上了上一次的要点。
        用不超过 6 条写出到目前为止的要点，每条一行，以「- 」开头，每条不超过 30 个字。
        只写文字稿里有的，不要猜还没说到的；没有实质内容就只写「- 还没有要点」。
        """

    /// Due when the interval passed and enough was said since the last time.
    static func isDue(now: Date, last: Date?, characters: Int, charactersAtLast: Int) -> Bool {
        guard characters - charactersAtLast >= minimumNewCharacters else { return false }
        guard let last else { return true }
        return now.timeIntervalSince(last) >= interval
    }

    /// The newest part of the transcript with times, and the previous points.
    static func material(_ segments: [Segment], previous: [String]) -> String {
        var lines: [String] = []
        var length = 0
        for seg in segments.reversed() {
            let line = "[\(clockText(seg.start))] \(seg.text)"
            if length + line.count > materialLimit, !lines.isEmpty { break }
            lines.append(line)
            length += line.count + 1
        }
        var text = "文字稿：\n" + lines.reversed().joined(separator: "\n")
        if !previous.isEmpty { text = "上一次的要点：\n" + previous.map { "- " + $0 }.joined(separator: "\n") + "\n\n" + text }
        return text
    }

    /// The `- ` lines of the reply, at most `maxPoints`; 「还没有要点」 gives none.
    static func parse(_ reply: String) -> [String] {
        reply.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") || $0.hasPrefix("• ") || $0.hasPrefix("* ") }
            .map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "还没有要点" }
            .prefix(maxPoints)
            .map { $0 }
    }

    static func characters(_ segments: [Segment]) -> Int {
        segments.reduce(0) { $0 + $1.text.count }
    }

    static func clockText(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}

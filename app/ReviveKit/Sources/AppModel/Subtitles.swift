import Foundation
import Library

/// A run of transcript lines to share on its own (features.md X29): the audio from the first
/// line's start to the start of the line after the last (or the end of the recording).
public struct TranscriptClip: Equatable, Sendable {
    public let first: Int
    public let last: Int
    public let startMs: Int
    public let endMs: Int

    /// Nil when the lines are out of range or the recording has no length.
    public static func make(segments: [TranscriptSegment], first: Int, last: Int, durationMs: Int) -> TranscriptClip? {
        guard segments.indices.contains(first), segments.indices.contains(last), first <= last, durationMs > 0 else {
            return nil
        }
        let start = min(max(0, segments[first].startMs), durationMs)
        let next = last + 1 < segments.count ? segments[last + 1].startMs : durationMs
        let end = min(max(next, start), durationMs)
        guard end > start else { return nil }
        return TranscriptClip(first: first, last: last, startMs: start, endMs: end)
    }

    public var durationMs: Int { endMs - startMs }

    /// The lines, each led by its time in the recording, for the picture and the clipboard.
    public func text(of segments: [TranscriptSegment], name: (Int) -> String = Subtitles.speakerName) -> String {
        segments[first...last].map { segment in
            let who = segment.speaker.map { name($0) + "：" } ?? ""
            return "[\(RecordingText.clock(seconds: segment.startMs / 1000))] " + who + segment.text
        }.joined(separator: "\n")
    }
}

/// The transcript as subtitles (features.md X29): SubRip (`.srt`) and WebVTT (`.vtt`), for
/// video editors and players. Each line shows from its start until the next line starts, at
/// most `maxCueMs`, at least `minCueMs`.
public enum Subtitles {
    public static let maxCueMs = 10_000
    public static let minCueMs = 800

    /// 「发言人 1」 for speaker 0 (features.md X30).
    public static func speakerName(_ speaker: Int) -> String { "发言人 \(speaker + 1)" }

    /// Some line says who spoke: the speaker option is worth offering.
    public static func hasSpeakers(_ segments: [TranscriptSegment]) -> Bool {
        segments.contains { $0.speaker != nil }
    }

    public static func srt(_ segments: [TranscriptSegment], durationMs: Int, speakers: Bool, name: (Int) -> String = Subtitles.speakerName) -> String {
        cues(segments, durationMs: durationMs).enumerated().map { index, cue in
            let who = speakers ? cue.speaker.map { name($0) + "：" } ?? "" : ""
            return "\(index + 1)\n\(time(cue.start, comma: true)) --> \(time(cue.end, comma: true))\n\(who)\(cue.text)\n"
        }.joined(separator: "\n")
    }

    public static func vtt(_ segments: [TranscriptSegment], durationMs: Int, speakers: Bool, name: (Int) -> String = Subtitles.speakerName) -> String {
        let body = cues(segments, durationMs: durationMs).map { cue in
            let text = speakers ? cue.speaker.map { "<v \(escape(name($0)))>\(escape(cue.text))" } ?? escape(cue.text)
                : escape(cue.text)
            return "\(time(cue.start, comma: false)) --> \(time(cue.end, comma: false))\n\(text)\n"
        }
        return (["WEBVTT\n"] + body).joined(separator: "\n")
    }

    struct Cue: Equatable {
        var start: Int
        var end: Int
        var text: String
        var speaker: Int?
    }

    static func cues(_ segments: [TranscriptSegment], durationMs: Int) -> [Cue] {
        let lines = segments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return lines.enumerated().map { index, segment in
            let start = max(0, segment.startMs)
            var end = index + 1 < lines.count ? lines[index + 1].startMs : (durationMs > start ? durationMs : start + maxCueMs)
            end = min(end, start + maxCueMs)
            end = max(end, start + minCueMs)
            let text = segment.text.replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
            return Cue(start: start, end: end, text: text, speaker: segment.speaker)
        }
    }

    /// `00:01:02,345` (SRT) or `00:01:02.345` (WebVTT).
    static func time(_ ms: Int, comma: Bool) -> String {
        let ms = max(0, ms)
        return String(format: "%02d:%02d:%02d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60)
            + (comma ? "," : ".") + String(format: "%03d", ms % 1000)
    }

    /// WebVTT treats `<` and `&` as markup.
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

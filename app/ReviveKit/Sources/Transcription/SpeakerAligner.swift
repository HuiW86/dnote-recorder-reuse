import Foundation
import Library

/// A stretch of audio in which one voice speaks, as a diarizer reports it (ADR-016). `voice` is
/// the diarizer's own label; it only tells one voice from another within one recording.
public struct SpeakerTurn: Equatable, Sendable {
    public var startMs: Int
    public var endMs: Int
    public var voice: String

    public init(startMs: Int, endMs: Int, voice: String) {
        self.startMs = startMs
        self.endMs = endMs
        self.voice = voice
    }

    var lengthMs: Int { max(0, endMs - startMs) }
}

/// Who said each sentence (features.md X30, ADR-016 decision 4). Works on the sentences of any
/// of the three transcription paths, since it only needs where each one starts: a sentence runs
/// until the next one starts (the last until the end of the recording).
public enum SpeakerAligner {
    /// Below this much speech a voice's label is shown as 「待确认」 (ADR-016 decision 5).
    public static let steadySpeechMs = 30_000

    public struct Result: Equatable, Sendable {
        /// The sentences with `speaker` set: 0 for the voice that speaks first in the text, 1 for
        /// the next new one, and so on. nil where no voice was heard near the sentence.
        public var segments: [TranscriptSegment]
        /// How long each numbered speaker talks, in ms; index = speaker. Overlapping speech
        /// counts for everyone talking.
        public var speakingMs: [Int]
        /// Speakers with less than `steadySpeechMs` of speech.
        public var tentative: Set<Int>
        /// The diarizer's label of each numbered speaker; index = speaker. For putting the
        /// voice's embedding on the number (ADR-018).
        public var voices: [String] = []
    }

    /// Gives each sentence the voice whose turns overlap it most; ties go to the voice heard
    /// first. A sentence that no turn overlaps takes the nearest turn within `nearestWithinMs`,
    /// or none. Every earlier `speaker` is replaced: the result of a whole recording replaces
    /// labels given while recording (ADR-016 decision 1).
    public static func align(_ segments: [TranscriptSegment], turns: [SpeakerTurn], durationMs: Int,
                             nearestWithinMs: Int = 1_000) -> Result {
        let turns = turns.filter { $0.lengthMs > 0 }.sorted { ($0.startMs, $0.endMs) < ($1.startMs, $1.endMs) }
        var firstHeard: [String: Int] = [:]
        for (i, turn) in turns.enumerated() where firstHeard[turn.voice] == nil { firstHeard[turn.voice] = i }

        var voices: [String?] = []
        for (i, segment) in segments.enumerated() {
            let start = segment.startMs
            let next = i + 1 < segments.count ? segments[i + 1].startMs : durationMs
            let end = max(start, next)
            voices.append(voice(start: start, end: end, turns: turns, firstHeard: firstHeard,
                                nearestWithinMs: nearestWithinMs))
        }

        var number: [String: Int] = [:]
        for case let voice? in voices where number[voice] == nil { number[voice] = number.count }
        var speakingMs = Array(repeating: 0, count: number.count)
        for turn in turns {
            if let n = number[turn.voice] { speakingMs[n] += turn.lengthMs }
        }
        var out = segments
        for i in out.indices { out[i].speaker = voices[i].flatMap { number[$0] } }
        let tentative = Set(speakingMs.indices.filter { speakingMs[$0] < steadySpeechMs })
        var voiceOf = Array(repeating: "", count: number.count)
        for (voice, n) in number { voiceOf[n] = voice }
        return Result(segments: out, speakingMs: speakingMs, tentative: tentative, voices: voiceOf)
    }

    private static func voice(start: Int, end: Int, turns: [SpeakerTurn], firstHeard: [String: Int],
                              nearestWithinMs: Int) -> String? {
        var overlap: [String: Int] = [:]
        for turn in turns {
            if turn.startMs >= end { break }
            let shared = min(end, turn.endMs) - max(start, turn.startMs)
            if shared > 0 { overlap[turn.voice, default: 0] += shared }
        }
        if let best = overlap.max(by: { a, b in
            a.value != b.value ? a.value < b.value : firstHeard[a.key, default: .max] > firstHeard[b.key, default: .max]
        }) {
            return best.key
        }
        // No turn inside the sentence (a zero-length one, or speech the diarizer missed).
        var nearest: (gap: Int, voice: String)?
        for turn in turns {
            let gap = turn.endMs <= start ? start - turn.endMs : max(0, turn.startMs - end)
            if gap <= nearestWithinMs, nearest == nil || gap < nearest!.gap { nearest = (gap, turn.voice) }
        }
        return nearest?.voice
    }

    /// How long each numbered speaker talks, read back from stored sentences (a sentence lasts
    /// until the next one starts; the last until `durationMs`). Coarser than the diarizer's turns,
    /// which are not stored, but enough for 「发言占比」 and 「待确认」 after the page is reopened.
    public static func speakingMs(_ segments: [TranscriptSegment], durationMs: Int) -> [Int] {
        // Cloud transcripts may contain sparse or invalid IDs. Bound storage by input size.
        let limit = max(64, segments.count)
        let count = (segments.lazy.compactMap(\.speaker).filter { (0..<limit).contains($0) }.max() ?? -1) + 1
        var total = Array(repeating: 0, count: count)
        for (i, segment) in segments.enumerated() {
            guard let speaker = segment.speaker, total.indices.contains(speaker) else { continue }
            let next = i + 1 < segments.count ? segments[i + 1].startMs : durationMs
            total[speaker] += max(0, next - segment.startMs)
        }
        return total
    }

    /// Share of all speech per speaker, in whole percent that add up to 100 (largest
    /// remainders); empty when nobody spoke. For 「发言占比」 (features.md X30).
    public static func shares(_ speakingMs: [Int]) -> [Int] {
        let total = speakingMs.reduce(0, +)
        guard total > 0 else { return [] }
        let exact = speakingMs.map { Double($0) * 100 / Double(total) }
        var whole = exact.map { Int($0.rounded(.down)) }
        let order = exact.indices.sorted { a, b in
            let ra = exact[a] - Double(whole[a]), rb = exact[b] - Double(whole[b])
            return ra != rb ? ra > rb : a < b
        }
        for i in order.prefix(100 - whole.reduce(0, +)) { whole[i] += 1 }
        return whole
    }
}

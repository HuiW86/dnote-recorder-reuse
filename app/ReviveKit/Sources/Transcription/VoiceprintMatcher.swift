import Foundation
import Library

/// Puts names on the numbered speakers of a recording from the voiceprints the user kept
/// (features.md X38, ADR-018 decision 4). Pure: embeddings in, matches out.
public enum VoiceprintMatcher {
    /// Where the bands start. Cosine similarity of the diarizer's raw embeddings; provisional
    /// until the `asr-evaluation.md` §9 run on card recordings sets them (ADR-018 decision 10).
    /// Chosen on the safe side of FluidAudio's guide (cosine distance below 0.3: same speaker,
    /// very high confidence; below 0.5: high): better no name than a wrong one.
    public struct Thresholds: Equatable, Sendable {
        /// At or above: named automatically, shown as 「自动认出」.
        public var auto: Double
        /// At or above (and below `auto`): 「可能是 X？」.
        public var suggest: Double
        /// The best person must beat the next one by this much to be named automatically;
        /// otherwise it is only suggested.
        public var margin: Double

        public init(auto: Double = 0.70, suggest: Double = 0.50, margin: Double = 0.05) {
            self.auto = auto
            self.suggest = suggest
            self.margin = margin
        }

        public static let standard = Thresholds()
        /// 「只问不自动标」: the evaluation's wrong-name rate was above the user's limit
        /// (ADR-018 decision 10). Nothing reaches `auto`.
        public static let suggestOnly = Thresholds(auto: .infinity)
    }

    public struct Match: Equatable, Sendable {
        public var voiceprintId: UUID
        public var similarity: Double
        /// `.auto` or `.suggested`.
        public var kind: SpeakerMatch
    }

    /// One match per speaker number that has one. Each person goes to at most one speaker: the
    /// pair with the highest similarity is settled first, then the next among those left
    /// (a handful of speakers and people, so this greedy order is what a person would do too).
    /// A person's similarity to a voice is that of their closest sample. Speakers in `tentative`
    /// (too little speech, ADR-016 decision 5) are at most suggested.
    public static func match(speakers: [Int: [Float]], people: [UUID: [[Float]]], tentative: Set<Int> = [],
                             thresholds: Thresholds = .standard) -> [Int: Match] {
        match(scores: scores(speakers: speakers, people: people), tentative: tentative, thresholds: thresholds)
    }

    /// Each speaker's similarity to each person (their closest sample); people with no sample
    /// of the same length are left out. Logged for the threshold evaluation (asr-evaluation.md
    /// §9.5): numbers only, no embedding.
    public static func scores(speakers: [Int: [Float]], people: [UUID: [[Float]]]) -> [Int: [UUID: Double]] {
        var out: [Int: [UUID: Double]] = [:]
        for (speaker, voice) in speakers {
            for (person, samples) in people {
                guard let best = samples.compactMap({ cosine(voice, $0) }).max() else { continue }
                out[speaker, default: [:]][person] = best
            }
        }
        return out
    }

    /// The bands and the one-to-one assignment on similarities already worked out.
    /// `client/voiceprint_eval.py` repeats this exactly; change both together.
    public static func match(scores table: [Int: [UUID: Double]], tentative: Set<Int> = [],
                             thresholds: Thresholds = .standard) -> [Int: Match] {
        var scores: [(speaker: Int, person: UUID, similarity: Double)] = []
        var bySpeaker: [Int: [(person: UUID, similarity: Double)]] = [:]
        for (speaker, row) in table {
            for (person, best) in row {
                scores.append((speaker, person, best))
                bySpeaker[speaker, default: []].append((person, best))
            }
        }
        scores.sort { a, b in
            a.similarity != b.similarity ? a.similarity > b.similarity
                : (a.speaker, a.person.uuidString) < (b.speaker, b.person.uuidString)
        }

        var out: [Int: Match] = [:]
        var taken: Set<UUID> = []
        for score in scores where score.similarity >= thresholds.suggest {
            guard out[score.speaker] == nil, !taken.contains(score.person) else { continue }
            // The closest other person, taken or not: two people this close are not told apart.
            let runnerUp = (bySpeaker[score.speaker] ?? []).filter { $0.person != score.person }.map(\.similarity).max() ?? -1
            let clear = score.similarity - runnerUp >= thresholds.margin
            let sure = score.similarity >= thresholds.auto && clear && !tentative.contains(score.speaker)
            out[score.speaker] = Match(voiceprintId: score.person, similarity: score.similarity,
                                       kind: sure ? .auto : .suggested)
            taken.insert(score.person)
        }
        return out
    }

    /// Cosine similarity; nil for vectors of different length or with no length.
    public static func cosine(_ a: [Float], _ b: [Float]) -> Double? {
        guard a.count == b.count, !a.isEmpty else { return nil }
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in a.indices {
            let x = Double(a[i]), y = Double(b[i])
            dot += x * y
            na += x * x
            nb += y * y
        }
        guard na > 0, nb > 0 else { return nil }
        return dot / (na.squareRoot() * nb.squareRoot())
    }

    /// Mean of several embeddings, each weighted (by speech length); nil when there are none or
    /// they differ in length.
    public static func mean(_ embeddings: [(vector: [Float], weight: Double)]) -> [Float]? {
        guard let first = embeddings.first?.vector, !first.isEmpty,
              embeddings.allSatisfy({ $0.vector.count == first.count }) else { return nil }
        let total = embeddings.reduce(0) { $0 + max(0, $1.weight) }
        guard total > 0 else { return nil }
        var sum = [Double](repeating: 0, count: first.count)
        for (vector, weight) in embeddings where weight > 0 {
            for i in vector.indices { sum[i] += Double(vector[i]) * weight }
        }
        return sum.map { Float($0 / total) }
    }

    /// The rows to store for a recording after its speakers were worked out again (all old rows
    /// are replaced: the numbers now mean other voices).
    public static func rows(recordingId: UUID, matches: [Int: Match], people: [Voiceprint]) -> [RecordingSpeaker] {
        let names = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) })
        return matches.keys.sorted().compactMap { speaker in
            guard let match = matches[speaker], let name = names[match.voiceprintId] else { return nil }
            return RecordingSpeaker(recordingId: recordingId, speaker: speaker, name: name,
                                    voiceprintId: match.voiceprintId, match: match.kind, similarity: match.similarity)
        }
    }
}

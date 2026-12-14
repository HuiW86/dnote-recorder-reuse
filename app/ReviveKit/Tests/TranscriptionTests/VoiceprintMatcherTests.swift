import Foundation
import Library
import Testing
@testable import Transcription

// X38, ADR-018 decision 4: names on numbered speakers from kept voiceprints.
struct VoiceprintMatcherTests {
    /// A unit vector at `degrees` in the first two dimensions: cos(angle between two) is their
    /// similarity, so the bands are easy to hit.
    private func voice(_ degrees: Double) -> [Float] {
        let r = degrees * .pi / 180
        return [Float(cos(r)), Float(sin(r)), 0]
    }

    private let ana = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    private let bo = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    @Test func cosineAndMean() throws {
        #expect(try #require(VoiceprintMatcher.cosine([1, 0], [2, 0])) == 1)
        #expect(abs(try #require(VoiceprintMatcher.cosine([1, 0], [0, 3]))) < 1e-9)
        #expect(VoiceprintMatcher.cosine([1, 0], [1, 0, 0]) == nil)
        #expect(VoiceprintMatcher.cosine([0, 0], [1, 0]) == nil)
        #expect(VoiceprintMatcher.mean([(vector: [1, 0], weight: 3), (vector: [0, 1], weight: 1)]) == [0.75, 0.25])
        #expect(VoiceprintMatcher.mean([(vector: [1, 0], weight: 1), (vector: [1], weight: 1)]) == nil)
        #expect(VoiceprintMatcher.mean([]) == nil)
    }

    /// cos 20° ≈ 0.94 auto; cos 55° ≈ 0.57 suggested; cos 70° ≈ 0.34 nothing.
    @Test func threeBands() {
        let out = VoiceprintMatcher.match(speakers: [0: voice(20), 1: voice(55), 2: voice(70)],
                                          people: [ana: [voice(0)]])
        #expect(out[0]?.voiceprintId == ana)
        #expect(out[0]?.kind == .auto)
        #expect(out[1] == nil)  // Ana is already speaker 0: one person, one speaker
        #expect(out[2] == nil)

        let alone = VoiceprintMatcher.match(speakers: [1: voice(55), 2: voice(70)], people: [ana: [voice(0)]])
        #expect(alone[1]?.kind == .suggested)
        #expect(alone[2] == nil)
    }

    /// The closest pair is settled first, so each person goes to the speaker most like them.
    @Test func oneToOneByClosestPairFirst() {
        let out = VoiceprintMatcher.match(speakers: [0: voice(30), 1: voice(85)],
                                          people: [ana: [voice(0)], bo: [voice(90)]])
        #expect(out[0]?.voiceprintId == ana)
        #expect(out[1]?.voiceprintId == bo)
        #expect(out[0]?.kind == .auto)
        #expect(out[1]?.kind == .auto)
    }

    /// Two people almost as close to a voice: only a suggestion, even above the auto band.
    @Test func tooCloseToTellIsOnlySuggested() {
        let out = VoiceprintMatcher.match(speakers: [0: voice(10)], people: [ana: [voice(9)], bo: [voice(11)]])
        #expect(out[0]?.kind == .suggested)
    }

    /// A person's closest sample counts (one from the card, one from the phone).
    @Test func closestSampleCounts() {
        let out = VoiceprintMatcher.match(speakers: [0: voice(85)], people: [ana: [voice(0), voice(80)]])
        #expect(out[0]?.kind == .auto)
        #expect((out[0]?.similarity ?? 0) > 0.99)
    }

    @Test func shortSpeechAndSuggestOnlyAreNeverAutomatic() {
        #expect(VoiceprintMatcher.match(speakers: [0: voice(5)], people: [ana: [voice(0)]], tentative: [0])[0]?.kind
                == .suggested)
        #expect(VoiceprintMatcher.match(speakers: [0: voice(5)], people: [ana: [voice(0)]], thresholds: .suggestOnly)[0]?.kind
                == .suggested)
    }

    /// Embeddings of another length (another model) are never compared.
    @Test func otherModelsDoNotMatch() {
        #expect(VoiceprintMatcher.match(speakers: [0: [1, 0]], people: [ana: [voice(0)]]).isEmpty)
    }

    @Test func rowsCarryTheNames() {
        let recording = UUID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let people = [Voiceprint(id: ana, name: "安娜", isMe: true, consentedAt: nil, createdAt: now, updatedAt: now)]
        let rows = VoiceprintMatcher.rows(recordingId: recording, matches: [
            1: .init(voiceprintId: ana, similarity: 0.9, kind: .auto),
            0: .init(voiceprintId: bo, similarity: 0.6, kind: .suggested),  // deleted meanwhile: left out
        ], people: people)
        #expect(rows == [RecordingSpeaker(recordingId: recording, speaker: 1, name: "安娜", voiceprintId: ana,
                                          match: .auto, similarity: 0.9)])
        #expect(rows[0].shownName == "安娜")
    }
}

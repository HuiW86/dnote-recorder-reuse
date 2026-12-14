import Foundation
import Testing
@testable import RevivePodApp

/// 闻笺 features.md X33 (T-M4-29): live text from the computer's sound and the provisional speaker.
struct LiveMixTests {
    @Test func oneSourceComesOutAsItIs() {
        var carry: [Float] = []
        #expect(LiveMix.combine(mic: [0.1, 0.2], system: nil, carry: &carry) == LiveMix.Chunk(mixed: [0.1, 0.2]))
        #expect(LiveMix.combine(mic: nil, system: [0.3], carry: &carry) == LiveMix.Chunk(mixed: [0.3]))
        #expect(LiveMix.combine(mic: nil, system: nil, carry: &carry).mixed.isEmpty)
        #expect(carry.isEmpty)
    }

    @Test func bothAreAddedOnTheMicrophonesClock() {
        var carry: [Float] = []
        // System sound ahead of the microphone waits for the next step.
        let first = LiveMix.combine(mic: [0.1, 0.1], system: [0.2, 0.2, 0.2], carry: &carry)
        #expect(first.mixed.count == 2)
        #expect(abs(first.mixed[0] - 0.3) < 1e-6)
        #expect(first.mic == [0.1, 0.1] && first.system == [0.2, 0.2])
        #expect(carry == [0.2])
        // System sound behind: the missing part is silence, the length is still the microphone's.
        let second = LiveMix.combine(mic: [0.1, 0.1, 0.1], system: [], carry: &carry)
        #expect(second.mixed.count == 3 && second.system == [0.2, 0, 0])
        #expect(carry.isEmpty)
        // Loud sums are clipped like the finished mix.
        #expect(LiveMix.combine(mic: [0.9], system: [0.9], carry: &carry).mixed == [1])
    }

    @Test func systemSoundFarAheadIsDropped() {
        var carry: [Float] = []
        _ = LiveMix.combine(mic: [], system: [Float](repeating: 0.1, count: LiveMix.carryLimit * 3), carry: &carry)
        #expect(carry.count == LiveMix.carryLimit)
    }

    @Test func provisionalSpeakerIsTheClearlyLouderSide() {
        let loud = [Float](repeating: 0.4, count: 320), quiet = [Float](repeating: 0.05, count: 320)
        let same = [Float](repeating: 0.3, count: 320), silent = [Float](repeating: 0, count: 320)
        #expect(LiveMix.provisionalSpeaker(mic: loud[...], system: quiet[...]) == LiveMix.me)
        #expect(LiveMix.provisionalSpeaker(mic: quiet[...], system: loud[...]) == LiveMix.other)
        #expect(LiveMix.provisionalSpeaker(mic: loud[...], system: same[...]) == nil)
        #expect(LiveMix.provisionalSpeaker(mic: silent[...], system: silent[...]) == nil)
        // One source only: no guess.
        #expect(LiveMix.provisionalSpeaker(mic: loud[...], system: []) == nil)
        #expect(LiveMix.provisionalName(LiveMix.me).contains("暂定"))
        #expect(LiveMix.provisionalName(LiveMix.other).contains("暂定"))
    }
}

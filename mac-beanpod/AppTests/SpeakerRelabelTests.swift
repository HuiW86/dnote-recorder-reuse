import Foundation
import Testing
import struct Transcription.SpeakerTurn
@testable import RevivePodApp

/// 闻笺 features.md X30 on the Mac: speakers worked out again after transcription, never over
/// the user's own marks or names, never touching the text.
struct SpeakerRelabelTests {
    private func recording(_ segments: [Segment], speakers: [String] = [], duration: TimeInterval = 60) -> RevivePodApp.Recording {
        var r = RevivePodApp.Recording(id: 1, size: 1, date: nil, duration: duration)
        r.segments = segments
        r.speakers = speakers
        return r
    }

    private let plain = [Segment(start: 0, text: "你好", clean: "你好。"), Segment(start: 20, text: "嗯 好的"),
                         Segment(start: 40, text: "那就这样")]
    private let twoVoices = [SpeakerTurn(startMs: 0, endMs: 19_000, voice: "S1"),
                             SpeakerTurn(startMs: 20_000, endMs: 39_000, voice: "S2"),
                             SpeakerTurn(startMs: 40_000, endMs: 60_000, voice: "S1")]

    @Test func skipsWhenOffUnsupportedOrModelsMissing() {
        let r = recording(plain)
        #expect(SpeakerRelabel.skip(enabled: false, supportedSystem: true, modelsPresent: true, recording: r) == .off)
        #expect(SpeakerRelabel.skip(enabled: true, supportedSystem: false, modelsPresent: true, recording: r) == .unsupportedSystem)
        #expect(SpeakerRelabel.skip(enabled: true, supportedSystem: true, modelsPresent: false, recording: r) == .modelsMissing)
        #expect(SpeakerRelabel.skip(enabled: true, supportedSystem: true, modelsPresent: true, recording: r) == nil)
    }

    @Test func skipsWhatTheUserMarkedOrNamed() {
        var marked = plain
        marked[1].speaker = 0
        #expect(SpeakerRelabel.skip(enabled: true, supportedSystem: true, modelsPresent: true,
                                    recording: recording(marked)) == .markedByHand)
        #expect(SpeakerRelabel.skip(enabled: true, supportedSystem: true, modelsPresent: true,
                                    recording: recording(plain, speakers: ["张三"])) == .markedByHand)
        #expect(SpeakerRelabel.skip(enabled: true, supportedSystem: true, modelsPresent: true,
                                    recording: recording([plain[0]])) == .tooShort)
    }

    @Test func numbersVoicesWithoutTouchingText() throws {
        let r = recording(plain)
        let out = try #require(SpeakerRelabel.apply(twoVoices, to: r, expectedStarts: SpeakerRelabel.starts(r)))
        #expect(out.segments.map(\.speaker) == [0, 1, 0])
        #expect(out.speakers == [String(localized: "说话人 \(1)"), String(localized: "说话人 \(2)")])
        #expect(out.segments.map(\.text) == r.segments.map(\.text))
        #expect(out.segments.map(\.clean) == r.segments.map(\.clean))
        #expect(out.transcript == r.transcript)
    }

    @Test func leavesItWhenTheTranscriptOrMarksChangedMeanwhile() {
        let r = recording(plain)
        let starts = SpeakerRelabel.starts(r)
        var retranscribed = r
        retranscribed.segments = [Segment(start: 0, text: "新"), Segment(start: 30, text: "文字稿")]
        #expect(SpeakerRelabel.apply(twoVoices, to: retranscribed, expectedStarts: starts) == nil)
        var named = r
        named.speakers = ["李四"]
        #expect(SpeakerRelabel.apply(twoVoices, to: named, expectedStarts: starts) == nil)
        var marked = r
        marked.segments[0].speaker = 0
        #expect(SpeakerRelabel.apply(twoVoices, to: marked, expectedStarts: starts) == nil)
    }

    /// #240: re-transcribing replaces the sentences without speakers but keeps the names the user
    /// gave. New voice numbers would land those names on whoever is voice 1, 2… now, so the
    /// recording is left alone and the names stay as they are; nothing deletes them.
    @Test func namesGivenBeforeRetranscribingAreKeptNotReassigned() {
        var named = plain
        named[0].speaker = 1
        named[1].speaker = 0
        var r = recording(named, speakers: ["张三", "李四"])
        // What `run` writes when it transcribes again: new sentences, no speaker on them.
        r.segments = [Segment(start: 0, text: "重新转写的第一句"), Segment(start: 25, text: "第二句"),
                      Segment(start: 45, text: "第三句")]
        #expect(SpeakerRelabel.skip(enabled: true, supportedSystem: true, modelsPresent: true, recording: r) == .markedByHand)
        #expect(SpeakerRelabel.apply(twoVoices, to: r, expectedStarts: SpeakerRelabel.starts(r)) == nil)
        #expect(r.speakers == ["张三", "李四"])
    }

    @Test func oneVoiceOrNoneWritesNothing() {
        let r = recording(plain)
        let starts = SpeakerRelabel.starts(r)
        #expect(SpeakerRelabel.apply([SpeakerTurn(startMs: 0, endMs: 60_000, voice: "S1")], to: r, expectedStarts: starts) == nil)
        #expect(SpeakerRelabel.apply([], to: r, expectedStarts: starts) == nil)
    }
}

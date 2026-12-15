import AVFoundation
import Foundation
import Testing
@testable import RevivePodApp

/// #240: stopping a Mac recording cuts every track at once; pausing keeps the paused sound out of
/// live text even when resumed before the live loop looks again (it looks every 700 ms); a stopped
/// recording's live text, still finishing, never touches the next recording.
@MainActor
struct MacRecordingStopTests {
    /// A capture source the way `LiveDownmix` behaves: gated sound is dropped on arrival, sound
    /// already waiting stays.
    final class Source {
        var gated = false
        var stopped = false
        private var buffer: [Float] = []
        func arrive(_ samples: [Float]) { if !gated { buffer += samples } }
        func take() -> [Float] { defer { buffer = [] }; return buffer }
    }

    private func feed(mic: Source?, system: Source?) -> MacLiveFeed {
        MacLiveFeed(takeMic: mic.map { m in { m.take() } }, takeSystem: system.map { s in { s.take() } },
                    gate: { on in mic?.gated = on; system?.gated = on },
                    stop: { mic?.stopped = true; system?.gated = true })
    }

    @Test func quickPauseAndResumeLeavesNoPausedMicrophoneSound() {
        let mic = Source()
        let live = feed(mic: mic, system: nil)
        mic.arrive([0.1, 0.1])                 // before the pause, not yet taken by the loop
        live.setPaused(true)
        mic.arrive([0.9, 0.9, 0.9])            // spoken while paused
        live.setPaused(false)                  // resumed well within 700 ms: the loop never saw the pause
        mic.arrive([0.2])
        // What came before the pause is kept, what was said during it is not.
        #expect(live.take() == LiveMix.Chunk(mixed: [0.1, 0.1, 0.2]))
    }

    @Test func pauseKeepsBothSourcesOnOneClock() {
        let mic = Source(), system = Source()
        let live = feed(mic: mic, system: system)
        mic.arrive([0.1, 0.1])
        system.arrive([0.2, 0.2, 0.2, 0.2])    // system sound ahead of the microphone
        live.setPaused(true)
        mic.arrive([0.5]); system.arrive([0.5])
        live.setPaused(false)
        mic.arrive([0.1, 0.1])
        system.arrive([0.3, 0.3])
        let chunk = live.take()
        // Before the pause: mixed on the microphone's clock; the system sound that ran ahead is
        // dropped so it does not land on the sound after resuming.
        #expect(chunk.mic == [0.1, 0.1, 0.1, 0.1])
        #expect(chunk.system == [0.2, 0.2, 0.3, 0.3])
        #expect(chunk.mixed.count == 4)
        #expect(abs(chunk.mixed[2] - 0.4) < 1e-6)
    }

    @Test func pausingTwiceOrAfterClosingChangesNothing() {
        let mic = Source()
        let live = feed(mic: mic, system: nil)
        mic.arrive([0.1])
        live.setPaused(true)
        live.setPaused(true)                    // the earlier sound is not taken twice or lost
        #expect(live.take() == LiveMix.Chunk(mixed: [0.1]))
        live.setPaused(false)
        live.close()
        live.setPaused(false)                   // a resume after stopping does not reopen the sources
        #expect(mic.gated && live.isClosed)
    }

    @Test func closingCutsBothSourcesButKeepsTheTail() {
        let mic = Source(), system = Source()
        let live = feed(mic: mic, system: system)
        mic.arrive([0.1, 0.1]); system.arrive([0.1, 0.1])
        live.close()
        #expect(live.isClosed && mic.stopped && mic.gated && system.gated)
        mic.arrive([0.5]); system.arrive([0.5])  // after the stop: never reaches live text
        let tail = live.take()
        #expect(tail.mic == [0.1, 0.1] && tail.system == [0.1, 0.1])
        #expect(live.take().mixed.isEmpty)
    }

    @Test func gatedDownmixDropsArrivingSoundButKeepsWhatWaits() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        func buffer() throws -> AVAudioPCMBuffer {
            let b = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600))
            b.frameLength = 1600
            for i in 0..<1600 { b.floatChannelData![0][i] = 0.25 }
            return b
        }
        let live = LiveDownmix()
        live.append(try buffer())
        live.setGated(true)
        live.append(try buffer())
        let waiting = live.take()
        #expect(waiting.count > 1000 && waiting.count <= 1600 + 32)
        live.append(try buffer())
        #expect(live.take().isEmpty)
        live.setGated(false)
        live.append(try buffer())
        #expect(!live.take().isEmpty)
    }

    @Test func stoppingDetachesTheLiveTextAtOnce() {
        let store = BeanStore(forTesting: true)
        let mic = Source()
        let live = feed(mic: mic, system: nil)
        store.macLiveGeneration = 3
        store.macLiveFeed = live
        store.liveTask = Task {}
        let ending = store.detachMacLiveText()
        #expect(ending?.generation == 3)
        #expect(ending?.task != nil)
        #expect(store.macLiveFeed == nil && store.liveTask == nil)
        #expect(live.isClosed && mic.stopped)
        // Nothing live running: nothing to detach.
        #expect(store.detachMacLiveText() == nil)
    }

    @Test func anOldRecordingsEndingLeavesTheNewOneAlone() async {
        let store = BeanStore(forTesting: true)
        let old = Task<Void, Never> {}
        // The next recording already started its own live text.
        let newer = feed(mic: Source(), system: nil)
        let newerTask = Task<Void, Never> {}
        store.macLiveGeneration = 2
        store.macLiveFeed = newer
        store.liveTask = newerTask
        store.liveActive = true
        await store.endMacLiveText(MacLiveEnding(task: old, generation: 1))
        #expect(store.liveActive)
        #expect(store.macLiveFeed === newer && !newer.isClosed)
        #expect(store.liveTask == newerTask)
    }

    @Test func theCurrentRecordingsEndingSwitchesLiveTextOff() async {
        let store = BeanStore(forTesting: true)
        store.macLiveGeneration = 4
        store.liveActive = true
        store.livePending = 1.5
        await store.endMacLiveText(MacLiveEnding(task: Task {}, generation: 4))
        #expect(!store.liveActive)
        #expect(store.livePending == 0)
    }

    /// A live-points request asked during one recording and answered after the next one began
    /// writes nothing on the new stage and does not hold the new one's first request back.
    @Test func anOldRecordingsLivePointsReplyStaysOffTheNextStage() {
        let store = BeanStore(forTesting: true)
        store.resetLiveStage()
        let old = store.liveStageSession
        store.liveSegments = [Segment(start: 0, text: "上一条的实时字幕", speaker: LiveMix.other)]
        store.livePointsBusy = true                       // the old request is still out
        store.resetLiveStage()                            // the next recording starts
        #expect(store.liveSegments.isEmpty && !store.livePointsBusy)
        store.finishLivePoints(.success("- 上一条的要点"), session: old, characters: 300,
                               at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(store.livePoints.isEmpty)
        #expect(store.livePointsAt == nil && store.livePointsCharacters == 0)
        #expect(!store.livePointsBusy)
        store.finishLivePoints(.failure(URLError(.notConnectedToInternet)), session: old, characters: 300, at: .now)
        #expect(store.livePointsAt == nil)
    }

    @Test func theCurrentRecordingsLivePointsReplyIsShown() {
        let store = BeanStore(forTesting: true)
        store.resetLiveStage()
        store.livePointsBusy = true
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        store.finishLivePoints(.success("- 预算十万\n- 周三上线"), session: store.liveStageSession, characters: 240, at: at)
        #expect(store.livePoints == ["预算十万", "周三上线"])
        #expect(store.livePointsAt == at && store.livePointsCharacters == 240 && !store.livePointsBusy)
        // Offline: the points stay, the clock moves so it waits for the next interval.
        let later = at.addingTimeInterval(180)
        store.livePointsBusy = true
        store.finishLivePoints(.failure(URLError(.notConnectedToInternet)), session: store.liveStageSession, characters: 400, at: later)
        #expect(store.livePoints == ["预算十万", "周三上线"])
        #expect(store.livePointsAt == later && store.livePointsCharacters == 240 && !store.livePointsBusy)
    }

    /// A card recording started while the last Mac recording's live text still finishes: the Mac
    /// one's ending leaves the card's live text on.
    @Test func aMacEndingLeavesACardRecordingStartedMeanwhileAlone() async {
        let store = BeanStore(forTesting: true)
        store.macLiveGeneration = 5
        let ending = MacLiveEnding(task: Task {}, generation: 5)
        store.resetLiveStage()                            // what the card's `beginLiveTranscript` does
        store.liveActive = true
        store.livePending = 0.4
        await store.endMacLiveText(ending)
        #expect(store.liveActive && store.livePending == 0.4)
    }

    /// The next recording's request is out (busy): the old recording's reply, success or failure,
    /// neither shows nor frees the new one, so no second request goes out alongside it.
    @Test func anOldReplyNeverFreesTheNewRequest() {
        let store = BeanStore(forTesting: true)
        store.resetLiveStage()
        let old = store.liveStageSession
        store.resetLiveStage()
        store.livePointsBusy = true                       // the new recording's own request
        store.finishLivePoints(.success("- 上一条的要点"), session: old, characters: 300, at: .now)
        #expect(store.livePointsBusy && store.livePoints.isEmpty && store.livePointsAt == nil)
        store.finishLivePoints(.failure(URLError(.notConnectedToInternet)), session: old, characters: 300, at: .now)
        #expect(store.livePointsBusy && store.livePointsAt == nil)
    }

    /// The old Mac recording's last sentence, finishing after the next recording began, is not
    /// added to the new subtitles and leaves the new stage's numbers alone.
    @Test func anOldTailIsNotAddedToTheNewSubtitles() async {
        let store = BeanStore(forTesting: true)
        store.macLiveGeneration = 7
        store.resetLiveStage()                            // the next recording (Mac or card)
        let newer = Segment(start: 0, text: "新录音的第一句")
        store.liveSegments = [newer]
        store.livePending = 0.3
        var tail = LiveMix.Chunk(mixed: [Float](repeating: 0.3, count: 32_000),
                                 mic: [Float](repeating: 0.3, count: 32_000), system: [Float](repeating: 0, count: 32_000))
        let before = tail
        var offset = 48_000
        await store.macLiveStep(&tail, offset: &offset, final: true, generation: 7)
        #expect(store.liveSegments == [newer])
        #expect(store.livePending == 0.3)
        #expect(tail == before && offset == 48_000)
    }

    /// The card's real entry (`beginLiveTranscript`, from 「开始录音」 and the card's own button):
    /// a new recording clears what the previous one left even when live text cannot start; a
    /// resumed one (`reset: false`) keeps its subtitles, points and request.
    @Test func cardEntryClearsANewStageAndKeepsAResumedOne() {
        let key = "liveTranscribe"
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let store = BeanStore(forTesting: true)
        store.settings.liveTranscribe = false            // live text cannot start: only the stage matters
        func fill() {
            store.liveActive = true
            store.livePending = 1.5
            store.liveSegments = [Segment(start: 0, text: "上一条 Mac 录音的字幕", speaker: LiveMix.other)]
            store.livePoints = ["上一条的要点"]
            store.livePointsAt = Date(timeIntervalSince1970: 1_800_000_000)
            store.livePointsCharacters = 120
            store.livePointsBusy = true
        }

        fill()
        let session = store.liveStageSession, generation = store.macLiveGeneration
        store.beginLiveTranscript(reset: false)
        #expect(store.liveActive && store.livePending == 1.5)
        #expect(store.liveSegments.count == 1 && store.livePoints == ["上一条的要点"])
        #expect(store.livePointsCharacters == 120 && store.livePointsBusy)
        #expect(store.liveStageSession == session && store.macLiveGeneration == generation)

        store.beginLiveTranscript(reset: true)
        #expect(!store.liveActive && store.livePending == 0)
        #expect(store.liveSegments.isEmpty && store.livePoints.isEmpty && store.livePointsAt == nil)
        #expect(store.livePointsCharacters == 0 && !store.livePointsBusy)
        #expect(store.liveStageSession == session + 1 && store.macLiveGeneration == generation + 1)
    }
}

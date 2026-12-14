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
}

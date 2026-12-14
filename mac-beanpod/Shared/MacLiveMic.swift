import AVFoundation
import Foundation

/// 闻笺 X33: any sound that arrives, turned into 16 kHz mono for live text. Nothing here keeps
/// audio after it is taken.
nonisolated final class LiveDownmix: @unchecked Sendable {
    /// More than this waiting (nobody took it) is dropped from the front, so a stalled reader
    /// cannot grow memory without end.
    static let cap = 16_000 * 600
    private let lock = NSLock()
    private var buffer: [Float] = []
    private var converter: AVAudioConverter?
    private var source: AVAudioFormat?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    private var gated = false

    /// While gated (paused or stopped) arriving sound is thrown away; what is already waiting
    /// stays for `take()`. Takes effect for the next buffer, so a quick pause and resume can never
    /// let the paused sound through (#240).
    func setGated(_ on: Bool) { lock.withLock { gated = on } }

    /// Called on the capture's own queue, one buffer at a time.
    func append(_ pcm: AVAudioPCMBuffer) {
        if lock.withLock({ gated }) { return }
        if source != pcm.format {
            converter = AVAudioConverter(from: pcm.format, to: target)
            converter?.downmix = true          // stereo system sound: both channels, not just the left
            source = pcm.format
        }
        guard let converter, pcm.frameLength > 0 else { return }
        let ratio = target.sampleRate / pcm.format.sampleRate
        let capacity = AVAudioFrameCount(Double(pcm.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return pcm
        }
        guard error == nil, let data = out.floatChannelData else { return }
        let samples = Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
        lock.lock()
        // Gated while this buffer was converted: it belongs after the pause or the stop.
        if gated { lock.unlock(); return }
        buffer += samples
        if buffer.count > Self.cap { buffer.removeFirst(buffer.count - Self.cap) }
        lock.unlock()
    }

    /// What arrived since the last call.
    func take() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let out = buffer
        buffer = []
        return out
    }
}

/// 闻笺 X33: the Mac microphone's sound while it records. The file itself is still written by
/// `AVAudioRecorder`; this only listens alongside it.
nonisolated final class MacLiveMic: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let live = LiveDownmix()

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] pcm, _ in
            self?.live.append(pcm)
        }
        engine.prepare()
        try engine.start()
    }

    /// Paused sound never reaches live text, even if live text does not look before resuming.
    func setPaused(_ on: Bool) { live.setGated(on) }

    func stop() {
        live.setGated(true)
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    func take() -> [Float] { live.take() }
}

/// 闻笺 X33: what live text listens to on the Mac — the microphone, the computer's own sound, or
/// both added together on the microphone's clock (the same way the finished file is mixed).
/// Pausing and closing gate both sources at once, the moment they happen (#240): the live loop
/// only looks every 700 ms, and a pause shorter than that must still leave nothing behind.
nonisolated final class MacLiveFeed: @unchecked Sendable {
    private let takeMic: (() -> [Float])?
    private let takeSystem: (() -> [Float])?
    private let gate: (Bool) -> Void
    private let stopSources: () -> Void
    private var carry: [Float] = []
    /// Sound from before the last pause, taken when the pause began so it is never mixed with
    /// what follows it.
    private var held = LiveMix.Chunk(mixed: [])
    private(set) var isPaused = false
    /// Closed when the recording stops: nothing more arrives, what is waiting can still be taken.
    private(set) var isClosed = false

    convenience init(mic: MacLiveMic?, system: LiveDownmix?) {
        self.init(takeMic: mic.map { m in { m.take() } }, takeSystem: system.map { s in { s.take() } },
                  gate: { on in mic?.setPaused(on); system?.setGated(on) },
                  stop: { mic?.stop(); system?.setGated(true) })
    }

    /// Sources as plain functions, so pausing and closing can be tested without audio hardware.
    init(takeMic: (() -> [Float])?, takeSystem: (() -> [Float])?, gate: @escaping (Bool) -> Void,
         stop: @escaping () -> Void) {
        self.takeMic = takeMic
        self.takeSystem = takeSystem
        self.gate = gate
        self.stopSources = stop
        // Sound captured before the microphone started is not on the microphone's clock.
        if takeMic != nil { _ = takeSystem?() }
    }

    /// Called only on the main actor (the live loop, pause, resume, stop).
    func take() -> LiveMix.Chunk {
        var out = held
        held = LiveMix.Chunk(mixed: [])
        LiveMix.append(&out, LiveMix.combine(mic: takeMic?(), system: takeSystem?(), carry: &carry))
        return out
    }

    /// Pausing gates both sources together, sets aside what came before, and drops system sound
    /// still waiting for the microphone, so the two stay on one clock after resuming.
    func setPaused(_ on: Bool) {
        guard !isClosed, on != isPaused else { return }
        isPaused = on
        gate(on)
        if on {
            held = take()
            carry = []
        }
    }

    /// The recording stopped: cut both sources now; live text then takes what is left and ends.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        gate(true)
        stopSources()
    }
}

/// 闻笺 X33: adding the two live sources, kept free of audio frameworks so it can be tested.
nonisolated enum LiveMix {
    /// System sound waiting for the microphone beyond this is old and dropped (1 s).
    static let carryLimit = 16_000

    /// One live step's sound. With both sources, `mic` and `system` are the two parts on the
    /// same clock as `mixed` (same length), kept to guess who spoke; with one source they are empty.
    struct Chunk: Equatable {
        var mixed: [Float]
        var mic: [Float] = []
        var system: [Float] = []
    }

    /// Puts `next` after `chunk`.
    static func append(_ chunk: inout Chunk, _ next: Chunk) {
        chunk.mixed += next.mixed
        chunk.mic += next.mic
        chunk.system += next.system
    }

    /// Only one source: that source as it is. Both: the microphone decides how much comes out
    /// (its clock is the recording's); system sound is added sample by sample and what is ahead
    /// waits in `carry` for the next call.
    static func combine(mic: [Float]?, system: [Float]?, carry: inout [Float]) -> Chunk {
        guard let mic else { return Chunk(mixed: system ?? []) }
        guard let system else { return Chunk(mixed: mic) }
        carry += system
        let n = min(carry.count, mic.count)
        var out = mic
        var part = [Float](repeating: 0, count: mic.count)
        for i in 0..<n {
            part[i] = carry[i]
            out[i] = max(-1, min(1, out[i] + carry[i]))
        }
        carry.removeFirst(n)
        if carry.count > carryLimit { carry.removeFirst(carry.count - carryLimit) }
        return Chunk(mixed: out, mic: mic, system: part)
    }

    /// Provisional speaker numbers while recording microphone + computer sound (闻笺 X33):
    /// the microphone is the user, the computer's sound is the other side.
    static let me = 0, other = 1
    /// One side must be this many times as loud (energy, about 6 dB) to be named.
    static let dominance: Float = 4

    /// Who a piece of live text is, by which part was louder; nil when neither clearly was (both
    /// talking, or the speakers' sound leaking into the microphone at the same level). Only a
    /// guess for the stage: the finished recording is transcribed again from the file and these
    /// numbers are not kept.
    static func provisionalSpeaker(mic: ArraySlice<Float>, system: ArraySlice<Float>) -> Int? {
        guard !mic.isEmpty, mic.count == system.count else { return nil }
        let a = mic.reduce(0) { $0 + $1 * $1 }, b = system.reduce(0) { $0 + $1 * $1 }
        if a >= b * dominance, a > 0 { return me }
        if b >= a * dominance, b > 0 { return other }
        return nil
    }

    /// The label on the stage. Always says 暂定.
    static func provisionalName(_ speaker: Int) -> String {
        speaker == me ? String(localized: "我（暂定）") : String(localized: "对方（暂定）")
    }
}

/// A stopped recording's live text, finishing its last sentence (#240).
struct MacLiveEnding {
    let task: Task<Void, Never>?
    /// `BeanStore.macLiveGeneration` of that recording; a newer one means another recording began.
    let generation: Int
}

extension BeanStore {
    /// Live text while recording on the Mac (闻笺 X33): the microphone, the computer's sound or
    /// both. Cut at pauses like the card's live stream (`lastPause`), transcribed by the same
    /// on-device model. Paused time is not counted, so the times match the recording.
    func beginMacLiveText() {
        // A new recording: whatever the previous one's live text still does no longer counts (#240).
        macLiveGeneration += 1
        let generation = macLiveGeneration
        refreshASRAvailability()
        let systemLive = macTap?.live
        // Still on from the previous recording's live text while it finishes; the card's own live
        // text (`live`) is not ours to switch off.
        if live == nil { liveActive = false }
        guard settings.liveTranscribe, asrAvailable else {
            macTap?.setFeedsLive(false)
            liveNote = settings.liveTranscribe && !asrAvailable
                ? String(localized: "这次不能实时出字。") + localASR.shortReason : nil
            return
        }
        var mic: MacLiveMic?
        if macSource.usesMic {
            let m = MacLiveMic()
            do {
                try m.start()
                mic = m
            } catch {
                addLog("Mac 实时出字没听到麦克风：\(error.localizedDescription)")
            }
        }
        guard mic != nil || systemLive != nil else { return }
        let feed = MacLiveFeed(mic: mic, system: systemLive)
        macLiveFeed = feed
        liveActive = true
        let server = settings.llamaServerPath
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            await QwenASR.shared.warmUp(serverPath: server)
            var pending = LiveMix.Chunk(mixed: [])
            var offset = 0          // samples already cut, i.e. where `pending` starts
            // Paused time never reaches `feed` (it is gated at the pause), so the times still
            // match the recording without looking at the pause here.
            while let self, self.macLiveGeneration == generation, self.liveActive, !feed.isClosed, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700))
                guard self.macLiveGeneration == generation else { return }
                LiveMix.append(&pending, feed.take())
                await self.macLiveStep(&pending, offset: &offset, final: false, generation: generation)
            }
            // A newer recording began: this one's leftovers must not show on its stage.
            guard let self, self.macLiveGeneration == generation else { return }
            LiveMix.append(&pending, feed.take())       // the tail, cut off when recording stopped
            await self.macLiveStep(&pending, offset: &offset, final: true, generation: generation)
        }
    }

    /// Detaches the running live text from the store, synchronously, when the recording stops:
    /// both sources are cut now, and a recording started right afterwards gets fresh handles.
    /// Returns what `endMacLiveText` waits for.
    func detachMacLiveText() -> MacLiveEnding? {
        guard let feed = macLiveFeed else { return nil }
        feed.close()
        macLiveFeed = nil
        let task = liveTask
        liveTask = nil
        return MacLiveEnding(task: task, generation: macLiveGeneration)
    }

    /// Waits for the detached live text to write its last sentence. Touches the shared state
    /// (live flag, model) only while no newer recording has started (#240).
    func endMacLiveText(_ ending: MacLiveEnding?) async {
        guard let ending else { return }
        await ending.task?.value
        if macLiveGeneration == ending.generation {
            liveActive = false
            livePending = 0
        }
        // Another recording's live text, or the processing queue, may be using the model.
        if worker == nil, macLiveFeed == nil, live == nil { await QwenASR.shared.stop() }
    }

    private func macLiveStep(_ chunk: inout LiveMix.Chunk, offset: inout Int, final: Bool, generation: Int) async {
        guard macLiveGeneration == generation else { return }
        let pending = chunk.mixed
        let frames = pending.count / 320
        livePending = Double(frames) * 0.02
        guard frames >= (final ? 15 : 100) else { return }
        let cut: Int
        if final {
            cut = frames
        } else if let pause = Self.lastPause(in: pending, forced: frames >= 600) {
            cut = min(pause, frames)
        } else {
            return
        }
        guard cut > 0 else { return }
        let n = min(pending.count, cut * 320)
        let piece = Array(pending.prefix(n))
        let speaker = LiveMix.provisionalSpeaker(mic: chunk.mic.prefix(n), system: chunk.system.prefix(n))
        let start = Double(offset) / 16_000
        chunk.mixed.removeFirst(n)
        chunk.mic.removeFirst(min(chunk.mic.count, n))
        chunk.system.removeFirst(min(chunk.system.count, n))
        offset += n
        livePending = Double(chunk.mixed.count / 320) * 0.02
        guard Self.hasSpeech(piece),
              let text = try? await QwenASR.shared.transcribe(samples: piece, serverPath: settings.llamaServerPath,
                                                               context: settings.qwenContext),
              macLiveGeneration == generation,       // transcribing took a while: still this recording?
              !text.isEmpty, !Self.isFiller(text) else { return }
        liveSegments.append(Segment(start: start, text: applyVocabulary(text), speaker: speaker))
    }
}

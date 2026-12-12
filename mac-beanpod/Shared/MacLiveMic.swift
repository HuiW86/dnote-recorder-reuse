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

    /// Called on the capture's own queue, one buffer at a time.
    func append(_ pcm: AVAudioPCMBuffer) {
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

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    func take() -> [Float] { live.take() }
}

/// 闻笺 X33: what live text listens to on the Mac — the microphone, the computer's own sound, or
/// both added together on the microphone's clock (the same way the finished file is mixed).
nonisolated final class MacLiveFeed: @unchecked Sendable {
    private let mic: MacLiveMic?
    private let system: LiveDownmix?
    private var carry: [Float] = []

    init(mic: MacLiveMic?, system: LiveDownmix?) {
        self.mic = mic
        self.system = system
        // Sound captured before the microphone started is not on the microphone's clock.
        if mic != nil { _ = system?.take() }
    }

    /// Called only from the live loop.
    func take() -> LiveMix.Chunk {
        LiveMix.combine(mic: mic?.take(), system: system?.take(), carry: &carry)
    }

    /// While paused nothing counts; leftover system sound would land after the pause.
    func dropPending() {
        _ = take()
        carry = []
    }

    func stop() { mic?.stop() }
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

extension BeanStore {
    /// Live text while recording on the Mac (闻笺 X33): the microphone, the computer's sound or
    /// both. Cut at pauses like the card's live stream (`lastPause`), transcribed by the same
    /// on-device model. Paused time is not counted, so the times match the recording.
    func beginMacLiveText() {
        refreshASRAvailability()
        let systemLive = macTap?.live
        guard settings.liveTranscribe, asrAvailable else {
            macTap?.setFeedsLive(false)
            liveNote = settings.liveTranscribe && !asrAvailable
                ? String(localized: "还没有转写模型，这次不能实时出字。") : nil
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
            while let self, self.liveActive, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700))
                guard self.macRec == .recording else { feed.dropPending(); continue }   // paused: not counted
                let fresh = feed.take()
                pending.mixed += fresh.mixed
                pending.mic += fresh.mic
                pending.system += fresh.system
                await self.macLiveStep(&pending, offset: &offset, final: false)
            }
            if let self { await self.macLiveStep(&pending, offset: &offset, final: true) }
        }
    }

    func endMacLiveText() async {
        macTap?.setFeedsLive(false)
        guard let feed = macLiveFeed else { return }
        feed.stop()
        macLiveFeed = nil
        liveActive = false
        await liveTask?.value
        liveTask = nil
        if worker == nil { await QwenASR.shared.stop() }
    }

    private func macLiveStep(_ chunk: inout LiveMix.Chunk, offset: inout Int, final: Bool) async {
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
              !text.isEmpty, !Self.isFiller(text) else { return }
        liveSegments.append(Segment(start: start, text: applyVocabulary(text), speaker: speaker))
    }
}

import AVFoundation
import Foundation

/// 闻笺 X33: the Mac microphone's sound while it records, at 16 kHz mono, for live text. The file
/// itself is still written by `AVAudioRecorder`; this only listens alongside it. Nothing here
/// keeps audio after it is taken.
nonisolated final class MacLiveMic: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var buffer: [Float] = []
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    func start() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        converter = AVAudioConverter(from: format, to: target)
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] pcm, _ in
            self?.append(pcm)
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// What arrived since the last call.
    func take() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        let out = buffer
        buffer = []
        return out
    }

    private func append(_ pcm: AVAudioPCMBuffer) {
        guard let converter else { return }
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
        lock.lock(); buffer += samples; lock.unlock()
    }
}

extension BeanStore {
    /// Live text while recording the Mac microphone (闻笺 X33): cut at pauses like the card's
    /// live stream (`lastPause`), transcribed by the same on-device model. Paused time is not
    /// counted, so the times match the recording.
    func beginMacLiveText() {
        refreshASRAvailability()
        guard settings.liveTranscribe, asrAvailable, macSource.usesMic else {
            liveNote = settings.liveTranscribe && macSource.usesMic && !asrAvailable
                ? String(localized: "还没有转写模型，这次不能实时出字。") : nil
            return
        }
        let mic = MacLiveMic()
        do { try mic.start() } catch {
            addLog("Mac 实时出字没开始：\(error.localizedDescription)")
            return
        }
        macLiveMic = mic
        liveActive = true
        let server = settings.llamaServerPath
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            await QwenASR.shared.warmUp(serverPath: server)
            var pending: [Float] = []
            var offset = 0          // samples already cut, i.e. where `pending` starts
            while let self, self.liveActive, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700))
                let fresh = mic.take()
                guard self.macRec == .recording else { continue }      // paused: dropped, not counted
                pending += fresh
                await self.macLiveStep(&pending, offset: &offset, final: false)
            }
            if let self { await self.macLiveStep(&pending, offset: &offset, final: true) }
        }
    }

    func endMacLiveText() async {
        guard let mic = macLiveMic else { return }
        mic.stop()
        macLiveMic = nil
        liveActive = false
        await liveTask?.value
        liveTask = nil
        if worker == nil { await QwenASR.shared.stop() }
    }

    private func macLiveStep(_ pending: inout [Float], offset: inout Int, final: Bool) async {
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
        let piece = Array(pending.prefix(cut * 320))
        let start = Double(offset) / 16_000
        pending.removeFirst(min(pending.count, cut * 320))
        offset += cut * 320
        livePending = Double(pending.count / 320) * 0.02
        guard Self.hasSpeech(piece),
              let text = try? await QwenASR.shared.transcribe(samples: piece, serverPath: settings.llamaServerPath,
                                                               context: settings.qwenContext),
              !text.isEmpty, !Self.isFiller(text) else { return }
        liveSegments.append(Segment(start: start, text: applyVocabulary(text)))
    }
}

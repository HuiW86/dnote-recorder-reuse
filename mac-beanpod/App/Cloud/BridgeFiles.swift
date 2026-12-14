import AVFoundation
import BeanKit
import CryptoKit
import Foundation
import enum Player.RecordingExporter

/// Audio between beanpod's folder and the iCloud mirror (ADR-017 decision 5): beanpod keeps 16 kHz
/// WAV, which is too big for iCloud, so a Mac recording goes up as AAC; what comes from another
/// device is decoded back to beanpod's WAV. Runs off the main actor.
nonisolated enum BridgeFiles {
    struct NoAudio: LocalizedError {
        var errorDescription: String? { String(localized: "文件里没有能解码的音频") }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// beanpod's WAV as AAC in an .m4a, same rate and channels (32 kbit/s mono at 16 kHz: about
    /// 14 MB an hour instead of 115 MB). `rangeMs` limits it to that part (a clip, features.md X29).
    static func m4a(fromWAV wav: URL, to out: URL, rangeMs: Range<Int>? = nil) throws {
        let input = try AVAudioFile(forReading: wav)
        let format = input.processingFormat
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: input.fileFormat.sampleRate,
            AVNumberOfChannelsKey: input.fileFormat.channelCount,
            AVEncoderBitRateKey: 32_000 * Int(input.fileFormat.channelCount),
        ]
        try? FileManager.default.removeItem(at: out)
        let output = try AVAudioFile(forWriting: out, settings: settings, commonFormat: format.commonFormat,
                                     interleaved: format.isInterleaved)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768) else { throw NoAudio() }
        var frames: AVAudioFramePosition = 0
        let span = rangeMs.map { RecordingExporter.clipFrames($0, sampleRate: format.sampleRate, length: input.length) }
            ?? 0..<input.length
        input.framePosition = span.lowerBound
        while input.framePosition < span.upperBound {
            let left = min(AVAudioFramePosition(buffer.frameCapacity), span.upperBound - input.framePosition)
            try input.read(into: buffer, frameCount: AVAudioFrameCount(left))
            if buffer.frameLength == 0 { break }
            try output.write(from: buffer)
            frames += AVAudioFramePosition(buffer.frameLength)
        }
        output.close()
        guard frames > 0 else { throw NoAudio() }
    }

    /// Audio from another device as beanpod keeps it: an Ogg Opus file (a card recording) is kept
    /// as `ogg` and decoded to `wav`; anything else (AAC) is decoded to `wav` only. Returns its
    /// length in seconds.
    static func storeForBeanpod(audio: URL, wav: URL, ogg: URL) throws -> TimeInterval {
        if audio.pathExtension.lowercased() == "ogg" {
            let data = try Data(contentsOf: audio)
            let packets = OggOpus.packets(fromOgg: data)
            guard let first = packets.first, let perPacket = OggOpus.samplesPerPacket(first) else { throw NoAudio() }
            try data.write(to: ogg, options: .atomic)
            return try OpusDecoder.writeWAV(packets: packets, to: wav, framesPerPacket: UInt32(perPacket))
        }
        let samples = try QwenASR.loadMono16k(audio)
        guard !samples.isEmpty else { throw NoAudio() }
        try QwenASR.wav(samples).write(to: wav, options: .atomic)
        return TimeInterval(samples.count) / 16_000
    }
}

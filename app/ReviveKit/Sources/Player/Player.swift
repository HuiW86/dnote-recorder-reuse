// Playback and OGG export of stored recordings (features.md E1a).
//
// AVAudioPlayer reads the OGG Opus files directly on iOS 27 / macOS 27 (T-M1-04). Where it
// cannot (older systems, unverified), the file is decoded once to a PCM CAF under the library
// (`decoded/`, removed with the recording) and that copy is played instead (OggOpusDecoder).

import AVFoundation
import Foundation
import Glossary
import Library
import Observation

public enum PlayerError: Error, Equatable, Sendable {
    /// The OGG file is missing (deleted, or the library was restored without audio).
    case audioMissing
    /// The system player could not open the file.
    case cannotOpen
    /// A phone recording is running: playing would switch the shared audio session to
    /// output only and the recording would stop hearing anything (features.md X18).
    case microphoneBusy
}

@MainActor
@Observable
public final class RecordingPlayer: NSObject {
    public enum State: Equatable, Sendable {
        case idle, playing, paused
    }

    public private(set) var state: State = .idle
    /// Recording loaded in the player, if any.
    public private(set) var recordingId: UUID?
    public private(set) var duration: TimeInterval = 0
    /// Read on demand (e.g. from a TimelineView); not observed.
    public var currentTime: TimeInterval { player?.currentTime ?? 0 }

    @ObservationIgnored private let library: RecordingLibrary
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Bumped by every load and stop, so a decode that finishes late does not take over.
    @ObservationIgnored private var loadToken = 0
    /// Turned off by tests and the debug screen to exercise the decode fallback on systems that
    /// open OGG directly. Takes effect on the next load (a different recording, or after `stop`).
    @ObservationIgnored public var opensOggDirectly = true
    /// True while something records with the microphone (the phone recorder); `play` refuses then.
    @ObservationIgnored public var microphoneInUse: @MainActor () -> Bool = { false }
    /// Stops a 「听原声」 snippet at its end; cancelled by any pause, stop or other play.
    @ObservationIgnored private var snippetTask: Task<Void, Never>?
    /// Where the snippet playing now ends, in seconds; nil when none is playing.
    public private(set) var snippetEnd: TimeInterval?
    /// Bumped by every pause, stop and play, so a snippet still loading (decoding) when one of
    /// them comes in does not start afterwards.
    @ObservationIgnored private var snippetToken = 0

    public init(library: RecordingLibrary) {
        self.library = library
        super.init()
        observeSession()
    }

    /// Plays `recording` from `time` (the current position, or the start when loading fresh, if
    /// `time` is nil), resuming it if it is already loaded and paused.
    /// The first play may decode the file off the main thread (see the file header). Throws
    /// `CancellationError` if `stop` or another `play` comes in while that decode is running.
    public func play(_ recording: Recording, from time: TimeInterval? = nil) async throws {
        cancelSnippet()
        try await start(recording, from: time)
    }

    /// 「听原声」 for a review item (prd.md §5.16, T-M2-57): plays `paddingSeconds` before
    /// `centerMs` to `paddingSeconds` after it, cut to the start and end of the recording, and
    /// pauses there. A pause, stop or other play before then cancels the stop. Throws
    /// `audioMissing` for a recording without audio (text only) or whose file is gone.
    public func playSnippet(_ recording: Recording, centerMs: Int, paddingSeconds: TimeInterval = 3) async throws {
        guard recording.hasAudio else { throw PlayerError.audioMissing }
        guard !microphoneInUse() else { throw PlayerError.microphoneBusy }
        cancelSnippet()
        let token = snippetToken
        if recordingId != recording.id || player == nil {
            try await load(recording)
        }
        // Paused, stopped or played otherwise while the file was decoding: do not start now.
        guard token == snippetToken else { throw CancellationError() }
        let range = ReviewEngine.snippetRange(centerMs: centerMs, paddingMs: Int(paddingSeconds * 1000),
                                              durationMs: Int(duration * 1000))
        try await start(recording, from: Double(range.lowerBound) / 1000)
        let end = Double(range.upperBound) / 1000
        snippetEnd = end
        snippetTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.state == .playing, self.recordingId == recording.id else { break }
                if self.currentTime >= end {
                    self.player?.pause()
                    self.state = .paused
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if !Task.isCancelled { self?.snippetEnd = nil }
        }
    }

    private func cancelSnippet() {
        snippetToken += 1
        snippetTask?.cancel()
        snippetTask = nil
        snippetEnd = nil
    }

    private func start(_ recording: Recording, from time: TimeInterval?) async throws {
        guard !microphoneInUse() else { throw PlayerError.microphoneBusy }
        if recordingId != recording.id || player == nil {
            try await load(recording)
        }
        // Again after a decode that may have taken seconds: a phone recording may have started.
        // Unload too, so the page does not take a half-loaded player for one it can seek.
        guard !microphoneInUse() else {
            stop()
            throw PlayerError.microphoneBusy
        }
        if let time { seek(to: time) }
        try activateSession()
        player?.play()
        state = .playing
    }

    public func pause() {
        cancelSnippet()
        player?.pause()
        if state == .playing { state = .paused }
    }

    public func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, time), player.duration)
    }

    public func stop() {
        cancelSnippet()
        unload()
    }

    /// Unloads the player without touching a snippet being started: `load` calls this, and a
    /// snippet that is loading must not cancel itself (`snippetToken`).
    private func unload() {
        loadToken += 1
        player?.stop()
        player = nil
        recordingId = nil
        duration = 0
        state = .idle
    }

    /// Playback speed, kept for the next recording too (design-spec.md §3 播放条).
    public private(set) var rate: Float = 1

    public func setRate(_ newRate: Float) {
        rate = newRate
        player?.rate = newRate
    }

    /// Used by tests to keep the speakers quiet.
    public var volume: Float {
        get { player?.volume ?? 1 }
        set { player?.volume = newValue }
    }

    private func load(_ recording: Recording) async throws {
        unload()
        let token = loadToken
        // A text-only recording (features.md E2) has no file; its empty path names the store.
        guard recording.hasAudio else { throw PlayerError.audioMissing }
        let url = library.store.url(forAudioPath: recording.audioPath)
        guard FileManager.default.fileExists(atPath: url.path) else { throw PlayerError.audioMissing }
        let p: AVAudioPlayer
        // Only OGG may need decoding; a phone recording's M4A always opens directly.
        if opensOggDirectly || url.pathExtension.lowercased() != "ogg",
           let direct = try? AVAudioPlayer(contentsOf: url), direct.duration > 0 {
            p = direct
        } else {
            let decoded = library.store.decodedURL(for: recording.id)
            if !FileManager.default.fileExists(atPath: decoded.path) {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try OggOpusDecoder.decode(url, to: decoded)
                    }.value
                } catch {
                    throw PlayerError.cannotOpen
                }
                // Another play or a stop came in while decoding.
                guard token == loadToken else { throw CancellationError() }
            }
            do {
                p = try AVAudioPlayer(contentsOf: decoded)
            } catch {
                // Do not keep a bad copy around; the next play decodes again.
                try? FileManager.default.removeItem(at: decoded)
                throw PlayerError.cannotOpen
            }
        }
        p.delegate = self
        p.enableRate = true
        p.rate = rate
        p.prepareToPlay()
        player = p
        recordingId = recording.id
        duration = p.duration
    }

    // MARK: Audio session (background playback; UIBackgroundModes has `audio`)

    private func activateSession() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        #endif
    }

    private func observeSession() {
        #if os(iOS)
        let center = NotificationCenter.default
        // A call or another app took the audio; do not resume on our own afterwards.
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init)
            guard type == .began else { return }
            MainActor.assumeIsolated { self?.pause() }
        })
        // Headphones unplugged: pause instead of playing out loud.
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init)
            guard reason == .oldDeviceUnavailable else { return }
            MainActor.assumeIsolated { self?.pause() }
        })
        #endif
    }
}

extension RecordingPlayer: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        MainActor.assumeIsolated {
            // A snippet that ran to the end of the file is over too.
            cancelSnippet()
            self.player?.currentTime = 0
            state = .idle
        }
    }

    nonisolated public func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        MainActor.assumeIsolated { stop() }
    }
}

/// Copies a recording's OGG to a temporary file named after its title, for the share sheet.
public enum RecordingExporter {
    /// `title` names the file; nil uses the stored title.
    public static func exportFile(for recording: Recording, library: RecordingLibrary,
                                  title: String? = nil) throws -> URL {
        guard recording.hasAudio else { throw PlayerError.audioMissing }  // text only (E2)
        let source = library.store.url(forAudioPath: recording.audioPath)
        guard FileManager.default.fileExists(atPath: source.path) else { throw PlayerError.audioMissing }
        // One directory per export so two recordings with the same title do not collide.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("export", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // OGG for card recordings, M4A for phone ones (features.md X18): keep what is stored.
        let ext = source.pathExtension.isEmpty ? "ogg" : source.pathExtension
        let target = dir.appendingPathComponent(fileName(for: title ?? recording.title, fileExtension: ext))
        try FileManager.default.copyItem(at: source, to: target)
        return target
    }

    /// The recording as a PCM file the system frameworks can read (the decoded copy the player
    /// also uses), made if it is not there yet. For speech recognition (features.md X9).
    public static func decodedPCM(for recording: Recording, library: RecordingLibrary) async throws -> URL {
        guard recording.hasAudio else { throw PlayerError.audioMissing }  // text only (E2)
        let source = library.store.url(forAudioPath: recording.audioPath)
        guard FileManager.default.fileExists(atPath: source.path) else { throw PlayerError.audioMissing }
        // A phone recording is already AAC, which the system reads as it is.
        if source.pathExtension.lowercased() != "ogg" { return source }
        let decoded = library.store.decodedURL(for: recording.id)
        if !FileManager.default.fileExists(atPath: decoded.path) {
            do { try OggOpusDecoder.decode(source, to: decoded) } catch { throw PlayerError.cannotOpen }
        }
        return decoded
    }

    /// An AAC `.m4a` copy for the share sheet (features.md E1b): other apps and older systems do
    /// not open OGG Opus. Decodes and encodes off the main actor; a long recording takes a while.
    /// `base` is where the export directory is made; the default is the one `cleanUp` empties.
    public static func exportM4A(for recording: Recording, library: RecordingLibrary,
                                 title: String? = nil, in base: URL? = nil) async throws -> URL {
        guard recording.hasAudio else { throw PlayerError.audioMissing }  // text only (E2)
        let source = library.store.url(forAudioPath: recording.audioPath)
        guard FileManager.default.fileExists(atPath: source.path) else { throw PlayerError.audioMissing }
        let dir = (base ?? FileManager.default.temporaryDirectory.appendingPathComponent("export", isDirectory: true))
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A phone recording is already M4A: copy it as it is.
        if source.pathExtension.lowercased() == "m4a" {
            let target = dir.appendingPathComponent(fileName(for: title ?? recording.title, fileExtension: "m4a"))
            try FileManager.default.copyItem(at: source, to: target)
            return target
        }
        let pcm = dir.appendingPathComponent("decoded.caf")
        defer { try? FileManager.default.removeItem(at: pcm) }
        try OggOpusDecoder.decode(source, to: pcm)
        let target = dir.appendingPathComponent(fileName(for: title ?? recording.title, fileExtension: "m4a"))
        try transcode(pcm, to: target) { format in
            [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
             AVNumberOfChannelsKey: Int(format.channelCount)]
        }
        return target
    }

    /// A 16-bit PCM `.wav` copy for the share sheet (features.md E1c): for editors and tools that
    /// take neither OGG nor AAC. Lossless against the decoded audio, about 32 KB per second at
    /// 16 kHz mono, so ten times the OGG. A phone recording's M4A is decoded the same way.
    public static func exportWAV(for recording: Recording, library: RecordingLibrary,
                                 title: String? = nil, in base: URL? = nil) async throws -> URL {
        guard recording.hasAudio else { throw PlayerError.audioMissing }  // text only (E2)
        let source = library.store.url(forAudioPath: recording.audioPath)
        guard FileManager.default.fileExists(atPath: source.path) else { throw PlayerError.audioMissing }
        let dir = (base ?? FileManager.default.temporaryDirectory.appendingPathComponent("export", isDirectory: true))
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let isOgg = source.pathExtension.lowercased() == "ogg"
        let pcm = dir.appendingPathComponent("decoded.caf")
        defer { try? FileManager.default.removeItem(at: pcm) }
        if isOgg { try OggOpusDecoder.decode(source, to: pcm) }
        let target = dir.appendingPathComponent(fileName(for: title ?? recording.title, fileExtension: "wav"))
        try transcode(isOgg ? pcm : source, to: target) { format in
            [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate,
             AVNumberOfChannelsKey: Int(format.channelCount), AVLinearPCMBitDepthKey: 16,
             AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
        }
        return target
    }

    /// Reads `input` with the system reader and writes it to `target` with the settings made from
    /// the input's processing format; the file type follows `target`'s extension. Both files are
    /// closed, and the output finished, when this returns.
    /// `rangeMs` limits it to that part of the input (a clip, features.md X29).
    private static func transcode(_ input: URL, to target: URL, rangeMs: Range<Int>? = nil,
                                  settings: (AVAudioFormat) -> [String: Any]) throws {
        do {
            let reader = try AVAudioFile(forReading: input)
            let format = reader.processingFormat
            let writer = try AVAudioFile(forWriting: target, settings: settings(format),
                                         commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16384) else {
                throw PlayerError.cannotOpen
            }
            var stop = reader.length
            if let rangeMs {
                let frames = clipFrames(rangeMs, sampleRate: format.sampleRate, length: reader.length)
                reader.framePosition = frames.lowerBound
                stop = frames.upperBound
            }
            while reader.framePosition < stop {
                try Task.checkCancellation()
                let left = AVAudioFrameCount(min(Int64(buffer.frameCapacity), stop - reader.framePosition))
                try reader.read(into: buffer, frameCount: left)
                if buffer.frameLength == 0 { break }
                try writer.write(from: buffer)
            }
        }
    }

    /// The frames of `rangeMs` at `sampleRate`, within a file of `length` frames.
    public static func clipFrames(_ rangeMs: Range<Int>, sampleRate: Double, length: AVAudioFramePosition)
        -> Range<AVAudioFramePosition> {
        let start = AVAudioFramePosition((Double(max(0, rangeMs.lowerBound)) / 1000 * sampleRate).rounded())
        let end = AVAudioFramePosition((Double(max(0, rangeMs.upperBound)) / 1000 * sampleRate).rounded())
        let lower = min(start, length)
        return lower..<max(lower, min(end, length))
    }

    /// An AAC `.m4a` of part of a recording, for sharing a few lines (features.md X29). Decodes
    /// the whole OGG first (reusing the decoded copy the player keeps), then encodes the range.
    public static func exportClip(for recording: Recording, library: RecordingLibrary, rangeMs: Range<Int>,
                                  title: String, in base: URL? = nil) async throws -> URL {
        let source = try await decodedPCM(for: recording, library: library)
        let dir = (base ?? FileManager.default.temporaryDirectory.appendingPathComponent("export", isDirectory: true))
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(fileName(for: title, fileExtension: "m4a"))
        try transcode(source, to: target, rangeMs: rangeMs) { format in
            [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
             AVNumberOfChannelsKey: Int(format.channelCount)]
        }
        return target
    }

    /// `2026-11-01 09:00` -> `2026-11-01 09.00.ogg`; characters file systems reject are replaced.
    public static func fileName(for title: String, fileExtension: String = "ogg") -> String {
        let cleaned = title
            .replacingOccurrences(of: ":", with: ".")
            .map { "/\\?%*|\"<>".contains($0) || $0.isNewline ? "_" : $0 }
        let base = String(cleaned).trimmingCharacters(in: .whitespaces)
        return (base.isEmpty ? "recording" : String(base.prefix(100))) + "." + fileExtension
    }

    /// Removes exported copies; call when the share sheet closes or at launch.
    public static func cleanUp() {
        try? FileManager.default.removeItem(
            at: FileManager.default.temporaryDirectory.appendingPathComponent("export", isDirectory: true))
    }
}

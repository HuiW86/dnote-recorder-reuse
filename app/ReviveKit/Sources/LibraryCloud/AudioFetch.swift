import CloudLibrary
import CryptoKit
import Foundation
import Library

/// Where one recording's audio is downloaded from (features.md X31, ADR-017 decision 6: the text
/// and metadata arrive first, the audio when the user asks for it). The CloudKit layer gives one
/// that reads the `audio-<sha256>` record; tests give a fake. Nothing here talks to a network.
public protocol CloudAudioSource: Sendable {
    /// Downloads the audio with these bytes. Throws `CloudAudioSourceError` for what can be told
    /// apart; any other error counts as `failed`.
    func downloadAudio(sha256: String) async throws -> CloudAudioDownload
}

/// A downloaded audio file, not yet checked.
public struct CloudAudioDownload: Sendable {
    public var file: URL
    /// File extension of the format (`ogg`, `m4a`), from the audio record.
    public var format: String
    /// True when the file is a temporary copy the caller may delete once done with it. False when
    /// someone else (CloudKit's asset cache) owns and removes it.
    public var isTemporary: Bool

    public init(file: URL, format: String, isTemporary: Bool) {
        self.file = file
        self.format = format
        self.isTemporary = isTemporary
    }
}

public enum CloudAudioSourceError: Error, Equatable, Sendable {
    /// iCloud has no audio for these bytes (not uploaded yet, audio uploads off on the other device).
    case missing
    /// No network, iCloud unavailable or busy: try again later.
    case network
    /// Not signed in to iCloud, or another account.
    case account
}

/// A source made of one closure.
public struct ClosureAudioSource: CloudAudioSource {
    let body: @Sendable (String) async throws -> CloudAudioDownload

    public init(_ body: @escaping @Sendable (String) async throws -> CloudAudioDownload) {
        self.body = body
    }

    public func downloadAudio(sha256: String) async throws -> CloudAudioDownload {
        try await body(sha256)
    }
}

/// What asking for one recording's audio came to.
public enum AudioFetchResult: Equatable, Sendable {
    /// Downloaded, checked against its sha256 and stored: the recording plays here now.
    case stored
    /// The recording already has its audio here; nothing was downloaded or written.
    case alreadyStored
    /// No such recording in the library.
    case notFound
    /// The recording has no audio anywhere (text only).
    case noAudio
    /// Sync is off or the iCloud account changed: nothing was written.
    case syncOff
    /// iCloud has no audio for it yet.
    case missingInCloud
    /// The downloaded bytes are not the recording's (sha256 differs); nothing was written.
    case corrupt
    /// Network or iCloud unavailable.
    case networkFailed
    /// Anything else; the text is for the log.
    case failed(String)

    /// True when asking again later may succeed.
    public var canRetry: Bool {
        switch self {
        case .missingInCloud, .corrupt, .networkFailed, .failed: true
        case .stored, .alreadyStored, .notFound, .noAudio, .syncOff: false
        }
    }
}

extension LibraryCloudSync {
    /// Downloads and stores the audio of one recording that waits for it (`isAudioPending`),
    /// for 「下载音频」 on either device. Every recording here waiting for the same bytes gets
    /// it too (`attachDownloadedAudio`).
    ///
    /// - `allowed` is asked before downloading and again right before anything is written; when
    ///   it says no (sync turned off, another iCloud account) nothing is written and the result is
    ///   `syncOff`.
    /// - Two calls for the same bytes at once share one download, only within one `session`.
    ///   The caller moves `session` on when sync stops or the iCloud account changes, so an ask
    ///   in the new session never waits for, or takes the result of, a download from the old one.
    /// - The bytes are checked against the sha256 before anything is stored; a recording that
    ///   already has its file is never written over.
    /// - Temporary copies are removed whatever the outcome.
    public func fetchAudio(recordingId: UUID, from source: any CloudAudioSource, session: Int = 0,
                           allowed: @escaping @Sendable () -> Bool) async -> AudioFetchResult {
        let sha: String
        do {
            guard let r = try library.recording(id: recordingId) else { return .notFound }
            if r.audioSha256.isEmpty { return .noAudio }
            if !r.isAudioPending { return .alreadyStored }
            sha = r.audioSha256
        } catch {
            return .failed(String(describing: error))
        }
        guard allowed() else { return .syncOff }
        let shared = audioFetches.task(for: sha, session: session) {
            await self.downloadAndAttach(sha256: sha, from: source, allowed: allowed)
        }
        let outcome = await shared.value
        // Whoever stored it, this recording's row says whether it has its audio now.
        if outcome == .stored || outcome == .alreadyStored {
            guard let r = try? library.recording(id: recordingId) else { return .notFound }
            return r.isAudioPending ? .failed("audio not attached") : (outcome == .stored ? .stored : .alreadyStored)
        }
        return outcome
    }

    private func downloadAndAttach(sha256: String, from source: any CloudAudioSource,
                                   allowed: @escaping @Sendable () -> Bool) async -> AudioFetchResult {
        let download: CloudAudioDownload
        do {
            download = try await source.downloadAudio(sha256: sha256)
        } catch let error as CloudAudioSourceError {
            switch error {
            case .missing: return .missingInCloud
            case .network: return .networkFailed
            case .account: return .syncOff
            }
        } catch {
            return .failed(String(describing: error))
        }
        defer {
            if download.isTemporary { try? FileManager.default.removeItem(at: download.file) }
        }
        do {
            guard try Self.sha256(of: download.file) == sha256 else { return .corrupt }
            guard let format = Self.safeFormat(download.format) else { return .failed("bad audio format") }
            return try audioAttach.withLock {
                // Sync off or another account while downloading: nothing goes into the library.
                guard allowed() else { return .syncOff }
                if try audioToFetch().contains(sha256) == false { return .alreadyStored }
                return try attachLocked(sha256: sha256, format: format, file: download.file) > 0 ? .stored : .failed("not attached")
            }
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// Only a plain extension names the stored file (`audio/<id>.<format>`).
    static func safeFormat(_ format: String) -> String? {
        let f = format.lowercased()
        guard !f.isEmpty, f.count <= 8, f.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return f
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Downloads in progress, by session and sha256: a second ask for the same bytes in the same
/// session waits for the first.
final class AudioFetches: @unchecked Sendable {
    private struct Key: Hashable {
        var session: Int
        var sha256: String
    }

    private let lock = NSLock()
    private var running: [Key: (id: UUID, task: Task<AudioFetchResult, Never>)] = [:]

    func task(for sha256: String, session: Int,
              _ start: @escaping @Sendable () async -> AudioFetchResult) -> Task<AudioFetchResult, Never> {
        let key = Key(session: session, sha256: sha256)
        lock.lock()
        defer { lock.unlock() }
        if let entry = running[key] { return entry.task }
        let id = UUID()
        let task = Task<AudioFetchResult, Never> {
            let result = await start()
            self.finish(key, id: id)
            return result
        }
        running[key] = (id, task)
        return task
    }

    /// Removes only this download's own entry, never a later one under the same key.
    private func finish(_ key: Key, id: UUID) {
        lock.lock()
        if running[key]?.id == id { running[key] = nil }
        lock.unlock()
    }
}

/// One attach at a time: two attaches of the same bytes would both pass the pending check and the
/// second would replace, then remove, the file the first stored.
final class AudioAttachLock: @unchecked Sendable {
    private let lock = NSRecursiveLock()

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

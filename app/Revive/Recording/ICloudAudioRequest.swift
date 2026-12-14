import Foundation
import LibraryCloud
import Observation

/// 「从 iCloud 下载」 on a recording whose audio is still on another device (features.md X31,
/// ADR-017 decision 6). The download itself is `ICloudLibrary.fetchAudio(recordingId:)`, reached
/// through `AppEnvironment`; this keeps the page's side of it: whether it may ask, the one ask in
/// flight, and what to say when it did not work.
///
/// Foundation and the cloud result type only: no CloudKit, no player, no card, so the page's
/// playback and export never depend on it (CLAUDE.md rule 3) and it is tested without either.
@MainActor
@Observable
final class ICloudAudioRequest {
    enum Phase: Equatable {
        case idle
        case downloading
        /// Asking did not bring the audio; `canRetry` is `AudioFetchResult.canRetry`.
        case failed(message: String, canRetry: Bool)
    }

    let recordingId: UUID
    private(set) var phase: Phase = .idle

    /// The sync session downloads may run in now; nil while iCloud sync is off. It moves on when
    /// sync stops or starts again, and an ask begun in an older one does not change the page.
    @ObservationIgnored private let session: @MainActor () -> Int?
    /// The download; nil when sync was off by the time it was asked.
    @ObservationIgnored private let fetch: @MainActor (UUID) async -> AudioFetchResult?
    /// Which ask the page is waiting for: an answer to any other one is dropped.
    @ObservationIgnored private var ticket = 0

    init(recordingId: UUID, session: @escaping @MainActor () -> Int?,
         fetch: @escaping @MainActor (UUID) async -> AudioFetchResult?) {
        self.recordingId = recordingId
        self.session = session
        self.fetch = fetch
    }

    /// True while iCloud sync is on: the button is shown only then.
    var isAvailable: Bool { session() != nil }

    /// Starts the download unless one is already running. `onStored` runs once the recording has
    /// its audio here (stored now or already), on this page only, so it can show the player.
    func start(onStored: @escaping @MainActor () -> Void) {
        guard phase != .downloading, let started = session() else { return }
        ticket += 1
        let mine = ticket
        phase = .downloading
        // Neither the request nor the page is held while the download runs: a page that was left
        // goes away, and its answer finds nobody to tell.
        let fetch = self.fetch, recordingId = self.recordingId
        Task { [weak self, onStored] in
            let result = await fetch(recordingId)
            // Left the page or the page reset (another recording, sync changed): not this page's answer.
            guard let self, mine == self.ticket else { return }
            // Sync stopped or started again meanwhile: nothing to show, and the button is free again.
            guard self.session() == started else {
                self.phase = .idle
                return
            }
            self.finish(result, onStored: onStored)
        }
    }

    /// Drops the ask in flight (the page closes, shows another recording, or sync changed): its
    /// answer, when it comes, changes nothing here.
    func reset() {
        ticket += 1
        phase = .idle
    }

    private func finish(_ result: AudioFetchResult?, onStored: @MainActor () -> Void) {
        guard let result else {
            phase = .idle
            return
        }
        switch result {
        case .stored, .alreadyStored:
            phase = .idle
            onStored()
        case .syncOff:
            // Sync was turned off or the iCloud account changed meanwhile: nothing was written.
            phase = .failed(message: "iCloud 同步已关闭或账号已更换，没有下载。", canRetry: false)
        default:
            phase = .failed(message: Self.message(for: result), canRetry: result.canRetry)
        }
    }

    /// What the page says when the audio did not come.
    static func message(for result: AudioFetchResult) -> String {
        switch result {
        case .networkFailed: "没有连上 iCloud，请联网后重试。"
        case .missingInCloud: "iCloud 里还没有这条录音的音频，等录音的设备上传后再试。"
        case .corrupt: "下载的音频不完整，没有保存，请重试。"
        case .failed: "下载没有完成，请重试。"
        case .notFound: "这条录音已不在录音库里。"
        case .noAudio: "这条录音只有文字，没有音频。"
        case .syncOff: "iCloud 同步已关闭或账号已更换，没有下载。"
        case .stored, .alreadyStored: ""
        }
    }
}

import Diarization
import Foundation
import Observation

/// The settings row for 发言人区分 (features.md X30, ADR-016 decision 7): whether the models are
/// on this device, and fetching them when the user taps 下载. Nothing else downloads them.
@MainActor
@Observable
public final class SpeakerModelSetup {
    public enum State: Equatable, Sendable {
        case missing
        /// 0…1.
        case downloading(Double)
        case ready
        case failed(String)
    }

    public private(set) var state: State
    /// False on macOS 14, where the pipeline crashes (FluidAudio #878).
    public let isSupported: Bool
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(directory: URL = SpeakerModels.directory) {
        self.directory = directory
        isSupported = SpeakerDiarizer.isSupportedSystem
        state = SpeakerModels.arePresent(in: directory) ? .ready : .missing
    }

    public var isReady: Bool { state == .ready }

    /// What the row says next to 「模型」.
    public var statusText: String {
        switch state {
        case .missing: "未下载"
        case .downloading(let fraction): "下载中 \(Int((fraction * 100).rounded()))%"
        case .ready: "已下载"
        case .failed: "下载失败"
        }
    }

    /// `mirror` fetches from hf-mirror.com, for networks where HuggingFace is slow or blocked.
    public func download(mirror: Bool) {
        guard task == nil, state != .ready else { return }
        state = .downloading(0)
        let directory = directory
        // Strong captures: the setup lives as long as the app, and a weak `self` is a captured var
        // that Swift 6 refuses to send into the progress callback's task.
        task = Task {
            do {
                try await SpeakerModels.download(from: mirror ? .hfMirror : .huggingface, to: directory) { fraction in
                    Task { @MainActor in self.report(fraction) }
                }
                finish(SpeakerModels.arePresent(in: directory) ? .ready : .failed("下载的文件不完整，请重试"))
            } catch {
                finish(.failed(mirror ? "连不上国内镜像，请检查网络后重试" : "连不上 HuggingFace，可以换「国内镜像」再试"))
            }
        }
    }

    private func report(_ fraction: Double) {
        guard case .downloading = state else { return }
        state = .downloading(min(1, max(0, fraction)))
    }

    private func finish(_ state: State) {
        self.state = state
        task = nil
    }

    /// Removes the models, for 「删除模型」.
    public func remove() {
        guard task == nil else { return }
        try? FileManager.default.removeItem(at: directory)
        state = .missing
    }
}

// The one place that may let FluidAudio use the network (ADR-016 decision 7,
// scripts/check-m1-rules.sh): fetching the diarization models when the user asks for them.
// Diarizing itself never downloads.

import FluidAudio
import Foundation

extension SpeakerModels {
    /// Where to fetch from. HuggingFace is often slow or unreachable in mainland China, so the
    /// mirror is offered as well; both serve the same pinned revision of the same repository.
    public enum Source: String, CaseIterable, Sendable {
        case huggingface
        case hfMirror

        var baseURL: String {
            switch self {
            case .huggingface: "https://huggingface.co"
            case .hfMirror: "https://hf-mirror.com"
            }
        }
    }

    /// Downloads the offline diarization models into `directory`. Only call this from an explicit
    /// user action; network use is switched off again before returning.
    public static func download(from source: Source, to directory: URL = directory,
                                progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await download(from: source, to: directory) { dir in
            var handler: ProgressHandler?
            if let progress {
                handler = { (step: DownloadProgress) in progress(step.fractionCompleted) }
            }
            try await ModelHub.download(.diarizer, to: dir, variant: "offline", progressHandler: handler)
        }
    }

    static func download(from source: Source, to directory: URL,
                         fetch: @escaping @Sendable (URL) async throws -> Void) async throws {
        try await FluidAudioGate.shared.withExclusiveAccess(prepare: {
            ModelRegistry.baseURL = source.baseURL
            ModelHub.offlineMode = false
        }) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await fetch(directory)
        }
    }
}

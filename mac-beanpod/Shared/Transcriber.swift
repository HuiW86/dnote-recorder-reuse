import Foundation
import Glossary
import Transcription

nonisolated enum TranscribeError: LocalizedError {
    case denied, unsupported(String), failed(String)

    var errorDescription: String? {
        switch self {
        case .denied: String(localized: "没有语音识别权限，请到 系统设置 → 隐私与安全性 → 语音识别 里打开。")
        case .unsupported(let lang): String(localized: "这台 Mac 不支持「\(lang)」的本机识别。")
        case .failed(let why): String(localized: "转写失败：\(why)")
        }
    }
}

/// 用系统自带的语音识别在本机转写，录音不出这台电脑。
nonisolated enum Transcriber {
    static let languages: [(id: String, name: String)] = [
        ("zh-CN", "普通话"), ("zh-TW", "國語（繁體）"), ("yue-CN", "粤语"), ("en-US", "English"), ("ja-JP", "日本語"),
    ]

    /// `hotwords` 交给系统识别作为 contextualStrings（ADR-015 第 9 条）；空的时候和以前一样。
    static func transcribe(_ url: URL, language: String, startingAtMs: Int, hotwords: [String] = [],
        didFinish: @MainActor @Sendable (Int, Int, [Segment]) async throws -> Void
    ) async throws {
        do {
            try await OnDeviceTranscriber.transcribeFile(url, language: language, startingAtMs: startingAtMs,
                                                         hotwords: Hotwords.fit(hotwords, .onDevice)) { end, total, pieces in
                let segments = TranscriptGrouper.group(pieces).map { Segment(start: Double($0.startMs) / 1000, text: $0.text) }
                try await didFinish(end, total, segments)
            }
        } catch TranscriptionError.permissionDenied {
            throw TranscribeError.denied
        } catch TranscriptionError.unsupportedLanguage {
            throw TranscribeError.unsupported(language)
        } catch TranscriptionError.failed(let message) {
            throw TranscribeError.failed(message)
        }
    }
}

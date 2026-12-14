import enum AppModel.Subtitles
import Foundation
import struct Library.TranscriptSegment
import SwiftUI

nonisolated enum SubtitleFormat: String, CaseIterable, Sendable {
    case srt, vtt
}

/// The whole transcript as subtitles (features.md X29). Cue times, skipped blank lines and markup
/// follow the iPhone's `Subtitles`; only the speakers' names, which can be edited here, are added.
extension Recording {
    /// Subtitles need times: a transcript of a recording with audio, as on the iPhone.
    var canExportSubtitles: Bool {
        !textOnly && subtitleLines.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var subtitlesHaveSpeakers: Bool { Subtitles.hasSpeakers(subtitleLines) }

    func subtitles(_ format: SubtitleFormat, speakers withSpeakers: Bool) -> String {
        let durationMs = Int((duration * 1000).rounded())
        switch format {
        case .srt:
            return Subtitles.srt(subtitleLines, durationMs: durationMs, speakers: withSpeakers, name: subtitleName)
        case .vtt:
            return Subtitles.vtt(subtitleLines, durationMs: durationMs, speakers: withSpeakers, name: subtitleName)
        }
    }

    /// The polished line where there is one, the same text iCloud sync gives the iPhone.
    private var subtitleLines: [TranscriptSegment] { transcriptLines(clean: true) }

    /// The lines in the iPhone's form; `clean` takes the polished text where there is one.
    func transcriptLines(clean: Bool) -> [TranscriptSegment] {
        segments.map {
            TranscriptSegment(startMs: Int(($0.start * 1000).rounded()), text: clean ? ($0.clean ?? $0.text) : $0.text,
                              speaker: $0.speaker.flatMap { (0..<MirrorView.namedSpeakerLimit).contains($0) ? $0 : nil })
        }
    }

    func subtitleName(_ speaker: Int) -> String {
        let name = speakers.indices.contains(speaker)
            ? speakers[speaker].components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces) : ""
        return name.isEmpty ? Subtitles.speakerName(speaker) : name
    }
}

struct SubtitleMenu: View {
    @Environment(BeanStore.self) private var store
    let recording: Recording
    /// 外发软关卡 (X23): subtitles carry the transcript, so they wait for the review list like
    /// the other transcript exports.
    var gate: (@escaping () -> Void) -> Void = { $0() }

    var body: some View {
        Menu("导出字幕") {
            Button("SRT（剪映等剪辑软件）…") { export(.srt, speakers: false) }
            Button("WebVTT（网页播放器）…") { export(.vtt, speakers: false) }
            if recording.subtitlesHaveSpeakers {
                Divider()
                Button("SRT（带发言人）…") { export(.srt, speakers: true) }
                Button("WebVTT（带发言人）…") { export(.vtt, speakers: true) }
            }
        }
        .disabled(!recording.canExportSubtitles)
    }

    /// Reads the recording again when the export runs, so a review done just before it is in the file.
    private func export(_ format: SubtitleFormat, speakers: Bool) {
        let id = recording.id
        gate { if let current = store.recording(id) { store.exportSubtitles(current, format: format, speakers: speakers) } }
    }
}

extension BeanStore {
    func exportSubtitles(_ recording: Recording, format: SubtitleFormat, speakers: Bool) {
        let data = Data(recording.subtitles(format, speakers: speakers).utf8)
        saveMeetingFiles(title: recording.displayTitle, ext: format.rawValue) { [data] }
    }
}

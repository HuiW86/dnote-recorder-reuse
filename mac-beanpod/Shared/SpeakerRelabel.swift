import enum Diarization.SpeakerDiarizer
import enum Diarization.SpeakerModels
import Foundation
import struct Library.TranscriptSegment
import enum Transcription.SpeakerAligner
import struct Transcription.SpeakerTurn

/// Who spoke when, after a Mac recording is transcribed (闻笺 features.md X30, ADR-016 decision 1:
/// provisional while recording, worked out again on the whole recording afterwards). Reuses the
/// iPhone's on-device pieces: `SpeakerDiarizer` (FluidAudio offline, never downloads) and
/// `SpeakerAligner` (voices onto sentences). Only the `speaker` numbers and default names are
/// written; the text, the polished text and any name or mark the user gave are never touched.
nonisolated enum SpeakerRelabel {
    /// Why a recording is left as it is. Every case is quiet: the recording and its transcript
    /// are already saved, and nothing here may get in their way.
    enum Skip: Equatable {
        /// 「录完自动区分发言人」 is off (the default).
        case off
        case unsupportedSystem
        /// The models are not on this Mac; nothing is downloaded for this.
        case modelsMissing
        /// Fewer than two sentences: nothing to tell apart.
        case tooShort
        /// The user already marked or named speakers; new numbers would put those names on other voices.
        case markedByHand
    }

    static func skip(enabled: Bool, supportedSystem: Bool, modelsPresent: Bool, recording: Recording) -> Skip? {
        guard enabled else { return .off }
        guard supportedSystem else { return .unsupportedSystem }
        guard modelsPresent else { return .modelsMissing }
        guard recording.segments.count > 1 else { return .tooShort }
        if !recording.speakers.isEmpty || recording.segments.contains(where: { $0.speaker != nil }) { return .markedByHand }
        return nil
    }

    /// The sentences' starts, to see afterwards whether the transcript was replaced meanwhile.
    static func starts(_ recording: Recording) -> [TimeInterval] { recording.segments.map(\.start) }

    /// Puts the voices on `recording`'s sentences. Nil when the transcript is no longer the one the
    /// voices were found for (other sentence starts), or the user marked or named speakers meanwhile,
    /// or fewer than two voices were heard (then there is nothing worth showing).
    static func apply(_ turns: [SpeakerTurn], to recording: Recording, expectedStarts: [TimeInterval]) -> Recording? {
        guard starts(recording) == expectedStarts, recording.speakers.isEmpty,
              !recording.segments.contains(where: { $0.speaker != nil }) else { return nil }
        // Only where each sentence starts matters to the aligner.
        let lines = recording.segments.map { TranscriptSegment(startMs: Int(($0.start * 1000).rounded()), text: $0.text) }
        let result = SpeakerAligner.align(lines, turns: turns, durationMs: Int((recording.duration * 1000).rounded()))
        guard result.speakingMs.count > 1, result.segments.count == recording.segments.count else { return nil }
        var out = recording
        for n in out.segments.indices { out.segments[n].speaker = result.segments[n].speaker }
        out.speakers = (1...result.speakingMs.count).map { String(localized: "说话人 \($0)") }
        return out
    }
}

extension BeanStore {
    /// Runs after a transcription made in this pass (`process`); failures only go to the log.
    func relabelSpeakers(_ id: UInt32) async {
        guard let rec = recordings.first(where: { $0.id == id }) else { return }
        if let skip = SpeakerRelabel.skip(enabled: settings.autoSpeakers, supportedSystem: SpeakerDiarizer.isSupportedSystem,
                                          modelsPresent: SpeakerModels.arePresent(), recording: rec) {
            if skip != .off { addLog("区分发言人跳过：\(skip)") }
            return
        }
        let starts = SpeakerRelabel.starts(rec)
        let audio = wavURL(id)
        let turns: [SpeakerTurn]
        do {
            turns = try await SpeakerDiarizer.turns(in: audio)
        } catch {
            addLog("区分发言人没成功（录音和文字稿不受影响）：\(error)")
            return
        }
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        guard let labeled = SpeakerRelabel.apply(turns, to: recordings[i], expectedStarts: starts) else {
            addLog("区分发言人没写入：文字稿已变、已手动标记，或只听出一个人")
            return
        }
        let previous = recordings[i]
        recordings[i].segments = labeled.segments
        recordings[i].speakers = labeled.speakers
        if saveLibrary() {
            addLog("区分发言人：\(labeled.speakers.count) 人")
        } else {
            recordings[i] = previous
        }
    }
}

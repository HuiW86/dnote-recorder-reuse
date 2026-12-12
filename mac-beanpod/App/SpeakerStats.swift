import Foundation
import Library
import Transcription

/// One speaker's talk time and share of all speech, for the transcript page (features.md X30, #237).
struct SpeakerStat: Equatable {
    let speaker: Int
    let name: String
    let seconds: Int
    let percent: Int

    /// 「3:05」 or 「1:02:30」.
    var durationText: String {
        let h = seconds / 3600, m = seconds / 60 % 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

extension Recording {
    /// Who talked how long, with the iPhone's rules (`SpeakerAligner`: a sentence lasts until the
    /// next one starts, the last until the end; percents are whole and add up to 100). Only
    /// speakers who said something, and empty unless at least two did.
    var speakerStats: [SpeakerStat] {
        let lines = segments.map { TranscriptSegment(startMs: Int(($0.start * 1000).rounded()), text: "", speaker: $0.speaker) }
        let spoken = SpeakerAligner.speakingMs(lines, durationMs: Int((duration * 1000).rounded()))
        let shares = SpeakerAligner.shares(spoken)
        let stats = spoken.indices.filter { spoken[$0] > 0 }.map { n in
            SpeakerStat(speaker: n,
                        name: subtitleName(n),
                        seconds: Int((Double(spoken[n]) / 1000).rounded()),
                        percent: shares[n])
        }
        return stats.count > 1 ? stats : []
    }
}

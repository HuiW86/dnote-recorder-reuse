import Foundation
import MeetingDocuments

/// The current segments are the displayed transcript, including hand corrections.
public struct SummarySources: Sendable {
    public let transcript: Transcript
    private let edition: Summary
    public let index: MeetingSources

    public init?(summary: Summary, transcript: Transcript?) {
        guard let transcript, transcript.recordingId == summary.recordingId else { return nil }
        self.transcript = transcript
        edition = summary
        index = MeetingSources(lines: transcript.segments.map(\.text))
    }

    public func isCurrent(summary: Summary?, transcript: Transcript?) -> Bool {
        summary == edition && transcript == self.transcript
    }

    /// Cloud replies can store estimated offsets without marking them. Only the device
    /// recognizer guarantees word timestamps in this schema.
    public func playableLine(_ line: Int, recording: Recording?) -> TranscriptSegment? {
        guard let recording, recording.id == transcript.recordingId, recording.hasAudio,
              transcript.engine == "on-device", transcript.segments.indices.contains(line) else { return nil }
        let segment = transcript.segments[line]
        guard segment.startMs >= 0, segment.startMs < recording.durationMs else { return nil }
        return segment
    }
}

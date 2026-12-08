import Assistant
import Foundation
import Glossary
import Library

/// 检查术语 (X23, ADR-015 items 2, 3 and 8): the AI adjudication (`TermCorrector`) over a stored
/// transcript, its result stored as review items (prd.md §5.16). Run after each transcription
/// unless the user turned it off (`Preferences.autoTermCheck`), and by hand from the recording
/// page. Offline recall decides whether anything is sent: with no candidate there is no request
/// at all, whatever the switch says.
public enum TermCheck {
    public struct Outcome: Equatable, Sendable {
        /// Requests sent to the user's service; 0 when recall found nothing.
        public var requests: Int
        /// Changes written without asking (recorded as accepted, undoable items).
        public var applied: Int
        /// Changes left for a person (open items).
        public var suggestions: Int
        /// Replies that could not be read; their places were left as they were.
        public var unreadReplies: Int
        /// The transcript as stored afterwards; nil when it changed while the check ran, and
        /// then nothing was stored.
        public var transcript: Transcript?

        public init(requests: Int = 0, applied: Int = 0, suggestions: Int = 0, unreadReplies: Int = 0,
                    transcript: Transcript? = nil) {
            self.requests = requests
            self.applied = applied
            self.suggestions = suggestions
            self.unreadReplies = unreadReplies
            self.transcript = transcript
        }
    }

    /// Checks `transcript` (as stored) against the glossary and stores what came of it, only
    /// while the transcript is still the same. Network and service errors are thrown.
    @MainActor
    public static func run(_ transcript: Transcript, library: RecordingLibrary, corrector: TermCorrector,
                           config: ServiceConfig) async throws -> Outcome {
        let lines = transcript.segments.map(\.text)
        let terms = try library.glossary().terms
        let result = try await corrector.correct(lines, terms: terms, config: config)
        guard result.requests > 0 else { return Outcome(transcript: transcript) }
        let applied = result.applied.map {
            ReviewChange(line: $0.line, start: $0.start, original: $0.original, suggested: $0.suggested)
        }
        let suggestions = result.suggestions.map {
            ReviewChange(line: $0.line, start: $0.start, original: $0.original, suggested: $0.suggested)
        }
        let original = ReviewEngine.inOriginalOffsets(applied: applied, suggestions: suggestions)
        let stored = try library.saveTermCheck(recordingId: transcript.recordingId, ifStill: transcript,
                                               applied: original.applied, suggestions: original.suggestions)
        return Outcome(requests: result.requests, applied: stored == nil ? 0 : applied.count,
                       suggestions: stored == nil ? 0 : suggestions.count, unreadReplies: result.unreadReplies,
                       transcript: stored)
    }
}

import CloudLibrary
import CryptoKit
import Foundation
import Library
import MeetingDocuments

/// Library rows to exchange records and back (features.md X31, ADR-017). Where the library cannot
/// hold what another device wrote (a source it does not have, a content key of a card it never
/// saw), the record keeps the other device's value instead of overwriting it.
enum Mapping {
    // MARK: Library -> exchange

    static func recording(_ r: Recording, device: Device?, marksMs: [Int], previous: ExchangeRecording?) -> ExchangeRecording {
        var key: ContentKey?
        if r.source == .card, let device, let name = r.cardFileName {
            key = try? ContentKey(cardSNSHA256: sha256Hex(Data(device.sn.utf8)), fileName: name)
        } else if !r.audioSha256.isEmpty {
            key = try? ContentKey(audioSHA256: r.audioSha256)
        }
        var out = ExchangeRecording(
            source: r.source.rawValue, startedAt: r.startedAt, durationMs: r.durationMs, title: r.title,
            titleSource: r.titleSource?.rawValue, starredAt: r.starredAt, folderID: r.folderId,
            trashedAt: r.trashedAt, contentKey: key, audioSHA256: r.audioSha256.isEmpty ? nil : r.audioSha256,
            markOffsetsMs: Array(Set(marksMs)).sorted(), createdAt: r.createdAt)
        if let previous {
            // A content key never changes once given: the first device to send it knew the card.
            if let theirs = previous.contentKey { out.contentKey = theirs }
            if source(previous.source) == r.source { out.source = previous.source }
            if out.titleSource == nil, let theirs = previous.titleSource, titleSource(theirs) == nil {
                out.titleSource = theirs
            }
        }
        return out
    }

    static func audio(_ r: Recording, size: Int) -> ExchangeAudio? {
        guard !r.audioPath.isEmpty else { return nil }
        let ext = (r.audioPath as NSString).pathExtension.lowercased()
        return ExchangeAudio(format: ext.isEmpty ? "ogg" : ext, size: size, durationMs: r.durationMs)
    }

    static func transcript(_ t: Transcript) -> ExchangeTranscript {
        ExchangeTranscript(segments: t.segments.map(outSegment), originalSegments: t.originalSegments?.map(outSegment),
                           engine: t.engine, language: t.language, createdAt: t.createdAt, editedAt: t.editedAt)
    }

    static func summary(_ s: Summary) -> ExchangeSummary {
        ExchangeSummary(scene: s.scene, title: s.title, summary: s.summary, sections: s.sections.map(outSection),
                        todos: s.todos.map { ExchangeTodo(text: $0.text, done: $0.done) }, tags: s.tags, people: s.people,
                        outline: s.outline.map { ExchangeOutlineItem(title: $0.title, points: $0.points) },
                        quotes: s.quotes, model: s.model, createdAt: s.createdAt)
    }

    /// Chapters made from an older text than the one stored travel with a digest that matches no
    /// text, so the other device shows them as stale too.
    static func chapters(_ c: ChapterList, transcript: Transcript?) -> ExchangeChapters {
        let digest = transcript.map { c.isCurrent(for: $0) ? transcriptDigest($0.segments) : "stale" } ?? "stale"
        return ExchangeChapters(
            chapters: c.chapters.map { ExchangeChapter(segmentIndex: $0.segmentIndex, startMs: $0.startMs,
                                                       title: $0.title, summary: $0.summary) },
            transcriptDigest: digest, model: c.model, createdAt: c.createdAt)
    }

    static func note(_ n: RecordingNote, recordingID: UUID, previous: ExchangeNote?) -> ExchangeNote {
        // Photos travel in a later step; until then the other device's photo reference is kept.
        ExchangeNote(recordingID: recordingID, offsetMs: n.offsetMs, text: n.text, photoSHA256: previous?.photoSHA256,
                     createdAt: n.createdAt, trashedAt: n.trashedAt)
    }

    static func folder(_ f: Folder) -> ExchangeFolder { ExchangeFolder(name: f.name, createdAt: f.createdAt) }

    // MARK: Exchange -> library

    /// A source the library has; anything newer (a Mac recording) counts as imported here.
    static func source(_ text: String) -> Recording.Source {
        Recording.Source(rawValue: text) ?? .import
    }

    static func titleSource(_ text: String?) -> Recording.TitleSource? {
        text.flatMap(Recording.TitleSource.init(rawValue:))
    }

    static func newRecording(id: UUID, _ e: ExchangeRecording) -> Recording {
        var cardFileName: String?
        if case .card(_, let name)? = e.parsedContentKey { cardFileName = name }
        var r = Recording(id: id, deviceId: nil, source: source(e.source), cardFileName: cardFileName, cardFileSize: nil,
                          startedAt: e.startedAt, durationMs: e.durationMs, audioPath: "",
                          audioSha256: e.audioSHA256 ?? "", title: e.title, createdAt: e.createdAt, updatedAt: e.createdAt)
        r.titleSource = titleSource(e.titleSource)
        r.starredAt = e.starredAt
        r.folderId = e.folderID
        r.trashedAt = e.trashedAt
        return r
    }

    static func transcript(_ e: ExchangeTranscript, recordingId: UUID) -> Transcript {
        Transcript(recordingId: recordingId, engine: e.engine, language: e.language,
                   segments: e.segments.map(inSegment), createdAt: e.createdAt,
                   originalSegments: e.originalSegments?.map(inSegment), editedAt: e.editedAt)
    }

    static func summary(_ e: ExchangeSummary, recordingId: UUID) -> Summary {
        Summary(recordingId: recordingId, scene: e.scene, title: e.title, summary: e.summary,
                sections: e.sections.map(inSection), todos: e.todos.map { SummaryTodo(text: $0.text, done: $0.done) },
                tags: e.tags, people: e.people, outline: e.outline.map { OutlineItem(title: $0.title, points: $0.points) },
                quotes: e.quotes, model: e.model, createdAt: e.createdAt)
    }

    /// Current here when made from the very lines stored here; else one version behind, so the
    /// page offers to make them again.
    static func chapterList(_ e: ExchangeChapters, recordingId: UUID, transcript: Transcript?) -> ChapterList {
        let generation: Int = if let transcript {
            transcriptDigest(transcript.segments) == e.transcriptDigest ? transcript.generation : transcript.generation - 1
        } else {
            0
        }
        return ChapterList(recordingId: recordingId,
                           chapters: e.chapters.map { RecordingChapter(segmentIndex: $0.segmentIndex, startMs: $0.startMs,
                                                                       title: $0.title, summary: $0.summary) },
                           transcriptGeneration: generation, model: e.model, createdAt: e.createdAt)
    }

    // MARK: Pieces

    private static func outSegment(_ s: TranscriptSegment) -> ExchangeSegment {
        ExchangeSegment(startMs: s.startMs, text: s.text, speaker: s.speaker)
    }

    private static func inSegment(_ s: ExchangeSegment) -> TranscriptSegment {
        TranscriptSegment(startMs: s.startMs, text: s.text, speaker: s.speaker)
    }

    private static func outSection(_ s: SummarySection) -> ExchangeSection {
        ExchangeSection(heading: s.heading, items: s.items, subsections: s.subsections.map(outSection))
    }

    private static func inSection(_ s: ExchangeSection) -> SummarySection {
        SummarySection(heading: s.heading, items: s.items, subsections: s.subsections.map(inSection))
    }

    /// Which lines a transcript has, the same on every device: times and words, not speakers.
    static func transcriptDigest(_ segments: [TranscriptSegment]) -> String {
        let text = segments.map { "\($0.startMs)\t\($0.text)" }.joined(separator: "\n")
        return sha256Hex(Data(text.utf8))
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

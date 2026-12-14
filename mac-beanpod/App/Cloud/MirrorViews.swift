import Foundation
import Library
import MeetingDocuments

// What a beanpod recording and its copy in the iCloud mirror (a ReviveKit library, ADR-017) have
// in common, in parts that change on their own: title and the like, marks, transcript, summary.
// Each part is a value both sides can hold exactly, so comparing the two tells whether they agree;
// `MirrorSync` compares each side with what it was last time to tell which one changed.

nonisolated enum MirrorPart: String, Codable, CaseIterable, Sendable {
    case meta, marks, transcript, summary
}

nonisolated struct MirrorMeta: Codable, Equatable, Sendable {
    /// nil: no title of its own, shown as its date.
    var title: String?
    var titleByUser: Bool
    var starred: Bool
    var trashed: Bool
    /// beanpod's project, the library's folder: the same UUID on both sides.
    var folder: UUID?
}

nonisolated struct MirrorLine: Codable, Equatable, Sendable {
    var startMs: Int
    /// What is shown: the polished line where there is one.
    var text: String
    /// The line as transcribed, when polishing changed it.
    var original: String?
    var speaker: Int?
}

nonisolated struct MirrorTranscript: Codable, Equatable, Sendable {
    var lines: [MirrorLine]
    var engine: String
}

nonisolated struct MirrorSummary: Codable, Equatable, Sendable {
    var scene: String
    var summary: String
    var sections: [SummarySection]
    var todos: [SummaryTodo]
    var tags: [String]
    var people: [String]
    var outline: [OutlineItem]
    var model: String
}

/// The four parts read from either side, and written back.
nonisolated enum MirrorView {
    static func ms(_ seconds: TimeInterval) -> Int { Int((seconds * 1000).rounded()) }

    static func trimmedTitle(_ title: String?) -> String? {
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        return title
    }

    // MARK: beanpod

    static func meta(_ r: Recording, trashed: Bool) -> MirrorMeta {
        let title = trimmedTitle(r.title)
        return MirrorMeta(title: title, titleByUser: title != nil && r.titleEdited, starred: r.starred,
                          trashed: trashed, folder: r.project)
    }

    static func marks(_ r: Recording) -> [Int] { Set(r.marks.map(ms)).sorted() }

    static func transcript(_ r: Recording) -> MirrorTranscript? {
        var lines = r.segments.map { s -> MirrorLine in
            let shown = s.clean ?? s.text
            return MirrorLine(startMs: ms(s.start), text: shown, original: shown == s.text ? nil : s.text, speaker: s.speaker)
        }
        // An imported text, or a transcript from before segments: one line.
        if lines.isEmpty, let text = r.transcript, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines = [MirrorLine(startMs: 0, text: text, original: nil, speaker: nil)]
        }
        guard !lines.isEmpty else { return nil }
        return MirrorTranscript(lines: lines, engine: r.transcribedBy ?? "")
    }

    static func summary(_ r: Recording) -> MirrorSummary? {
        guard let text = r.summary else { return nil }
        return MirrorSummary(scene: r.scene?.rawValue ?? "", summary: text, sections: r.sections.map(section),
                             todos: r.todos.map { SummaryTodo(text: $0.text, done: $0.done) }, tags: r.tags,
                             people: r.people, outline: r.outline, model: r.analyzedBy ?? "")
    }

    static func section(_ s: NoteSection) -> SummarySection {
        SummarySection(heading: s.heading, items: s.items, subsections: s.subsections.map(section))
    }

    static func noteSection(_ s: SummarySection) -> NoteSection {
        NoteSection(heading: s.heading, items: s.items, subsections: s.subsections.map(noteSection))
    }

    /// Title, star and project onto a beanpod recording (最近删除 is moved by the caller).
    static func apply(_ m: MirrorMeta, to r: inout Recording) {
        r.title = m.title
        r.titleEdited = m.title != nil && m.titleByUser
        r.starred = m.starred
        r.project = m.folder
    }

    static func apply(marks: [Int], to r: inout Recording) {
        r.marks = marks.map { TimeInterval($0) / 1000 }
    }

    /// Speaker numbers below this get a default name when the mirror brings them without one; a
    /// number at or past it (a huge or very sparse one from another device) keeps its number but
    /// shows no name, so a bad transcript cannot make this allocate without bound.
    static let namedSpeakerLimit = 64

    static func apply(_ t: MirrorTranscript?, to r: inout Recording) {
        guard let t, !t.lines.isEmpty else {
            r.segments = []
            r.transcript = nil
            r.transcribedBy = nil
            r.speakers = []
            return
        }
        // Names are per device for now (ADR-017 step 3), so they stay only while the numbers still
        // mean the same voices: every line with the same start and speaker as before (only the
        // words changed). Otherwise they would land on other voices; the same rule as the iPhone's
        // `RecordingLibrary.dropSpeakerNamesIfRegrouped`.
        let before = r.segments.map { [ms($0.start), $0.speaker] as [Int?] }
        let after = t.lines.map { [$0.startMs, $0.speaker] as [Int?] }
        if before != after { r.speakers = [] }
        r.segments = t.lines.map { line in
            Segment(start: TimeInterval(line.startMs) / 1000, text: line.original ?? line.text,
                    clean: line.original == nil ? nil : line.text, speaker: line.speaker)
        }
        r.transcript = r.segments.map(\.text).joined(separator: "\n")
        r.transcribedBy = t.engine.isEmpty ? nil : t.engine
        // One name per number in use, so the transcript and exports show each speaker: the kept
        // ones, then 「说话人 N」 as `addSpeaker` and offline relabeling number them.
        let count = (t.lines.compactMap(\.speaker).filter { (0..<namedSpeakerLimit).contains($0) }.max() ?? -1) + 1
        if r.speakers.count > count { r.speakers = Array(r.speakers.prefix(count)) }
        while r.speakers.count < count { r.speakers.append(String(localized: "说话人 \(r.speakers.count + 1)")) }
    }

    static func apply(_ s: MirrorSummary?, to r: inout Recording) {
        guard let s else {
            r.summary = nil
            r.sections = []
            r.todos = []
            r.outline = []
            r.analyzedBy = nil
            return
        }
        r.summary = s.summary
        r.sections = s.sections.map(noteSection)
        // beanpod's todo ids are its own: keep the id of a todo whose text is unchanged.
        var old = r.todos
        r.todos = s.todos.map { todo in
            if let i = old.firstIndex(where: { $0.text == todo.text }) {
                var kept = old.remove(at: i)
                kept.done = todo.done
                return kept
            }
            return Todo(text: todo.text, done: todo.done)
        }
        r.tags = s.tags
        r.people = s.people
        r.outline = s.outline
        r.analyzedBy = s.model.isEmpty ? nil : s.model
        if let scene = Scene(rawValue: s.scene) { r.scene = scene }
    }

    // MARK: Mirror library

    static func meta(_ r: Library.Recording) -> MirrorMeta {
        let title = r.hasGivenTitle ? trimmedTitle(r.title) : nil
        let byUser = r.titleSource == .user || (r.titleSource == nil && r.hasCustomTitle)
        return MirrorMeta(title: title, titleByUser: title != nil && byUser, starred: r.starredAt != nil,
                          trashed: r.trashedAt != nil, folder: r.folderId)
    }

    static func transcript(_ t: Transcript?) -> MirrorTranscript? {
        guard let t, !t.segments.isEmpty else { return nil }
        let originals = t.originalSegments.flatMap { $0.count == t.segments.count ? $0 : nil }
        let lines = t.segments.enumerated().map { i, s -> MirrorLine in
            let original = originals?[i].text
            return MirrorLine(startMs: s.startMs, text: s.text, original: original == s.text ? nil : original, speaker: s.speaker)
        }
        return MirrorTranscript(lines: lines, engine: t.engine)
    }

    static func summary(_ s: Summary?) -> MirrorSummary? {
        guard let s else { return nil }
        return MirrorSummary(scene: s.scene, summary: s.summary, sections: s.sections, todos: s.todos, tags: s.tags,
                             people: s.people, outline: s.outline, model: s.model)
    }

    /// Title, star, folder and 最近删除 onto the mirror's row, keeping its dates where the state
    /// did not change.
    static func apply(_ m: MirrorMeta, to r: inout Library.Recording, now: Date) {
        if let title = m.title {
            r.title = title
            if m.titleByUser {
                r.titleSource = .user
            } else if r.titleSource != .ai && r.titleSource != .imported {
                r.titleSource = .ai
            }
        } else {
            r.title = Library.Recording.defaultTitle(for: r.startedAt)
            r.titleSource = nil
        }
        r.starredAt = m.starred ? (r.starredAt ?? now) : nil
        r.trashedAt = m.trashed ? (r.trashedAt ?? now) : nil
        r.folderId = m.folder
    }

    static func transcript(_ t: MirrorTranscript, recordingId: UUID, previous: Transcript?, now: Date) -> Transcript {
        let segments = t.lines.map { TranscriptSegment(startMs: $0.startMs, text: $0.text, speaker: $0.speaker) }
        let polished = t.lines.contains { $0.original != nil }
        let originals = polished
            ? t.lines.map { TranscriptSegment(startMs: $0.startMs, text: $0.original ?? $0.text, speaker: $0.speaker) } : nil
        // Lines changed on the Mac count as edited by hand there, so the other device asks before
        // transcribing again (Transcript.hasUserWork).
        let edited = previous.map { $0.segments.map(\.text) != segments.map(\.text) ? now : $0.editedAt } ?? nil
        return Transcript(recordingId: recordingId, engine: t.engine, language: previous?.language ?? "zh-CN",
                          segments: segments, createdAt: previous?.createdAt ?? now, originalSegments: originals,
                          editedAt: edited, generation: previous?.generation ?? 1)
    }

    static func summary(_ s: MirrorSummary, recordingId: UUID, title: String, previous: Summary?, now: Date) -> Summary {
        Summary(recordingId: recordingId, scene: s.scene, title: previous?.title ?? title, summary: s.summary,
                sections: s.sections, todos: s.todos, tags: s.tags, people: s.people, outline: s.outline,
                quotes: previous?.quotes ?? [], model: s.model, createdAt: previous?.createdAt ?? now,
                id: previous?.id ?? UUID())
    }

    // MARK: Digests

    /// One generic path for every caller, so a part with no value digests the same whether it is
    /// passed as `T?` or as a generic `V` that happens to be optional.
    static func digest<V: Encodable>(_ value: V) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(value) else { return "unencodable" }
        return BridgeFiles.sha256Hex(data)
    }
}

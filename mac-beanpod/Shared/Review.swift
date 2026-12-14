import Assistant
import Foundation
import Glossary
import MeetingDocuments

// 待核对的项 in mac-beanpod (X23 PR E3, prd.md §5.16, product-spec.md P06): the same items and
// decisions as the iPhone app and ReviveMac, kept on each `Recording` in library.json. The rules
// are `Glossary.ReviewBook` / `ReviewEngine`; this file maps a recording to the `ReviewDocument`
// they check against, writes their results back, and hooks them into the pipeline:
//
// - transcription: force-replacements are recorded as automatic changes that can be undone;
//   then, with 「转写后自动检查术语」 on and an analysis model, the AI adjudication (`TermCorrector`,
//   only the lines with a candidate and their context are sent; no candidate, no request);
// - a new summary: names in `people` that are not in the glossary become items;
// - the review sheet: accept (one place plus ticked places, never making the summary again),
//   「原词无误」, 「这次不管」, undo of automatic changes; written back to glossary.json.

// MARK: - the recording as review items see it

nonisolated extension Recording {
    /// `ReviewFlag.recordingId` for this recording: its numeric id in a fixed UUID, so items stay
    /// with the recording through 最近删除 and back.
    var reviewKey: UUID {
        let hex = String(id, radix: 16, uppercase: true)
        return UUID(uuidString: "00000000-0000-4000-8000-" + String(repeating: "0", count: 12 - hex.count) + hex)!
    }

    /// The transcript lines items point at: each sentence's original text (`Segment.text`), or
    /// the lines of a transcript without sentences (imported text).
    var reviewLines: [String] {
        if !segments.isEmpty { return segments.map(\.text) }
        guard let transcript, !transcript.isEmpty else { return [] }
        return transcript.components(separatedBy: "\n")
    }

    /// The summary fields items can point at, in reading order, with their paths (prd.md §5.16
    /// `location.field`): `summary`, `sections[i].heading`, `sections[i].items[j]` and the same
    /// under `.subsections[k]`, `todos[i]`, `people[i]`, `outline[i].title`, `outline[i].points[j]`.
    /// The title is the recording's name here (renamed by hand), and tags are labels: neither is
    /// a field.
    var reviewFields: [ReviewField] {
        guard let summary else { return [] }
        var fields = [ReviewField(path: "summary", text: summary)]
        func walk(_ section: NoteSection, _ path: String) {
            fields.append(ReviewField(path: "\(path).heading", text: section.heading))
            for (j, item) in section.items.enumerated() { fields.append(ReviewField(path: "\(path).items[\(j)]", text: item)) }
            for (k, child) in section.subsections.enumerated() { walk(child, "\(path).subsections[\(k)]") }
        }
        for (i, section) in sections.enumerated() { walk(section, "sections[\(i)]") }
        for (i, todo) in todos.enumerated() { fields.append(ReviewField(path: "todos[\(i)]", text: todo.text)) }
        for (i, name) in people.enumerated() { fields.append(ReviewField(path: "people[\(i)]", text: name)) }
        for (i, item) in outline.enumerated() {
            fields.append(ReviewField(path: "outline[\(i)].title", text: item.title))
            for (j, point) in item.points.enumerated() {
                fields.append(ReviewField(path: "outline[\(i)].points[\(j)]", text: point))
            }
        }
        return fields
    }

    /// What this recording's items are checked against. No transcript: no generation; no summary
    /// id (a summary written outside the pipeline): its fields are not reviewed.
    var reviewDocument: ReviewDocument {
        let lines = reviewLines
        let starts = segments.isEmpty ? Array(repeating: 0, count: lines.count)
            : segments.map { Int(($0.start * 1000).rounded()) }
        let fields = summaryId == nil ? [] : reviewFields
        return ReviewDocument(generation: lines.isEmpty ? nil : transcriptGeneration, lines: lines,
                              lineStartsMs: starts, summaryId: fields.isEmpty ? nil : summaryId, fields: fields)
    }

    var reviewBook: ReviewBook {
        get { ReviewBook(flags: reviewFlags) }
        set { reviewFlags = newValue.flags }
    }

    /// Every item as it stands now (stale where its text changed), in reading order.
    var currentReviewFlags: [ReviewFlag] { reviewFlags.isEmpty ? [] : reviewBook.current(in: reviewDocument) }

    /// The items waiting for a person (banner, marks, 外发软关卡).
    var openReviewFlags: [ReviewFlag] { currentReviewFlags.filter { $0.status == .open } }

    /// Automatic changes that can still be undone (「已自动改正」).
    var undoableReviewFlags: [ReviewFlag] { currentReviewFlags.filter(\.isUndoable) }

    /// 「听原声」 only for an item with a time, in a recording with audio and sentence times.
    func canPlaySnippet(_ flag: ReviewFlag) -> Bool {
        flag.audioMs != nil && !textOnly && !segments.isEmpty && downloaded
    }

    /// Writes the lines and fields of `document` that differ from what is stored. A sentence's
    /// polished version (`clean`) gets the same edit when it holds the replaced text exactly once;
    /// otherwise it is left as it was (it is a rewording, not what items point at).
    mutating func apply(_ document: ReviewDocument) {
        let lines = reviewLines
        if lines.count == document.lines.count {
            if segments.isEmpty {
                if lines != document.lines { transcript = document.lines.joined(separator: "\n") }
            } else {
                var changed = false
                for i in segments.indices where !sameScalars(segments[i].text, document.lines[i]) {
                    if let clean = segments[i].clean {
                        segments[i].clean = Self.carry(from: segments[i].text, to: document.lines[i], into: clean)
                    }
                    segments[i].text = document.lines[i]
                    changed = true
                }
                if changed { transcript = segments.map(\.text).joined(separator: "\n") }
            }
        }
        let stored = reviewFields
        for field in document.fields {
            guard let old = stored.first(where: { $0.path == field.path }), !sameScalars(old.text, field.text) else { continue }
            setReviewField(field.path, to: field.text)
        }
    }

    /// The edit from `old` to `new` (what differs between their common start and end) made in
    /// `clean` too, when `clean` holds the replaced stretch exactly once; `clean` as it was otherwise.
    static func carry(from old: String, to new: String, into clean: String) -> String {
        let a = Array(old.unicodeScalars), b = Array(new.unicodeScalars)
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        let removed = Array(a[head..<(a.count - tail)]), added = Array(b[head..<(b.count - tail)])
        guard !removed.isEmpty else { return clean }
        let c = Array(clean.unicodeScalars)
        var hits: [Int] = []
        var i = 0
        while i + removed.count <= c.count {
            if Array(c[i..<i + removed.count]) == removed { hits.append(i); i += removed.count } else { i += 1 }
        }
        guard hits.count == 1, let at = hits.first else { return clean }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: c[..<at])
        view.append(contentsOf: added)
        view.append(contentsOf: c[(at + removed.count)...])
        return String(view)
    }

    /// Sets one summary field by its path (one of `reviewFields`). False for a path it does not have.
    @discardableResult
    mutating func setReviewField(_ path: String, to text: String) -> Bool {
        let parts = Self.pathParts(path)
        guard let first = parts.first else { return false }
        switch (first.name, first.index, parts.count) {
        case ("summary", nil, 1):
            guard summary != nil else { return false }
            summary = text
        case ("todos", let i?, 1):
            guard todos.indices.contains(i) else { return false }
            todos[i].text = text
        case ("people", let i?, 1):
            guard people.indices.contains(i) else { return false }
            people[i] = text
        case ("outline", let i?, 2):
            guard outline.indices.contains(i) else { return false }
            switch (parts[1].name, parts[1].index) {
            case ("title", nil): outline[i].title = text
            case ("points", let j?) where outline[i].points.indices.contains(j): outline[i].points[j] = text
            default: return false
            }
        case ("sections", let i?, _):
            guard sections.indices.contains(i), let updated = Self.setting(sections[i], parts.dropFirst(), to: text) else {
                return false
            }
            sections[i] = updated
        default:
            return false
        }
        return true
    }

    private static func setting(_ section: NoteSection, _ parts: ArraySlice<(name: String, index: Int?)>,
                                to text: String) -> NoteSection? {
        guard let first = parts.first else { return nil }
        var copy = section
        switch (first.name, first.index, parts.count) {
        case ("heading", nil, 1):
            copy.heading = text
        case ("items", let j?, 1):
            guard copy.items.indices.contains(j) else { return nil }
            copy.items[j] = text
        case ("subsections", let k?, _):
            guard copy.subsections.indices.contains(k),
                  let child = setting(copy.subsections[k], parts.dropFirst(), to: text) else { return nil }
            copy.subsections[k] = child
        default:
            return nil
        }
        return copy
    }

    /// `sections[1].items[0]` → [("sections", 1), ("items", 0)].
    static func pathParts(_ path: String) -> [(name: String, index: Int?)] {
        path.split(separator: ".").map { part in
            guard let open = part.firstIndex(of: "["), part.last == "]",
                  let index = Int(part[part.index(after: open)..<part.index(before: part.endIndex)]) else {
                return (String(part), nil)
            }
            return (String(part[..<open]), index)
        }
    }

    /// New sentences from a transcription, with the glossary's force-replacements made and
    /// recorded as automatic changes (accepted, undoable); the transcript becomes a new version,
    /// and items of earlier versions that can never matter again are dropped.
    mutating func installTranscript(_ raw: [Segment], glossary: Glossary, now: Date = .now) {
        var applied: [ReviewChange] = []
        segments = raw.enumerated().map { n, segment in
            let tracked = glossary.applyForcedTracked(to: segment.text)
            applied += tracked.changes.map {
                ReviewChange(line: n, start: $0.start, original: $0.alias, suggested: $0.canonical, sources: $0.sources)
            }
            return Segment(start: segment.start, text: tracked.text)
        }
        transcript = segments.map(\.text).joined(separator: "\n")
        transcriptGeneration += 1
        var book = reviewBook
        book.prune(generation: transcriptGeneration, summaryId: summaryId)
        book.record(applied: applied, suggestions: [], recordingId: reviewKey, in: reviewDocument, now: now)
        reviewBook = book
    }

    /// A summary was just stored: it gets a new id, items of the old one that can never matter
    /// again are dropped, and names in `people` not in the glossary become items (T-M2-57).
    mutating func summaryStored(glossary: Glossary, now: Date = .now) {
        summaryId = UUID()
        var book = reviewBook
        book.prune(generation: reviewLines.isEmpty ? nil : transcriptGeneration, summaryId: summaryId)
        book.flagUnverifiedNames(in: reviewDocument, glossary: glossary, recordingId: reviewKey, now: now)
        reviewBook = book
    }
}

/// Text compared as written (Unicode scalars), as the Glossary module compares it.
nonisolated func sameScalars(_ a: String, _ b: String) -> Bool {
    a.unicodeScalars.elementsEqual(b.unicodeScalars)
}

// MARK: - decisions, the term check and 听原声

extension BeanStore {
    /// The recording as stored now (exports read it when they run, after any review).
    func recording(_ id: UInt32) -> Recording? {
        recordings.first { $0.id == id }
    }

    /// What a decision in the review sheet came to, for the sheet and a toast.
    struct ReviewResult: Equatable {
        var status: ReviewBook.Outcome.Status
        var changedPlaces = 0
        var skippedPlaces = 0
        /// The library could not be written: nothing changed.
        var notSaved = false
        /// The text changed but glossary.json could not be written (the decision stands).
        var glossaryError: String?
        /// After 撤销: the misheard form is no longer force-replaced (the second undo).
        var stoppedForcing = false
    }

    /// Changes one recording's items (and maybe its text) and saves library.json; puts the
    /// recording back as it was when the save fails.
    private func changeReview(_ id: UInt32, _ body: (inout Recording) -> ReviewBook.Outcome) -> ReviewResult? {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return nil }
        let previous = recordings[i]
        var rec = recordings[i]
        let outcome = body(&rec)
        if let document = outcome.document { rec.apply(document) }
        guard rec != previous else {
            return ReviewResult(status: outcome.status, changedPlaces: outcome.changedPlaces, skippedPlaces: outcome.skippedPlaces)
        }
        recordings[i] = rec
        guard saveLibrary() else {
            recordings[i] = previous
            return ReviewResult(status: outcome.status, notSaved: true)
        }
        return ReviewResult(status: outcome.status, changedPlaces: outcome.changedPlaces, skippedPlaces: outcome.skippedPlaces)
    }

    private func reviewFlag(_ id: UInt32, _ flagId: UUID) -> ReviewFlag? {
        recordings.first { $0.id == id }?.reviewFlags.first { $0.id == flagId }
    }

    /// 「采用「…」」: `spelling` at the item's place and at the ticked `others` only; the summary is
    /// not made again. With `remember`, written back to the glossary (`ReviewBook.writeBack`).
    @discardableResult
    func acceptReview(_ id: UInt32, flagId: UUID, spelling: String, alsoAt others: [ReviewPointer] = [],
                      remember: Bool) -> ReviewResult {
        let flag = reviewFlag(id, flagId)
        guard var result = changeReview(id, { rec in
            var book = rec.reviewBook
            let outcome = book.accept(flagId, spelling: spelling, alsoAt: others, in: rec.reviewDocument)
            rec.reviewBook = book
            return outcome
        }) else { return ReviewResult(status: .unavailable) }
        if result.status == .done, !result.notSaved, remember, let flag {
            do { try settings.changeGlossary { try ReviewBook.writeBack(accepting: flag, spelling: spelling, into: &$0, now: .now) } }
            catch {
                result.glossaryError = error.localizedDescription
                addLog("核对「\(flag.text) → \(spelling)」没能记进词库：\(error.localizedDescription)")
            }
        }
        return result
    }

    /// 「原词无误」: the place is right and is not flagged again; with `remember`, a name is added as
    /// a person and a term with this text counts a confirmation.
    @discardableResult
    func keepReview(_ id: UInt32, flagId: UUID, remember: Bool) -> ReviewResult {
        let flag = reviewFlag(id, flagId)
        guard var result = changeReview(id, { rec in
            var book = rec.reviewBook
            let outcome = book.keep(flagId, in: rec.reviewDocument)
            rec.reviewBook = book
            return outcome
        }) else { return ReviewResult(status: .unavailable) }
        if result.status == .done, !result.notSaved, remember, let flag {
            do { try settings.changeGlossary { try ReviewBook.writeBack(keeping: flag, into: &$0, now: .now) } }
            catch { result.glossaryError = error.localizedDescription }
        }
        return result
    }

    /// 「这次不管」.
    @discardableResult
    func dismissReview(_ id: UInt32, flagId: UUID) -> ReviewResult {
        changeReview(id) { rec in
            var book = rec.reviewBook
            let outcome = book.dismiss(flagId)
            rec.reviewBook = book
            return outcome
        } ?? ReviewResult(status: .unavailable)
    }

    /// 撤销 an automatic change: the original back at that place only; each misheard form that made
    /// it counts a rejection, and at 2 it is no longer force-replaced (prd.md §5.15).
    @discardableResult
    func undoAutomaticChange(_ id: UInt32, flagId: UUID) -> ReviewResult {
        let flag = reviewFlag(id, flagId)
        guard var result = changeReview(id, { rec in
            var book = rec.reviewBook
            let outcome = book.undo(flagId, in: rec.reviewDocument)
            rec.reviewBook = book
            return outcome
        }) else { return ReviewResult(status: .unavailable) }
        if result.status == .done, !result.notSaved, let flag {
            let before = settings.glossary
            do {
                try settings.changeGlossary { try ReviewBook.countRejections(of: flag, in: &$0, now: .now) }
                result.stoppedForcing = ReviewBook.stoppedForcing(forms: ReviewBook.undoForms(of: flag), before: before,
                                                                  after: settings.glossary)
            } catch {
                result.glossaryError = error.localizedDescription
            }
        }
        return result
    }

    /// What 检查术语 came to.
    struct TermCheckOutcome: Equatable {
        var requests = 0
        var applied = 0
        var suggestions = 0
        var unreadReplies = 0
        /// The transcript changed while the check ran: nothing was stored.
        var outdated = false
    }

    /// 检查术语 (ADR-015 items 2, 3 and 8): offline recall finds places that may be a glossary
    /// term written wrong; only then are those lines, with two lines of context each, sent to the
    /// analysis model (`TermCorrector`). High-confidence changes are written in and can be undone;
    /// the rest become items. Stored only while the transcript is still the one checked.
    func checkTerms(_ id: UInt32) async throws -> TermCheckOutcome {
        guard let rec = recordings.first(where: { $0.id == id }) else { return TermCheckOutcome() }
        let before = rec.reviewDocument
        let terms = settings.glossary.terms
        guard !before.lines.isEmpty, !terms.isEmpty else { return TermCheckOutcome() }
        // Nothing recalled: no request at all, whatever model is set up.
        // (The same recall `TermCorrector` runs first; checked here so no model is even started.)
        guard Self.hasTermCandidates(before.lines, terms: terms) else { return TermCheckOutcome() }
        let lines = before.lines
        let result = try await withLLM { config in
            try await TermCorrector().correct(lines, terms: terms,
                                              config: ServiceConfig(baseURL: config.baseURL, model: config.model, apiKey: config.key))
        }
        var outcome = TermCheckOutcome(requests: result.requests, unreadReplies: result.unreadReplies)
        guard result.requests > 0 else { return outcome }
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].reviewDocument == before else {
            outcome.outdated = true
            return outcome
        }
        let change = { (p: TermPatch) in ReviewChange(line: p.line, start: p.start, original: p.original, suggested: p.suggested) }
        let moved = ReviewEngine.inOriginalOffsets(applied: result.applied.map(change), suggestions: result.suggestions.map(change))
        let previous = recordings[i]
        var book = recordings[i].reviewBook
        let after = book.saveTermCheck(applied: moved.applied, suggestions: moved.suggestions,
                                       recordingId: recordings[i].reviewKey, in: before, now: .now)
        recordings[i].reviewBook = book
        recordings[i].apply(after)
        guard saveLibrary() else {
            recordings[i] = previous
            throw CocoaError(.fileWriteUnknown)
        }
        outcome.applied = result.applied.count
        outcome.suggestions = result.suggestions.count
        return outcome
    }

    /// Whether offline recall finds any place in `lines` that may be one of `terms` written wrong.
    nonisolated static func hasTermCandidates(_ lines: [String], terms: [GlossaryTerm]) -> Bool {
        lines.contains { !Recall.candidates(in: $0, terms: terms).isEmpty }
    }

    /// After a transcription: the term check when 「转写后自动检查术语」 is on and a model is there.
    /// Failures are logged; the transcription stands.
    func checkTermsAfterTranscription(_ id: UInt32) async {
        guard settings.autoTermCheck, analysisAvailable, !settings.glossary.terms.isEmpty else { return }
        do {
            let o = try await checkTerms(id)
            if o.requests > 0 {
                addLog("录音 \(id) 检查术语：问了 \(o.requests) 次，自动改正 \(o.applied) 处，待核对 \(o.suggestions) 处"
                       + (o.unreadReplies > 0 ? "，\(o.unreadReplies) 次回答看不懂" : "") + (o.outdated ? "（文字稿已改，没存）" : ""))
            }
        } catch {
            addLog("录音 \(id) 检查术语没成功：\(error.localizedDescription)")
        }
    }

    // MARK: 听原声

    /// The stretch 「听原声（前后 3 秒）」 plays for `flag`, in seconds; nil when it cannot.
    func snippetSpan(_ id: UInt32, _ flag: ReviewFlag) -> ClosedRange<TimeInterval>? {
        guard let rec = recordings.first(where: { $0.id == id }), rec.canPlaySnippet(flag), let center = flag.audioMs else {
            return nil
        }
        let range = ReviewEngine.snippetRange(centerMs: center, durationMs: Int((rec.duration * 1000).rounded()))
        return Double(range.lowerBound) / 1000...Double(range.upperBound) / 1000
    }

    /// Plays 3 s around the item's line, stopping there by itself (`playSpan`).
    func playSnippet(_ id: UInt32, _ flag: ReviewFlag) {
        guard let span = snippetSpan(id, flag) else { return }
        playSpan(id, span, loop: false)
        snippetFlag = flag.id
    }

    func isPlayingSnippet(_ flag: ReviewFlag) -> Bool {
        snippetFlag == flag.id && isPlaying
    }

    /// 停止播放, and closing the sheet.
    func stopSnippet() {
        guard snippetFlag != nil else { return }
        snippetFlag = nil
        pausePlayback()
    }
}

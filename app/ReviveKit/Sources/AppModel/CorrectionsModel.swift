import Foundation
import Glossary
import Library
import Observation

/// 纠错词库 in settings (#75), now read from the term glossary (X23, prd.md §5.15): every
/// misheard form with the term it belongs to, newest first. Migrated rows are still replaced in
/// later transcripts; forms learned from a fixed sentence are only hints. Local only. The page
/// itself is redone with the glossary screens (ADR-015); until then a row keeps the old shape.
@MainActor
@Observable
public final class CorrectionsModel {
    public private(set) var corrections: [Correction] = []
    public var toast: Toast?

    @ObservationIgnored private let library: RecordingLibrary

    public init(library: RecordingLibrary) {
        self.library = library
        reload()
    }

    public func reload() {
        let glossary = (try? library.glossary()) ?? Glossary()
        corrections = Self.rows(glossary)
    }

    /// One row per misheard form, newest first; ties keep the glossary's order.
    static func rows(_ glossary: Glossary) -> [Correction] {
        glossary.terms.flatMap { term in
            term.aliases.map { Correction(wrong: $0.text, right: term.canonical, createdAt: $0.createdAt) }
        }
        .enumerated()
        .sorted { ($0.element.createdAt, $1.offset) > ($1.element.createdAt, $0.offset) }
        .map(\.element)
    }

    /// Forgets this misheard form. A term that only existed for it (made when it was learned or
    /// migrated, never confirmed) goes too, as the old row did; anything else keeps its term.
    public func delete(_ correction: Correction) {
        do {
            try library.updateGlossary { glossary in
                glossary.removeAlias(correction.wrong, now: Date())
                if let term = glossary.term(canonical: correction.right), term.aliases.isEmpty,
                   term.source == .learned || term.source == .legacy, term.confirmedCount == 0 {
                    glossary.removeTerm(canonical: term.canonical)
                }
            }
            reload()
        } catch {
            toast = Toast("删除失败，请重试")
        }
    }
}

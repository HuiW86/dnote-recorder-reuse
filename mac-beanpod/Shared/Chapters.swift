import Foundation
import MeetingDocuments

/// 章节速览（闻笺 features.md X27，Mac 版 #237）：一章从哪句开始、标题、一到三句摘要。
/// 问模型和读回答用 ReviveKit 的 ChapterRules，和 iPhone 同一套规则。
nonisolated struct Chapter: Codable, Equatable, Identifiable, Sendable {
    var start: TimeInterval
    var title: String
    var summary: String
    var id: TimeInterval { start }
}

nonisolated enum Chapters {
    /// Ties the drafts read from a reply to their lines' start times.
    static func make(_ drafts: [ChapterRules.Draft], segments: [Segment]) -> [Chapter] {
        drafts.compactMap { draft in
            guard segments.indices.contains(draft.line) else { return nil }
            return Chapter(start: segments[draft.line].start, title: draft.title, summary: draft.summary)
        }
    }

    /// A stable fingerprint of the transcript's lines (FNV-1a over their text), so chapters made
    /// before a re-transcription or an edit show as out of date instead of pointing at wrong times.
    static func fingerprint(_ segments: [Segment]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for segment in segments {
            for byte in segment.text.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            hash = (hash ^ 0x0a) &* 0x0000_0100_0000_01b3   // line break, so 「ab」「c」 differs from 「a」「bc」
        }
        return "\(segments.count)-" + String(hash, radix: 16)
    }

    /// Long recordings get chapters right after their notes, like the iPhone.
    static func makesAutomatically(_ r: Recording) -> Bool {
        r.duration >= ChapterRules.automaticMinimumSeconds && r.segments.count > 1
            && r.chapters.isEmpty && !r.isDictation
    }

    /// 导出纪要时的章节一段：「章节」，每章一行「时间 标题：摘要」。
    static func exportLines(_ chapters: [Chapter]) -> [String] {
        chapters.map { chapter in
            let head = clock(chapter.start) + "  " + chapter.title
            return chapter.summary.isEmpty ? head : head + "：" + chapter.summary
        }
    }
}

extension Recording {
    /// The chapters, when they were made from the transcript as it is now.
    var currentChapters: [Chapter] {
        guard !chapters.isEmpty, chaptersFor == Chapters.fingerprint(segments) else { return [] }
        return chapters
    }

    /// Chapters exist but the transcript changed since: 「重新分章」.
    var chaptersAreStale: Bool { !chapters.isEmpty && chaptersFor != Chapters.fingerprint(segments) }
}

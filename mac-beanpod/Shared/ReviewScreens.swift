import Foundation
import Glossary

// The rules behind mac-beanpod's review screens (X23 PR E3, prd.md §5.16, product-spec.md P06):
// their words, the 外发软关卡, where the yellow marks go and the context shown with an item. The
// same words and rules as the iPhone app and ReviveMac (AppModel's ReviewScreens.swift, which
// mac-beanpod may not import); Foundation and Glossary only, so they are tested without a screen.

/// What is about to leave the app with the recording's text (T-M2-57).
nonisolated enum OutgoingKind: Sendable {
    /// Exporting a document: Markdown, PDF, Word, images (PNG), the mind map, a rewrite.
    case export
    /// 拷贝文字稿.
    case copy
}

/// 外发软关卡 (ADR-015 item 2, T-M2-57): the short review list shown before text leaves the app
/// while some items are open. Never for audio, nor when nothing is open.
nonisolated struct ReviewGate: Equatable, Sendable {
    let kind: OutgoingKind
    let count: Int

    /// Nil when nothing is open: the export or copy goes ahead without asking.
    init?(kind: OutgoingKind, openCount: Int) {
        guard openCount > 0 else { return nil }
        self.kind = kind
        count = openCount
    }

    var title: String {
        kind == .export ? String(localized: "导出前有 \(count) 处待核对") : String(localized: "拷贝前有 \(count) 处待核对")
    }
    static var message: String { String(localized: "这些人名或术语可能听错了，核对后再发出去更稳妥。") }
    /// Stays on the list to go through the items; the export waits.
    var reviewButton: String { kind == .export ? String(localized: "核对后再导出") : String(localized: "核对后再拷贝") }
    /// Goes ahead as before; the file carries no marks.
    var proceedButton: String { kind == .export ? String(localized: "直接导出") : String(localized: "直接拷贝") }
    /// Once every item is decided.
    var continueButton: String { kind == .export ? String(localized: "继续导出") : String(localized: "继续拷贝") }
}

/// 外发软关卡 for an export of many recordings (知识库 「导出 Markdown」): how many items are open,
/// in how many recordings, and the first of them to open for 「核对后再导出」.
nonisolated struct BulkReviewGate: Equatable {
    let gate: ReviewGate
    let recordings: Int
    let first: UInt32

    /// Nil when nothing is open in any of `items`.
    static func make(_ items: [Recording], kind: OutgoingKind = .export) -> BulkReviewGate? {
        let waiting = items.compactMap { r -> (UInt32, Int)? in
            guard !r.reviewFlags.isEmpty else { return nil }
            let n = r.openReviewFlags.count
            return n > 0 ? (r.id, n) : nil
        }
        guard let first = waiting.first,
              let gate = ReviewGate(kind: kind, openCount: waiting.reduce(0) { $0 + $1.1 }) else { return nil }
        return BulkReviewGate(gate: gate, recordings: waiting.count, first: first.0)
    }
}

/// The words of the review screens, in one place.
nonisolated enum ReviewText {
    static func banner(count: Int) -> String { String(localized: "有 \(count) 处人名或术语待核对") }
    static var bannerAction: String { String(localized: "去核对") }
    static var listTitle: String { String(localized: "待核对") }
    static var automaticTitle: String { String(localized: "已自动改正") }
    static var automaticNote: String {
        String(localized: "转写后按词库自动改正的地方。改错了可以撤销；同一个错写撤销 2 次后，以后不再自动替换。")
    }
    static var undo: String { String(localized: "撤销") }
    static var checkTerms: String { String(localized: "检查术语") }
    static var checkingTerms: String { String(localized: "正在检查术语") }

    static func title(for flag: ReviewFlag) -> String {
        flag.kind == .unverifiedName ? String(localized: "核对这个人名") : String(localized: "核对这个词")
    }

    static var listen: String { String(localized: "听原声（前后 3 秒）") }
    static var stopListening: String { String(localized: "停止播放") }
    static func accept(_ spelling: String) -> String { String(localized: "采用「\(spelling)」") }
    static var customPlaceholder: String { String(localized: "改成其他写法") }
    static var customAccept: String { String(localized: "采用") }
    static var keep: String { String(localized: "原词无误") }
    static var dismiss: String { String(localized: "这次不管") }
    static var remember: String { String(localized: "记住这个词，以后转写时优先识别") }
    static func places(count: Int) -> String { String(localized: "这条录音里还有 \(count) 处相同文字") }
    static var placesNote: String { String(localized: "默认只勾选同样待核对的位置，其他位置不改。不会重新生成纪要。") }
    static var stale: String { String(localized: "这段文字已经改过了，这条核对已失效") }
    static var allDone: String { String(localized: "都核对完了") }
    static func chip(_ text: String) -> String { String(localized: "核对「\(text)」") }

    /// After 撤销; the second undo of the same misheard form also turns its force-replacement
    /// off (prd.md §5.15), and the toast says so.
    static func undone(stoppedForcing: Bool) -> String {
        stoppedForcing ? String(localized: "已撤销自动改正，以后不再自动替换这个词") : String(localized: "已撤销自动改正")
    }

    /// 「人名」 or 「术语」 for a row of the list.
    static func kind(of flag: ReviewFlag) -> String {
        flag.kind == .unverifiedName ? String(localized: "人名") : String(localized: "术语")
    }

    /// Where an item or a place is: 「文字稿第 3 句」, 「纪要 · 人物」, 「纪要」.
    static func location(of pointer: ReviewPointer) -> String {
        if let line = pointer.location.line { return String(localized: "文字稿第 \(line + 1) 句") }
        let field = pointer.location.field ?? ""
        if field.hasPrefix("people[") { return String(localized: "纪要 · 人物") }
        if field.hasPrefix("todos[") { return String(localized: "纪要 · 待办") }
        return String(localized: "纪要")
    }

    /// The spellings to offer as one-click buttons: the item's candidates in order, without
    /// repeats, empty ones, or the text already there.
    static func candidates(for flag: ReviewFlag) -> [String] {
        var list: [String] = []
        for candidate in flag.candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !sameScalars(trimmed, flag.text),
                  !list.contains(where: { sameScalars($0, trimmed) }) else { continue }
            list.append(trimmed)
        }
        return list
    }

    /// A custom spelling, trimmed; nil when empty or the same as the text there.
    static func customChoice(_ text: String, for flag: ReviewFlag) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sameScalars(trimmed, flag.text) else { return nil }
        return trimmed
    }
}

/// One yellow mark: the `occurrence`-th time (from 0) `text` appears in a line or field. Counted
/// in the stored text, then found again in what the screen draws, so a field drawn with its
/// `**bold**` markers taken out (or a polished sentence) still gets the mark on the right word.
nonisolated struct ReviewMark: Equatable, Sendable {
    let flagId: UUID
    let text: String
    let occurrence: Int
}

nonisolated enum ReviewMarks {
    /// The open items in `unit` whose text is still at their place in `text`, as marks.
    static func marks(in unit: ReviewUnit, text: String, flags: [ReviewFlag]) -> [ReviewMark] {
        let scalars = Array(text.unicodeScalars)
        return flags.compactMap { flag in
            guard flag.status == .open, flag.location.unit == unit else { return nil }
            let needle = Array(flag.text.unicodeScalars)
            guard !needle.isEmpty else { return nil }
            // A whole field (a name in 人物): the field is the name.
            guard let start = flag.location.start else {
                return needle == scalars ? ReviewMark(flagId: flag.id, text: flag.text, occurrence: 0) : nil
            }
            let starts = occurrences(of: needle, in: scalars)
            guard let n = starts.firstIndex(of: start) else { return nil }
            return ReviewMark(flagId: flag.id, text: flag.text, occurrence: n)
        }
    }

    /// Where each mark is in `scalars`, as scalar offsets; marks not found are left out.
    static func offsets(of marks: [ReviewMark], in scalars: [Unicode.Scalar]) -> [(mark: ReviewMark, range: Range<Int>)] {
        marks.compactMap { mark in
            let needle = Array(mark.text.unicodeScalars)
            let starts = occurrences(of: needle, in: scalars)
            guard starts.indices.contains(mark.occurrence) else { return nil }
            let start = starts[mark.occurrence]
            return (mark, start..<start + needle.count)
        }
    }

    /// The ranges of `marks` in an attributed string (what the screen draws).
    static func ranges(of marks: [ReviewMark], in string: AttributedString)
        -> [(mark: ReviewMark, range: Range<AttributedString.Index>)] {
        guard !marks.isEmpty else { return [] }
        let view = string.unicodeScalars
        return offsets(of: marks, in: Array(view)).map { found in
            let lower = view.index(view.startIndex, offsetBy: found.range.lowerBound)
            let upper = view.index(lower, offsetBy: found.range.count)
            return (found.mark, lower..<upper)
        }
    }

    /// Start offsets of `needle` in `scalars`, left to right, not overlapping.
    static func occurrences(of needle: [Unicode.Scalar], in scalars: [Unicode.Scalar]) -> [Int] {
        guard !needle.isEmpty, needle.count <= scalars.count else { return [] }
        var found: [Int] = []
        var i = 0
        while i + needle.count <= scalars.count {
            if scalars[i] == needle[0], Array(scalars[i..<i + needle.count]) == needle {
                found.append(i)
                i += needle.count
            } else {
                i += 1
            }
        }
        return found
    }
}

/// An item with a little of its line or field on each side, for the sheet and the list.
nonisolated struct ReviewSnippet: Equatable, Sendable {
    let before: String
    let text: String
    let after: String
    /// 「文字稿第 3 句」 and the like.
    let location: String

    /// Nil when the item's line or field is gone; then only the stored text can be shown.
    static func make(for flag: ReviewFlag, in document: ReviewDocument, radius: Int = 24) -> ReviewSnippet? {
        guard let unit = flag.location.unit, let whole = document.text(of: unit) else { return nil }
        let location = ReviewText.location(of: flag.pointer)
        let scalars = Array(whole.unicodeScalars)
        guard let start = flag.location.start else {
            return ReviewSnippet(before: "", text: whole, after: "", location: location)
        }
        let length = flag.location.length ?? flag.text.unicodeScalars.count
        guard start >= 0, start + length <= scalars.count else { return nil }
        let from = max(0, start - radius), to = min(scalars.count, start + length + radius)
        func string(_ range: Range<Int>) -> String {
            var s = String.UnicodeScalarView()
            s.append(contentsOf: scalars[range])
            return String(s)
        }
        return ReviewSnippet(before: (from > 0 ? "…" : "") + string(from..<start),
                             text: string(start..<start + length),
                             after: string(start + length..<to) + (to < scalars.count ? "…" : ""),
                             location: location)
    }
}

/// A yellow mark in text opens its item: the mark is a link to this URL, which the page handles
/// itself (nothing is opened outside the app).
nonisolated enum ReviewLink {
    static let scheme = "revivepod-review"

    static func url(for flagId: UUID) -> URL {
        URL(string: "\(scheme):\(flagId.uuidString)")!
    }

    /// The item a mark's link names; nil for any other URL.
    static func flagId(from url: URL) -> UUID? {
        guard url.scheme == scheme else { return nil }
        return UUID(uuidString: String(url.absoluteString.dropFirst(scheme.count + 1)))
    }
}

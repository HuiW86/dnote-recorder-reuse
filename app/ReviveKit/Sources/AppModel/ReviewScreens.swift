import Foundation
import Glossary

// The rules behind the review screens (X23 PR E2, prd.md §5.16, product-spec.md P06 术语与人名核对):
// their words, the 外发软关卡, where the yellow marks go, and the context shown with an item.
// Foundation and Glossary only, so the iPhone app and ReviveMac draw the same thing and the
// rules are tested without a screen.

/// What is about to leave the app with the recording's text (T-M2-57).
public enum OutgoingKind: Sendable {
    /// Sharing or exporting a document: Markdown, PDF, Word, mind map (OPML), images (PNG).
    case export
    /// 拷贝文字稿.
    case copy
}

/// 外发软关卡 (ADR-015 item 2, T-M2-57): the short review list shown before text leaves the app
/// while some items are open. Never shown for audio, nor when nothing is open.
public struct ReviewGate: Equatable, Sendable {
    public let kind: OutgoingKind
    public let count: Int

    /// Nil when nothing is open: the export or copy goes ahead without asking.
    public init?(kind: OutgoingKind, openCount: Int) {
        guard openCount > 0 else { return nil }
        self.kind = kind
        count = openCount
    }

    private static func verb(_ kind: OutgoingKind) -> String { kind == .export ? "导出" : "拷贝" }
    private var verb: String { Self.verb(kind) }

    public var title: String { "\(verb)前有 \(count) 处待核对" }
    public static let message = "这些人名或术语可能听错了，核对后再发出去更稳妥。"
    /// Stays on the list to go through the items; the export waits.
    public var reviewButton: String { "核对后再\(verb)" }
    /// Goes ahead as before; the file carries no marks.
    public var proceedButton: String { "直接\(verb)" }
    /// Once every item is decided.
    public var continueButton: String { Self.continueButton(for: kind) }
    public static func continueButton(for kind: OutgoingKind) -> String { "继续\(verb(kind))" }
}

/// The words of the review screens, in one place for both apps.
public enum ReviewText {
    /// The bar at the top of the detail page.
    public static func banner(count: Int) -> String { "有 \(count) 处人名或术语待核对" }
    public static let bannerAction = "去核对"
    public static let listTitle = "待核对"
    public static let automaticTitle = "已自动改正"
    public static let automaticNote = "转写后按词库自动改正的地方。改错了可以撤销；同一个错写撤销 2 次后，以后不再自动替换。"
    public static let checkTerms = "检查术语"
    public static let checkingTerms = "正在检查术语"

    /// The sheet for one item.
    public static func title(for flag: ReviewFlag) -> String {
        flag.kind == .unverifiedName ? "核对这个人名" : "核对这个词"
    }

    public static let listen = "听原声（前后 3 秒）"
    public static let stopListening = "停止播放"
    public static func accept(_ spelling: String) -> String { "采用「\(spelling)」" }
    public static let customPlaceholder = "改成其他写法"
    public static let customAccept = "采用"
    public static let keep = "原词无误"
    public static let dismiss = "这次不管"
    public static let remember = "记住这个词，以后转写时优先识别"
    public static func places(count: Int) -> String { "这条录音里还有 \(count) 处相同文字" }
    public static let placesNote = "默认只勾选同样待核对的位置，其他位置不改。不会重新生成纪要。"
    public static let stale = "这段文字已经改过了，这条核对已失效"
    public static let allDone = "都核对完了"

    /// After 撤销 on an automatic change; the second undo of the same misheard form also turns
    /// its force-replacement off (prd.md §5.15), and the toast says so.
    public static func undone(stoppedForcing: Bool) -> String {
        stoppedForcing ? "已撤销自动改正，以后不再自动替换这个词" : "已撤销自动改正"
    }

    /// 「人名」 or 「术语」 for a row of the list.
    public static func kind(of flag: ReviewFlag) -> String {
        flag.kind == .unverifiedName ? "人名" : "术语"
    }

    /// Where an item or a place is: 「文字稿第 3 句」, 「纪要 · 人物」, 「纪要」.
    public static func location(of pointer: ReviewPointer) -> String {
        if let line = pointer.location.line { return "文字稿第 \(line + 1) 句" }
        let field = pointer.location.field ?? ""
        if field.hasPrefix("people[") { return "纪要 · 人物" }
        if field.hasPrefix("todos[") { return "纪要 · 待办" }
        if field == "title" { return "纪要 · 标题" }
        return "纪要"
    }

    /// The spellings to offer as one-tap buttons: the item's candidates in order, without
    /// repeats, empty ones, or the text already there.
    public static func candidates(for flag: ReviewFlag) -> [String] {
        var list: [String] = []
        for candidate in flag.candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !sameScalars(trimmed, flag.text),
                  !list.contains(where: { sameScalars($0, trimmed) }) else { continue }
            list.append(trimmed)
        }
        return list
    }

    /// True when undoing turned off the force-replacement of one of `forms`: it was on before
    /// and is off after (the second rejection, prd.md §5.15).
    public static func stoppedForcing(forms: [String], before: Glossary?, after: Glossary?) -> Bool {
        guard let before, let after else { return false }
        return forms.contains { form in
            let was = before.owner(ofAlias: form)?.aliases.first { sameScalars($0.text, form) }?.forceReplace ?? false
            let now = after.owner(ofAlias: form)?.aliases.first { sameScalars($0.text, form) }?.forceReplace ?? false
            return was && !now
        }
    }

    /// The misheard forms an automatic change counts a rejection for when undone.
    public static func undoForms(of flag: ReviewFlag) -> [String] {
        flag.sources.isEmpty ? (flag.original.map { [$0] } ?? []) : flag.sources
    }
}

/// One yellow mark: the `occurrence`-th time (from 0) `text` appears in a line or field. Counted
/// in the stored text, then found again in what the screen draws, so a field drawn with its
/// `**bold**` markers taken out still gets the mark on the right word.
public struct ReviewMark: Equatable, Sendable {
    public let flagId: UUID
    public let text: String
    public let occurrence: Int

    public init(flagId: UUID, text: String, occurrence: Int) {
        self.flagId = flagId
        self.text = text
        self.occurrence = occurrence
    }
}

public enum ReviewMarks {
    /// The open items in `unit` (a transcript line or a summary field) whose text is still at
    /// their place in `text`, as marks. Items whose text moved are left out: they are stale and
    /// the list says so when opened.
    public static func marks(in unit: ReviewUnit, text: String, flags: [ReviewFlag]) -> [ReviewMark] {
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
    public static func offsets(of marks: [ReviewMark], in scalars: [Unicode.Scalar]) -> [(mark: ReviewMark, range: Range<Int>)] {
        marks.compactMap { mark in
            let needle = Array(mark.text.unicodeScalars)
            let starts = occurrences(of: needle, in: scalars)
            guard starts.indices.contains(mark.occurrence) else { return nil }
            let start = starts[mark.occurrence]
            return (mark, start..<start + needle.count)
        }
    }

    /// The ranges of `marks` in an attributed string (what the screen draws).
    public static func ranges(of marks: [ReviewMark], in string: AttributedString) -> [(mark: ReviewMark, range: Range<AttributedString.Index>)] {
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
public struct ReviewSnippet: Equatable, Sendable {
    public let before: String
    public let text: String
    public let after: String
    /// 「文字稿第 3 句」 and the like.
    public let location: String

    public init(before: String, text: String, after: String, location: String) {
        self.before = before
        self.text = text
        self.after = after
        self.location = location
    }

    /// Nil when the item's line or field is gone; then only the stored text can be shown.
    public static func make(for flag: ReviewFlag, in document: ReviewDocument, radius: Int = 24) -> ReviewSnippet? {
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

/// A yellow mark in text that is not a button opens its item: the mark is a link to this URL,
/// which the page handles itself (nothing is opened outside the app).
public enum ReviewLink {
    public static let scheme = "revive-review"

    public static func url(for flagId: UUID) -> URL {
        URL(string: "\(scheme):\(flagId.uuidString)")!
    }

    /// The item a mark's link names; nil for any other URL.
    public static func flagId(from url: URL) -> UUID? {
        guard url.scheme == scheme else { return nil }
        let rest = url.absoluteString.dropFirst(scheme.count + 1)
        return UUID(uuidString: String(rest))
    }
}

/// Text compared as written (Unicode scalars), as the Glossary module compares it.
func sameScalars(_ a: String, _ b: String) -> Bool {
    a.unicodeScalars.elementsEqual(b.unicodeScalars)
}

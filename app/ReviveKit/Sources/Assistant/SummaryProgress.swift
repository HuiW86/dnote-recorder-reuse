// 纪要实时预览: what the page shows while a summary is being written, instead of a bare spinner.
// A long meeting's summary takes a minute or more; the step, the characters written so far and
// what can already be read of the reply tell the user it is moving.

import Foundation

/// How far a summary has got. `Summarizer.summarize(…, progress:)` reports one after each step
/// starts and then at most every `Summarizer.progressInterval` while the reply arrives.
public struct SummaryProgress: Equatable, Sendable {
    public enum Step: Equatable, Sendable {
        /// Notes on one part of a long transcript; `index` counts from 1.
        case chunk(index: Int, of: Int)
        /// The summary itself.
        case writing
    }

    public var step: Step
    /// Characters of the reply in this step, a `<think>` block not counted.
    public var characters: Int
    /// The model has written nothing visible yet, or is inside a `<think>` block.
    public var thinking: Bool
    /// What can be read of the reply so far.
    public var preview: SummaryPreview

    public init(step: Step, characters: Int = 0, thinking: Bool = true, preview: SummaryPreview = SummaryPreview()) {
        self.step = step
        self.characters = characters
        self.thinking = thinking
        self.preview = preview
    }

    /// The progress a step's raw reply so far shows. `json` replies are read as a summary;
    /// others (a chunk's notes) as plain text.
    public static func of(_ step: Step, raw: String, json: Bool) -> SummaryProgress {
        let visible = ChatClient.visibleText(raw)
        let thinking = visible.isEmpty || ChatClient.stripThinking(raw).contains("<think>")
        return SummaryProgress(step: step, characters: visible.count, thinking: thinking,
                               preview: json ? .json(visible) : .notes(visible))
    }

    /// 「正在分块整理 1/2」, 「正在生成纪要」: the step in words.
    public var stepText: String {
        switch step {
        case .chunk(let index, let count): "正在分块整理 \(index)/\(count)"
        case .writing: "正在生成纪要"
        }
    }

    /// The line over the live preview: 「正在生成纪要 · 已输出 1,280 字 · 16 秒」. Without
    /// progress (a summary made by the 闻笺 account) only the step and the time.
    public static func statusLine(_ progress: SummaryProgress?, elapsed: TimeInterval?) -> String {
        var parts = [progress?.stepText ?? "正在生成纪要"]
        if let progress, progress.characters > 0 { parts.append("已输出 \(grouped(progress.characters)) 字") }
        if let elapsed { parts.append(elapsedText(elapsed)) }
        return parts.joined(separator: " · ")
    }

    /// 「16 秒」, 「2 分 05 秒」.
    public static func elapsedText(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        return whole < 60 ? "\(whole) 秒" : String(format: "%d 分 %02d 秒", whole / 60, whole % 60)
    }

    /// 1280 → "1,280", whatever the locale: the line mixes it with Chinese either way.
    static func grouped(_ number: Int) -> String {
        let digits = Array(String(number))
        var out = ""
        for (i, digit) in digits.enumerated() {
            if i > 0, (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return out
    }
}

/// The readable part of a reply that is still arriving.
public struct SummaryPreview: Equatable, Sendable {
    /// The summary's `title`, as far as written.
    public var title = ""
    /// The summary's `summary`, as far as written.
    public var summary = ""
    /// Section and sub-topic headings, in the order written.
    public var headings: [String] = []
    /// Points written so far, at any level.
    public var points = 0
    /// For plain-text notes: the last few lines written.
    public var text = ""

    public init(title: String = "", summary: String = "", headings: [String] = [], points: Int = 0, text: String = "") {
        self.title = title
        self.summary = summary
        self.headings = headings
        self.points = points
        self.text = text
    }

    public var isEmpty: Bool { title.isEmpty && summary.isEmpty && headings.isEmpty && text.isEmpty }

    /// The last `limit` characters of plain notes.
    public static func notes(_ text: String, limit: Int = 240) -> SummaryPreview {
        SummaryPreview(text: text.count > limit ? "…" + String(text.suffix(limit)) : text)
    }

    /// Reads what it can of a summary's JSON that may stop anywhere: the top-level `title` and
    /// `summary` (an unfinished string as far as it goes), every `heading`, and how many strings
    /// sit under an `items` key. Anything it does not understand is skipped.
    public static func json(_ text: String) -> SummaryPreview {
        var preview = SummaryPreview()
        let chars = Array(text)
        var i = 0
        var depth = 0
        var key: String?
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "{":
                depth += 1
                key = nil
                i += 1
            case "}":
                depth -= 1
                key = nil
                i += 1
            case "\"":
                let (string, end, closed) = readString(chars, from: i + 1)
                var next = end
                while next < chars.count, chars[next].isWhitespace { next += 1 }
                if closed, next < chars.count, chars[next] == ":" {
                    key = string
                    i = next + 1
                    continue
                }
                switch key {
                case "title" where depth == 1: preview.title = string
                case "summary" where depth == 1: preview.summary = string
                case "heading": if closed, !string.isEmpty { preview.headings.append(string) }
                case "items": if closed { preview.points += 1 }
                default: break
                }
                i = end
            default:
                i += 1
            }
        }
        return preview
    }

    /// The string starting after an opening quote at `start`: its text, the index after the
    /// closing quote (or the end), and whether the quote came.
    private static func readString(_ chars: [Character], from start: Int) -> (String, Int, Bool) {
        var out = ""
        var i = start
        while i < chars.count {
            let c = chars[i]
            if c == "\"" { return (out, i + 1, true) }
            if c == "\\" {
                guard i + 1 < chars.count else { break }
                let e = chars[i + 1]
                switch e {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "u":
                    // An escape cut off at the end stops the string; a half surrogate is skipped.
                    guard i + 5 < chars.count else { return (out, chars.count, false) }
                    if let code = UInt32(String(chars[(i + 2)...(i + 5)]), radix: 16),
                       let scalar = Unicode.Scalar(code) { out.append(Character(scalar)) }
                    i += 6
                    continue
                default: out.append(e)
                }
                i += 2
                continue
            }
            out.append(c)
            i += 1
        }
        return (out, chars.count, false)
    }
}

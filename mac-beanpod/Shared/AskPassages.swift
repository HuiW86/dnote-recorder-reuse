import Foundation

/// 全库问答 on the Mac (闻笺 features.md X32), as on the iPhone (ReviveKit `PassageSearch`):
/// the transcript sentences and summary points that share words with the question are found on
/// this Mac, and only those go to the analysis model. Each answer's [n] names one passage, so a
/// citation opens its recording and plays from that sentence.
nonisolated struct AskPassage: Hashable, Sendable {
    let recordingID: UInt32
    let title: String
    /// "12月3日" or empty.
    let date: String
    /// Where the first sentence starts; nil for summary points.
    let start: TimeInterval?
    let text: String
}

/// A question found its passages and waits for 「发送」.
nonisolated struct AskPending: Equatable, Sendable {
    let question: String
    let passages: [AskPassage]

    var recordingCount: Int { Set(passages.map(\.recordingID)).count }

    /// 「会把 3 条录音里的 12 段原话和纪要发给云端分析模型。」
    var text: String {
        String(localized: "会把 \(recordingCount) 条录音里的 \(passages.count) 段原话和纪要发给云端分析模型。")
    }
}

nonisolated enum AskPassages {
    static let passageLimit = 40
    static let perRecording = 6
    static let windowChars = 160
    static let summaryChars = 400
    static let fallbackRecordings = 8

    /// Words that mean "lately" or "everything": the newest summaries come along with what matched.
    static let generalWords = ["最近", "这几天", "这周", "本周", "今天", "昨天", "哪些", "总结", "待办", "没做", "答应"]

    /// `recordings` newest first, as the library lists them.
    static func find(_ question: String, in recordings: [Recording]) -> [AskPassage] {
        let grams = bigrams(question)
        var all: [(rank: Int, passage: AskPassage)] = []
        for (rank, r) in recordings.enumerated() {
            let date = r.date.map { $0.formatted(.dateTime.month().day()) } ?? ""
            if let text = summaryText(r) {
                all.append((rank, AskPassage(recordingID: r.id, title: r.displayTitle, date: date, start: nil, text: text)))
            }
            for w in windows(r.segments) {
                all.append((rank, AskPassage(recordingID: r.id, title: r.displayTitle, date: date, start: w.start, text: w.text)))
            }
        }
        let scored = all.map { item in
            (rank: item.rank, passage: item.passage,
             score: grams.reduce(0) { $0 + ((item.passage.text + item.passage.title).lowercased().contains($1) ? 1 : 0) })
        }
        .filter { $0.score > 0 }
        .sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return ($0.passage.start ?? -1) < ($1.passage.start ?? -1)
        }
        var count: [UInt32: Int] = [:]
        var picked: [AskPassage] = []
        for item in scored where picked.count < passageLimit {
            let n = count[item.passage.recordingID, default: 0]
            guard n < perRecording else { continue }
            count[item.passage.recordingID] = n + 1
            picked.append(item.passage)
        }
        // 「最近聊了什么」: nothing to match word for word, so the newest summaries come too.
        let general = generalWords.contains { question.contains($0) }
        if general || picked.isEmpty {
            var added = Set(picked.filter { $0.start == nil }.map(\.recordingID))
            for item in all where item.passage.start == nil && !added.contains(item.passage.recordingID)
                && added.count < fallbackRecordings && picked.count < passageLimit {
                added.insert(item.passage.recordingID)
                picked.append(item.passage)
            }
        }
        return picked
    }

    /// "[1]《周会》（12月3日 · 03:12 原话）\n句子" or "（… · 纪要）".
    static func material(_ passages: [AskPassage]) -> String {
        passages.enumerated().map { n, p in
            let place = p.start.map { "\(clock($0)) 原话" } ?? "纪要"
            let when = p.date.isEmpty ? place : "\(p.date) · \(place)"
            return "[\(n + 1)]《\(p.title)》（\(when)）\n\(p.text)"
        }.joined(separator: "\n\n")
    }

    /// The [n] marks that name one of `count` passages, in order of first use; others are dropped.
    static func citations(in text: String, count: Int) -> [Int] {
        var seen: [Int] = []
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "[") {
            let after = rest[rest.index(after: open)...]
            guard let close = after.firstIndex(of: "]") else { break }
            for part in after[..<close].split(whereSeparator: { $0 == "," || $0 == "，" || $0 == " " }) {
                if let n = Int(part), n >= 1, n <= count, !seen.contains(n) { seen.append(n) }
            }
            rest = after[after.index(after: close)...]
        }
        return seen
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%02d:%02d", s / 60, s % 60)
    }

    static func summaryText(_ r: Recording) -> String? {
        var lines = [r.summary ?? ""]
        for sec in r.sections { lines.append("\(sec.heading)：" + sec.allLines.joined(separator: "；")) }
        if !r.todos.isEmpty {
            lines.append("待办：" + r.todos.map { ($0.done ? "（已完成）" : "（未完成）") + $0.text }.joined(separator: "；"))
        }
        let text = lines.filter { !$0.isEmpty }.joined(separator: "\n")
        return text.isEmpty ? nil : String(text.prefix(summaryChars))
    }

    /// Consecutive sentences up to about `windowChars`, never split; dictation without segments
    /// has none.
    static func windows(_ segments: [Segment]) -> [(start: TimeInterval, text: String)] {
        var out: [(start: TimeInterval, text: String)] = []
        var start: TimeInterval?
        var text = ""
        for seg in segments {
            let line = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if start == nil { start = seg.start }
            text += line
            if text.count >= windowChars, let s = start {
                out.append((s, text))
                start = nil
                text = ""
            }
        }
        if let s = start, !text.isEmpty { out.append((s, text)) }
        return out
    }

    /// Two-character pieces of the question, without question words such as 「什么」「时候」
    /// that would match nearly every transcript (the iPhone's list, `QuestionSources`).
    static func bigrams(_ text: String) -> Set<String> {
        let chars = Array(text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation })
        guard chars.count >= 2 else { return chars.isEmpty ? [] : [String(chars)] }
        return Set((0..<(chars.count - 1)).map { String(chars[$0...($0 + 1)]) }).subtracting(stopPairs)
    }

    static let stopPairs: Set<String> = [
        "什么", "哪些", "哪个", "哪里", "怎么", "怎样", "如何", "为什", "为何", "是否", "有没", "没有",
        "我们", "你们", "他们", "我的", "一下", "一些", "这个", "那个", "这些", "那些", "关于", "的是",
        "是什", "么时", "时候", "多少", "可以", "能不", "不能", "了吗", "过吗", "提到", "说过",
        "录音", "里面", "所有", "哪次", "之前", "以前",
    ]
}

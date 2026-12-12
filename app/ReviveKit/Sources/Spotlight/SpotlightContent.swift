import Foundation

/// A recording as Spotlight sees it (features.md X36), built by each app from its own library:
/// the iPhone's `RecordingLibrary`, the Mac's beanpod library. Ids are strings so both fit.
public struct SpotlightRecording: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        public var startMs: Int
        public var text: String

        public init(startMs: Int, text: String) {
            self.startMs = startMs
            self.text = text
        }
    }

    public var id: String
    public var title: String
    public var startedAt: Date
    public var durationSeconds: Double?
    /// The summary's synopsis, shown under the title.
    public var synopsis: String?
    /// Every other line of the summary: sections, todos, outline. Searched, not shown.
    public var summaryLines: [String]
    /// Tags and people.
    public var keywords: [String]
    public var lines: [Line]

    public init(id: String, title: String, startedAt: Date, durationSeconds: Double? = nil, synopsis: String? = nil,
                summaryLines: [String] = [], keywords: [String] = [], lines: [Line] = []) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.synopsis = synopsis
        self.summaryLines = summaryLines
        self.keywords = keywords
        self.lines = lines
    }
}

/// One item in the system index: the recording itself (title and summary), or a passage of its
/// transcript that opens the recording at its first line.
public struct SpotlightEntry: Equatable, Sendable {
    public var identifier: String
    /// The recording's id: every entry of a recording is removed together.
    public var domain: String
    public var title: String
    public var summary: String
    public var text: String
    public var keywords: [String]
    public var date: Date
    public var durationSeconds: Double?
    public var startMs: Int?
}

public enum SpotlightContent {
    /// A passage is cut once it holds this many characters; a line is never split.
    public static let passageCharacters = 240
    /// What is shown under a title is cut to this.
    public static let summaryCharacters = 160

    /// The recording entry, then one per passage of the transcript. The recording entry holds
    /// no transcript text, so a word said once finds its passage, not the recording twice.
    public static func entries(for r: SpotlightRecording) -> [SpotlightEntry] {
        let title = r.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let synopsis = r.synopsis?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let firstWords = r.lines.prefix(4).map(\.text).joined(separator: " ")
        let shown = synopsis.isEmpty ? firstWords : synopsis
        var seen = Set<String>()
        let keywords = r.keywords.filter { !$0.isEmpty && seen.insert($0).inserted }
        var entries = [SpotlightEntry(
            identifier: identifier(recording: r.id, startMs: nil), domain: r.id, title: title,
            summary: cut(shown, to: summaryCharacters),
            text: ([title, synopsis] + r.summaryLines).filter { !$0.isEmpty }.joined(separator: "\n"),
            keywords: keywords, date: r.startedAt, durationSeconds: r.durationSeconds, startMs: nil)]
        for passage in passages(r.lines) {
            let text = passage.map(\.text).joined(separator: " ")
            let start = passage[0].startMs
            entries.append(SpotlightEntry(
                identifier: identifier(recording: r.id, startMs: start), domain: r.id,
                title: "\(title) · \(clock(ms: start))", summary: cut(text, to: summaryCharacters), text: text,
                keywords: keywords, date: r.startedAt, durationSeconds: r.durationSeconds, startMs: start))
        }
        return entries
    }

    /// Lines in order, a new passage once the current one is long enough. Blank lines are left out.
    static func passages(_ lines: [SpotlightRecording.Line]) -> [[SpotlightRecording.Line]] {
        var result: [[SpotlightRecording.Line]] = []
        var current: [SpotlightRecording.Line] = []
        var count = 0
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            current.append(SpotlightRecording.Line(startMs: line.startMs, text: text))
            count += text.count
            if count >= passageCharacters {
                result.append(current)
                current = []
                count = 0
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// "<recording>" for the recording, "<recording>@<ms>" for a passage.
    public static func identifier(recording: String, startMs: Int?) -> String {
        startMs.map { "\(recording)@\($0)" } ?? recording
    }

    /// The recording and the time an identifier names; nil for one this app did not make.
    public static func parse(_ identifier: String) -> (recording: String, startMs: Int?)? {
        let parts = identifier.split(separator: "@", omittingEmptySubsequences: false)
        guard let first = parts.first, !first.isEmpty, parts.count <= 2 else { return nil }
        guard parts.count == 2 else { return (String(first), nil) }
        guard let ms = Int(parts[1]), ms >= 0 else { return nil }
        return (String(first), ms)
    }

    /// Changes whenever any entry of the recording would: the index is rewritten only then.
    public static func digest(_ r: SpotlightRecording) -> String {
        var hasher = StableHasher()
        hasher.add(r.title)
        hasher.add(String(r.startedAt.timeIntervalSince1970))
        hasher.add(r.durationSeconds.map { String($0) } ?? "-")
        hasher.add(r.synopsis ?? "-")
        r.summaryLines.forEach { hasher.add($0) }
        hasher.add("|")
        r.keywords.forEach { hasher.add($0) }
        hasher.add("|")
        r.lines.forEach { hasher.add("\($0.startMs)\t\($0.text)") }
        return hasher.value
    }

    static func clock(ms: Int) -> String {
        let seconds = ms / 1000
        let h = seconds / 3600, m = seconds % 3600 / 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func cut(_ text: String, to limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }
}

/// FNV-1a over UTF-8, 64-bit: the same on every run and platform (Swift's `Hasher` is seeded
/// per process), and enough to tell that a recording changed.
struct StableHasher {
    private var hash: UInt64 = 0xcbf2_9ce4_8422_2325

    mutating func add(_ text: String) {
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        // A separator, so ["ab", "c"] and ["a", "bc"] differ.
        hash ^= 0xff
        hash = hash &* 0x0000_0100_0000_01b3
    }

    var value: String { String(hash, radix: 16) }
}

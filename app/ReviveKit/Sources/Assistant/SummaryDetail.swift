// 纪要详略 (features.md G1): how much of a recording a summary keeps. A two-hour meeting summed up
// in four sentences loses most of what was said; a two-minute memo needs no more.
// The backend resolves the setting the same way (revive_api/summaries.py, ADR-009).

import Foundation

/// The setting: pick by length (the default), or always concise, or always detailed.
public enum SummaryDetailLevel: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto, concise, detailed

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .auto: "按时长自动"
        case .concise: "精简"
        case .detailed: "详尽"
        }
    }

    /// What the prompt asks for. `auto` goes by the recording's length: under 15 minutes concise,
    /// under 45 standard, longer detailed. A recording with no length (an imported text file) is
    /// measured by its text, at `SummaryDepth.charactersPerMinute`.
    public func depth(durationMs: Int, characters: Int) -> SummaryDepth {
        switch self {
        case .concise: return .concise
        case .detailed: return .detailed
        case .auto:
            let minutes = durationMs > 0 ? durationMs / 60_000 : characters / SummaryDepth.charactersPerMinute
            if minutes < 15 { return .concise }
            return minutes < 45 ? .standard : .detailed
        }
    }
}

/// The detail a summary prompt asks for, once `SummaryDetailLevel.auto` is resolved.
public enum SummaryDepth: String, CaseIterable, Sendable {
    case concise, standard, detailed

    /// Roughly how many characters of Chinese transcript one minute of speech gives.
    public static let charactersPerMinute = 200

    public var name: String {
        switch self {
        case .concise: "精简"
        case .standard: "标准"
        case .detailed: "详尽"
        }
    }

    /// The prompt's lines for this depth; the Mac app sends the same.
    public var rules: String {
        switch self {
        case .concise:
            """
            - summary 两到四句话。
            - sections 每条一句完整的话，只留最要紧的结论、事实和决定；不分子主题，不输出 subsections。
            - outline 3 到 7 个话题，每个话题 1 到 3 条要点。
            """
        case .standard:
            """
            - summary 写一段完整的话（四到六句）：先说结论，再交代主要依据和结果。
            - sections 每条一到两句，写清是什么、为什么、结果如何；重要的数字和理由不要省。
            - 某一章要点超过 6 条或谈到几个不同子议题时，用 subsections 按子议题分成二级目录，不要把十几条平铺在一章里；内容少的章节保持扁平。
            - 要写 outline 时，覆盖录音里谈到的每个话题，每个话题 2 到 5 条要点。
            """
        case .detailed:
            """
            - 纪要要让没听录音的人也能了解全貌，不要过度压缩。
            - summary 写一到两段完整的概括：先说结论，再交代背景、讨论的主要过程和最后的结果。
            - sections 充分展开：写清背景、各方观点和理由、论据与数据、方案对比、分歧与结论；每条可以写二到四句，宁可多写一条，也不要漏掉讨论过的要点。
            - 某一章下内容多或包含多个子议题时，用 subsections 按子议题分成二级目录；某个子议题仍然很多时再分一层细分要点（最多三级）。不要把几十条平铺成一长串。
            - 要写 outline 时，完整覆盖录音里谈到的每一个议题，不要省略议题，每个议题 3 到 12 条要点。
            """
        }
    }
}

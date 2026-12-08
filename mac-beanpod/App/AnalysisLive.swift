import Assistant
import MeetingDocuments
import SwiftUI

// 整理纪要时看得见进度（纪要实时预览）：现在哪一步、写了多少字、用了多久，以及已经能读出来的标题、摘要和栏目。
// 润色文字稿单独算一步，显示「润色 4/20」，不再混在「整理中」里。

extension BeanStore {
    /// 这一步已经用了多久
    func stageElapsed(_ id: UInt32, now: Date) -> TimeInterval {
        stageSince[id].map { now.timeIntervalSince($0) } ?? 0
    }

    /// 详情页上的一行：「正在生成纪要 · 已输出 1,280 字 · 16 秒」「正在分块整理 1/2 · 40 秒」
    func analysisLine(_ id: UInt32, now: Date) -> String {
        let elapsed = BeanStore.spokenSpan(stageElapsed(id, now: now))
        guard let progress = analysisLive[id] else { return String(localized: "正在生成纪要 · \(elapsed)") }
        let step: String = switch progress.step {
        case .chunk(let index, let count): String(localized: "正在分块整理 \(index)/\(count)")
        case .writing: String(localized: "正在生成纪要")
        }
        guard progress.characters > 0 else { return "\(step) · \(elapsed)" }
        return "\(step) · " + String(localized: "已输出 \(progress.characters.formatted()) 字") + " · \(elapsed)"
    }

    /// 列表里的短说法：「整理纪要 · 12 秒」「分块整理 1/2 · 12 秒」「润色 4/20」
    func stageBadgeText(_ id: UInt32, stage: Stage, now: Date) -> String {
        switch stage {
        case .queued: return String(localized: "排队中")
        case .transcribing(let f): return f > 0 ? String(localized: "转写 \(Int(f * 100))%") : String(localized: "正在转写")
        case .analyzing:
            let elapsed = BeanStore.spokenSpan(stageElapsed(id, now: now))
            if case .chunk(let index, let count)? = analysisLive[id]?.step {
                return String(localized: "分块整理 \(index)/\(count) · \(elapsed)")
            }
            return String(localized: "整理纪要 · \(elapsed)")
        case .polishing(let done, let total): return String(localized: "润色 \(done)/\(total)")
        }
    }
}

/// 详情页顶上：整理纪要时的实时预览卡。不再只有一个转圈。
struct AnalysisLiveCard: View {
    @Environment(BeanStore.self) private var store
    let id: UInt32

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(store.analysisLine(id, now: context.date)).monospacedDigit()
                }
                .font(.callout).foregroundStyle(.secondary)
                if let progress = store.analysisLive[id], !progress.preview.isEmpty {
                    preview(progress.preview)
                } else if store.analysisLive[id]?.thinking ?? true {
                    Text("模型思考中…").font(.system(size: 13)).foregroundStyle(Theme.warm500)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.warm50, in: .rect(cornerRadius: Theme.Radius.panel))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.panel).strokeBorder(Theme.warm200.opacity(0.8), lineWidth: 1))
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func preview(_ p: SummaryPreview) -> some View {
        if !p.title.isEmpty {
            Text(p.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.warm900)
        }
        if !p.summary.isEmpty {
            Text(p.summary).font(.system(size: 13)).foregroundStyle(Theme.warm700).lineLimit(5).lineSpacing(4)
        }
        if !p.headings.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(p.headings.suffix(6).enumerated()), id: \.offset) { _, heading in
                    Text("· " + heading).font(.system(size: 12)).foregroundStyle(Theme.warm500).lineLimit(1)
                }
            }
        }
        if p.points > 0 {
            Text("已写 \(p.points) 条要点").font(.system(size: 11)).foregroundStyle(Theme.warm500)
        }
        if !p.text.isEmpty {
            Text(p.text).font(.system(size: 12)).foregroundStyle(Theme.warm500).lineLimit(6)
        }
    }
}

/// 纪要已经存好、文字稿还在润色时的一行：不挡着看、改、导出纪要。
struct PolishingLine: View {
    let done: Int
    let total: Int

    var body: some View {
        HStack(spacing: 10) {
            ProgressView(value: Double(done), total: Double(max(total, 1))).frame(width: 120)
            Text("纪要已生成 · 正在润色文字稿 \(done)/\(total)，不影响阅读、编辑和导出").monospacedDigit()
        }
        .font(.callout).foregroundStyle(.secondary)
    }
}

// MARK: - 多级纪要

/// 纪要的一栏：栏目下面的子主题、细分要点逐级缩进，点标题可以收起或展开，默认全部展开。
struct NoteSectionCard: View {
    let section: NoteSection
    /// Its review path in the stored notes (`sections[2]`), for the yellow marks (X23); nil in
    /// the live preview, which has no items yet.
    var path: String?
    /// 收起来的子主题，按位置记（"0"、"0.1"）；页面开着时一直记着
    @State private var folded: Set<String> = []

    var body: some View {
        Card(title: SummaryMarkup.plain(section.heading), icon: "checklist") {
            NoteItems(items: section.items, field: path)
            ForEach(Array(section.subsections.enumerated()), id: \.offset) { index, child in
                NoteSubsection(section: child, level: 2, path: "\(index)", field: path.map { "\($0).subsections[\(index)]" },
                               folded: $folded)
            }
        }
    }
}

/// 子主题（第 2 级）或细分要点（第 3 级）
private struct NoteSubsection: View {
    let section: NoteSection
    let level: Int
    let path: String
    /// Its review path (`sections[2].subsections[0]`); nil when not marked.
    let field: String?
    @Binding var folded: Set<String>

    var body: some View {
        let open = !folded.contains(path)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.18)) {
                    if open { folded.insert(path) } else { folded.remove(path) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.warm500)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text(SummaryMarkup.plain(section.heading))
                        .font(.system(size: level == 2 ? 14 : 13, weight: level == 2 ? .semibold : .medium))
                        .foregroundStyle(Theme.warm900)
                    if !open {
                        Text("\(Self.points(section)) 条").font(.system(size: 11)).foregroundStyle(Theme.warm500)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(open ? String(localized: "收起") : String(localized: "展开"))
            .accessibilityValue(open ? String(localized: "已展开") : String(localized: "已收起"))
            if open {
                VStack(alignment: .leading, spacing: 8) {
                    NoteItems(items: section.items, field: field)
                    ForEach(Array(section.subsections.enumerated()), id: \.offset) { index, child in
                        NoteSubsection(section: child, level: level + 1, path: "\(path).\(index)",
                                       field: field.map { "\($0).subsections[\(index)]" }, folded: $folded)
                    }
                }
                .padding(.leading, 16)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Theme.warm200).frame(width: 1).padding(.leading, 4)
                }
            }
        }
    }

    static func points(_ section: NoteSection) -> Int {
        section.items.count + section.subsections.reduce(0) { $0 + points($1) }
    }
}

/// 一串要点：每条前面一个小圆点
private struct NoteItems: View {
    @Environment(\.reviewHighlighter) private var highlight
    let items: [String]
    /// The section's review path; each item is `<field>.items[j]`. Nil: no marks.
    var field: String?

    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { j, item in
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(Theme.accent).frame(width: 6, height: 6).offset(y: -2)
                Text(field.map { highlight(item, .field("\($0).items[\(j)]"), rendered: MarkdownView.inline(item)) }
                     ?? MarkdownView.inline(item)).font(.system(size: 14)).foregroundStyle(Theme.warm700).textSelection(.enabled).lineSpacing(4)
            }
        }
    }
}

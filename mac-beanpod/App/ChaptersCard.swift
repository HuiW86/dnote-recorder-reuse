import SwiftUI

/// 章节速览（闻笺 X27，Mac 版 #237）：纪要页上的章节卡片。点一章从它开始的那句播放。
/// 没有章节时给「生成章节」；文字稿改过之后旧章节对不上时间，换成「重新分章」。
struct ChaptersCard: View {
    @Environment(BeanStore.self) private var store
    let recording: Recording

    private var chapters: [Chapter] { recording.currentChapters }
    private var busy: Bool { store.chaptering.contains(recording.id) }
    private var canMake: Bool { recording.segments.count > 1 && store.analysisAvailable && !busy }

    var body: some View {
        // Same wording as the iPhone's 「章节」 card (product-spec P06).
        if recording.segments.count > 1, recording.isAnalyzed, !chapters.isEmpty || store.analysisAvailable {
            Card(title: String(localized: "章节"), icon: "list.bullet.rectangle") {
                if chapters.isEmpty {
                    Text(recording.chaptersAreStale ? String(localized: "文字稿改过了，原来的章节已不对应。")
                                                    : String(localized: "把录音按话题分成几章，点一章就从那里开始听。"))
                        .font(.system(size: 13)).foregroundStyle(Theme.warm700)
                } else {
                    ForEach(chapters) { chapter in
                        ChapterRow(chapter: chapter) { store.play(recording.id, at: chapter.start) }
                            .disabled(recording.textOnly)   // a text-only note has nothing to play
                    }
                }
                action
            }
        }
    }

    @ViewBuilder private var action: some View {
        if busy {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在分章…").font(.callout).foregroundStyle(.secondary)
            }
        } else if store.analysisAvailable {
            Button(chapters.isEmpty && !recording.chaptersAreStale ? String(localized: "生成章节") : String(localized: "重新分章"),
                   systemImage: "list.bullet.rectangle") { store.makeChapters(recording.id) }
                .buttonStyle(.plain).foregroundStyle(Theme.accent).font(.callout)
                .disabled(!canMake)
                .help(String(localized: "按话题把录音分成几章，每章有开始时间、标题和摘要。只发送文字稿，不发送音频。"))
        }
    }
}

private struct ChapterRow: View {
    let chapter: Chapter
    let play: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: play) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(clock(chapter.start)).font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text(chapter.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.warm900)
                    if !chapter.summary.isEmpty {
                        Text(chapter.summary).font(.system(size: 13)).foregroundStyle(Theme.warm700).lineSpacing(3)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "play.fill").font(.system(size: 10)).foregroundStyle(Theme.accent).opacity(hovering ? 1 : 0)
            }
            .padding(.vertical, 6).padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovering ? Theme.surface : .clear, in: .rect(cornerRadius: Theme.Radius.card))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(String(localized: "从 \(clock(chapter.start)) 开始播放"))
        .accessibilityLabel(String(localized: "\(chapter.title)，从 \(clock(chapter.start)) 开始播放"))
    }
}

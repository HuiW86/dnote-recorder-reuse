import AppModel
import Glossary
import Library
import Player
import SwiftUI
import Transcription
import Assistant

/// One recording on the Mac: playback, its transcript and its summary (ADR-011 step one).
/// Transcribing uses 本机转写 or the user's service; summaries the user's service (X11). The
/// audio or text leaves the Mac only for the service the user set, and the pane says so.
struct RecordingPane: View {
    @State private var model: RecordingDetailModel
    /// Where the bar is being dragged to; the seek (and, before the first play, the playing)
    /// waits for the release, as on the iPhone (#153).
    @State private var scrubbing: Double?
    @State private var renaming = false
    @State private var asking = false
    @State private var newTitle = ""
    /// 核对 (X23): the review list (also the 外发软关卡 before an export), the export it holds
    /// back, and the sheet for one item.
    @State private var reviewList: MacReviewRequest?
    @State private var afterReviewList: (() -> Void)?
    @State private var reviewing: ReviewSheetModel?

    init(recordingId: UUID, library: RecordingLibrary, player: RecordingPlayer, env: MacEnvironment) {
        // Read on every use, so a change in 设置 applies to an open pane too (#85).
        let source: @MainActor () -> (any SpeechTranscribing)? = { [env] in env.transcriber(library: library) }
        _model = State(initialValue: RecordingDetailModel(recordingId: recordingId, library: library, player: player,
                                                          transcriberSource: source, assistant: env.assistantConfig,
                                                          preferences: env.preferences))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.title).font(.title2.weight(.semibold)).textSelection(.enabled)
                    Text(model.hasAudio ? "\(model.startedAtText) · \(model.durationText)" : model.startedAtText)
                        .foregroundStyle(.secondary)
                }
                if model.hasAudio {
                    if model.audioMissing {
                        Text("找不到这条录音的音频文件。").foregroundStyle(.secondary)
                    } else {
                        playerBar
                    }
                }
                // 核对 (X23, prd.md §5.16): how many places wait.
                if !model.openReviewFlags.isEmpty {
                    MacReviewBanner(count: model.openReviewFlags.count) { reviewList = MacReviewRequest() }
                        .motionTransition(.fade)
                }
                actions
                if let summary = model.summary { summaryView(summary) }
                transcriptView
            }
            .environment(\.macReviewHighlighter, highlight)
            .environment(\.openURL, OpenURLAction { url in
                guard let id = ReviewLink.flagId(from: url) else { return .systemAction }
                model.reloadReviewFlags()
                if let flag = model.reviewFlag(id: id) { openReview(flag) }
                return .handled
            })
            .padding(24)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(model.title)
        .toolbar {
            ToolbarItem {
                Button { model.toggleStar() } label: {
                    Label(model.isStarred ? "取消星标" : "标星", systemImage: model.isStarred ? "star.fill" : "star")
                }
            }
            ToolbarItem {
                Button {
                    newTitle = model.editableTitle
                    renaming = true
                } label: { Label("重命名", systemImage: "pencil") }
            }
            ToolbarItem { exportMenu }
        }
        .sheet(item: $model.assistantOutput) { output in
            AssistantOutputSheet(output: output)
        }
        .sheet(isPresented: $asking) {
            AskSheet { model.ask($0) }
        }
        // The export chosen in the list runs once the sheet has gone (its save panel is modal).
        .sheet(item: $reviewList, onDismiss: {
            guard let run = afterReviewList else { return }
            afterReviewList = nil
            run()
        }) { request in
            MacReviewListSheet(model: model, request: request) {
                afterReviewList = request.run
                reviewList = nil
            }
        }
        .sheet(item: $reviewing, onDismiss: { model.reloadReviewFlags() }) { sheet in
            MacReviewSheet(model: sheet)
        }
        .alert("重命名", isPresented: $renaming) {
            TextField("录音名称", text: $newTitle)
            Button("保存") { model.rename(to: newTitle) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("留空则恢复为录音时间。")
        }
        .onChange(of: model.isTranscribing) { _, running in
            if !running { model.reloadTranscript() }
        }
        .onChange(of: model.isSummarizing) { _, running in
            if !running { model.reloadSummary() }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Text(toast.text)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 20)
                    .motionTransition(.bottom)
                    .id(toast.id)
                    .task(id: toast.id) {
                        try? await Task.sleep(for: .seconds(3))
                        if model.toast?.id == toast.id { model.toast = nil }
                    }
            }
        }
        .motion(Motion.overlay, value: model.toast?.id)
        .onDisappear { model.leave() }
    }

    /// 导出: the iPhone's exports (E1a, E1b, E1c, J1), saved where the user picks.
    private var exportMenu: some View {
        Menu {
            if model.hasAudio, !model.audioMissing {
                Button("原始音频") { save(model.exportFile()) }
                Button("M4A（大多数软件都能播放）") { Task { save(await model.exportM4A()) } }
                Button("WAV（用于剪辑）") { Task { save(await model.exportWAV()) } }
            }
            // Text leaves the Mac: open review items are shown first (外发软关卡, T-M2-57).
            if model.canExportMarkdown {
                Divider()
                Button("纪要和文字稿（Markdown）") { outgoing { save(model.exportMarkdown()) } }
                Button("纪要和文字稿（PDF）") { outgoing { save(model.exportPDF()) } }
                Button("纪要和文字稿（Word）") { outgoing { save(model.exportDOCX()) } }
            }
            if model.canExportMindMap {
                Button("思维导图（OPML）") { outgoing { save(model.exportMindMap()) } }
            }
        } label: {
            Label("导出", systemImage: "square.and.arrow.up")
        }
        .disabled(model.isExporting || !(model.hasAudio || model.canExportMarkdown))
        .help("导出到这台 Mac 上的文件夹")
    }

    private func save(_ file: URL?) {
        guard let file else { return }
        FileSaver.save(file)
    }

    /// 外发软关卡 (ADR-015 item 2, T-M2-57): with open items, an export of text shows the review
    /// list first; 「直接导出」 runs `action` as before. Audio never asks.
    private func outgoing(_ action: @escaping () -> Void) {
        if model.outgoingGate(.export) != nil {
            reviewList = MacReviewRequest(kind: .export, run: action)
        } else {
            action()
        }
    }

    private func openReview(_ flag: ReviewFlag) {
        reviewing = ReviewSheetModel(flag: flag, detail: model)
    }

    private var highlight: MacReviewHighlighter { MacReviewHighlighter(flags: model.openReviewFlags) }

    /// 转成文字 and 生成纪要, with what they send and where (ADR-009).
    @ViewBuilder private var actions: some View {
        let showsTranscribe = model.canTranscribe || model.isTranscribing
        let showsSummarize = model.canSummarize || model.isSummarizing
        let showsReview = model.canCheckTerms || model.isCheckingTerms || !model.automaticChanges.isEmpty
        if showsTranscribe || showsSummarize || model.canRewrite || showsReview {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 12) {
                    if showsTranscribe {
                        Button(model.transcript == nil ? "转成文字" : "重新转写") { model.transcribe() }
                            .disabled(model.isTranscribing)
                    }
                    if model.isTranscribing {
                        ProgressView().controlSize(.small)
                        Text(model.transcriptionRemainingText ?? "正在转文字").foregroundStyle(.secondary)
                    }
                    if showsSummarize {
                        Button(model.summary == nil ? "生成纪要" : "重新生成纪要") { model.summarize() }
                            .disabled(model.isSummarizing)
                    }
                }
                if model.isSummarizing {
                    SummaryLiveView(progress: model.summaryProgress, startedAt: model.summaryStartedAt)
                }
                if showsTranscribe, model.transcriptionUsesNetwork {
                    Text("转文字时，录音音频会上传给你在设置里填的服务。").font(.caption).foregroundStyle(.secondary)
                }
                if showsSummarize {
                    Text("生成纪要时，文字稿会发给你在设置里填的 AI 服务。").font(.caption).foregroundStyle(.secondary)
                }
                // 检查术语 (X23) by hand, and the automatic changes with 撤销.
                if model.canCheckTerms || model.isCheckingTerms || !model.automaticChanges.isEmpty {
                    HStack(spacing: 12) {
                        if model.isCheckingTerms {
                            ProgressView().controlSize(.small)
                            Text(ReviewText.checkingTerms).foregroundStyle(.secondary)
                        } else if model.canCheckTerms {
                            Button(ReviewText.checkTerms) { model.checkTerms() }
                        }
                        if !model.automaticChanges.isEmpty {
                            Button("撤销自动改正（\(model.automaticChanges.count) 处）") { reviewList = MacReviewRequest() }
                        }
                    }
                    if model.canCheckTerms {
                        Text("检查术语时，只把匹配到词库的句子发给你的 AI 服务，不发整篇文字稿或音频。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if model.canRewrite {
                    HStack(spacing: 12) {
                        Menu("改写") {
                            ForEach(RewriteStyle.allCases) { style in
                                Button(style.name) { model.rewrite(style) }
                            }
                        }
                        .fixedSize()
                        .disabled(model.isAsking)
                        Button("问一问") { asking = true }
                            .disabled(model.isAsking)
                    }
                    Text("改写和问一问时，这条录音的文字稿和纪要会发给你在设置里填的 AI 服务。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if let hint = model.summaryHint {
            Text(hint.replacingOccurrences(of: "「设置 → AI 服务」", with: "「设置」（⌘,）"))
                .foregroundStyle(.secondary)
        }
    }

    private var playerBar: some View {
        HStack(spacing: 12) {
            Button { model.skip(by: -15) } label: { Image(systemName: "gobackward.15") }
                .help("后退 15 秒")
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .help(model.isPlaying ? "暂停" : "播放")
            .disabled(model.isPreparing)
            Button { model.skip(by: 15) } label: { Image(systemName: "goforward.15") }
                .help("前进 15 秒")
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let total = max(model.duration, 0.1)
                HStack(spacing: 8) {
                    Slider(value: Binding(get: { scrubbing ?? min(model.currentTime, total) }, set: { scrubbing = $0 }),
                           in: 0...total) { editing in
                        if !editing, let target = scrubbing {
                            model.seek(to: target)
                            scrubbing = nil
                        }
                    }
                    Text(RecordingText.clock(seconds: Int(scrubbing ?? model.currentTime)))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Button(model.speedText) { model.cycleSpeed() }
                .help("播放速度")
        }
    }

    private func summaryView(_ summary: Summary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("纪要").font(.headline)
            Text(highlight(summary.summary, .field("summary"))).textSelection(.enabled)
            if !summary.people.isEmpty {
                // A name not in the glossary (unverified_name) is marked; a tap opens it.
                HStack(spacing: 6) {
                    Text("人物").foregroundStyle(.secondary)
                    ForEach(Array(summary.people.enumerated()), id: \.offset) { index, person in
                        if let flag = highlight.flags(in: .field("people[\(index)]")).first {
                            Button { openReview(flag) } label: {
                                Text(highlight(person, .field("people[\(index)]"), links: false))
                            }
                            .buttonStyle(.plain)
                            .help("待核对，点按核对这个人名")
                        } else {
                            Text(person)
                        }
                    }
                }
            }
            ForEach(Array(summary.sections.enumerated()), id: \.offset) { index, section in
                Text(highlight(section.heading, .field("sections[\(index)].heading"),
                               rendered: AttributedString(RichText.plain(section.heading))))
                    .font(.subheadline.weight(.semibold)).padding(.top, 4)
                ForEach(Array(section.items.enumerated()), id: \.offset) { j, item in
                    Text(AttributedString("• ") + highlight(item, .field("sections[\(index)].items[\(j)]"),
                                                            rendered: RichText.attributed(item)))
                        .textSelection(.enabled)
                }
                ForEach(Array(section.subsections.enumerated()), id: \.offset) { k, child in
                    SummarySubsectionView(section: child, level: 2, fieldPath: "sections[\(index)].subsections[\(k)]")
                }
            }
            if !summary.todos.isEmpty {
                Text("待办").font(.subheadline.weight(.semibold)).padding(.top, 4)
                ForEach(Array(summary.todos.enumerated()), id: \.offset) { index, todo in
                    Label {
                        Text(highlight(todo.text, .field("todos[\(index)]"), rendered: RichText.todo(todo.text)))
                    } icon: { Image(systemName: todo.done ? "checkmark.circle" : "circle") }
                }
            }
        }
    }

    @ViewBuilder private var transcriptView: some View {
        if let transcript = model.transcript, !transcript.segments.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("文字稿").font(.headline)
                ForEach(Array(transcript.segments.enumerated()), id: \.offset) { index, segment in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if model.hasAudio {
                            Button(model.timeText(segment)) { model.play(from: segment) }
                                .buttonStyle(.link).monospacedDigit()
                                .help("从这里播放")
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(highlight(segment.text, .line(index))).textSelection(.enabled)
                            let lineFlags = highlight.flags(in: .line(index))
                            if !lineFlags.isEmpty {
                                MacReviewChips(flags: lineFlags) { openReview($0) }
                            }
                        }
                    }
                }
            }
        } else if model.hasAudio, !model.canTranscribe {
            Text("这条录音还没有文字稿。在「设置」（⌘,）里打开本机转写，或填上带转写模型的 AI 服务，就能转成文字。")
                .foregroundStyle(.secondary)
        }
    }
}

/// A 子主题 (level 2) or 细分要点 (level 3) of a summary block: indented, folds with its
/// disclosure arrow, open at first.
private struct SummarySubsectionView: View {
    let section: SummarySection
    let level: Int
    /// Its field path for review items, `sections[1].subsections[0]` (prd.md §5.16).
    let fieldPath: String
    @State private var open = true
    @Environment(\.macReviewHighlighter) private var highlight

    var body: some View {
        DisclosureGroup(isExpanded: $open) {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(section.items.enumerated()), id: \.offset) { j, item in
                    Text(AttributedString("• ") + highlight(item, .field("\(fieldPath).items[\(j)]"),
                                                            rendered: RichText.attributed(item)))
                        .textSelection(.enabled)
                }
                ForEach(Array(section.subsections.enumerated()), id: \.offset) { k, child in
                    SummarySubsectionView(section: child, level: level + 1, fieldPath: "\(fieldPath).subsections[\(k)]")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 6)
        } label: {
            Text(highlight(section.heading, .field("\(fieldPath).heading"),
                           rendered: AttributedString(RichText.plain(section.heading)), links: false))
                .font(level == 2 ? .subheadline.weight(.semibold) : .subheadline)
        }
        .padding(.leading, CGFloat(level - 2) * 14)
    }
}

/// 纪要实时预览: the step, time and characters so far, and what can be read of the reply.
private struct SummaryLiveView: View {
    let progress: SummaryProgress?
    let startedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(SummaryProgress.statusLine(progress, elapsed: startedAt.map { context.date.timeIntervalSince($0) }))
                        .monospacedDigit()
                }
            }
            if let preview = progress?.preview, !preview.isEmpty {
                if !preview.title.isEmpty { Text(preview.title).font(.headline) }
                if !preview.summary.isEmpty { Text(preview.summary).lineLimit(4) }
                ForEach(Array(preview.headings.suffix(6).enumerated()), id: \.offset) { _, heading in
                    Text("· " + heading).foregroundStyle(.secondary).lineLimit(1)
                }
                if !preview.text.isEmpty { Text(preview.text).foregroundStyle(.secondary).lineLimit(5) }
            } else if progress?.thinking ?? true {
                Text("模型思考中…").foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 8))
    }
}

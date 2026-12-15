import AppModel
import Assistant
import Glossary
import Library
import MeetingDocuments
import OSLog
import Player
import SwiftUI
import Transcription
import UIKit

/// Content available from recording detail, in the order the tab bar shows it (#199).
enum DetailPane: String, CaseIterable, Identifiable {
    case summary, mindMap, transcript, rewrite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .summary: "纪要"
        case .mindMap: "思维导图"
        case .transcript: "文字稿"
        case .rewrite: "改写"
        }
    }
}

/// P06 recording detail: header, the 纪要 / 文字稿 / 改写 panes, the floating player, and the
/// page's actions in "⋯" (product-spec.md §4.2, #89).
struct RecordingDetailView: View {
    let env: AppEnvironment
    let recordingId: UUID
    /// The pane to open on; nil picks one from what the recording has.
    var initialPane: DetailPane?
    /// Opened by 「整理最新一条」 (features.md X24): transcribe and summarize on arrival.
    var organizes = false
    /// Shows the transcript line at this time once it is there (a Spotlight passage, X36).
    var startAtMs: Int?
    /// With `startAtMs`: also plays from that line (a cited sentence of 全库问答, X32).
    var playsAtStart = false
    /// Called after the recording was moved to 最近删除, so the list can offer "撤销" (#85).
    var onDeleted: (UUID) -> Void = { _ in }

    var body: some View {
        // One page per recording: when SwiftUI reuses this view for another recording, the old
        // page closes (its model leaves, its download is dropped) and a new one opens.
        RecordingDetailPage(env: env, recordingId: recordingId, initialPane: initialPane, organizes: organizes,
                            startAtMs: startAtMs, playsAtStart: playsAtStart, onDeleted: onDeleted)
            .id(recordingId)
    }
}

/// `RecordingDetailView` for one recording; its state never outlives that recording.
private struct RecordingDetailPage: View {
    let env: AppEnvironment
    let recordingId: UUID
    var initialPane: DetailPane?
    var organizes: Bool
    var startAtMs: Int?
    var playsAtStart: Bool
    var onDeleted: (UUID) -> Void
    @State private var model: RecordingDetailModel?
    /// 「从 iCloud 下载」 for a recording whose audio is still on another device (X31).
    @State private var iCloudAudio: ICloudAudioRequest?

    var body: some View {
        Group {
            if let model, let iCloudAudio {
                RecordingDetailContent(model: model, env: env, iCloudAudio: iCloudAudio,
                                       initialPane: initialPane ?? LaunchOptions.startPane,
                                       startAtMs: startAtMs, playsAtStart: playsAtStart, onDeleted: onDeleted)
            } else {
                ProgressView().paperPage()
            }
        }
        .onAppear {
            if model == nil, let library = env.library, let player = env.player {
                // The three AI paths (§7.3b) are read on every use, so a change in settings
                // applies to this page too (#85).
                model = RecordingDetailModel(recordingId: recordingId, library: library, player: player,
                                             assistant: env.assistantConfig, paths: env.aiPaths(library: library),
                                             diagnostics: env.diagnostics)
                model?.templates = env.summaryTemplates
                if organizes { model?.organize() }
                iCloudAudio = ICloudAudioRequest(recordingId: recordingId, session: { [env] in env.iCloudAudioSession },
                                                 fetch: { [env] id in await env.fetchICloudAudio(recordingId: id) })
            } else if let model, model.isAudioPending {
                // Back on the page: a download dropped when it was covered may have stored the audio.
                model.reloadSummary()
            }
        }
        .onChange(of: model?.transcript?.generation) { model?.transcriptChanged() }
        .onDisappear {
            model?.leave()
            // The download goes on into the library; its answer no longer touches this page.
            iCloudAudio?.reset()
        }
    }
}

private struct RecordingDetailContent: View {
    @Bindable var model: RecordingDetailModel
    let env: AppEnvironment
    let iCloudAudio: ICloudAudioRequest
    var initialPane: DetailPane?
    var startAtMs: Int?
    var playsAtStart = false
    var onDeleted: (UUID) -> Void = { _ in }
    /// The line at `startAtMs` was brought into view once; the page is the user's after that.
    @State private var shownStart = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pane: DetailPane?
    @State private var readingMode: ReadingMode = .detail
    @State private var citation: Citation?
    /// The transcript line being played, polled while 文字稿 is shown.
    @State private var playingLine: Int?
    /// The user scrolled the transcript themselves: the page stops following the line being
    /// played until they tap 回到当前句 (#153), so reading back or holding a line is not undone.
    @State private var followPaused = false
    /// The question last sent, until its answer starts (see `askEnded`).
    @State private var sentQuestion: String?
    @State private var shareURL: URL?
    @State private var documentExport = DocumentShare()
    /// 生词 (features.md X20 单词分级) in a sheet.
    @State private var showsWords = false
    @State private var showsHandoff = false
    @State private var showsNote = false
    @State private var noteAtMs = 0
    @State private var renaming = false
    @State private var question = ""
    @State private var newTitle = ""
    @State private var newFolder = false
    @State private var folderName = ""
    /// The transcript line being corrected (纠错词库, #75), and its text in the field.
    @State private var editingLine: Int?
    @State private var lineText = ""
    /// 核对 (X23): the review list, also shown before text leaves the app (外发软关卡), the export
    /// or copy it holds back, and the sheet for one item.
    @State private var reviewList: ReviewListRequest?
    @State private var afterReviewList: (() -> Void)?
    @State private var reviewing: ReviewSheetModel?
    /// 分享这一段 (features.md X29): the line it starts at, and what was chosen in the sheet,
    /// run once it has gone (a share sheet cannot open over another sheet).
    @State private var clipStart: ClipStart?
    @State private var afterClip: (() -> Void)?
    /// 发言人改名 and 保存为说话人 (features.md X38): which speaker of this recording.
    @State private var renamingSpeaker: Int?
    @State private var speakerNameText = ""
    @State private var keepingSpeaker: SpeakerNumber?
    /// 改名 with 「其他录音里同一个人也改」 (features.md X30): only for a confirmed person or a typed name.
    @State private var renamingAcross: SpeakerRenameTarget?
    /// 合并发言人 (features.md X30), waiting for the user's yes.
    @State private var mergingSpeakers: SpeakerMergePlan?

    var body: some View {
        withSheets(withUpdates(withAlerts(page.toolbar { toolbarContent })))
    }

    /// The page, or why there is none.
    private var page: some View {
        Group {
            if model.recording == nil {
                ContentUnavailableView("这条录音已删除", systemImage: "trash")
                    .paperPage()
            } else if model.audioMissing {
                ContentUnavailableView {
                    Label("找不到这条录音的音频文件", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("删除这条记录", role: .destructive) { model.delete() }
                        .buttonStyle(.bordered)
                }
                .paperPage()
            } else {
                content
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        if model.recording != nil {
            ToolbarItemGroup(placement: .topBarTrailing) {
                // Said in words, not only a spinner (#153).
                if model.isExporting || documentExport.preparing {
                    busyLabel("正在导出")
                } else if model.isRetitling {
                    busyLabel("正在起标题")
                } else if model.isCheckingTerms {
                    busyLabel(ReviewText.checkingTerms)
                }
                // The two things done most on a recording, one tap each (#153); the rest is in ⋯.
                Button {
                    model.toggleStar()
                } label: {
                    Image(systemName: model.isStarred ? "star.fill" : "star")
                        .motionSymbolReplace()
                }
                .accessibilityLabel(model.isStarred ? "取消星标" : "标星")
                if hasSomethingToShare {
                    shareMenu
                }
                moreMenu
            }
        }
    }

    /// 修改这一句, 新建文件夹, 重命名, 发言人改名.
    private func withAlerts(_ view: some View) -> some View {
        view
            .alert("发言人改名", isPresented: Binding(get: { renamingSpeaker != nil }, set: { if !$0 { renamingSpeaker = nil } })) {
                TextField("名字", text: $speakerNameText)
                Button("保存") { if let speaker = renamingSpeaker { model.renameSpeaker(speaker, to: speakerNameText) } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("只改这条录音。其他录音里的「发言人 N」不一定是同一个人，不会跟着改。留空恢复为「发言人 N」。")
            }
            .alert(mergingSpeakers.map { "把「\(model.speakerName($0.source))」合并到「\(model.speakerName($0.target))」？" } ?? "",
                   isPresented: Binding(get: { mergingSpeakers != nil }, set: { if !$0 { mergingSpeakers = nil } }),
                   presenting: mergingSpeakers) { plan in
                Button("合并") { model.mergeSpeakers(plan) }
                Button("取消", role: .cancel) {}
            } message: { plan in
                Text("只改这条录音：「\(model.speakerName(plan.source))」的 \(plan.movedLines) 句改标为同一个人，合并后都显示为「\(plan.resultName)」。文字、时间、说话人管理里的声纹和其他录音都不变。合并后不能撤销，要分开只能重新区分发言人，这条录音的名字会清空。")
            }
            .sheet(item: $renamingAcross) { target in
                SpeakerRenameSheet(target: target, label: { model.renameCandidateLabel($0) }) { name, everywhere, ticked in
                    switch target.scope {
                    case .person(let person, _, _, _) where everywhere:
                        model.renamePerson(of: target.speaker, person: person, to: name)
                    case .sameTypedName(let typed, _) where !ticked.isEmpty:
                        model.renameSpeaker(target.speaker, from: typed, to: name, alsoIn: Array(ticked))
                    default:
                        model.renameSpeaker(target.speaker, to: name)
                    }
                }
            }
            .sheet(item: $keepingSpeaker) { target in
                NewSpeakerSheet(canBeMe: !model.voiceprintPeople.contains { $0.isMe }, problem: nil) { name, isMe, consented in
                    model.keepVoice(of: target.number, person: nil, newName: name, isMe: isMe, consented: consented)
                    return true
                }
            }
            .alert("修改这一句", isPresented: Binding(get: { editingLine != nil }, set: { if !$0 { editingLine = nil } })) {
                TextField("文字", text: $lineText, axis: .vertical)
                Button("保存") { if let index = editingLine { model.editLine(index, to: lineText) } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("改正听错的词后，会记进「术语与人名」，以后转写时优先识别。")
            }
            .alert("新建文件夹", isPresented: $newFolder) {
                TextField("文件夹名称", text: $folderName)
                Button("新建并移入") { model.moveToNewFolder(named: folderName) }
                Button("取消", role: .cancel) {}
            }
            .alert("重命名", isPresented: $renaming) {
                TextField("录音名称", text: $newTitle)
                Button("保存") { model.rename(to: newTitle) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("留空则恢复为录音时间。")
            }
    }

    /// Reloads after work done while the page is open, the page closing after a delete, and toasts.
    private func withUpdates(_ view: some View) -> some View {
        view
            .onChange(of: model.isTranscribing) { _, running in
                if !running { model.reloadTranscript() }
            }
            // A summary made by 录完自动整理 while the page is open (features.md X22).
            .onChange(of: model.isSummarizing) { _, running in
                if !running { model.reloadSummary() }
            }
            .onChange(of: model.isDeleted) { _, deleted in
                guard deleted else { return }
                onDeleted(model.recordingId)
                dismiss()
            }
            // "撤销" follows 让 AI 重新起标题 or a deleted note (features.md I1).
            .toast($model.toast) { model.undoLastToast() }
    }

    /// Share sheets, 生词, AI answers, confirmations, and 核对 (X23).
    private func withSheets(_ view: some View) -> some View {
        view
            .sheet(item: $citation) { hit in
                SourceContext(model: model, hit: hit)
            }
            .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } }),
                   onDismiss: { RecordingExporter.cleanUp() }) {
                if let shareURL { ShareSheet(url: shareURL).presentationDetents([.medium, .large]) }
            }
            .modifier(DocumentSharePresentation(export: documentExport))
            .sheet(isPresented: $showsWords) {
                WordListSheet(model: model)
            }
            .sheet(isPresented: $showsNote) {
                NoteComposer { text, photo in model.addNote(text: text, photo: photo, atMs: noteAtMs) }
            }
            .sheet(isPresented: $showsHandoff) {
                TodoHandoffSheet(reminders: model.reminderDrafts, events: model.eventDrafts,
                                 done: model.summary?.todos.map(\.done) ?? []) { text in
                    model.toast = Toast(text)
                }
            }
            .sheet(item: $model.assistantOutput) { output in
                AssistantOutputSheet(output: output)
            }
            // Doing it again would replace the user's own fixes or ticks (#153): asked first.
            .confirmationDialog(model.replacementText?.title ?? "",
                                isPresented: Binding(get: { model.replacementToConfirm != nil },
                                                     set: { if !$0 { model.replacementToConfirm = nil } }),
                                titleVisibility: .visible) {
                Button(model.replacementText?.button ?? "", role: .destructive) { model.confirmReplacement() }
                Button("取消", role: .cancel) {}
            } message: {
                Text(model.replacementText?.message ?? "")
            }
            // Closing it lets a task that waited for a sign-in or a service go ahead (#153).
            .sheet(item: $model.aiPrompt, onDismiss: { model.promptClosed() }) { prompt in
                AIPathSheet(model: model, prompt: prompt, env: env)
            }
            // The export or copy chosen in the list runs once it has gone: a share sheet cannot
            // open over another sheet.
            .sheet(item: $reviewList, onDismiss: {
                guard let run = afterReviewList else { return }
                afterReviewList = nil
                run()
            }) { request in
                ReviewListSheet(model: model, request: request) {
                    afterReviewList = request.run
                    reviewList = nil
                }
            }
            .sheet(item: $reviewing, onDismiss: { model.reloadReviewFlags() }) { sheet in
                ReviewSheet(model: sheet)
            }
            .sheet(item: $clipStart, onDismiss: {
                guard let run = afterClip else { return }
                afterClip = nil
                run()
            }) { start in
                ClipSheet(model: model, first: start.index) { choice in
                    afterClip = { shareClip(choice) }
                    clipStart = nil
                }
            }
    }

    /// 「加到提醒事项和日历」 (features.md X28): text leaves the app, so open review items are
    /// shown first, as for an export.
    private func handOffTodos() {
        outgoing(.export) { showsHandoff = true }
    }

    /// 外发软关卡 (ADR-015 item 2, T-M2-57): with open items, sharing, exporting or copying text
    /// shows the review list first; 「直接导出」 runs `action` as before. Audio never asks.
    private func outgoing(_ kind: OutgoingKind, _ action: @escaping () -> Void) {
        if model.outgoingGate(kind) != nil {
            reviewList = ReviewListRequest(kind: kind, run: action)
        } else {
            action()
        }
    }

    /// 分享这一段 (features.md X29): audio needs no review; a picture or a copy is text leaving
    /// the app, so it goes through the soft gate like the other text exports.
    private func shareClip(_ choice: ClipChoice) {
        switch choice.kind {
        case .audio:
            Task { shareURL = await model.exportClip(choice.clip) }
        case .image:
            outgoing(.export) {
                documentExport.text(title: model.clipTitle(choice.clip), body: model.clipText(choice.clip), format: .png)
            }
        case .copy:
            outgoing(.copy) {
                UIPasteboard.general.string = model.clipText(choice.clip)
                model.toast = Toast("已拷贝这一段")
            }
        }
    }

    private func openReview(_ flag: ReviewFlag) {
        reviewing = ReviewSheetModel(flag: flag, detail: model)
    }

    /// Everything the page can do, in one menu (#89).
    /// Only when there is something to share (a page with no audio and no text has none).
    private var hasSomethingToShare: Bool {
        (model.hasAudio && !model.audioMissing) || model.canExportMarkdown || model.canExportMindMap
    }

    /// 分享: the recording's audio and its text, in the formats other apps open.
    private var shareMenu: some View {
        Menu {
            if currentPane == .summary, let summary = model.summary {
                Section("当前纪要") {
                    DocumentFormatButtons { format in
                        // Read when it runs: a review in the list before it may have changed words.
                        outgoing(.export) {
                            let current = model.summary ?? summary
                            let notes = Self.meetingNotes(current)
                            documentExport.text(title: current.title.isEmpty ? model.title : current.title,
                                                body: notes.plainText, format: format, notes: notes)
                        }
                    }
                }
            } else if currentPane == .transcript, let transcript = model.transcript, !transcript.segments.isEmpty {
                Section("当前文字稿") {
                    DocumentFormatButtons { format in
                        outgoing(.export) {
                            let text = (model.transcript ?? transcript).segments.map { segment in
                                model.hasAudio ? "\(model.timeText(segment))  \(segment.text)" : segment.text
                            }.joined(separator: "\n")
                            documentExport.text(title: model.title, body: text, format: format)
                        }
                    }
                }
            } else if currentPane == .mindMap, let summary = model.summary, !summary.meetingTree.roots.isEmpty {
                Button("导出思维导图图片（PNG）", systemImage: "photo") {
                    outgoing(.export) {
                        let current = model.summary ?? summary
                        documentExport.map(title: current.title.isEmpty ? model.title : current.title,
                                           tree: current.meetingTree)
                    }
                }
            }
            if model.hasAudio, !model.audioMissing {
                Button("M4A（微信等大多数 App 可播放）", systemImage: "waveform") {
                    Task { shareURL = await model.exportM4A() }
                }
                Button("WAV（无损，用于剪辑，文件较大）", systemImage: "waveform.badge.plus") {
                    Task { shareURL = await model.exportWAV() }
                }
                Button("原始文件（\(model.originalFormat)）", systemImage: "doc") {
                    shareURL = model.exportFile()
                }
            }
            if model.canExportMarkdown {
                Button("纪要和文字稿（Markdown）", systemImage: "doc.text") {
                    outgoing(.export) { shareURL = model.exportMarkdown() }
                }
                Button("纪要和文字稿（PDF）", systemImage: "doc.richtext") {
                    outgoing(.export) { shareURL = model.exportPDF() }
                }
                Button("纪要和文字稿（Word）", systemImage: "doc.text.fill") {
                    outgoing(.export) { shareURL = model.exportDOCX() }
                }
            }
            if model.canExportSubtitles {
                // 字幕 (features.md X29): for 剪映、Final Cut and video players.
                Button("字幕（SRT，剪映等剪辑软件）", systemImage: "captions.bubble") {
                    outgoing(.export) { shareURL = model.exportSubtitles(vtt: false, speakers: false) }
                }
                Button("字幕（WebVTT，网页播放器）", systemImage: "captions.bubble.fill") {
                    outgoing(.export) { shareURL = model.exportSubtitles(vtt: true, speakers: false) }
                }
                if model.transcriptHasSpeakers {
                    Button("字幕（SRT，带发言人）", systemImage: "person.2.wave.2") {
                        outgoing(.export) { shareURL = model.exportSubtitles(vtt: false, speakers: true) }
                    }
                }
            }
            if model.canExportMindMap {
                Button("交互导图（HTML，浏览器打开）", systemImage: "safari") {
                    outgoing(.export) { shareURL = model.exportInteractiveMap() }
                }
                Button("思维导图（OPML，可导入 XMind、幕布）", systemImage: "point.3.connected.trianglepath.dotted") {
                    outgoing(.export) { shareURL = model.exportMindMap() }
                }
            }
            if model.canHandOffTodos {
                Button("待办和日程加到提醒事项、日历", systemImage: "calendar.badge.plus") { handOffTodos() }
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .accessibilityLabel("分享")
        .disabled(model.isExporting || documentExport.preparing)
    }

    private static func meetingNotes(_ summary: Summary) -> MeetingNotes {
        var blocks = [summary.summary]
        if !summary.people.isEmpty { blocks.append("人物：" + summary.people.joined(separator: "、")) }
        if !summary.tags.isEmpty { blocks.append("标签：" + summary.tags.joined(separator: "、")) }
        let introduction = blocks
        blocks = []
        if !summary.todos.isEmpty {
            blocks.append((["待办"] + summary.todos.map { ($0.done ? "☑ " : "☐ ") + RichText.plain($0.text) }).joined(separator: "\n"))
        }
        if !summary.outline.isEmpty {
            var lines = ["大纲"]
            for item in summary.outline {
                lines.append(item.title)
                lines += item.points.map { "  • " + $0 }
            }
            blocks.append(lines.joined(separator: "\n"))
        }
        if !summary.quotes.isEmpty { blocks.append((["金句"] + summary.quotes).joined(separator: "\n")) }
        return MeetingNotes(introduction: introduction, sections: MeetingTree(sections: summary.sections), appendix: blocks)
    }

    private var moreMenu: some View {
        Menu {
            // 记一笔 at the playback position (features.md I1).
            Button("记一笔", systemImage: "square.and.pencil") {
                noteAtMs = Int((model.currentTime * 1000).rounded())
                showsNote = true
            }
            Button("重命名", systemImage: "pencil") {
                newTitle = model.editableTitle
                renaming = true
            }
            // features.md D1c.
            Menu("移到文件夹", systemImage: "folder") {
                ForEach(model.folders) { folder in
                    Button(folder.name) { model.move(toFolder: folder.id) }
                }
                Button("新建文件夹…", systemImage: "folder.badge.plus") {
                    folderName = ""
                    newFolder = true
                }
                if model.recording?.folderId != nil {
                    Button("移出文件夹", systemImage: "folder.badge.minus") { model.move(toFolder: nil) }
                }
            }
            if model.choosesPaths, model.canTranscribe, !model.isTranscribing {
                // §7.3b: another way for this recording only.
                Button(model.choosePathTitle, systemImage: "arrow.triangle.branch") {
                    model.transcribeAgain(choosing: true)
                }
            }
            if model.canSummarize {
                if model.summary == nil {
                    Button("生成纪要", systemImage: "sparkles") {
                        pane = .summary
                        model.summarize()
                    }
                    .disabled(model.isSummarizing)
                } else {
                    // G2a: regenerate with the scene the model picks, or one the user chooses. Named
                    // apart from 纪要's own 「重新生成纪要」, which just runs (#153).
                    Menu("按场景重新生成纪要", systemImage: "sparkles") {
                        Button("自动判断场景") {
                            pane = .summary
                            model.summarizeAgain()
                        }
                        ForEach(model.scenes) { scene in
                            Button("按「\(scene.name)」") {
                                pane = .summary
                                model.summarizeAgain(scene: scene)
                            }
                        }
                        // features.md X26: the user's own templates.
                        if !model.userTemplates.isEmpty {
                            Section("我的模板") {
                                ForEach(model.userTemplates) { template in
                                    Button("用「\(template.name)」") {
                                        pane = .summary
                                        model.summarizeAgain(template: template)
                                    }
                                }
                            }
                        }
                    }
                    .disabled(model.isSummarizing)
                }
            }
            if model.canRewrite {
                // G1: a title from another angle; replaces even a title the user typed.
                Button("让 AI 重新起标题", systemImage: "wand.and.stars") { model.retitle() }
                    .disabled(!model.canRetitle)
            }
            // 核对 (X23): by hand, and the automatic changes with 撤销.
            if model.canCheckTerms {
                Button(ReviewText.checkTerms, systemImage: "text.magnifyingglass") { model.checkTerms() }
            }
            if !model.openReviewFlags.isEmpty || !model.automaticChanges.isEmpty {
                Button(model.automaticChanges.isEmpty ? "核对人名和术语" : "核对与撤销自动改正",
                       systemImage: "checklist") {
                    reviewList = ReviewListRequest()
                }
            }
            if let transcript = model.transcript, !transcript.segments.isEmpty {
                Button("拷贝文字稿", systemImage: "doc.on.doc") {
                    outgoing(.copy) {
                        // Read when it runs: the review list before it may have changed lines.
                        let lines = model.transcript?.segments.map(\.text) ?? transcript.segments.map(\.text)
                        UIPasteboard.general.string = lines.joined(separator: "\n")
                        model.toast = Toast("已拷贝文字稿")
                    }
                }
            }
            Divider()
            // Straight to 最近删除: the page closes and the list offers "撤销" (#85).
            Button("删除录音", systemImage: "trash", role: .destructive) { model.delete() }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("更多")
    }

    private func busyLabel(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text(text).font(.caption).foregroundStyle(Theme.inkMuted)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    /// Asks, and empties the field once the question is on its way (#153).
    private func sendQuestion() {
        // Another question is still being answered: this one is not sent, so its draft stays.
        guard !model.isAsking else { return }
        let asked = question
        model.ask(asked)
        if model.isAsking {
            sentQuestion = asked
            question = ""
        }
    }

    /// The ask ended: a failure before any answer text gives the question back (#172 review),
    /// unless the user has typed another meanwhile.
    private func askEnded() {
        defer { sentQuestion = nil }
        guard let sent = sentQuestion, question.isEmpty else { return }
        if model.assistantOutput?.text.isEmpty ?? true { question = sent }
    }

    /// The yellow marks of this page's open items (the subviews read the same from the environment).
    private var highlight: ReviewHighlighter { ReviewHighlighter(flags: model.openReviewFlags) }

    /// The pane shown: the user's choice, else the one asked for, else 纪要 when there is one,
    /// else 文字稿 (where 转成文字 and the marks are).
    private var currentPane: DetailPane {
        pane ?? initialPane ?? (model.summary != nil ? .summary : .transcript)
    }

    private var paneBinding: Binding<DetailPane> {
        Binding(get: { currentPane }, set: { pane = $0 })
    }

    private var content: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    header
                        .listRowSeparator(.hidden)
                    Picker("内容", selection: paneBinding) {
                        ForEach(DetailPane.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowSeparator(.hidden)
                }
                .listRowBackground(Color.clear)
                // 核对 (X23, prd.md §5.16): how many places wait, one tap from the list.
                if !model.openReviewFlags.isEmpty {
                    Section {
                        ReviewBanner(count: model.openReviewFlags.count) { reviewList = ReviewListRequest() }
                            .calloutRow()
                            .motionTransition(.fade)
                    }
                }
                switch currentPane {
                case .summary:
                    if !model.notes.isEmpty { notesSection }
                    summarySection
                        .environment(\.summarySources, model.summary.flatMap {
                            SummarySources(summary: $0, transcript: model.transcript)
                        })
                        .environment(\.openCitation, { citation = $0 })
                    infoSection
                case .transcript:
                    if !model.notes.isEmpty { notesSection }
                    if !model.marks.isEmpty {
                        marksSection
                    }
                    transcriptSection
                case .rewrite:
                    rewriteSection
                case .mindMap:
                    mindMapSection
                }
            }
            .listStyle(.plain)
            .paperBackground()
            // The yellow marks, and the link each mark outside a button is (opens its item).
            .environment(\.reviewHighlighter, ReviewHighlighter(flags: model.openReviewFlags))
            .environment(\.openURL, OpenURLAction { url in
                guard let id = ReviewLink.flagId(from: url) else { return .systemAction }
                model.reloadReviewFlags()
                if let flag = model.reviewFlag(id: id) { openReview(flag) }
                return .handled
            })
            .motion(Motion.standard, reduced: .instant, value: model.openReviewFlags.count)
            // Work that finishes by itself while the page is open: the spinner row gives way to
            // the text, the summary or the button, and the rows below move down to make room.
            // List animates only the rows on screen, so a long transcript costs no more. The
            // pane picker is not here: switching panes is instant, like any segmented control.
            .motion(Motion.standard, reduced: .instant, value: model.isTranscribing)
            .motion(Motion.standard, reduced: .instant, value: model.isSummarizing)
            .motion(Motion.standard, reduced: .instant, value: model.isPolishing)
            .motion(Motion.standard, reduced: .instant, value: model.isAsking)
            .onChange(of: model.isAsking) { _, asking in if !asking { askEnded() } }
            .motion(Motion.standard, reduced: .instant, value: model.isListingWords)
            .motion(Motion.standard, reduced: .instant, value: model.summary)
            .motion(Motion.standard, reduced: .instant, value: model.loopingIndex)
            .motion(Motion.standard, reduced: .instant, value: model.marks.count)
            // A drag of the user's own (it never blocks the list's scrolling) stops the following.
            .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in
                if currentPane == .transcript, model.isPlaying { followPaused = true }
            })
            .onChange(of: playingLine) { _, line in
                // Follow the line being played; with Reduce Motion on, the page does not move (#89).
                guard let line, !reduceMotion, !followPaused, currentPane == .transcript else { return }
                withMotion(Motion.follow) { proxy.scrollTo(TranscriptLineID(index: line), anchor: .center) }
            }
            .onChange(of: currentPane) { _, _ in followPaused = false }
            .onChange(of: model.transcript?.segments.count ?? 0, initial: true) { _, _ in
                guard let ms = startAtMs, !shownStart, currentPane == .transcript,
                      let starts = model.transcript?.segments.map(\.startMs),
                      let line = RecordingDetailModel.segmentIndex(starts, atMs: ms) else { return }
                shownStart = true
                if playsAtStart, let segment = model.transcript?.segments[line] { model.play(from: segment) }
                Task {
                    // After the rows exist: List scrolls only to rows it has laid out once.
                    try? await Task.sleep(for: .milliseconds(300))
                    withMotion(Motion.follow) { proxy.scrollTo(TranscriptLineID(index: line), anchor: .center) }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if followPaused, currentPane == .transcript, model.isPlaying, let line = playingLine {
                    Button {
                        followPaused = false
                        withMotion(Motion.follow) { proxy.scrollTo(TranscriptLineID(index: line), anchor: .center) }
                    } label: {
                        Label("回到当前句", systemImage: "arrow.down.to.line")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Theme.surface, in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.line))
                    }
                    .buttonStyle(.pressable)
                    .accessibilityHint("跳回正在播放的那一句，并重新跟着播放滚动")
                    .padding(.bottom, 8)
                    .motionTransition(.bottom)
                }
            }
            .motion(Motion.overlay, value: followPaused && model.isPlaying)
        }
        .task(id: currentPane) {
            guard currentPane == .transcript else { return }
            while !Task.isCancelled {
                let line = model.currentSegmentIndex
                // The highlight hands over from one line to the next instead of blinking.
                if line != playingLine { withMotion(Motion.tap) { playingLine = line } }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        // The player floats over the bottom of the page (design-spec.md §3).
        .safeAreaInset(edge: .bottom) {
            // A text-only recording (features.md E2) has nothing to play.
            if model.hasAudio {
                PlayerCard(model: model)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            } else if model.isAudioPending {
                ICloudAudioCard(request: iCloudAudio) {
                    // The library row has the audio now: the player takes this card's place.
                    guard model.recordingId == iCloudAudio.recordingId else { return }
                    withMotion(Motion.standard) { model.reloadSummary() }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        // Sync turned off or on again: a download asked before does not change this page.
        .onChange(of: env.iCloudAudioSession) { iCloudAudio.reset() }
    }

    /// Title, then when, how long, the scene, and the star.
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            // A new title (重命名, 让 AI 重新起标题, 撤销) cross-fades in place.
            Text(model.title)
                .font(.title.bold())
                .foregroundStyle(Theme.ink)
                .contentTransition(.opacity)
            if let folder = model.folderName {
                Label(folder, systemImage: "folder")
                    .font(.subheadline)
                    .foregroundStyle(Theme.inkMuted)
                    .contentTransition(.opacity)
                    .motionTransition(.fade)
            }
            HStack(spacing: 6) {
                Text(headerLine)
                    .font(.subheadline)
                    .foregroundStyle(Theme.inkMuted)
                    .monospacedDigit()
                if model.isStarred {
                    Image(systemName: "star.fill")
                        .font(.subheadline)
                        .foregroundStyle(Theme.accent)
                        .accessibilityLabel("已标星")
                        .motionTransition(.pop)
                }
            }
        }
        .motion(Motion.tap, value: model.isStarred)
        .motion(Motion.standard, value: model.title)
        .motion(Motion.standard, value: model.folderName)
    }

    private var headerLine: String {
        var parts = [model.startedAtText, model.durationText]
        if let scene = model.sceneName { parts.append(scene) }
        return parts.joined(separator: " · ")
    }

    private var marksSection: some View {
        Section("重点") {
            ForEach(model.marks) { mark in
                Button { model.play(from: mark) } label: {
                    Label(model.markText(mark), systemImage: "bookmark.fill")
                        .monospacedDigit()
                }
                .accessibilityHint("从这里播放")
            }
        }
        .listRowBackground(Color.clear)
    }

    /// 笔记 (features.md I1): text and photos by time; a tap plays from there, a swipe deletes.
    private var notesSection: some View {
        Section("笔记") {
            ForEach(model.notes) { note in
                Button { model.play(note: note) } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Text(RecordingText.clock(seconds: note.offsetMs / 1000))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 6) {
                            if !note.text.isEmpty {
                                Text(note.text).foregroundStyle(Theme.ink).multilineTextAlignment(.leading)
                            }
                            if let url = model.photoURL(of: note), let image = UIImage(contentsOfFile: url.path) {
                                Image(uiImage: image)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: 240, maxHeight: 180, alignment: .leading)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .accessibilityLabel("照片")
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.hasAudio)
                .accessibilityHint(model.hasAudio ? "从这里播放" : "")
                .swipeActions {
                    Button("删除", role: .destructive) { model.deleteNote(note) }
                }
            }
        }
        .listRowBackground(Color.clear)
    }

    /// 时长, 来源, 大小: small print, one card, below everything else.
    private var infoSection: some View {
        Section {
            VStack(spacing: 10) {
                // To the second: the header stops at the minute (#179 review).
                LabeledContent("开始时间", value: model.startedAtFullText)
                    .monospacedDigit()
                if model.hasAudio || model.isAudioPending {
                    LabeledContent("时长", value: model.durationText)
                }
                if let source = model.sourceText {
                    LabeledContent("来源", value: model.hasAudio || model.isAudioPending ? source : source + "（文字文件）")
                }
                if model.hasAudio {
                    LabeledContent("大小", value: model.sizeText)
                }
            }
            .font(.subheadline)
            .foregroundStyle(Theme.inkMuted)
            .card()
            .calloutRow()
        }
    }
}

private extension View {
    /// A full-width card as a list row: no row background, no separator, page margins.
    func calloutRow() -> some View {
        listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 8, leading: Theme.Space.page, bottom: 8, trailing: Theme.Space.page))
    }
}

/// Scroll target of a transcript line.
private struct TranscriptLineID: Hashable {
    let index: Int
}

/// The speaker 「保存为说话人 → 新的说话人」 is for (features.md X38).
private struct SpeakerNumber: Identifiable {
    let number: Int
    var id: Int { number }
}

/// The speaker 「改名」 is for when other recordings may change too (features.md X30).
private struct SpeakerRenameTarget: Identifiable {
    let speaker: Int
    let currentName: String
    let scope: SpeakerRenameScope
    var id: Int { speaker }
}

/// 发言人改名 with 「其他录音里同一个人也改」 (features.md X30). Off until the user turns it on
/// or ticks a recording: who is the same person is never guessed from a number or a voice.
private struct SpeakerRenameSheet: View {
    let target: SpeakerRenameTarget
    let label: (SpeakerRef) -> String
    /// The name, 「其他录音里也改」 for a person, and the ticked speakers for a typed name.
    let save: (String, Bool, Set<SpeakerRef>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var everywhere = false
    @State private var ticked: Set<SpeakerRef> = []

    init(target: SpeakerRenameTarget, label: @escaping (SpeakerRef) -> String,
         save: @escaping (String, Bool, Set<SpeakerRef>) -> Void) {
        self.target = target
        self.label = label
        self.save = save
        _name = State(initialValue: target.currentName)
    }

    private var reachesOthers: Bool { everywhere || !ticked.isEmpty }
    private var isBlank: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名字", text: $name)
                } footer: {
                    Text(reachesOthers ? "一起改时名字不能留空。" : "留空恢复为「发言人 N」。")
                }
                switch target.scope {
                case .person(_, let person, let confirmed, let auto):
                    Section {
                        Toggle("其他录音里的「\(person)」也改", isOn: $everywhere)
                    } footer: {
                        Text(everywhere ? Self.personNote(person, confirmed: confirmed, auto: auto)
                                        : "只改这条录音，这条里的发言人不再算作「\(person)」。")
                    }
                case .sameTypedName(let typed, let candidates):
                    Section {
                        ForEach(candidates, id: \.self) { ref in
                            Toggle(label(ref), isOn: Binding(
                                get: { ticked.contains(ref) },
                                set: { if $0 { ticked.insert(ref) } else { ticked.remove(ref) } }))
                        }
                    } header: {
                        Text("其他录音里也叫「\(typed)」的发言人")
                    } footer: {
                        Text("这些是你在其他录音里手动改成「\(typed)」的。同名不一定是同一个人，只有勾上的会一起改。")
                    }
                case .thisRecordingOnly:
                    EmptyView()
                }
            }
            .navigationTitle("发言人改名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(ticked.isEmpty ? "保存" : "保存（另改 \(ticked.count) 处）") {
                        save(name, everywhere, ticked)
                        dismiss()
                    }
                    .disabled(reachesOthers && isBlank)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private static func personNote(_ person: String, confirmed: Int, auto: Int) -> String {
        var parts = ["「说话人管理」里的「\(person)」一起改名"]
        if confirmed > 0 { parts.append("你确认过是「\(person)」的另外 \(confirmed) 条录音跟着改") }
        if auto > 0 { parts.append("自动认出的 \(auto) 条录音也显示新名字，仍标「自动认出」，认错了可以撤销") }
        return parts.joined(separator: "；") + "。其他录音里没认出是「\(person)」的发言人不动。"
    }
}

extension RecordingDetailContent {
    /// 改写和提问 (features.md X15, G3): the user's own AI service, on this recording's text.
    @ViewBuilder fileprivate var rewriteSection: some View {
        if !model.canRewrite {
            Section {
                // The missing step, one tap away.
                if model.transcript == nil, model.summary == nil {
                    if model.canTranscribe {
                        TranscribeCallout(model: model,
                                          reason: "转成文字、再设置好 AI 服务后，就能改写成文章、邮件，或对这条录音提问。") {
                            // Stays on this pane: the card shows the progress in place (#178).
                            model.transcribe()
                        }
                        .calloutRow()
                    } else {
                        Text("转成文字、再设置好 AI 服务后，可以把这条录音改写成文章、邮件等，或直接提问。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.inkMuted)
                    }
                } else {
                    Text("设置 AI 服务后，可以把这条录音改写成文章、邮件等，或直接提问。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkMuted)
                    NavigationLink("设置 AI 服务", value: Route.assistant)
                }
            }
            .listRowBackground(Color.clear)
        } else {
            rewriteControls
        }
    }

    @ViewBuilder private var rewriteControls: some View {
        Section {
            Menu {
                ForEach(RewriteStyle.allCases) { style in
                    Button(style.name) { model.rewrite(style) }
                }
            } label: {
                Label("改写成…", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(model.isAsking)
            HStack {
                TextField("问这条录音一个问题", text: $question)
                    .submitLabel(.send)
                    .onSubmit { sendQuestion() }
                Button("提问") { sendQuestion() }
                    .disabled(question.trimmingCharacters(in: .whitespaces).isEmpty || model.isAsking)
            }
            if model.isAsking {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在用你的 AI 服务处理").font(.subheadline).foregroundStyle(Theme.inkMuted)
                }
            }
        } header: {
            Text("改写和提问")
        } footer: {
            Text("会发送这条录音的纪要和文字稿给你的 AI 服务，不传音频；回答仅基于这条录音。")
        }
        .listRowBackground(Color.clear)
    }

    /// 纪要 (features.md G1): made by the user's own AI service from the transcript.
    fileprivate var summarySection: some View {
        Section {
            if let summary = model.summary {
                // One card per part (design-spec.md §3 纪要卡片): 摘要, the sections, 待办, 大纲, 金句.
                if !summary.sections.isEmpty {
                    DisclosureGroup("思维导图") {
                        MeetingTreeView(tree: summary.meetingTree)
                    }
                    .card()
                    .calloutRow()
                }
                summaryAbstractCard(summary)
                let tree = summary.meetingTree
                let canBrowse = !tree.roots.isEmpty && (!summary.sections.isEmpty || !summary.outline.isEmpty)
                if canBrowse {
                    Picker("阅读方式", selection: $readingMode) {
                        ForEach(ReadingMode.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("summary.mode")
                    .calloutRow()
                }
                if canBrowse, let mode = readingMode.brief {
                    BriefCards(brief: MeetingBrief(tree: tree, mode: mode))
                } else {
                    chaptersCard
                    ForEach(Array(summary.sections.enumerated()), id: \.offset) { index, section in
                        SummarySectionCard(section: section, number: String(index + 1), path: "sections[\(index)]")
                            .card()
                            .calloutRow()
                    }
                    summaryTodosCard(summary)
                    summaryOutlineCard(summary)
                    summaryQuotesCard(summary)
                }
            }
            summaryNextStep
        } footer: {
            // Only next to a 生成纪要 that is on the page.
            if model.canSummarize || model.summary != nil { Text(model.summaryFootnote) }
        }
        .listRowBackground(Color.clear)
        .listSectionSeparator(.hidden)
    }

    /// 摘要: the title, the summary, then 人物 and tags.
    private func summaryAbstractCard(_ summary: Summary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            CardHeading(title: "摘要", symbol: "text.alignleft")
            if !summary.title.isEmpty {
                Text(highlight(summary.title, .field("title"))).font(.headline).foregroundStyle(Theme.ink)
            }
            Text(highlight(summary.summary, .field("summary")))
                .foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            if !summary.tags.isEmpty || !summary.people.isEmpty {
                FlowLayout {
                    peopleChips(summary)
                    ForEach(summary.tags, id: \.self) { tag in
                        Chip(text: "# " + tag.trimmingCharacters(in: CharacterSet(charactersIn: "# ")), symbol: nil)
                    }
                }
                .padding(.top, 2)
            }
        }
        .card()
        .calloutRow()
    }

    /// 章节速览 (features.md X27): where each chapter starts, its title and summary; a tap plays
    /// from there. Offered as a button while there are none, or after the transcript changed.
    @ViewBuilder private var chaptersCard: some View {
        if let chapters = model.chapters {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    CardHeading(title: "章节", symbol: "list.bullet.rectangle")
                    Spacer()
                    if model.canMakeChapters {
                        Button("重新分章", systemImage: "arrow.clockwise") { model.makeChapters() }
                            .font(.subheadline)
                            .buttonStyle(.borderless)
                    }
                }
                ForEach(Array(chapters.enumerated()), id: \.offset) { _, chapter in
                    Button { model.play(chapter: chapter) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(RecordingText.clock(seconds: chapter.startMs / 1000))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(Theme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chapter.title).font(.headline).foregroundStyle(Theme.ink)
                                if !chapter.summary.isEmpty {
                                    Text(chapter.summary).font(.subheadline).foregroundStyle(Theme.inkMuted)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(!model.hasAudio)
                    .accessibilityHint(model.hasAudio ? "从这一章开始播放" : "")
                }
            }
            .card()
            .calloutRow()
        } else if model.isMakingChapters {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在分章…").foregroundStyle(Theme.inkMuted)
            }
            .card()
            .calloutRow()
        } else if model.canMakeChapters {
            VStack(alignment: .leading, spacing: 8) {
                CardHeading(title: "章节", symbol: "list.bullet.rectangle")
                Text(model.chaptersAreStale ? "文字稿改过了，原来的章节已不对应。" : "把录音按话题分成几章，点一章就从那里开始听。")
                    .font(.subheadline).foregroundStyle(Theme.inkMuted)
                Button(model.chaptersAreStale ? "重新分章" : "生成章节", systemImage: "list.bullet.rectangle") {
                    model.makeChapters()
                }
                .buttonStyle(.borderless)
            }
            .card()
            .calloutRow()
        }
    }

    /// 人物: a name not in the glossary (unverified_name) is marked, and a tap opens it.
    @ViewBuilder private func peopleChips(_ summary: Summary) -> some View {
        ForEach(Array(summary.people.enumerated()), id: \.offset) { index, person in
            if let flag = highlight.flags(in: .field("people[\(index)]")).first {
                Button { openReview(flag) } label: {
                    Chip(text: person, symbol: "person.fill.questionmark", flagged: true)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("\(person)，待核对")
                .accessibilityHint("核对这个人名")
            } else {
                Chip(text: person, symbol: "person")
            }
        }
    }

    @ViewBuilder private func summaryTodosCard(_ summary: Summary) -> some View {
        if !summary.todos.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    CardHeading(title: "待办", symbol: "checklist")
                    Spacer()
                    Button("加到提醒事项", systemImage: "calendar.badge.plus") { handOffTodos() }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                }
                .padding(.bottom, 4)
                ForEach(Array(summary.todos.enumerated()), id: \.offset) { index, todo in
                    Button { withMotion(Motion.tap) { model.setTodo(index, done: !todo.done) } } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: todo.done ? "checkmark.square.fill" : "square")
                                .foregroundStyle(todo.done ? Theme.accent : Theme.inkMuted)
                                .motionSymbolReplace()
                            Text(highlight(todo.text, .field("todos[\(index)]"), rendered: RichText.todo(todo.text),
                                           links: false))
                                .foregroundStyle(todo.done ? Theme.inkMuted : Theme.ink)
                                .strikethrough(todo.done, color: Theme.inkMuted)
                                .multilineTextAlignment(.leading)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityAddTraits(todo.done ? .isSelected : [])
                }
            }
            .card()
            .calloutRow()
        }
    }

    @ViewBuilder private func summaryOutlineCard(_ summary: Summary) -> some View {
        // G1 大纲: topics in the order discussed, with their points; also as a mind map.
        if !summary.outline.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    CardHeading(title: "大纲", symbol: "list.number")
                    Spacer()
                    Button("思维导图", systemImage: "point.3.connected.trianglepath.dotted") { pane = .mindMap }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                }
                ForEach(Array(summary.outline.enumerated()), id: \.offset) { index, item in
                    Text(AttributedString("\(index + 1). ") + highlight(item.title, .field("outline[\(index)].title")))
                        .foregroundStyle(Theme.ink)
                    ForEach(Array(item.points.enumerated()), id: \.offset) { j, point in
                        Bullet(text: point, path: "outline[\(index)].points[\(j)]")
                            .padding(.leading, 16)
                    }
                }
            }
            .card()
            .calloutRow()
        }
    }

    @ViewBuilder private func summaryQuotesCard(_ summary: Summary) -> some View {
        // G1 金句: sentences quoted as said.
        if !summary.quotes.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                CardHeading(title: "金句", symbol: "quote.opening")
                ForEach(Array(summary.quotes.enumerated()), id: \.offset) { index, quote in
                    Text(highlight(quote, .field("quotes[\(index)]")))
                        .italic()
                        .foregroundStyle(Theme.ink)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) {
                            Rectangle().fill(Theme.accent).frame(width: 2)
                        }
                        .textSelection(.enabled)
                }
            }
            .card()
            .calloutRow()
        }
    }

    /// 生成纪要 or its progress, or what is missing for it.
    @ViewBuilder private var summaryNextStep: some View {
        if model.isSummarizing {
            SummaryLiveCard(progress: model.summaryProgress, startedAt: model.summaryStartedAt)
                .card()
                .calloutRow()
        } else if model.canSummarize {
            if model.summary == nil {
                // The next step on a page with text but no summary: as loud as 转成文字.
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("还没有纪要")
                            .font(.headline)
                            .foregroundStyle(Theme.ink)
                            .accessibilityAddTraits(.isHeader)
                        Text("把文字稿整理成摘要、要点和待办。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button { model.summarizeAgain() } label: { Label("生成纪要", systemImage: "sparkles") }
                        .buttonStyle(.primary)
                }
                .card()
                .calloutRow()
            } else {
                Button("重新生成纪要", systemImage: "arrow.clockwise") { model.summarizeAgain() }
                    .font(.subheadline)
            }
        } else if let hint = model.summaryHint {
            Text(hint).font(.subheadline).foregroundStyle(Theme.inkMuted)
        } else if model.transcript == nil, model.canTranscribe {
            // No text yet: the one step that leads to a summary, right here.
            TranscribeCallout(model: model, reason: "先转成文字，才能生成纪要和待办。") {
                // Stays on this pane: the card shows the progress in place (#178).
                model.transcribe()
            }
            .calloutRow()
        }
    }

    private var mindMapSection: some View {
        Section {
            if let summary = model.summary, !summary.meetingTree.roots.isEmpty {
                MeetingTreeView(tree: summary.meetingTree, title: summary.title.isEmpty ? model.title : summary.title)
                    .calloutRow()
            } else if model.isSummarizing {
                busyLabel("正在整理会议大纲")
            } else if model.canSummarize {
                Text(model.summary == nil ? "生成纪要后，可在这里查看会议主题和要点。" : "这份纪要没有大纲，可以重新生成纪要。")
                Button(model.summary == nil ? "生成纪要" : "重新生成纪要", systemImage: "sparkles") {
                    model.summarizeAgain()
                }
            } else if model.transcript == nil, model.canTranscribe {
                TranscribeCallout(model: model, reason: "先转成文字，再整理成思维导图。") {
                    model.transcribe()
                }
            } else {
                Text(model.summaryHint ?? "这条记录还没有可展示的会议大纲。")
            }
        }
        .listRowBackground(Color.clear)
    }

    /// 文字稿 (features.md X9): made on this phone; tapping a line plays from there.
    fileprivate var transcriptSection: some View {
        Section {
            loopingBanner
            transcriptLines
            transcriptControls
                .listRowBackground(Color.clear)
        } footer: {
            transcriptFooter
        }
        .listSectionSeparator(.hidden)
    }

    /// 单句循环 (features.md X20): what is looping and how to stop it.
    @ViewBuilder private var loopingBanner: some View {
        if let looping = model.loopingIndex {
            HStack(spacing: 8) {
                Label("正在循环第 \(looping + 1) 句", systemImage: "repeat.1")
                    .font(.subheadline)
                    .foregroundStyle(Theme.accent)
                Spacer()
                Button("停止循环") { model.stopLoop() }
                    .font(.subheadline)
            }
            .listRowBackground(Color.clear)
        }
    }

    /// One row per line; a row with open review items also has their 「核对「…」」 buttons.
    @ViewBuilder private var transcriptLines: some View {
        if let transcript = model.transcript {
            let marks = highlight
            let segments = transcript.segments
            let tentative = model.hasSpeakers ? model.tentativeSpeakers : []
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let playing = index == playingLine
                TranscriptLineRow(model: model, index: index, segment: segment, playing: playing,
                                  speaker: speakerHeader(segments, at: index, tentative: tentative),
                                  flags: marks.flags(in: .line(index)),
                                  text: marks(segment.text, .line(index), links: false),
                                  review: { openReview($0) },
                                  edit: { lineText = segment.text; editingLine = index },
                                  shareClip: { clipStart = ClipStart(index: index) })
                    .id(TranscriptLineID(index: index))
                    .listRowBackground(playing ? Theme.accentWash : Color.clear)
            }
        }
    }

    /// 发言人 (features.md X30): named above a line only where the speaker changes; a speaker
    /// with too little speech is 「待确认」 (ADR-016 decision 5).
    private func speakerHeader(_ segments: [TranscriptSegment], at index: Int, tentative: Set<Int>) -> String? {
        guard let speaker = segments[index].speaker,
              index == 0 || segments[index - 1].speaker != speaker else { return nil }
        let name = model.speakerName(speaker) + speakerMatchNote(speaker)
        return tentative.contains(speaker) && model.speakerMatch(speaker) == nil ? name + "（待确认）" : name
    }

    /// 「（自动认出）」 or 「（可能是 X？）」 after a name matched by voiceprint (features.md X38).
    private func speakerMatchNote(_ speaker: Int) -> String {
        guard let match = model.speakerMatch(speaker) else { return "" }
        switch match.matchKind {
        case .auto: return "（自动认出）"
        case .suggested: return "（可能是\(match.name ?? "")？）"
        case .confirmed, .named: return ""
        }
    }

    /// One menu per speaker: confirm or undo a match, rename here, or keep the voice as someone
    /// in 「说话人管理」 (features.md X38, like 讯飞听见's 保存为说话人).
    @ViewBuilder private var speakerMenus: some View {
        let numbers = Set(model.transcript?.segments.compactMap(\.speaker) ?? []).sorted()
        if !numbers.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                ForEach(numbers, id: \.self) { speaker in
                    Menu(model.speakerName(speaker) + speakerMatchNote(speaker)) {
                        speakerActions(speaker)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
                }
            }
            .disabled(model.isKeepingVoice)
        }
    }

    @ViewBuilder private func speakerActions(_ speaker: Int) -> some View {
        if let match = model.speakerMatch(speaker) {
            switch match.matchKind {
            case .suggested:
                Button("是\(match.name ?? "")", systemImage: "checkmark") { model.confirmSpeaker(speaker) }
                Button("不是", systemImage: "xmark") { model.rejectSpeaker(speaker) }
            case .auto:
                Button("认对了", systemImage: "checkmark") { model.confirmSpeaker(speaker) }
                Button("认错了", systemImage: "xmark") { model.rejectSpeaker(speaker) }
            case .confirmed, .named:
                EmptyView()
            }
        }
        Button("改名…", systemImage: "pencil") {
            let current = model.speakerRows.first { $0.speaker == speaker }?.shownName ?? ""
            let scope = model.renameScope(speaker)
            if scope == .thisRecordingOnly {
                speakerNameText = current
                renamingSpeaker = speaker
            } else {
                renamingAcross = SpeakerRenameTarget(speaker: speaker, currentName: current, scope: scope)
            }
        }
        let targets = model.mergeTargets(for: speaker)
        if !targets.isEmpty {
            Menu("合并到…", systemImage: "arrow.triangle.merge") {
                ForEach(targets, id: \.self) { target in
                    Button(model.speakerName(target)) {
                        mergingSpeakers = model.speakerMergePlan(from: speaker, into: target)
                    }
                }
            }
        }
        if model.voiceprintsEnabled {
            Menu("保存为说话人", systemImage: "person.wave.2") {
                ForEach(model.voiceprintPeople) { person in
                    Button(person.isMe ? "\(person.name)（我）" : person.name) {
                        model.keepVoice(of: speaker, person: person.id)
                    }
                }
                Button("新的说话人…", systemImage: "person.badge.plus") { keepingSpeaker = SpeakerNumber(number: speaker) }
            }
        }
    }

    /// 区分发言人 or its progress, and 发言占比 once the speakers are on the transcript.
    @ViewBuilder private var speakerControls: some View {
        if model.isLabellingSpeakers {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在本机区分发言人").font(.subheadline).foregroundStyle(Theme.inkMuted)
            }
        } else if model.canLabelSpeakers {
            Button(model.hasSpeakers ? (model.voiceprintsEnabled ? "重新识别说话人" : "重新区分发言人") : "区分发言人",
                   systemImage: "person.2") {
                model.labelSpeakers()
            }
            .font(.subheadline)
        }
        if model.hasSpeakers, !model.isLabellingSpeakers {
            speakerMenus
            if model.isKeepingVoice {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在本机保存声纹").font(.subheadline).foregroundStyle(Theme.inkMuted)
                }
            }
            let shares = model.speakerShares
            if shares.count > 1 {
                Text("发言占比：" + shares.map { "\($0.name) \($0.percent)%" }.joined(separator: "，"))
                    .font(.caption)
                    .foregroundStyle(Theme.inkMuted)
            }
        }
    }

    /// 转成文字 or its progress, 检查术语, 润色, 生词, and what to do when none is possible.
    @ViewBuilder private var transcriptControls: some View {
        if model.transcript == nil, model.canTranscribe || model.isTranscribing {
            TranscribeCallout(model: model, reason: "转好后点哪句就从哪句播，也能搜索和生成纪要。") {
                model.transcribeAgain()
            }
            .calloutRow()
        } else if model.isTranscribing {
            HStack(spacing: 8) {
                ProgressView()
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.transcriptionProgressText)
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkMuted)
                    // #75: learned from earlier runs on this phone; refreshed every few seconds.
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        if let remaining = model.transcriptionRemainingText {
                            Text(remaining).font(.caption).foregroundStyle(Theme.inkMuted)
                        }
                    }
                }
            }
        } else if model.canTranscribe {
            Button("重新转写", systemImage: "arrow.clockwise") { model.transcribeAgain() }
                .font(.subheadline)
        }
        speakerControls
        // 检查术语 (X23): against the glossary, through the user's AI service.
        if model.isCheckingTerms {
            HStack(spacing: 8) {
                ProgressView()
                Text(ReviewText.checkingTerms).font(.subheadline).foregroundStyle(Theme.inkMuted)
            }
        } else if model.canCheckTerms {
            Button(ReviewText.checkTerms, systemImage: "text.magnifyingglass") { model.checkTerms() }
                .font(.subheadline)
        }
        // 逐句润色 (#75): optional, through the user's AI service; the transcribed text is kept.
        if model.isPolishing {
            HStack(spacing: 8) {
                ProgressView()
                Text("正在用你的 AI 服务润色文字稿").font(.subheadline).foregroundStyle(Theme.inkMuted)
            }
        } else if model.transcript?.isPolished == true {
            Button("恢复原文") { model.restoreOriginal() }
        } else if model.canPolish {
            Button("润色文字稿（去掉语气词，句子和时间不变）") { model.polish() }
        }
        // 单词分级 (X20): for a transcript mostly in a foreign language.
        if model.transcriptIsForeign {
            if model.isListingWords {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在用你的 AI 服务挑生词").font(.subheadline).foregroundStyle(Theme.inkMuted)
                }
            } else if let list = model.wordList {
                Button("生词 \(list.words.count) 个") { showsWords = true }
            } else if model.canListWords {
                Button("列出生词（按 A1～C2 分级）") { model.listWords() }
            }
        }
        if !model.choosesPaths, !model.isTranscribing, !model.canTranscribe, model.transcript == nil {
            Text("在设置里打开本机转写，或者给你的 AI 服务填上转写模型，就能把这条录音转成文字。")
                .font(.subheadline)
                .foregroundStyle(Theme.inkMuted)
        }
    }

    /// An empty footer still draws a band in the system background (2026-11-30 shots).
    @ViewBuilder private var transcriptFooter: some View {
        if hasTranscriptFooter {
            VStack(alignment: .leading, spacing: 4) {
                if let transcript = model.transcript, !transcript.segments.isEmpty {
                    // The long press is otherwise invisible.
                    Text(model.lineHint)
                }
                // With no text yet, the callout says it next to its button.
                if model.canTranscribe, model.transcript != nil {
                    Text(model.transcriptionFootnote)
                }
                if model.canPolish || model.transcript?.isPolished == true {
                    Text("润色时，文字稿会发送给你在设置里填的 AI 服务；原文保留，可以恢复。")
                }
                if model.canCheckTerms {
                    Text("检查术语时，只把匹配到词库的句子发给你的 AI 服务，不发整篇文字稿或音频。")
                }
            }
        }
    }

    private var hasTranscriptFooter: Bool {
        !(model.transcript?.segments.isEmpty ?? true) || (model.canTranscribe && model.transcript != nil)
            || model.canPolish || model.transcript?.isPolished == true || model.canCheckTerms
    }
}

/// One transcript line: its time and text (marks included); a tap plays from it. With open
/// review items the line's own button is borderless, so the 「核对「…」」 buttons under it take
/// their own taps. The long press has the line's actions.
private struct TranscriptLineRow: View {
    let model: RecordingDetailModel
    let index: Int
    let segment: TranscriptSegment
    let playing: Bool
    /// 「发言人 N」 above the line where the speaker changes (features.md X30).
    let speaker: String?
    /// Open review items in this line.
    let flags: [ReviewFlag]
    /// The line's text with its marks.
    let text: AttributedString
    let review: (ReviewFlag) -> Void
    /// 修改这一句.
    let edit: () -> Void
    /// 分享这一段 (features.md X29), from this line.
    let shareClip: () -> Void

    private var looping: Bool { index == model.loopingIndex }

    var body: some View {
        content
            .accessibilityValue(looping ? "正在循环" : playing ? "正在播放" : "")
            .accessibilityHint(model.hasAudio ? "从这里播放" : "")
            .contextMenu { menu }
            .accessibilityAction(named: looping ? "停止循环" : "单句循环") {
                guard model.hasAudio else { return }
                model.toggleLoop(lineAt: index)
            }
            .accessibilityAction(named: "解释这一句") {
                guard model.canRewrite, !model.isAsking else { return }
                model.explainLine(index)
            }
            .accessibilityAction(named: "修改这一句") {
                guard !model.isPolishing else { return }
                edit()
            }
            .accessibilityAction(named: "分享这一段") {
                guard model.hasAudio else { return }
                shareClip()
            }
    }

    @ViewBuilder private var content: some View {
        if flags.isEmpty, speaker == nil {
            line
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let speaker {
                    Text(speaker)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .accessibilityAddTraits(.isHeader)
                }
                line.buttonStyle(.borderless)
                if !flags.isEmpty { ReviewChips(flags: flags, open: review) }
            }
        }
    }

    private var line: some View {
        Button { model.play(from: segment) } label: { label }
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            // An imported text has no times (features.md E2).
            if model.hasAudio {
                Text(model.timeText(segment))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(playing ? Theme.accent : Theme.inkMuted)
            }
            // The line plays on a tap, so its marks are not links: the buttons below open them.
            Text(text)
                .foregroundStyle(Theme.ink)
                .multilineTextAlignment(.leading)
            if looping {
                Spacer(minLength: 0)
                Image(systemName: "repeat.1")
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
            }
        }
        // The whole width plays, also when the row holds the buttons as well.
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var menu: some View {
        ForEach(flags) { flag in
            Button("核对「\(flag.text)」", systemImage: "questionmark.circle") { review(flag) }
        }
        if model.hasAudio {
            Button(looping ? "停止循环" : "单句循环", systemImage: "repeat.1") { model.toggleLoop(lineAt: index) }
        }
        if model.canRewrite {
            Button("解释这一句", systemImage: "text.bubble") { model.explainLine(index) }
                .disabled(model.isAsking)
        }
        if !model.isPolishing {
            Button("修改这一句", systemImage: "pencil", action: edit)
        }
        if model.hasAudio, !model.audioMissing {
            Button("分享这一段…", systemImage: "scissors", action: shareClip)
        }
    }
}

/// The line 分享这一段 starts at.
private struct ClipStart: Identifiable {
    let index: Int
    var id: Int { index }
}

/// What 分享这一段 hands back: the clip and how to share it.
private struct ClipChoice {
    enum Kind { case audio, image, copy }
    let clip: TranscriptClip
    let kind: Kind
}

/// 分享这一段 (features.md X29, product-spec.md P06): pick the last line, see the clip, then
/// share it as audio, as a picture of its lines, or copy them.
private struct ClipSheet: View {
    let model: RecordingDetailModel
    let first: Int
    let choose: (ClipChoice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var last: Int

    init(model: RecordingDetailModel, first: Int, choose: @escaping (ClipChoice) -> Void) {
        self.model = model
        self.first = first
        self.choose = choose
        _last = State(initialValue: first)
    }

    private var segments: [TranscriptSegment] { model.transcript?.segments ?? [] }
    private var clip: TranscriptClip? { model.clip(first: first, last: last) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("到哪一句", selection: $last) {
                        ForEach(Array(segments.indices.dropFirst(first).prefix(60)), id: \.self) { index in
                            Text("\(model.timeText(segments[index]))  \(segments[index].text)")
                                .lineLimit(1)
                                .tag(index)
                        }
                    }
                    .pickerStyle(.navigationLink)
                    if let clip {
                        LabeledContent("时长", value: RecordingText.clock(seconds: (clip.endMs - clip.startMs + 999) / 1000))
                    }
                } footer: {
                    Text("从「\(segments.indices.contains(first) ? segments[first].text : "")」开始，最多选 60 句。")
                }
                if let clip {
                    Section("内容") {
                        Text(model.clipText(clip))
                            .font(.callout)
                            .foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                    }
                    Section {
                        Button("分享音频（M4A）", systemImage: "waveform") { choose(ClipChoice(clip: clip, kind: .audio)) }
                        Button("分享成图片", systemImage: "photo") { choose(ClipChoice(clip: clip, kind: .image)) }
                        Button("拷贝文字", systemImage: "doc.on.doc") { choose(ClipChoice(clip: clip, kind: .copy)) }
                    }
                }
            }
            .navigationTitle("分享这一段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Player bar: scrubber, current / total time, play and 15 s skips (product-spec.md P06).
private struct PlayerCard: View {
    let model: RecordingDetailModel
    /// Position while the user drags the scrubber; nil otherwise.
    @State private var scrubbing: Double?
    /// Taps on the 15 s keys, to turn their arrows once per tap.
    @State private var backSkips = 0
    @State private var forwardSkips = 0

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // One compact row (beanpod's player): it floats over the page, so it must not hide a
        // quarter of it. −15 s, play, +15 s, the scrubber with its times, then the speed. At
        // accessibility text sizes the scrubber gets a line of its own.
        let big = typeSize.isAccessibilitySize
        let layout = big ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 6))
        VStack(spacing: 2) {
            layout {
                HStack(spacing: 6) {
                    backKey
                    playKey
                    forwardKey
                    if big {
                        Spacer(minLength: 0)
                        speedKey
                    }
                }
                scrubber
                if !big { speedKey }
            }
            .buttonStyle(.pressable)
            .motion(Motion.tap, value: model.isPlaying)
            .motion(Motion.tap, value: model.speedText)
        }
        .motion(Motion.standard, value: model.isPreparing)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        // A capsule on one line; a card when it takes two.
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: big ? Theme.Radius.card : 40))
        .overlay(RoundedRectangle(cornerRadius: big ? Theme.Radius.card : 40).strokeBorder(Theme.line))
        .shadow(color: Theme.shadow, radius: 10, y: 4)
    }

    private var backKey: some View {
        Button {
            backSkips += 1
            model.skip(by: -15)
        } label: {
            // The arrow turns the way the time jumps.
            Image(systemName: "gobackward.15").font(.body.weight(.medium))
                .motionNod(value: backSkips, down: true)
                .foregroundStyle(Theme.ink)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("后退 15 秒")
    }

    private var playKey: some View {
        Button { model.togglePlay() } label: {
            ZStack {
                Circle().fill(Theme.accent)
                if model.isPreparing {
                    ProgressView().tint(Theme.onAccent).motionTransition(.fade)
                } else {
                    // Play and pause are one key: the glyph morphs, the key stays put.
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Theme.onAccent)
                        .offset(x: model.isPlaying ? 0 : 2)
                        .motionSymbolReplace()
                        .motionTransition(.fade)
                }
            }
            .frame(width: 46, height: 46)
        }
        .accessibilityLabel(model.isPreparing ? "正在准备播放" : model.isPlaying ? "暂停" : "播放")
    }

    private var forwardKey: some View {
        Button {
            forwardSkips += 1
            model.skip(by: 15)
        } label: {
            Image(systemName: "goforward.15").font(.body.weight(.medium))
                .motionNod(value: forwardSkips, down: true)
                .foregroundStyle(Theme.ink)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("前进 15 秒")
    }

    private var scrubber: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let duration = max(model.duration, 0.01)
            let position = scrubbing ?? min(model.currentTime, duration)
            VStack(spacing: 0) {
                Slider(value: Binding(get: { position }, set: { scrubbing = $0 }), in: 0...duration) { editing in
                    if !editing, let target = scrubbing {
                        model.seek(to: target)
                        scrubbing = nil
                    }
                }
                .controlSize(.mini)
                .accessibilityLabel("播放进度")
                .overlay(alignment: .leading) { markTicks }
                HStack {
                    // Said in words while the audio is being decoded, not only a spinner.
                    Text(model.isPreparing ? "正在准备播放" : Self.clock(position, hours: duration >= 3600))
                    Spacer()
                    // Decoded length is a few ms short of the stored one (Opus pre-skip); round so
                    // it reads like 时长 instead of dropping a second once loaded.
                    Text(Self.clock(duration.rounded(), hours: duration >= 3600))
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.inkMuted)
            }
        }
    }

    private var speedKey: some View {
        Button { model.cycleSpeed() } label: {
            // One line at any text size: "1.25×" wrapped and made the player taller (#89).
            Text(model.speedText)
                .font(.footnote.weight(.semibold).monospacedDigit())
                .motionNumber()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 8)
                .frame(minWidth: 44, minHeight: 30)
                .background(Theme.accentWash, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("播放速度 \(model.speedText)")
    }

    /// The marks as short ticks over the progress bar; not interactive (the 重点 list is).
    private var markTicks: some View {
        GeometryReader { proxy in
            ForEach(Array(model.markPositions.enumerated()), id: \.offset) { _, position in
                Rectangle()
                    .fill(Theme.ink)
                    .frame(width: 2, height: 10)
                    .position(x: proxy.size.width * position, y: proxy.size.height / 2)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func clock(_ seconds: Double, hours: Bool) -> String {
        let s = max(0, Int(seconds))
        return hours ? RecordingText.clock(seconds: s) : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// 生词 (features.md X20 单词分级): the words of the recording from the hardest level down,
/// filtered by a minimum level. Tapping one plays the line it was heard in.
private struct WordListSheet: View {
    @Bindable var model: RecordingDetailModel
    @Environment(\.dismiss) private var dismiss
    @State private var minimum: WordLevel = .b1

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("最低等级", selection: $minimum) {
                        Text("全部").tag(WordLevel.a1)
                        Text("B1 以上").tag(WordLevel.b1)
                        Text("B2 以上").tag(WordLevel.b2)
                        Text("C1 以上").tag(WordLevel.c1)
                    }
                    .pickerStyle(.segmented)
                }
                .listRowBackground(Color.clear)
                let groups = model.words(atLeast: minimum)
                if groups.isEmpty {
                    ContentUnavailableView("这个等级以上没有生词", systemImage: "character.book.closed")
                        .listRowBackground(Color.clear)
                }
                ForEach(groups, id: \.level) { group in
                    Section {
                        ForEach(group.words, id: \.self) { word in
                            Button {
                                model.play(word: word)
                                dismiss()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(word.word).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                                    if !word.meaning.isEmpty {
                                        Text(word.meaning).font(.subheadline).foregroundStyle(Theme.inkMuted)
                                    }
                                }
                            }
                            .accessibilityHint("播放这个词所在的句子")
                        }
                    } header: {
                        Text("\(group.level.rawValue) · \(group.words.count) 个").textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Theme.paper)
            // A higher level takes the easier words out; the ones left close up.
            .motion(Motion.standard, reduced: .instant, value: minimum)
            .navigationTitle("生词")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if model.isListingWords {
                        // Listing again in this sheet: say so here (#172 review).
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("正在重新列出").font(.caption).foregroundStyle(Theme.inkMuted)
                        }
                    } else if model.canListWords {
                        // Stays open: the new list replaces this one here (#153).
                        Button("重新列出") { model.listWords() }
                    }
                }
            }
        }
    }
}

/// A rewrite or an answer, to read, copy or share. It opens at once and fills in as the reply
/// arrives (features.md G3); closing it stops the request.
private struct AssistantOutputSheet: View {
    let output: AssistantOutput
    @State private var documentExport = DocumentShare()
    @Environment(\.dismiss) private var dismiss

    private var dismissTitle: LocalizedStringKey {
        if output.isStreaming { return "停止" }
        return output.isCutOff ? "关闭" : "完成"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if output.text.isEmpty, output.isStreaming {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在等你的 AI 服务回复").font(.subheadline).foregroundStyle(Theme.inkMuted)
                        }
                    } else {
                        Text(RichText.attributed(output.text))
                            .foregroundStyle(Theme.ink)
                            .textSelection(.enabled)
                    }
                    if output.isCutOff {
                        Label("回答没有收完整，可以关掉后再试一次。", systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.inkMuted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                // The first words replace the spinner with a fade; the reply then grows as it
                // arrives, without animating each piece (that would shimmer and cost frames).
                .motion(Motion.standard, value: output.text.isEmpty)
                .motion(Motion.standard, value: output.isCutOff)
            }
            .background(Theme.paper)
            .navigationTitle(output.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(dismissTitle) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    if output.isStreaming {
                        ProgressView().accessibilityLabel("正在接收")
                    } else {
                        Menu {
                            DocumentFormatButtons { format in
                                documentExport.text(title: output.title, body: output.text, format: format)
                            }
                            ShareLink("分享纯文本", item: output.text)
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("分享")
                        .accessibilityIdentifier("assistantOutput.share")
                        .disabled(output.text.isEmpty || documentExport.preparing)
                    }
                }
            }
        }
        .modifier(DocumentSharePresentation(export: documentExport))
    }
}

/// One 纪要 block with its sub-topics (栏目 → 子主题 → 细分要点): each sub-topic is indented under
/// its parent and folds away with a tap; all are open at first.
private struct SummarySectionCard: View {
    let section: SummarySection
    let number: String
    /// Its field path for review items, `sections[1]` (prd.md §5.16).
    let path: String
    /// Folded sub-topics by position, "0" or "0.1"; per card, for as long as the page is open.
    @State private var folded: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardHeading(title: MeetingTree.label(section.heading, number: number), symbol: "list.bullet")
            ForEach(Array(section.items.enumerated()), id: \.offset) { j, item in
                Bullet(text: item, path: "\(path).items[\(j)]")
            }
            ForEach(Array(section.subsections.enumerated()), id: \.offset) { index, child in
                SummarySubsection(section: child, number: "\(number).\(index + 1)", level: 2, path: "\(index)",
                                  fieldPath: "\(path).subsections[\(index)]", folded: $folded)
            }
        }
    }
}

/// A 子主题 (level 2) or 细分要点 (level 3): a heading that folds, its points, its own sub-topics.
private struct SummarySubsection: View {
    let section: SummarySection
    let number: String
    let level: Int
    let path: String
    /// Its field path for review items, `sections[1].subsections[0]`.
    let fieldPath: String
    @Binding var folded: Set<String>
    @Environment(\.reviewHighlighter) private var highlight

    var body: some View {
        let open = !folded.contains(path)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withMotion(Motion.tap) {
                    if open { folded.insert(path) } else { folded.remove(path) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.inkMuted)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .accessibilityHidden(true)
                    let heading = SummaryMarkup.plain(section.heading).trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = MeetingTree.label(section.heading, number: number)
                    Text(AttributedString(String(label.dropLast(heading.count))) +
                         highlight(section.heading, .field("\(fieldPath).heading"),
                                   rendered: AttributedString(heading), links: false))
                        .font(level == 2 ? .subheadline.weight(.semibold) : .subheadline)
                        .foregroundStyle(Theme.ink)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    if !open {
                        Text("\(Self.points(section)) 条").font(.caption).foregroundStyle(Theme.inkMuted)
                    }
                }
                .frame(minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityValue(open ? "已展开" : "已收起")
            .accessibilityHint(open ? "轻点收起" : "轻点展开")
            if open {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(section.items.enumerated()), id: \.offset) { j, item in
                        Bullet(text: item, path: "\(fieldPath).items[\(j)]")
                    }
                    ForEach(Array(section.subsections.enumerated()), id: \.offset) { index, child in
                        SummarySubsection(section: child, number: "\(number).\(index + 1)", level: level + 1, path: "\(path).\(index)",
                                          fieldPath: "\(fieldPath).subsections[\(index)]", folded: $folded)
                    }
                }
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Theme.line).frame(width: 1).padding(.leading, 3)
                }
            }
        }
    }

    static func points(_ section: SummarySection) -> Int {
        section.items.count + section.subsections.reduce(0) { $0 + points($1) }
    }
}

/// 纪要实时预览: while a summary is written, the step, time and characters so far, and what can
/// already be read of it, instead of a bare spinner.
private struct SummaryLiveCard: View {
    let progress: SummaryProgress?
    let startedAt: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(SummaryProgress.statusLine(progress, elapsed: startedAt.map { context.date.timeIntervalSince($0) }))
                        .font(.subheadline)
                        .foregroundStyle(Theme.ink)
                        .monospacedDigit()
                }
            }
            if let preview = progress?.preview, !preview.isEmpty {
                if !preview.title.isEmpty {
                    Text(preview.title).font(.headline).foregroundStyle(Theme.ink)
                }
                if !preview.summary.isEmpty {
                    Text(preview.summary).foregroundStyle(Theme.ink).lineLimit(5)
                }
                ForEach(Array(preview.headings.suffix(6).enumerated()), id: \.offset) { _, heading in
                    Text("· " + heading).font(.subheadline).foregroundStyle(Theme.inkMuted).lineLimit(1)
                }
                if !preview.text.isEmpty {
                    Text(preview.text).font(.subheadline).foregroundStyle(Theme.inkMuted).lineLimit(6)
                }
            } else if progress?.thinking ?? true {
                Text("模型思考中…").font(.subheadline).foregroundStyle(Theme.inkMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private enum ReadingMode: String, CaseIterable {
    case detail = "详细", business = "商务速览", technical = "技术速览"

    var brief: MeetingBrief.Mode? {
        switch self {
        case .detail: nil
        case .business: .business
        case .technical: .technical
        }
    }
}

private struct BriefCards: View {
    let brief: MeetingBrief

    var body: some View {
        Text("按纪要关键词归类，重要信息请核对原文。").font(.caption).calloutRow()
        ForEach(brief.groups) { group in
            points(group.title, group.points)
        }
        if !brief.timeline.isEmpty {
            points("时间轴", brief.timeline)
        }
        if brief.groups.isEmpty { Text("没有可速览的要点，请切换到详细。").calloutRow() }
    }

    private func points(_ title: String, _ rows: [MeetingBrief.Point]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(rows) { point in
                Text(verbatim: point.path).font(.caption).foregroundStyle(.secondary)
                Bullet(text: point.text)
            }
        }.card().calloutRow()
    }
}

private struct Citation: Identifiable {
    let id = UUID()
    let sources: SummarySources
    let line: Int
}

private extension EnvironmentValues {
    @Entry var summarySources: SummarySources?
    @Entry var openCitation: (@MainActor (Citation) -> Void)?
}

/// Present over the reading list so the scroll offset and disclosure state survive.
private struct SourceContext: View {
    let model: RecordingDetailModel
    let hit: Citation
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    if hit.sources.isCurrent(summary: model.summary, transcript: model.transcript) {
                        let segments = hit.sources.transcript.segments
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(max(0, hit.line - 1)..<min(segments.count, hit.line + 3), id: \.self) { i in
                                let segment = segments[i]
                                VStack(alignment: .leading, spacing: 6) {
                                    if i == hit.line {
                                        Label("匹配原句", systemImage: "quote.opening").font(.headline)
                                    }
                                    Text("第 \(i + 1) 句").font(.caption)
                                    if let speaker = segment.speaker { Text(model.speakerName(speaker)).font(.caption) }
                                    Text(verbatim: segment.text).textSelection(.enabled)
                                    if i == hit.line, !model.audioMissing,
                                       let timed = hit.sources.playableLine(i, recording: model.recording) {
                                        Button("播放原声 " + model.timeText(timed), systemImage: "play.fill") {
                                            guard !model.audioMissing,
                                                  hit.sources.isCurrent(summary: model.summary, transcript: model.transcript),
                                                  let current = hit.sources.playableLine(i, recording: model.recording) else { return }
                                            model.play(from: current)
                                        }
                                    }
                                }
                                .padding().frame(maxWidth: .infinity, alignment: .leading)
                                .background(i == hit.line ? Theme.accent.opacity(0.16) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 12))
                                .id(i)
                            }
                        }.padding()
                    } else {
                        Text("纪要或文字稿已更新，请返回重新核对。")
                    }
                }
                .onAppear { proxy.scrollTo(hit.line, anchor: .top) }
            }
            .navigationTitle("核对原文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("返回纪要") { dismiss() } } }
        }
    }
}

/// A point in a summary card: an accent dot, then the text.
private struct Bullet: View {
    let text: String
    /// Its field path for review items; nil where the text is not a summary field.
    var path: String?
    @Environment(\.reviewHighlighter) private var highlight

    @Environment(\.summarySources) private var sources
    @Environment(\.openCitation) private var open

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Circle().fill(Theme.accent).frame(width: 6, height: 6)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                    .accessibilityHidden(true)
                Text(path.map { highlight(text, .field($0), rendered: RichText.attributed(text)) } ?? RichText.attributed(text))
                    .foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
            }
            if let sources, let line = sources.index.line(for: text), let open {
                Button {
                    open(Citation(sources: sources, line: line))
                } label: {
                    Label("核对原文", systemImage: "text.magnifyingglass").frame(minHeight: 44)
                }
                .font(.callout).buttonStyle(.borderless)
                .accessibilityValue("第 \(line + 1) 句")
                .accessibilityIdentifier("summary.verify")
            }
        }
    }
}

private enum DocumentFormat: String, Sendable {
    case pdf, docx, png
}

private struct DocumentFormatButtons: View {
    let export: (DocumentFormat) -> Void

    var body: some View {
        Button("PDF 文档", systemImage: "doc.richtext") { export(.pdf) }
        Button("Word 文档（DOCX）", systemImage: "doc.text") { export(.docx) }
        Button("阅读图片（PNG）", systemImage: "photo") { export(.png) }
    }
}

@MainActor @Observable
private final class DocumentShare {
    var preparing = false
    var errorMessage: String?
    var files: [URL] = []
    var presenting = false

    func text(title: String, body: String, format: DocumentFormat, notes: MeetingNotes? = nil) {
        prepare(title: title, format: format) {
            switch format {
            case .pdf: [PDFExport.pdf(title: title, body: body)]
            case .docx: [notes.map { DOCXExport.docx(title: title, notes: $0) } ?? DOCXExport.docx(title: title, body: body)]
            case .png: try MeetingImageExport.pages(title: title, body: body)
            }
        }
    }

    func map(title: String, tree: MeetingTree) {
        prepare(title: title, format: .png) {
            [try MeetingImageExport.mindMap(title: title, tree: tree)]
        }
    }

    private func prepare(title: String, format: DocumentFormat, render: @escaping @Sendable () throws -> [Data]) {
        guard !preparing else { return }
        preparing = true
        let started = ContinuousClock.now
        let log = Logger(subsystem: "com.huiw86.revive", category: "DocumentExport")
        Task {
            defer { preparing = false }
            do {
                files = try await Task.detached(priority: .userInitiated) {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("export", isDirectory: true)
                        .appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    do {
                        let pages = try render()
                        guard !pages.isEmpty else { throw CocoaError(.fileWriteUnknown) }
                        return try pages.enumerated().map { index, data in
                            guard !data.isEmpty else { throw CocoaError(.fileWriteUnknown) }
                            let prefix = pages.count == 1 ? "" : String(format: "%03d-", index + 1)
                            let name = RecordingExporter.fileName(for: prefix + String(title.prefix(40)),
                                                                  fileExtension: format.rawValue)
                            let url = dir.appendingPathComponent(name)
                            try data.write(to: url, options: .atomic)
                            return url
                        }
                    } catch {
                        try? FileManager.default.removeItem(at: dir)
                        throw error
                    }
                }.value
                log.info("Export completed format=\(format.rawValue, privacy: .public) duration=\(String(describing: started.duration(to: .now)), privacy: .public)")
                presenting = true
            } catch {
                log.error("Export failed format=\(format.rawValue, privacy: .public) duration=\(String(describing: started.duration(to: .now)), privacy: .public)")
                errorMessage = error.localizedDescription
            }
        }
    }

    func cleanUp() {
        if let directory = files.first?.deletingLastPathComponent() { try? FileManager.default.removeItem(at: directory) }
        files = []
    }
}

private struct DocumentSharePresentation: ViewModifier {
    @Bindable var export: DocumentShare

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $export.presenting, onDismiss: export.cleanUp) {
                ShareSheet(urls: export.files).presentationDetents([.medium, .large])
            }
            .alert("导出失败", isPresented: Binding(get: { export.errorMessage != nil },
                                             set: { if !$0 { export.errorMessage = nil } })) {
                Button("好") {}
            } message: { Text(export.errorMessage ?? "") }
    }
}

/// From another device through iCloud (features.md X31, ADR-017 decision 6): the text is here,
/// the audio comes when the user asks for it, in place of the player until then.
private struct ICloudAudioCard: View {
    let request: ICloudAudioRequest
    let onStored: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(note, systemImage: "icloud.and.arrow.down")
                .font(.footnote)
                .foregroundStyle(Theme.inkMuted)
                .frame(maxWidth: .infinity, alignment: .leading)
            if case .failed(let message, _) = request.phase {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(Theme.amber)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .motionTransition(.fade)
            }
            if request.isAvailable, let title = buttonTitle {
                Button {
                    request.start(onStored: onStored)
                } label: {
                    HStack(spacing: 8) {
                        if request.phase == .downloading { ProgressView().controlSize(.small).tint(Theme.onAccent) }
                        Text(title)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.accentProminent)
                .disabled(request.phase == .downloading)
                .accessibilityIdentifier("icloudAudio.download")
            }
        }
        .padding(12)
        .card()
        .motion(Motion.standard, value: request.phase)
    }

    private var note: String {
        request.isAvailable
            ? "音频还在另一台设备上，下载后就能在这部手机上播放。"
            : "音频还在另一台设备上。在「设置 → iCloud 同步」打开同步后，可以从 iCloud 下载。"
    }

    /// Nil when asking again cannot help (only the message stays).
    private var buttonTitle: String? {
        switch request.phase {
        case .idle: "从 iCloud 下载"
        case .downloading: "正在从 iCloud 下载…"
        case .failed(_, let canRetry): canRetry ? "重试" : nil
        }
    }
}

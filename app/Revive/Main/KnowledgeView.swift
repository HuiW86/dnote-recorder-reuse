import AppModel
import Assistant
import Library
import SwiftUI

/// 知识库 (#89): ask across recordings (features.md G3) with the user's own service, search
/// titles, transcripts and summaries on this phone, and the latest summaries.
struct KnowledgeView: View {
    @Bindable var model: HomeModel
    @Bindable var overview: OverviewModel
    @Bindable var questions: LibraryQuestionModel
    let env: AppEnvironment
    @State private var query = ""
    @State private var question = ""
    /// The question last sent, until its answer starts: put back if it fails before a word
    /// arrives (#172 review), unless the user has typed another meanwhile.
    @State private var sentQuestion: String?

    var body: some View {
        List {
            Section {
                Text("知识库")
                    .font(.largeTitle.bold())
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))

            // G3: only when there are summaries to ask about; otherwise the empty state below says
            // how to get them.
            if model.searchResults == nil, !overview.digest.recentSummaries.isEmpty {
                askSection
            }

            if let results = model.searchResults {
                if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                } else {
                    Section {
                        ForEach(results, id: \.id) { recording in
                            NavigationLink(value: Route.recording(recording.id)) {
                                HStack(spacing: 12) {
                                IconTile(symbol: "waveform")
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(RecordingText.title(recording)).font(.headline).foregroundStyle(Theme.ink)
                                    Text(RecordingText.subtitle(recording, deviceName: model.deviceName(for: recording)))
                                        .font(.subheadline)
                                        .foregroundStyle(Theme.inkMuted)
                                        .monospacedDigit()
                                }
                                }
                            }
                        }
                    } header: {
                        Text("找到 \(results.count) 条").textCase(nil)
                    }
                    .surfaceRows()
                }
            } else if overview.digest.recentSummaries.isEmpty {
                ContentUnavailableView {
                    Label("还没有整理好的纪要", systemImage: "books.vertical")
                } description: {
                    Text("打开任意录音，转成文字并生成纪要后，就会汇总在这里。")
                } actions: {
                    NavigationLink("设置 AI 服务", value: Route.assistant)
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } else {
                if !overview.digest.tags.isEmpty {
                    tagsSection
                }
                Section {
                    ForEach(overview.digest.recentSummaries) { item in
                        NavigationLink(value: Route.recordingSummary(item.recording.id)) {
                            SummaryRow(item: item)
                        }
                    }
                } header: {
                    Text("最近整理好的").textCase(nil)
                }
                .surfaceRows()
            }
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        // The answer opening under the question, its sources arriving, 停止 turning into
        // 清除回答. Search results are not animated: they change with every key typed.
        .motion(Motion.standard, reduced: .instant, value: questions.isAsking)
        .onChange(of: questions.isAsking) { _, asking in if !asking { askEnded() } }
        .motion(Motion.standard, reduced: .instant, value: questions.answer?.id)
        .motion(Motion.standard, reduced: .instant, value: questions.answer?.text.isEmpty)
        .motion(Motion.standard, reduced: .instant, value: questions.answer?.sources.count)
        .motion(Motion.standard, reduced: .instant, value: questions.pending)
        .motion(Motion.standard, reduced: .instant, value: questions.answer?.isStreaming)
        .navigationBarTitleDisplayMode(.inline)
        // Its toasts show in MainContent's top stack, under 留着 / 不要.
        .searchable(text: $query, prompt: "搜索标题、文字稿、纪要")
        .onChange(of: query) { _, text in model.search(text) }
        // The library changed (a sync, a delete): refresh what the search shows.
        .onChange(of: model.recordings) { _, _ in if !query.isEmpty { model.search(query) } }
    }
}

extension KnowledgeView {
    /// 标签 (features.md D1c): the most used tags at a glance; the row opens the full list.
    @ViewBuilder fileprivate var tagsSection: some View {
        Section {
            NavigationLink(value: Route.tags) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("全部 \(overview.digest.tags.count) 个标签").font(.headline).foregroundStyle(Theme.ink)
                    // The most used, as the same chips as under a summary.
                    FlowLayout {
                        ForEach(overview.digest.tags.prefix(6).map(\.name), id: \.self) { name in
                            Chip(text: "# " + name, symbol: nil)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            Text("标签").textCase(nil)
        }
        .surfaceRows()
    }

    /// "问问你的录音": the question, the answer with the recordings it cited (features.md G3).
    /// Asks, and empties the field once the question is on its way (#153): the answer shows the
    /// question, and the next one starts from an empty field.
    fileprivate func send() {
        // Another question is still being answered: this one is not sent, so its draft stays.
        guard !questions.isAsking else { return }
        let asked = question
        questions.ask(asked)
        if questions.isAsking || questions.pending != nil {
            sentQuestion = asked
            question = ""
        }
    }

    /// The ask ended: a failure before any answer text gives the question back.
    fileprivate func askEnded() {
        defer { sentQuestion = nil }
        guard let sent = sentQuestion, question.isEmpty else { return }
        // Waiting on 「发送」: the question is on the card, not given back.
        guard questions.pending == nil else { return }
        if questions.answer?.text.isEmpty ?? true { question = sent }
    }

    @ViewBuilder fileprivate var askSection: some View {
        Section {
            if questions.isConfigured {
                HStack {
                    TextField("问问你的录音", text: $question, axis: .vertical)
                        .lineLimit(1...4)
                        .submitLabel(.send)
                        .onSubmit { send() }
                    if questions.isAsking {
                        ProgressView().motionTransition(.fade)
                    } else {
                        Button("提问") { send() }
                            .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .motionTransition(.fade)
                    }
                }
                if let pending = questions.pending {
                    SendCard(pending: pending, send: { dontAsk in
                        withMotion(Motion.standard, reduced: .instant) { questions.send(dontAskAgain: dontAsk) }
                    }, cancel: {
                        withMotion(Motion.standard, reduced: .instant) { questions.cancelPending() }
                        if question.isEmpty { question = pending.question }
                    })
                    .motionTransition(.fade)
                }
                if let answer = questions.answer {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(answer.question).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                            Spacer(minLength: 8)
                            // 停止 by the question, where it is while the answer grows below (#153).
                            if answer.isStreaming {
                                Button("停止") { withMotion(Motion.standard, reduced: .instant) { questions.clear() } }
                                    .font(.subheadline)
                                    .buttonStyle(.borderless)
                            }
                        }
                        // G3 "SSE 流式": the answer fills in as it arrives.
                        if answer.text.isEmpty, answer.isStreaming {
                            Text("正在生成回答…").font(.subheadline).foregroundStyle(Theme.inkMuted)
                        } else {
                            Text(RichText.attributed(answer.text)).foregroundStyle(Theme.ink).textSelection(.enabled)
                        }
                        if answer.isCutOff {
                            Label("回答中断了，可以再问一次。", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(Theme.inkMuted)
                        }
                    }
                    // X32: each citation is one passage; a sentence opens its recording and plays
                    // from there, summary points open the summary.
                    ForEach(Array(answer.sources.enumerated()), id: \.offset) { index, passage in
                        NavigationLink(value: passage.startMs.map { Route.recordingPlayAt(passage.recordingId, $0) }
                                       ?? Route.recordingSummary(passage.recordingId)) {
                            CitationRow(number: index + 1, passage: passage)
                        }
                    }
                    if !answer.isStreaming {
                        Button("清除回答") { withMotion(Motion.standard, reduced: .instant) { questions.clear() } }
                            .font(.subheadline)
                            .motionTransition(.fade)
                    }
                }
            } else {
                NavigationLink(value: Route.assistant) {
                    HStack(spacing: 12) {
                        IconTile(symbol: "sparkles", tint: .accent)
                        Text("设置 AI 服务，即可向所有录音提问").foregroundStyle(Theme.ink)
                    }
                }
            }
        } header: {
            Text("问问你的录音").textCase(nil)
        } footer: {
            if questions.isConfigured { Text(questions.privacyNote) }
        }
        .surfaceRows()
    }
}

/// Before a question leaves the phone (X32): how much goes, 「发送」 and 「取消」.
private struct SendCard: View {
    let pending: LibraryQuestionModel.Pending
    let send: (Bool) -> Void
    let cancel: () -> Void
    @State private var dontAskAgain = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(pending.question).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
            Text(pending.text).font(.subheadline).foregroundStyle(Theme.inkMuted)
            Toggle("以后直接发送", isOn: $dontAskAgain).font(.subheadline)
            HStack {
                Button("取消", action: cancel).buttonStyle(.borderless)
                Spacer()
                Button("发送") { send(dontAskAgain) }.buttonStyle(.primary)
            }
        }
        .padding(.vertical, 4)
    }
}

/// One cited passage: 「[1] 周会 · 03:12」 and its first words.
private struct CitationRow: View {
    let number: Int
    let passage: LibraryPassage

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label {
                Text("\(passage.label) · \(passage.startMs.map(LibraryPassage.clock) ?? "纪要")")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.ink)
                    .monospacedDigit()
            } icon: {
                Image(systemName: passage.startMs == nil ? "doc.text" : "play.circle")
            }
            Text("[\(number)] " + passage.text)
                .font(.footnote)
                .foregroundStyle(Theme.inkMuted)
                .lineLimit(2)
        }
        .accessibilityHint(passage.startMs == nil ? "打开纪要" : "从这一句开始播放")
    }
}

/// A summary: its title, its first lines, and when the recording was made.
private struct SummaryRow: View {
    let item: SummarizedRecording

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
        IconTile(symbol: "doc.text")
        VStack(alignment: .leading, spacing: 4) {
            Text(item.summary.title.isEmpty ? RecordingText.title(item.recording) : item.summary.title)
                .font(.headline)
                .foregroundStyle(Theme.ink)
            if !item.summary.summary.isEmpty {
                Text(item.summary.summary)
                    .font(.subheadline)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(2)
            }
            Text(RecordingText.dateTime(item.recording.startedAt))
                .font(.caption)
                .foregroundStyle(Theme.inkMuted)
                .monospacedDigit()
        }
        }
        .padding(.vertical, 4)
    }
}

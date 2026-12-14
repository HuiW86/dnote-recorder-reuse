import AIRoute
import AppModel
import Library
import SwiftUI

/// 总览 (#89): what needs attention, the todos not yet done across recordings, and the latest
/// recordings. Everything comes from this phone's library; no network (CLAUDE.md rule 3).
struct OverviewView: View {
    @Bindable var model: HomeModel
    @Bindable var overview: OverviewModel
    let env: AppEnvironment
    /// 录音, showing only the recordings not yet transcribed.
    let showUntranscribed: () -> Void

    /// How many of the latest recordings 总览 lists.
    private let recentCount = 3

    var body: some View {
        List {
            Section {
                // A greeting and what is waiting, instead of the tab's name (beanpod's 总览).
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.greeting(at: Date()))
                        .font(.largeTitle.bold())
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(waitingText)
                        .font(.title3)
                        .foregroundStyle(Theme.inkMuted)
                }
                .padding(.vertical, 8)
                if let problem = model.session.bluetoothProblem {
                    // The same banner as 录音, with 去设置 when it can help.
                    BluetoothBanner(problem: problem)
                }
                if let card = model.syncCard, !isDone(card) {
                    SyncStatusCard(card: card, diagnostics: model.session.diagnostics) { model.retrySync() }
                        .motionTransition(.fade)
                }
            }
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))

            if hasAttention {
                Section("需要处理") {
                    if let text = overview.untranscribedText {
                        Button(action: showUntranscribed) {
                            HStack(spacing: 12) {
                                IconTile(symbol: "text.bubble", tint: .accent)
                                Text(text).foregroundStyle(Theme.ink)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Theme.inkMuted)
                            }
                        }
                        .accessibilityHint("在「录音」里只看这些录音")
                    }
                    if needsAIService {
                        NavigationLink(value: Route.assistant) {
                            HStack(spacing: 12) {
                                IconTile(symbol: "sparkles", tint: .accent)
                                Text("设置 AI 服务，开启纪要和待办").foregroundStyle(Theme.ink)
                            }
                        }
                    }
                }
                .surfaceRows()
            }

            // 每周回顾 (features.md X34): what this week recorded, decided and left to do.
            if !model.recordings.isEmpty {
                Section {
                    NavigationLink(value: Route.weeklyReview) {
                        HStack(spacing: 12) {
                            IconTile(symbol: "calendar", tint: .accent)
                            Text("本周回顾").foregroundStyle(Theme.ink)
                        }
                    }
                }
                .surfaceRows()
            }

            if !overview.visibleTodos.isEmpty {
                Section {
                    ForEach(overview.visibleTodos) { todo in
                        TodoRow(todo: todo, source: overview.sourceText(todo)) { overview.complete(todo) }
                    }
                } header: {
                    Text("接下来要做的").textCase(nil)
                } footer: {
                    if let more = overview.moreTodosText { Text(more) }
                }
                .surfaceRows()
            }

            Section {
                if model.recordings.isEmpty {
                    Text(model.currentDevice == nil
                         ? "还没有录音。点下方红色按钮用手机录，或到「录音」页右上角导入。"
                         : "还没有录音。按卡上的录音键，或点下方红色按钮开始录音。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkMuted)
                } else {
                    ForEach(model.recordings.prefix(recentCount), id: \.id) { recording in
                        NavigationLink(value: Route.recording(recording.id)) {
                            HStack(spacing: 12) {
                            IconTile(symbol: "waveform")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(RecordingText.title(recording))
                                    .font(.headline)
                                    .foregroundStyle(Theme.ink)
                                Text(RecordingText.subtitle(recording, deviceName: model.deviceName(for: recording)))
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.inkMuted)
                                    .monospacedDigit()
                            }
                            }
                        }
                    }
                }
            } header: {
                Text("最近的录音").textCase(nil)
            }
            .surfaceRows()
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        // A ticked todo leaves (and comes back on 撤销), the sync card and banners come and go,
        // new recordings arrive: each slides into place instead of jumping.
        .motion(Motion.standard, reduced: .instant, value: overview.visibleTodos.map(\.id))
        .motion(Motion.standard, reduced: .instant, value: model.syncCard)
        .motion(Motion.standard, reduced: .instant, value: model.session.bluetoothProblem)
        .motion(Motion.standard, reduced: .instant, value: hasAttention)
        .motion(Motion.standard, reduced: .instant, value: model.recordings.prefix(recentCount).map(\.id))
        .navigationBarTitleDisplayMode(.inline)
        // As on 录音: pulling down syncs, or connects again after 断开连接.
        .refreshable { await model.refresh() }
        // Its toasts show in MainContent's top stack, under 留着 / 不要.
    }

    /// 早上好 / 中午好 / 下午好 / 晚上好 / 夜深了, by the phone's clock.
    static func greeting(at date: Date) -> String {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<11: "早上好"
        case 11..<13: "中午好"
        case 13..<18: "下午好"
        case 18..<24: "晚上好"
        default: "夜深了"
        }
    }

    private var waitingText: String {
        overview.waitingText(needsAIService: needsAIService)
    }

    private var hasAttention: Bool {
        overview.untranscribedText != nil || needsAIService
    }

    /// Only once there is something to summarize, and not when summaries go through the account.
    private var needsAIService: Bool {
        !model.recordings.isEmpty && env.assistantConfig.current() == nil
            && env.preferences.defaultSummaryPath != .account
    }

    private func isDone(_ card: SyncCard) -> Bool {
        if case .done = card { true } else { false }
    }
}

/// An open todo: the box ticks it; the text opens the recording's 纪要.
private struct TodoRow: View {
    let todo: OpenTodo
    let source: String
    /// False when the tick could not be saved.
    let complete: () -> Bool
    /// Ticked and saved, waiting for the row to leave; a second tap meanwhile does nothing. The
    /// row leaves with `Motion.standard` showing its tick, so the save need not wait for it.
    @State private var ticked = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Button {
                guard !ticked else { return }
                withMotion(Motion.tap) { ticked = true }
                // Saved at once, against the todo this row shows. Not saved (a failed write, or
                // the summary made again): the box empties again under the toast.
                if !complete() { withMotion(Motion.tap) { ticked = false } }
            } label: {
                Image(systemName: ticked ? "checkmark.square.fill" : "square")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                    .motionSymbolReplace()
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            // Borderless keeps the box's tap apart from the row's link.
            .buttonStyle(.borderless)
            .accessibilityLabel("完成：\(RichText.plain(todo.text))")
            NavigationLink(value: Route.recordingSummary(todo.recording.id)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(RichText.todo(todo.text)).foregroundStyle(ticked ? Theme.inkMuted : Theme.ink)
                        .strikethrough(ticked, color: Theme.inkMuted)
                    Text(source).font(.caption).foregroundStyle(Theme.inkMuted)
                }
            }
        }
    }
}

import AppModel
import CardService
import Library
import LiveStatus
import SwiftUI
import WidgetFeed

/// The four tabs under the bottom bar (#89, product-spec.md §2.2).
enum MainTab: String, Hashable, CaseIterable {
    case overview, recordings, knowledge, card

    var title: String {
        switch self {
        case .overview: "总览"
        case .recordings: "录音"
        case .knowledge: "知识库"
        case .card: "录音卡"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "house"
        case .recordings: "waveform"
        case .knowledge: "books.vertical"
        case .card: "rectangle.portrait"
        }
    }
}

/// After pairing, or after 先不连卡 on P01: the tabs, the bottom bar with the record key in its middle, and what every tab
/// shares (the recording page, prompts, "留着 / 不要", toasts). Each tab keeps its own
/// navigation stack.
struct MainView: View {
    let env: AppEnvironment
    @State private var model: HomeModel?
    @State private var overview: OverviewModel?
    @State private var questions: LibraryQuestionModel?

    var body: some View {
        Group {
            if let model, let overview, let questions {
                MainContent(model: model, overview: overview, questions: questions, env: env)
            } else {
                ContentUnavailableView(CardServiceError.bluetoothUnsupported.userText ?? "",
                                       systemImage: "exclamationmark.triangle")
                    .paperPage()
            }
        }
        .onAppear {
            // The real Bluetooth stack, or for 先不连卡 one that never asks for Bluetooth.
            if model == nil, let session = env.mainSession() {
                model = HomeModel(session: session, preferences: env.preferences, player: env.player)
            }
            if overview == nil, let library = env.library {
                overview = OverviewModel(library: library)
            }
            if questions == nil, let library = env.library {
                questions = LibraryQuestionModel(library: library, assistant: env.assistantConfig)
            }
            model?.start()
            overview?.start()
        }
    }
}

private struct MainContent: View {
    @Bindable var model: HomeModel
    @Bindable var overview: OverviewModel
    @Bindable var questions: LibraryQuestionModel
    let env: AppEnvironment
    @State private var tab: MainTab = LaunchOptions.startTab ?? .overview
    @State private var paths: [MainTab: [Route]] = [:]
    @State private var showsSwitcher = false
    /// The full-screen recording page (design-spec.md §3).
    @State private var showsStage = false
    /// The one Live Activity (features.md X25).
    @State private var liveActivity = LiveActivityController()
    /// The home-screen and lock-screen widgets' snapshot (features.md X35).
    @State private var widgets = WidgetFeedController()
    /// Recording with the phone's microphone (features.md X18).
    @State private var showsPhoneStage = false
    /// Toasts of the 录音卡 tab's page, shown in the top stack.
    @State private var cardToast: Toast?
    /// The card `cardToast` is about; it shows only while that card is the current one.
    @State private var cardToastDevice: UUID?
    /// When each source's current toast arrived (a running count), so the top stack shows the
    /// newest one the tab may show, even when a hidden tab's toast came after it.
    @State private var toastArrivals: [ToastSource: Int] = [:]
    @State private var toastCount = 0
    /// The record key was tapped while the card cannot record.
    @State private var offersPhone = false
    /// A phone recording is starting (microphone permission, storage check): a second tap waits.
    @State private var startingPhone = false

    var body: some View {
        // The bar sits below the pages, not over them. A safe-area inset on the outside does not
        // reach pages inside a TabView or a NavigationStack (both are UIKit containers), so the
        // bar covered the detail page's player on iPhone 16 (#89 evidence). Here the pages end
        // above the bar. All four stacks stay alive, so each tab keeps its place.
        VStack(spacing: 0) {
            ZStack {
                ForEach(MainTab.allCases, id: \.self) { item in
                    let selected = item == tab
                    NavigationStack(path: path(item)) {
                        root(item)
                            .navigationDestination(for: Route.self) { route in
                                RouteDestination(route: route, env: env, model: model, path: path(item))
                            }
                    }
                    .opacity(selected ? 1 : 0)
                    .allowsHitTesting(selected)
                    .accessibilityHidden(!selected)
                    // The stacks stay alive, so a page is not told it disappeared: it reads this (#153).
                    .environment(\.tabIsShown, selected)
                }
            }
            BottomBar(tab: $tab, paths: $paths, model: model, phone: env.phoneRecorder,
                      startingPhone: startingPhone) { recordKeyTapped() }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .overlay(alignment: .top) {
            // One stack for everything that floats over the tabs, so nothing covers anything:
            // "留着 / 不要" (features.md X10) on top, toasts under it. A toast leaving then never
            // moves the card's buttons under the finger.
            VStack(spacing: 8) {
                if let finished = model.justRecorded, !showsStage {
                    KeepOrDiscardCard(finished: finished, keep: { model.keepJustRecorded() },
                                      discard: { model.discardJustRecorded() })
                        .shadow(color: Theme.shadow, radius: 12, y: 4)
                        .padding(.horizontal, 16)
                        .motionTransition(.top)
                }
                // One toast at a time, the newest of those this tab may show, with its own 撤销.
                let shown = shownToast
                ToastBanner(toast: shown.map(toastBinding) ?? .constant(nil), timesOut: false,
                            onAction: shown.flatMap(toastUndo))
            }
            .padding(.top, 4)
            // With Reduce Motion on, 留着 / 不要 leaving must not slide the toast under it up:
            // then the stack lands at once; with no toast below, the card still fades.
            .motion(Motion.overlay, reduced: shownToast == nil ? .fade : .instant, value: model.justRecorded)
            // Closing the recording page brings 留着 / 不要 in too, not only a new recording.
            .motion(Motion.overlay, reduced: shownToast == nil ? .fade : .instant, value: showsStage)
        }
        // The toasts keep their time here, where switching tabs does not cancel it: an undo
        // hidden by another tab still ends when it would have.
        .task(id: model.toast?.id) { await expireToast($model.toast) }
        .task(id: overview.toast?.id) { await expireToast($overview.toast) }
        .task(id: questions.toast?.id) { await expireToast($questions.toast) }
        .task(id: cardToast?.id) { await expireToast($cardToast) }
        .onChange(of: model.toast?.id) { _, id in toastArrived(.home, id) }
        .onChange(of: overview.toast?.id) { _, id in toastArrived(.overview, id) }
        .onChange(of: questions.toast?.id) { _, id in toastArrived(.knowledge, id) }
        .onChange(of: cardToast?.id) { _, id in toastArrived(.card, id) }
        // The 录音卡 tab's own page hands its toasts up here (DeviceView, isTab).
        .environment(\.tabToast, { toast, deviceId in
            cardToastDevice = deviceId
            cardToast = toast
        })
        .fullScreenCover(isPresented: $showsStage) {
            RecordingStage(model: model) { showsStage = false }
        }
        .fullScreenCover(isPresented: $showsPhoneStage) {
            if let recorder = env.phoneRecorder {
                PhoneRecordingStage(recorder: recorder, collapse: { showsPhoneStage = false }) {
                    showsPhoneStage = false
                    if let toast = recorder.toast { model.toast = toast }
                }
            }
        }
        // Adding a card on P08 drops the current one; if the new one was not paired, wait for
        // the current card again.
        .sheet(isPresented: $showsSwitcher, onDismiss: { model.start() }) {
            DeviceSwitcherSheet(model: model, env: env)
        }
        .confirmationDialog(offerTitle,
                            isPresented: $offersPhone, titleVisibility: .visible) {
            if env.phoneRecorder != nil {
                Button("用这部手机录") { startPhoneRecording() }
            }
            if model.status == .noDevice {
                Button("添加录音卡") { addCard() }
            }
            if model.session.bluetoothProblem == .bluetoothUnauthorized {
                Button("去设置允许蓝牙") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            switch model.status {
            case .noDevice: Text("有录音卡时，点「添加录音卡」开始连接。")
            case .connecting: Text("稍等片刻，或先用这部手机录。")
            case .bluetoothUnavailable:
                Text((model.session.bluetoothProblem?.userText ?? "暂时连不上录音卡") + "。\n也可以先用这部手机录。")
            default: Text("按住卡上的录音键，白灯闪烁后松手即可连接。也可以先用这部手机录。")
            }
        }
        .alert(model.prompt?.title ?? "", isPresented: promptBinding, presenting: model.prompt) { prompt in
            Button(prompt.actionTitle) {
                switch prompt {
                case .repair:
                    model.repairTapped()
                    paths[tab, default: []].append(.pairing)
                case .rescan:
                    model.prompt = nil
                    paths[tab, default: []].append(.connectGuide)
                }
            }
            Button("取消", role: .cancel) {}
        } message: { prompt in
            Text(prompt.message)
        }
        .onChange(of: model.status) { old, new in
            let wasRecording = old == .recording || old == .paused
            let isRecording = new == .recording || new == .paused
            if isRecording, !wasRecording, !showsSwitcher {
                showsStage = true
            } else if !isRecording {
                showsStage = false
            }
        }
        // Audio shared from another app (features.md E2): imported like a pick from Files. Waits
        // here through first use, so it is not lost before a card is paired.
        .onChange(of: env.incomingAudio, initial: true) { _, urls in
            guard !urls.isEmpty, !model.isImporting else { return }
            env.incomingAudio = []
            tab = .recordings
            Task {
                let opened = urls.filter { $0.startAccessingSecurityScopedResource() }
                defer {
                    opened.forEach { $0.stopAccessingSecurityScopedResource() }
                    // The system's Inbox copies are ours to remove once imported.
                    urls.filter { $0.path.contains("/Inbox/") }.forEach { try? FileManager.default.removeItem(at: $0) }
                }
                await model.importAudio(urls)
            }
        }
        // A tapped sync notification about one recording opens it in 录音 (#85).
        .onChange(of: env.notifications.recordingToOpen, initial: true) { _, id in
            guard let id else { return }
            env.notifications.recordingToOpen = nil
            tab = .recordings
            if let ms = env.notifications.openAtMs {
                env.notifications.openAtMs = nil
                paths[.recordings] = [.recordingAt(id, ms)]
            } else {
                paths[.recordings] = [.recording(id)]
            }
        }
        // The Live Activity (features.md X25): recording, syncing, transcribing, summarizing.
        .task { followLiveActivity() }
        // The widgets (features.md X35): card, newest recordings, open to-dos.
        .task { followWidgets() }
        // A widget's to-do count opens 总览, where the to-dos are.
        .onChange(of: env.notifications.todosToOpen, initial: true) { _, open in
            guard open else { return }
            env.notifications.todosToOpen = false
            tab = .overview
            paths[.overview] = []
        }
        // Shortcuts, Siri and the Action button (features.md X24).
        .onChange(of: ShortcutInbox.shared.pending, initial: true) { _, command in
            guard let command else { return }
            ShortcutInbox.shared.pending = nil
            runShortcut(command)
        }
        // A collapsed phone recording that stopped on its own (out of space) still says so.
        .onChange(of: env.phoneRecorder?.isSaving) { wasSaving, saving in
            guard wasSaving == true, saving == false, !showsPhoneStage,
                  let toast = env.phoneRecorder?.toast else { return }
            model.toast = toast
        }
        .task {
            // A phone recording cut off last time (the app was killed while recording) is
            // stored now, and the user is told (features.md X18).
            if let recorder = env.phoneRecorder, await recorder.recoverUnfinished() > 0, let toast = recorder.toast {
                model.toast = toast
            }
        }
        .task {
            // DEBUG launch arguments for screenshots (scripts/shots.sh); nil in release builds.
            if let id = LaunchOptions.openRecording(in: model.recordings) {
                paths[tab, default: []].append(.recording(id))
            }
            if LaunchOptions.previewStage { showsStage = true }
        }
    }

    @ViewBuilder private func root(_ item: MainTab) -> some View {
        switch item {
        case .overview:
            OverviewView(model: model, overview: overview, env: env) {
                model.showOnly(.untranscribed)
                paths[.recordings] = []
                tab = .recordings
            }
        case .recordings:
            RecordingsView(model: model, env: env, showsSwitcher: $showsSwitcher, showsStage: $showsStage,
                           openCard: { if model.currentDevice == nil { addCard() } else { tab = .card } })
        case .knowledge:
            KnowledgeView(model: model, overview: overview, questions: questions, env: env)
        case .card:
            CardTabView(model: model, env: env, showsSwitcher: $showsSwitcher)
        }
    }

    private func path(_ item: MainTab) -> Binding<[Route]> {
        Binding(get: { paths[item] ?? [] }, set: { paths[item] = $0 })
    }

    /// Keeps the Live Activity in step with what the app is doing (features.md X25).
    private func followLiveActivity() {
        ActivityActions.mark = { runShortcut(.mark) }
        liveActivity.endLeftovers()
        let home = model
        let phone = env.phoneRecorder
        let jobs = TranscriptionJobs.shared
        liveActivity.follow {
            var input = ActivityPlan.Input(transcribing: jobs.running.count, summarizing: jobs.summarizing.count)
            if let phone, phone.state != .idle {
                input.recorder = .phone
                input.paused = phone.state == .paused
                input.recordedSeconds = Int(phone.elapsed)
            } else if home.status == .recording || home.status == .paused {
                input.recorder = .card
                input.paused = home.status == .paused
                input.recordedSeconds = home.recordedSeconds(at: Date())
            }
            if case .syncing(let index, let total, let fraction) = home.syncCard {
                input.syncIndex = index
                input.syncTotal = total
                input.syncFraction = fraction
            }
            return ActivityPlan.state(input, now: Date())
        }
    }

    /// Keeps the widgets' snapshot in step (features.md X35). Titles are left out while 面容 ID 锁
    /// is on (X37): a widget shows on the lock screen without unlocking 闻笺.
    private func followWidgets() {
        let home = model
        let todos = overview
        let preferences = env.preferences
        widgets.follow(library: env.library) {
            let card = home.currentDevice.map { device in
                let connected = [.idle, .recording, .paused].contains(home.status)
                return WidgetSnapshot.CardNow(name: device.name, connected: connected,
                                              battery: connected ? home.battery : nil)
            }
            return WidgetFeedController.Input(card: card, openTodos: todos.digest.openTodos.count,
                                              locked: preferences.appLockEnabled)
        }
    }

    /// Runs a command from Shortcuts or Siri like the matching tap (features.md X24).
    private func runShortcut(_ command: ShortcutCommand) {
        let phone = env.phoneRecorder
        let phoneBusy = phone.map { $0.state != .idle || $0.isSaving } ?? false
        switch command {
        case .startRecording:
            let plan = ShortcutPlan.start(card: model.status, phoneBusy: phoneBusy, phoneAvailable: phone != nil)
            switch plan {
            case .card:
                model.startTapped()
                showsStage = true
            case .phone: startPhoneRecording()
            case .showCard: showsStage = true
            case .showPhone: showsPhoneStage = true
            case .unavailable: break
            }
            model.toast = Toast(ShortcutPlan.text(plan))
        case .stopRecording:
            switch ShortcutPlan.running(card: model.status, phoneBusy: phoneBusy) {
            case .card:
                model.stopRecording()
                showsStage = true
            case .phone:
                showsPhoneStage = true
                if let phone, phone.state != .idle { Task { await phone.stop() } }
            case .none: model.toast = Toast(ShortcutPlan.nothingRecordingText)
            }
        case .mark:
            switch ShortcutPlan.running(card: model.status, phoneBusy: phoneBusy) {
            case .card:
                model.markNow()
                if model.toast == nil { model.toast = Toast("已标重点") }
            case .phone:
                model.toast = Toast(phone?.markNow() == true ? "已标重点" : "现在还不能标重点")
            case .none: model.toast = Toast(ShortcutPlan.nothingRecordingText)
            }
        case .organizeLatest:
            guard let latest = model.recordings.first else {
                model.toast = Toast(ShortcutPlan.noRecordingText)
                return
            }
            tab = .recordings
            paths[.recordings] = [.recordingOrganize(latest.id)]
        case .ask(let question):
            tab = .knowledge
            paths[.knowledge] = []
            guard questions.isConfigured else {
                questions.toast = Toast("在「设置 → AI 服务」里填上你的服务后，就能问你的录音")
                return
            }
            questions.ask(question)
        }
    }

    /// The record key: start on the card, go back to the recording page, or offer the phone.
    private func recordKeyTapped() {
        if let phone = env.phoneRecorder, phone.state != .idle || phone.isSaving {
            showsPhoneStage = true
            return
        }
        switch model.status {
        case .recording, .paused:
            showsStage = true
        case .idle:
            model.startTapped()
        case _ where model.currentDevice == nil && env.phoneRecorder != nil:
            // No card to ask about (Bluetooth off or not): the key records on the phone, as the
            // empty pages say.
            startPhoneRecording()
        default:
            offersPhone = true
        }
    }

    /// "添加录音卡" with no card: through P01 for 先不连卡 (no Bluetooth stack yet), otherwise
    /// P02 → P03 in the 录音卡 tab.
    /// Where a toast in the top stack comes from.
    private enum ToastSource { case home, overview, knowledge, card }

    private func toastArrived(_ source: ToastSource, _ id: UUID?) {
        guard id != nil else { return }
        toastCount += 1
        toastArrivals[source] = toastCount
    }

    /// The toast this tab shows: the home model's anywhere, the others only on their own tab;
    /// one with 撤销 first, then the newest. Two toasts never stand side by side.
    private var shownToast: ToastSource? {
        var visible: [ToastSource] = [.home]
        switch tab {
        case .overview: visible.append(.overview)
        case .knowledge: visible.append(.knowledge)
        case .card: visible.append(.card)
        case .recordings: break
        }
        // 撤销 first, then 去设置, then a plain message, so nothing hides an undo still open;
        // among the same kind, the newest shows.
        func rank(_ source: ToastSource) -> (Int, Int) {
            let toast = toastBinding(source).wrappedValue
            let kind = toast?.action == nil ? 0 : toast?.opensSettings == true ? 1 : 2
            return (kind, toastArrivals[source, default: 0])
        }
        return visible.filter(isShowable).max { rank($0) < rank($1) }
    }

    /// Has a toast that may show: a 录音卡 toast only while its card is still the current one
    /// (switching cards replaces the page; an error about the last card must not appear on it).
    private func isShowable(_ source: ToastSource) -> Bool {
        guard toastBinding(source).wrappedValue != nil else { return false }
        return source != .card || cardToastDevice == model.currentDevice?.id
    }

    private func toastBinding(_ source: ToastSource) -> Binding<Toast?> {
        switch source {
        case .home: $model.toast
        case .overview: $overview.toast
        case .knowledge: $questions.toast
        case .card: $cardToast
        }
    }

    private func toastUndo(_ source: ToastSource) -> (() -> Void)? {
        switch source {
        case .home: return { model.undoDelete() }
        case .overview: return { overview.undoComplete() }
        case .knowledge, .card: return nil
        }
    }

    /// Every "添加录音卡" on the tabs comes here, so none of them can leave a phone recording
    /// behind: adding the first card leaves the tabs for pairing, and with them the way back to a
    /// collapsed phone recording and its 停止.
    private func addCard() {
        if let phone = env.phoneRecorder, phone.state != .idle || phone.isSaving {
            model.toast = Toast("正在用这部手机录音，录完再添加录音卡")
            return
        }
        if env.isCardless {
            env.addFirstCard()
        } else {
            tab = .card
            paths[.card] = [.connectGuide]
        }
    }

    /// Starts the phone recorder and opens its page; no confirmation step in front (P04 removed).
    private func startPhoneRecording() {
        guard let recorder = env.phoneRecorder else { return }
        guard !startingPhone else { return }
        startingPhone = true
        // An old recording still playing would be heard by the microphone (X18).
        env.player?.stop()
        Task {
            defer { startingPhone = false }
            if await recorder.start() {
                showsPhoneStage = true
            } else if let toast = recorder.toast {
                model.toast = toast
            }
        }
    }

    private var offerTitle: String {
        switch model.status {
        case .noDevice: "还没有录音卡"
        case .connecting: "正在连接录音卡"
        case .bluetoothUnavailable: "蓝牙不可用"
        default: "录音卡还没连上"
        }
    }

    private var promptBinding: Binding<Bool> {
        Binding(get: { model.prompt != nil }, set: { if !$0 { model.prompt = nil } })
    }
}

/// Where a `Route` leads; the same in every tab.
struct RouteDestination: View {
    let route: Route
    let env: AppEnvironment
    let model: HomeModel
    @Binding var path: [Route]

    var body: some View {
        switch route {
        case .recording(let id):
            RecordingDetailView(env: env, recordingId: id) { model.offerUndo(forTrashed: $0) }
        case .recordingSummary(let id):
            RecordingDetailView(env: env, recordingId: id, initialPane: .summary) { model.offerUndo(forTrashed: $0) }
        case .recordingAt(let id, let ms):
            RecordingDetailView(env: env, recordingId: id, initialPane: .transcript, startAtMs: ms) {
                model.offerUndo(forTrashed: $0)
            }
        case .recordingPlayAt(let id, let ms):
            RecordingDetailView(env: env, recordingId: id, initialPane: .transcript, startAtMs: ms, playsAtStart: true) {
                model.offerUndo(forTrashed: $0)
            }
        case .recordingOrganize(let id):
            RecordingDetailView(env: env, recordingId: id, initialPane: .summary, organizes: true) {
                model.offerUndo(forTrashed: $0)
            }
        case .device(let id): DeviceView(env: env, deviceId: id)
        case .settings: SettingsView(diagnostics: env.diagnostics, preferences: env.preferences,
                                     speakerModels: env.speakerModels, account: env.account,
                                     autoProcessPlan: { env.autoProcessPlan() },
                                     refreshAccount: { await env.refreshAccount() },
                                     setSpotlight: { env.setSpotlight($0) },
                                     setAppLock: { await env.setAppLock($0) })
        case .trash: TrashView(env: env)
        case .assistant: AssistantSettingsView(preferences: env.preferences)
        case .corrections: CorrectionsView(env: env)
        case .summaryTemplates: SummaryTemplatesView(templates: env.summaryTemplates)
        case .iCloudSync: ICloudSyncView(env: env)
        case .voiceprints: VoiceprintsView(env: env)
        case .account:
            if let session = env.account {
                AccountView(session: session) { account, deleted in
                    AccountAI.leave(account, deleted: deleted, preferences: env.preferences, library: env.library)
                }
            }
        case .tags: TagsView(env: env)
        case .weeklyReview: WeeklyReviewView(env: env)
        case .tag(let name): TagRecordingsView(env: env, tag: name, model: model, path: $path)
        case .about: AboutView()
        case .privacy: PrivacyView()
        case .permissions: PermissionsView()
        case .connectGuide: ConnectGuideView { path.append(.pairing) }
        case .pairing: PairingView(env: env) { path.removeAll() }
        }
    }
}

/// Two tabs on each side and the red record key in the middle, in the same place on every tab
/// (#89). While recording, the key shows the recorded time and opens the recording page.
private struct BottomBar: View {
    @Binding var tab: MainTab
    @Binding var paths: [MainTab: [Route]]
    let model: HomeModel
    /// A phone recording shows its time on the key too (features.md X18).
    let phone: PhoneRecorder?
    /// The phone recorder is asking for the microphone or checking space.
    let startingPhone: Bool
    let recordTapped: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // The key sits inside the bar, centred on the tab icons: it never pokes out over the
        // page above (it covered the last row of every list, 2026-11-30 screenshots).
        HStack(alignment: .center, spacing: 0) {
            item(.overview)
            item(.recordings)
            recordKey.frame(maxWidth: .infinity)
            item(.knowledge)
            item(.card)
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 2)
        // Like the system tab bar: the bar stops growing at the largest standard size.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line).frame(height: 1) }
    }

    private func item(_ value: MainTab) -> some View {
        let selected = tab == value
        // Tapping the tab already shown goes back to its first page, as the system tab bar does.
        return Button { if selected { paths[value] = [] } else { tab = value } } label: {
            VStack(spacing: 3) {
                Image(systemName: value.symbol)
                    .font(.system(size: 20, weight: selected ? .semibold : .regular))
                    .frame(height: 26)
                // Accessibility text sizes show the icon only, as the system tab bar does;
                // a long press shows the title in the large content viewer.
                if !typeSize.isAccessibilitySize {
                    Text(value.title)
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .foregroundStyle(selected ? Theme.accent : Theme.inkMuted)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(value.title)
        .accessibilityShowsLargeContentViewer {
            Label(value.title, systemImage: value.symbol)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var phoneRecording: Bool { phone.map { $0.state != .idle } ?? false }
    private var isRecording: Bool { phoneRecording || model.status == .recording || model.status == .paused }
    private var isPaused: Bool { phoneRecording ? phone?.state == .paused : model.status == .paused }

    private func seconds(at date: Date) -> Int? {
        if phoneRecording, let phone { return Int(phone.elapsed) }
        return model.recordedSeconds(at: date)
    }

    /// What the key shows; a change between them is animated.
    private enum KeyState { case ready, busy, recording }

    private var keyState: KeyState {
        if isRecording { return .recording }
        // Starting on the phone, or storing one that stopped: the key is working, not ready.
        if startingPhone || phone?.isSaving == true { return .busy }
        return model.pendingCommand == .start || model.status == .connecting ? .busy : .ready
    }

    private var recordKey: some View {
        let busy = keyState == .busy
        return Button(action: recordTapped) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [Theme.record, Theme.recordDeep],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 54, height: 54)
                    .shadow(color: Theme.recordGlow, radius: 8, y: 3)
                if isRecording {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        Text(seconds(at: context.date).map { RecordingText.clock(seconds: $0) } ?? "")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                            .foregroundStyle(Theme.onDark.opacity(isPaused ? 0.6 : 1))
                            .padding(.horizontal, 6)
                    }
                    .frame(width: 54, height: 54)
                    .motionTransition(.pop)
                } else if busy {
                    ProgressView().tint(Theme.onDark)
                        .motionTransition(.fade)
                } else {
                    // The dot grows back out of the time when a recording ends, and shrinks
                    // into it when one starts: the same key, now in another state.
                    Circle().fill(Theme.onDark).frame(width: 18, height: 18)
                        .motionTransition(.pop)
                }
            }
            .motion(Motion.standard, value: keyState)
            .motion(Motion.standard, value: isPaused)
            .frame(minWidth: 54, minHeight: 54)
        }
        .buttonStyle(.pressable)
        .disabled(model.pendingCommand != nil && !phoneRecording)
        .accessibilityLabel(isRecording ? "正在录音，回到录音画面" : "开始录音")
    }
}

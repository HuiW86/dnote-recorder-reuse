import Account
import AIRoute
import AppLock
import AppModel
import CardLink
import CardService
import CloudSync
import CoreBluetooth
import Foundation
import Library
import LibraryCloud
import Assistant
import Observation
import os
import Player
import Spotlight
import SyncEngine
import Transcription
import UIKit

/// Composition root: the library, preferences and the one Bluetooth stack. Created in
/// `didFinishLaunching`, as state restoration requires.
@MainActor
@Observable
final class AppEnvironment {
    let preferences = Preferences()
    /// 发言人区分's models (features.md X30): fetched only from 设置, then used offline.
    let speakerModels = SpeakerModelSetup()
    /// The user's AI service, read fresh each time (features.md X11): nil until an address and
    /// a model are saved. The key comes from the Keychain.
    let assistantConfig = AssistantConfigSource.saved()

    /// The 闻笺 account (features.md K1); nil unless the build names a server (`ReviveAPIBaseURL`),
    /// so a build without one shows no account anywhere. Never needed by the card (CLAUDE.md rule 3).
    let account: AccountSession? = AccountService.session()

    /// The three AI paths for the recording page (product-spec.md §7.3b).
    func aiPaths(library: RecordingLibrary) -> AIPaths {
        AIPaths.app(preferences: preferences, library: library, assistant: assistantConfig, account: account)
    }

    /// Whether the 闻笺 account was signed in when last read (`refreshAccount`); nil in a build
    /// without a server. 录完自动整理 reads it again before each step; 设置 when it shows.
    private(set) var accountSignedIn: Bool?

    /// Reads the account's sign-in now. As on the recording page (`AIPaths.app`), consents given
    /// under another sign-in, or none, are forgotten here (§7.3b).
    func refreshAccount() async {
        guard let account else { return }
        let user = await account.user
        preferences.keepAIConsents(for: user?.id)
        accountSignedIn = user != nil
    }

    /// 录完自动整理's transcriber: the default way when it can be used now without asking
    /// (`AIRoute.automatic`). The phone only once speech recognition was allowed, so no prompt
    /// appears without a tap; the 闻笺 account only once 录完自动整理 was agreed to for it.
    func automaticTranscriber(library: RecordingLibrary) async -> (any SpeechTranscribing)? {
        await refreshAccount()
        guard let path = automaticTranscriptionPath() else { return nil }
        return aiPaths(library: library).transcriber(path)
    }

    /// 录完自动整理's way to make a summary now (`AIRoute.automatic`), by the same rule.
    func automaticSummaryWay(library: RecordingLibrary) async -> AutoSummaryWay? {
        await refreshAccount()
        switch automaticSummaryPath() {
        case .ownService?:
            return assistantConfig.current().map { AutoSummaryWay.ownService($0) }
        case .account?:
            guard let make = aiPaths(library: library).accountSummary else { return nil }
            // No scene: the server picks it by the transcript, as 生成纪要 does without one.
            return .account { recording, transcript in try await make(recording, transcript, nil) }
        case .onDevice?, nil:
            return nil
        }
    }

    /// The way 录完自动整理 transcribes a new recording now; nil when it would skip that step.
    private func automaticTranscriptionPath() -> AIPath? {
        let situation = AccountAI.situation(
            for: .transcribe, preferences: preferences,
            onDeviceSupported: OnDeviceTranscriber.isSupported() && OnDeviceTranscriber.isAuthorized,
            ownTranscription: TranscriberChoice.cloudConfig(preferences: preferences, assistant: assistantConfig) != nil,
            ownService: assistantConfig.current() != nil, accountSignedIn: accountSignedIn, hasTranscript: false)
        // A phone that had 录完自动整理 on with no way to transcribe kept skipping that step; it
        // keeps doing so until a 默认转写方式 is chosen, so the upgrade sends nothing new.
        if preferences.defaultTranscriptionPath == nil, preferences.autoTranscriptionSkippedBefore { return nil }
        return AIRoute.automatic(.transcribe, in: situation)
    }

    /// The way 录完自动整理 makes a summary now; nil when it leaves that to the recording page.
    private func automaticSummaryPath() -> AIPath? {
        let situation = AccountAI.situation(
            for: .summarize, preferences: preferences, onDeviceSupported: false, ownTranscription: false,
            ownService: assistantConfig.current() != nil, accountSignedIn: accountSignedIn, hasTranscript: true)
        return AIRoute.automatic(.summarize, in: situation)
    }

    /// The default ways use the 闻笺 account, the account is signed in, and 录完自动整理 was not
    /// agreed to for this sign-in (it was given under an earlier one, which forgets it): the
    /// account steps are skipped until the user agrees again.
    private var autoProcessNeedsAccountConsent: Bool {
        accountSignedIn == true
            && AIRoute.autoProcessNeedsConsent(transcribeDefault: preferences.defaultTranscriptionPath,
                                               summarizeDefault: preferences.defaultSummaryPath,
                                               consents: preferences.aiConsents)
    }

    /// What 录完自动整理 would do with a new recording now, by the same rules it follows, for the
    /// line under the switch (#153: it never skips a step without saying so).
    func autoProcessPlan() -> AutoProcessPlan {
        var plan = AutoProcessPlan()
        plan.needsAccountConsent = autoProcessNeedsAccountConsent
        let transcribePath = automaticTranscriptionPath()
        let transcribes: String
        if let path = transcribePath {
            transcribes = "新录音会用「\(path.title)」转文字"
        } else if preferences.defaultTranscriptionPath == .onDevice, OnDeviceTranscriber.isSupported(),
                  !OnDeviceTranscriber.isAuthorized {
            transcribes = "未开启语音识别权限，目前不会自动转文字。点上方「去设置打开语音识别」开启"
            plan.needsSpeechPermission = true
        } else if preferences.defaultTranscriptionPath == .account, accountSignedIn == false {
            transcribes = "闻笺账号未登录，目前不会自动转文字，可在录音页点「转成文字」"
        } else if preferences.defaultTranscriptionPath == .account, plan.needsAccountConsent {
            transcribes = "用闻笺账号自动整理要先确认，确认前不会自动转文字"
        } else {
            transcribes = "默认转写方式暂不可用，目前不会自动转文字，可在录音页点「转成文字」"
        }
        let summarizes: String
        if let path = automaticSummaryPath() {
            // A summary needs text: without a transcription step, only recordings that come with
            // it (imported text) get one.
            summarizes = transcribePath != nil ? "，再用「\(path.title)」生成纪要。" : "。导入的文字仍会用「\(path.title)」生成纪要。"
        } else if preferences.defaultSummaryPath == .account, accountSignedIn == false {
            summarizes = "。纪要不会自动生成：闻笺账号未登录，也可在录音页点「生成纪要」。"
        } else if preferences.defaultSummaryPath == .account, plan.needsAccountConsent {
            summarizes = "。用闻笺账号生成纪要要先确认，确认前不会自动生成。"
        } else if account != nil {
            summarizes = "。纪要不会自动生成：需选好默认纪要方式并能使用，也可在录音页点「生成纪要」。"
        } else {
            summarizes = "。纪要不会自动生成：需设好「你的 AI 服务」并选为默认纪要方式，也可在录音页点「生成纪要」。"
        }
        plan.text = transcribes + summarizes
        return plan
    }

    /// 录完自动整理 (features.md X22); nil without a library.
    private(set) var autoProcessor: AutoProcessor?
    /// 我的模板 (features.md X26): a JSON file beside the library folder, not inside the database.
    let summaryTemplates = SummaryTemplates(fileURL: SummaryTemplates.fileURL(
        in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LaunchOptions.demoLibrary ? "demo-library" : "library", isDirectory: true)))
    let library: RecordingLibrary?
    /// Set when the library could not be opened; the app cannot work without it.
    let libraryError: String?
    /// Nil until Bluetooth is started: creating the stack is what shows the permission prompt,
    /// so first use waits for "继续" on P01 (product-spec.md §3.1).
    private(set) var session: CardSession?
    /// Launch recovery ran; until it has, no card syncs (partial downloads are not trusted).
    @ObservationIgnored private var libraryRecovered = false
    /// At least one card paired from this phone; false shows the first-use flow, unless the
    /// user chose 先不连卡 (`Preferences.usesWithoutCard`).
    private(set) var hasPairedDevice: Bool
    /// The tabs' session for 先不连卡 while Bluetooth was never asked about: no CoreBluetooth
    /// behind it (`NoCardLink`), so iOS shows no prompt before P01 has explained it.
    @ObservationIgnored private var cardlessSession: CardSession?
    /// One player for the whole app, so leaving a page does not cut playback off.
    let player: RecordingPlayer?
    /// The phone's microphone, for when no card is at hand (features.md X18).
    let phoneRecorder: PhoneRecorder?
    /// Exported from P09; written by the card session (product-spec.md §8).
    let diagnostics = DiagnosticLog(
        fileURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("diagnostics.log"))

    /// Taps on the sync notification (#85); the notification center's delegate.
    let notifications = NotificationRouter()
    /// Audio files other apps handed over (features.md E2), waiting for the tabs to import them.
    var incomingAudio: [URL] = []

    #if DEBUG
    let debugLog = DebugLog()
    #endif

    /// iCloud sync (features.md X31): nil while 设置 → iCloud 同步 is off.
    @ObservationIgnored private var iCloud: ICloudLibrary?
    @ObservationIgnored private var iCloudObservation: LibraryObservation?
    @ObservationIgnored private var iCloudQueueTask: Task<Void, Never>?
    /// One line for 设置 → iCloud 同步: the last sync, or why it failed.
    var iCloudStatus: String?
    /// Moves on each time sync starts or stops, so a 「从 iCloud 下载」 begun before does not
    /// change the page after (`ICloudAudioRequest`).
    private var iCloudGeneration = 0

    /// 面容 ID 锁 (features.md X37): whether the pages are covered now. The card, syncing and
    /// recording go on underneath (CLAUDE.md rule 3).
    var lockState = AppLockState(enabled: false)
    /// 面容 ID is being asked for: the lock page's button waits.
    private(set) var unlocking = false

    /// Spotlight (features.md X36): nil while 设置 → 在系统搜索中显示 is off.
    @ObservationIgnored private var spotlight: SpotlightIndexer?
    @ObservationIgnored private var spotlightObservation: LibraryObservation?
    @ObservationIgnored private var spotlightTask: Task<Void, Never>?

    @ObservationIgnored private let log = Logger(subsystem: "revive", category: "App")
    /// Kept alive for as long as the Bluetooth stack (features.md X8).
    @ObservationIgnored private var syncNotifier: SyncNotifier?

    init() {
        do {
            // The DEBUG demo library (screenshots) lives apart from the real one.
            let folder = LaunchOptions.demoLibrary ? "demo-library" : "library"
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(folder, isDirectory: true)
            let opened = RecordingLibrary(database: try AppDatabase.onDisk(directory: root),
                                          store: try AudioStore(root: root))
            #if DEBUG
            if LaunchOptions.demoLibrary { DemoLibrary.seedIfEmpty(opened) }
            #endif
            // Here, at launch: not when the Bluetooth stack starts later (#166). A failure leaves the
            // library open and is retried before the card syncs (`startBluetooth`).
            libraryRecovered = (try? opened.recoverAfterLaunch()) != nil
            library = opened
            libraryError = nil
        } catch {
            library = nil
            libraryError = String(describing: error)
            diagnostics.add("app", "library unavailable: \(error)")
        }
        hasPairedDevice = ((try? library?.pairedDevices()) ?? []).isEmpty == false
        // Recordings deleted more than 7 days ago leave 最近删除 for good (features.md D1b).
        if let purged = try? library?.purgeTrash(trashedBefore: Date().addingTimeInterval(-Recording.trashRetention)),
           purged > 0 {
            diagnostics.add("app", "purged \(purged) recording(s) from trash")
        }
        let player = library.map { RecordingPlayer(library: $0) }
        let phoneRecorder = library.map { PhoneRecorder(library: $0) }
        // The phone recording page can be collapsed (X18): playing then would take the microphone's
        // audio session away from the recording.
        if let player, let phoneRecorder {
            player.microphoneInUse = { [weak phoneRecorder] in (phoneRecorder?.state ?? .idle) != .idle }
        }
        self.player = player
        self.phoneRecorder = phoneRecorder
        RecordingExporter.cleanUp()
        // §7.3b: a phone that had the app before keeps the ways it used, once.
        preferences.adoptEarlierAIDefaults(
            ownTranscription: TranscriberChoice.cloudConfig(preferences: preferences, assistant: assistantConfig) != nil,
            ownService: assistantConfig.current() != nil)
        if let library {
            let processor = AutoProcessor(library: library, preferences: preferences,
                                          transcriberSource: { [unowned self] in await self.automaticTranscriber(library: library) },
                                          assistant: assistantConfig,
                                          summaryWay: { [unowned self] in await self.automaticSummaryWay(library: library) },
                                          diagnostics: diagnostics, templates: summaryTemplates)
            processor.start()
            autoProcessor = processor
        }
        // The 设置 line under 录完自动整理 reads the sign-in from here (`autoProcessPlan`).
        Task { await refreshAccount() }
        startICloudSync()
        startSpotlight()
        lockState = AppLockState(enabled: preferences.appLockEnabled)
    }

    // MARK: 面容 ID 锁 (features.md X37)

    func appLeft() { lockState.left(at: Date()) }

    func appReturned() {
        lockState.returned(at: Date(), enabled: preferences.appLockEnabled, grace: preferences.appLockGrace)
        if lockState.isLocked { Task { await unlockApp() } }
    }

    /// Asks for 面容 ID (or the passcode); the pages open once verified. One request at a time.
    func unlockApp() async {
        guard lockState.isLocked, !unlocking else { return }
        unlocking = true
        defer { unlocking = false }
        if await DeviceOwnerCheck.verify(reason: "解锁闻笺，查看录音") { lockState.unlock() }
    }

    /// 设置 → 面容 ID 锁. Both ways ask for the owner first, so someone holding an unlocked phone
    /// cannot turn it off. Spotlight follows: names only while the lock is on.
    func setAppLock(_ on: Bool) async {
        guard on != preferences.appLockEnabled else { return }
        let reason = on ? "打开面容 ID 锁" : "关闭面容 ID 锁"
        guard await DeviceOwnerCheck.verify(reason: reason) else { return }
        preferences.appLockEnabled = on
        if !on { lockState.turnedOff() }
        if preferences.spotlightEnabled { refreshSpotlight() }
    }

    // MARK: Spotlight (features.md X36)

    /// Keeps the system index in step with the library while 在系统搜索中显示 is on: a moment
    /// after each change, only what changed is written again.
    func startSpotlight() {
        guard preferences.spotlightEnabled, spotlight == nil, let library, !LaunchOptions.demoLibrary else { return }
        let state = library.store.root.appendingPathComponent("spotlight.json")
        spotlight = SpotlightIndexer(stateURL: state)
        spotlightObservation = library.observeRecordingList(onError: { _ in }, onChange: { [weak self] _ in
            self?.refreshSpotlight()
        })
    }

    func refreshSpotlight() {
        guard let spotlight, let library else { return }
        let previous = spotlightTask
        previous?.cancel()
        spotlightTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            // One update at a time: the one before finishes first.
            await previous?.value
            let titlesOnly = self?.preferences.appLockEnabled ?? true
            let result = await Task.detached { () -> Error? in
                do {
                    let snapshot = try library.snapshotForSync()
                    let feed = SpotlightFeed.recordings(snapshot.recordings, transcripts: snapshot.transcripts,
                                                        summaries: snapshot.summaries, titlesOnly: titlesOnly)
                    try await spotlight.update(feed)
                    return nil
                } catch {
                    return error
                }
            }.value
            if let result { self?.diagnostics.add("spotlight", "update failed: \(result)") }
        }
    }

    /// 设置 → 在系统搜索中显示. Off empties the index.
    func setSpotlight(_ on: Bool) {
        preferences.spotlightEnabled = on
        if on {
            startSpotlight()
            refreshSpotlight()
            return
        }
        spotlightObservation?.cancel()
        spotlightObservation = nil
        let running = spotlightTask
        running?.cancel()
        spotlightTask = nil
        let indexer = spotlight ?? library.map { SpotlightIndexer(stateURL: $0.store.root.appendingPathComponent("spotlight.json")) }
        spotlight = nil
        guard let indexer else { return }
        Task { [weak self] in
            // An update already writing finishes first, so nothing is added back after clearing.
            await running?.value
            do {
                try await indexer.removeAll()
            } catch {
                self?.diagnostics.add("spotlight", "clear failed: \(error)")
            }
        }
    }

    // MARK: iCloud sync (features.md X31, ADR-017)

    /// Starts iCloud sync when 设置 has it on. Never in the way of the card: a failure here only
    /// leaves sync off and says why.
    func startICloudSync() {
        guard preferences.iCloudSyncEnabled, iCloud == nil, let library else { return }
        do {
            let state = try CloudState(path: library.store.root.appendingPathComponent("cloud.sqlite").path)
            let audioKey = Preferences.iCloudAudioKey
            let cloud = ICloudLibrary(sync: LibraryCloudSync(library: library, state: state), settings: {
                CloudSyncSettings(enabled: true, uploadsAudio: UserDefaults.standard.object(forKey: audioKey) as? Bool ?? true)
            })
            iCloud = cloud
            iCloudGeneration += 1
            // Off the main actor: the first pass reads the whole library.
            Task.detached { [weak self] in
                do {
                    try cloud.start()
                } catch {
                    await self?.iCloudFailed("start", error)
                }
            }
            // Pushes from iCloud wake the app to fetch what another device sent (CKSyncEngine).
            UIApplication.shared.registerForRemoteNotifications()
            // Library changes go up a moment later, gathered.
            iCloudObservation = library.observeRecordingList(onError: { _ in }, onChange: { [weak self] _ in
                self?.queueICloudChanges()
            })
            iCloudStatus = nil
        } catch {
            diagnostics.add("icloud", "start failed: \(error)")
            iCloudStatus = "iCloud 同步没能启动：\(error.localizedDescription)"
        }
    }

    private func queueICloudChanges() {
        iCloudQueueTask?.cancel()
        iCloudQueueTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let cloud = self?.iCloud else { return }
            await Task.detached {
                do {
                    try cloud.queueLocalChanges()
                } catch {
                    await self?.iCloudFailed("queue", error)
                }
            }.value
        }
    }

    private func iCloudFailed(_ step: String, _ error: Error) {
        diagnostics.add("icloud", "\(step) failed: \(error)")
        iCloudStatus = "iCloud 同步出错：\(error.localizedDescription)"
    }

    func setICloudSync(_ on: Bool) {
        preferences.iCloudSyncEnabled = on
        if on { startICloudSync() }
    }

    func syncICloudNow() async {
        guard let iCloud else { return }
        do {
            try await iCloud.syncNow()
            iCloudStatus = "已同步 \(Date().formatted(date: .omitted, time: .shortened))"
        } catch {
            diagnostics.add("icloud", "sync failed: \(error)")
            iCloudStatus = "同步没有完成：\(error.localizedDescription)"
        }
    }

    /// The session 「从 iCloud 下载」 may run in now; nil while sync is off.
    var iCloudAudioSession: Int? {
        preferences.iCloudSyncEnabled && iCloud != nil ? iCloudGeneration : nil
    }

    /// Downloads one recording's audio that is still on another device (features.md X31, ADR-017
    /// decision 6); nil when sync is off. Only the recording page asks, on the user's tap.
    func fetchICloudAudio(recordingId: UUID) async -> AudioFetchResult? {
        guard let iCloud, preferences.iCloudSyncEnabled else { return nil }
        let result = await iCloud.fetchAudio(recordingId: recordingId)
        if case .failed(let reason) = result { diagnostics.add("icloud", "audio fetch failed: \(reason)") }
        return result
    }

    /// Turns sync off. The library keeps every recording; with `deleteFromICloud` the copies in
    /// iCloud go too.
    func stopICloudSync(deleteFromICloud: Bool) async {
        preferences.iCloudSyncEnabled = false
        iCloudObservation?.cancel()
        iCloudObservation = nil
        iCloudQueueTask?.cancel()
        guard let cloud = iCloud else { return }
        iCloud = nil
        iCloudGeneration += 1
        do {
            try await cloud.stop(deleteFromICloud: deleteFromICloud)
            iCloudStatus = nil
        } catch {
            diagnostics.add("icloud", "stop failed: \(error)")
            iCloudStatus = deleteFromICloud ? "已关闭，但 iCloud 里的副本没能删掉：\(error.localizedDescription)" : nil
        }
    }

    /// Creates the Bluetooth stack once and returns it.
    @discardableResult
    func startBluetooth() -> CardSession? {
        if let session { return session }
        guard let library else { return nil }
        if !libraryRecovered { libraryRecovered = (try? library.recoverAfterLaunch()) != nil }
        guard libraryRecovered else {
            diagnostics.add("app", "library recovery failed; card not started")
            return nil
        }
        var link: any CardLink
        #if DEBUG
        if LaunchOptions.demoLibrary {
            link = NoCardLink()
        } else {
            let bluetooth = BluetoothCardLink()
            bluetooth.onRestore = { [debugLog] in debugLog.add($0) }
            link = TappedLink(bluetooth, log: debugLog)
        }
        #else
        link = BluetoothCardLink()
        #endif
        do {
            // The build lets SyncEngine retry, once per build, files an older build could not decrypt (#59).
            let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
            session = try CardSession(link: link, bondStore: KeychainBondStore(), library: library,
                                      syncOptions: SyncEngine.Options(appBuild: build), diagnostics: diagnostics)
            session?.deleteAfterSync = { [preferences] in preferences.deleteAfterSync(for: $0) }
            if let engine = session?.syncEngine {
                syncNotifier = SyncNotifier(engine: engine, library: library, preferences: preferences)
            }
        } catch {
            log.error("card session unavailable: \(String(describing: error), privacy: .public)")
        }
        return session
    }

    /// The session the tabs run on. The real Bluetooth stack whenever it exists, a card is
    /// paired, or iOS has already answered about Bluetooth (starting it then shows no prompt);
    /// otherwise, for 先不连卡, a session over `NoCardLink`.
    func mainSession() -> CardSession? {
        if BluetoothStart.realStackForTabs(stackExists: session != nil, hasPairedCard: hasPairedDevice,
                                           authorization: Self.bluetoothAuthorization) {
            return startBluetooth()
        }
        if let cardlessSession { return cardlessSession }
        guard let library else { return nil }
        cardlessSession = try? CardSession(link: NoCardLink(), bondStore: KeychainBondStore(), library: library,
                                           diagnostics: diagnostics)
        return cardlessSession
    }

    /// The tabs run without a Bluetooth stack (先不连卡); adding a card then goes through P01.
    var isCardless: Bool { session == nil }

    /// "添加录音卡" while `isCardless`: back to the first-use flow, where P01 says what Bluetooth
    /// is for before iOS asks (product-spec.md §3.1). Its own "先不连卡" comes back here.
    func addFirstCard() {
        diagnostics.add("app", "add first card from 先不连卡")
        preferences.usesWithoutCard = false
    }

    /// Re-reads whether any card is paired, after pairing or unpairing.
    func refreshDevices() {
        session?.refreshDevices()
        hasPairedDevice = ((try? library?.pairedDevices()) ?? []).isEmpty == false
        // Paired now: unpairing the last card goes back to P01 as for everyone else (§2.1), and
        // P01 offers 先不连卡 again.
        if hasPairedDevice { preferences.usesWithoutCard = false }
    }

    static var bluetoothAuthorization: BluetoothAuthorization {
        switch CBManager.authorization {
        case .allowedAlways: .allowed
        case .notDetermined: .notDetermined
        default: .denied
        }
    }
}

/// Where the account lives: the server named in Info.plist (`ReviveAPIBaseURL`, from
/// project.yml), the refresh token in the Keychain.
enum AccountService {
    static func session(bundle: Bundle = .main) -> AccountSession? {
        guard let text = bundle.object(forInfoDictionaryKey: "ReviveAPIBaseURL") as? String,
              let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
              url.scheme == "https", url.host != nil else { return nil }
        return AccountSession(client: AccountClient(baseURL: url), store: KeychainSessionStore())
    }
}

/// What 录完自动整理 would do with a new recording now, for the 设置 line under its switch (#153).
struct AutoProcessPlan {
    var text = ""
    /// The phone is the 默认转写方式 and speech recognition was not allowed: 「去设置」 shows.
    var needsSpeechPermission = false
    /// The account would be used and 录完自动整理 was not agreed to for this sign-in: a button to
    /// agree shows (§7.3b).
    var needsAccountConsent = false
}

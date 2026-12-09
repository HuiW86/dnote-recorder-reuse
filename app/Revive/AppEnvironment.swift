import Account
import AIRoute
import AppModel
import CardLink
import CardService
import CoreBluetooth
import Foundation
import Library
import Assistant
import Observation
import os
import Player
import SyncEngine
import Transcription

/// Composition root: the library, preferences and the one Bluetooth stack. Created in
/// `didFinishLaunching`, as state restoration requires.
@MainActor
@Observable
final class AppEnvironment {
    let preferences = Preferences()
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

    /// 录完自动整理's transcriber: the default way when it can be used now without asking
    /// (`AIRoute.automatic`). The phone only once speech recognition was allowed, so no prompt
    /// appears without a tap; the 闻笺 account is left for the page.
    func automaticTranscriber(library: RecordingLibrary) -> (any SpeechTranscribing)? {
        guard let path = automaticTranscriptionPath() else { return nil }
        return aiPaths(library: library).transcriber(path)
    }

    /// The way 录完自动整理 transcribes a new recording now; nil when it would skip that step.
    private func automaticTranscriptionPath() -> AIPath? {
        let situation = AccountAI.situation(
            for: .transcribe, preferences: preferences,
            onDeviceSupported: OnDeviceTranscriber.isSupported() && OnDeviceTranscriber.isAuthorized,
            ownTranscription: TranscriberChoice.cloudConfig(preferences: preferences, assistant: assistantConfig) != nil,
            ownService: assistantConfig.current() != nil, accountSignedIn: nil, hasTranscript: false)
        // A phone that had 录完自动整理 on with no way to transcribe kept skipping that step; it
        // keeps doing so until a 默认转写方式 is chosen, so the upgrade sends nothing new.
        if preferences.defaultTranscriptionPath == nil, preferences.autoTranscriptionSkippedBefore { return nil }
        return AIRoute.automatic(.transcribe, in: situation)
    }

    /// What 录完自动整理 would do with a new recording now, by the same rules it follows, for the
    /// line under the switch (#153: it never skips a step without saying so).
    func autoProcessPlan() -> (text: String, needsSpeechPermission: Bool) {
        var needsPermission = false
        let transcribes: String
        if let path = automaticTranscriptionPath() {
            transcribes = "新录音会用「\(path.title)」转文字"
        } else if preferences.defaultTranscriptionPath == .onDevice, OnDeviceTranscriber.isSupported(),
                  !OnDeviceTranscriber.isAuthorized {
            transcribes = "未开启语音识别权限，目前不会自动转文字。点上方「去设置打开语音识别」开启"
            needsPermission = true
        } else {
            transcribes = "默认转写方式暂不可用，目前不会自动转文字，可在录音页点「转成文字」"
        }
        let canSummarize = AutoProcessor.summarizes(preferences: preferences, assistant: assistantConfig)
        let summarizes: String
        if canSummarize, automaticTranscriptionPath() != nil {
            summarizes = "，再用「你的 AI 服务」生成纪要。"
        } else if canSummarize {
            // A summary needs text: only recordings that come with it (imported text) get one.
            summarizes = "。导入的文字仍会用「你的 AI 服务」生成纪要。"
        } else {
            summarizes = "。纪要不会自动生成：需设好「你的 AI 服务」并选为默认纪要方式，也可在录音页点「生成纪要」。"
        }
        return (transcribes + summarizes, needsPermission)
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
                                          transcriberSource: { [unowned self] in self.automaticTranscriber(library: library) },
                                          assistant: assistantConfig, diagnostics: diagnostics,
                                          templates: summaryTemplates)
            processor.start()
            autoProcessor = processor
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

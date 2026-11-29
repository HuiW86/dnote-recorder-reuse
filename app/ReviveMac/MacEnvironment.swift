import AppModel
import CardLink
import Foundation
import Library
import Observation
import Player
import SyncEngine
import Transcription

/// Composition root of the Mac app: the library on this Mac and one player.
@MainActor
@Observable
final class MacEnvironment {
    let preferences = Preferences()
    /// The user's AI service (features.md X11), shared with the iPhone's code; nil until saved.
    let assistantConfig = AssistantConfigSource.saved()
    let library: RecordingLibrary?
    let libraryError: String?
    let player: RecordingPlayer?
    let browser: LibraryBrowserModel?
    /// The card this Mac copies (#165); nil until the user connects one, so the Bluetooth
    /// prompt only appears after 连接录音卡. Once a card is remembered it starts at launch.
    private(set) var cards: CardCopyModel?
    /// Launch recovery ran (`recoverAfterLaunch`); until it has, no card syncs: partial
    /// downloads from before a crash are not trusted.
    @ObservationIgnored private var libraryRecovered = false
    #if DEBUG
    /// Frames to and from the card, redacted, in ~/Documents/card-debug.log (Mac evidence, #165).
    let debugLog = DebugLog()
    #endif

    init() {
        do {
            // Not sandboxed (ADR-011, distribution D): Application Support is shared by all apps,
            // so the library lives in a folder named after the bundle.
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.huiw86.revive.mac", isDirectory: true)
                .appendingPathComponent("library", isDirectory: true)
            let opened = RecordingLibrary(database: try AppDatabase.onDisk(directory: root),
                                          store: try AudioStore(root: root))
            // Here, at launch: not when 连接录音卡 starts the card later (#166). The revive command
            // may hold the database for a moment, so a failure leaves the library open and is
            // retried before the card syncs (`startCards`).
            libraryRecovered = (try? opened.recoverAfterLaunch(removesOrphans: false)) != nil
            library = opened
            libraryError = nil
            player = RecordingPlayer(library: opened)
            browser = LibraryBrowserModel(library: opened)
        } catch {
            library = nil
            libraryError = String(describing: error)
            player = nil
            browser = nil
        }
    }

    /// Starts Bluetooth and the card model; asks for Bluetooth the first time.
    @discardableResult
    func startCards() -> CardCopyModel? {
        if let cards { return cards }
        guard let library else { return nil }
        if !libraryRecovered { libraryRecovered = (try? library.recoverAfterLaunch(removesOrphans: false)) != nil }
        guard libraryRecovered else { return nil }
        #if DEBUG
        let link: any CardLink = TappedLink(BluetoothCardLink(), log: debugLog)
        #else
        let link: any CardLink = BluetoothCardLink()
        #endif
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String
        cards = try? CardCopyModel(link: link, library: library, preferences: preferences,
                                   syncOptions: SyncEngine.Options(appBuild: build))
        return cards
    }

    /// At launch: a card connected before is waited for without asking again.
    func startCardsIfRemembered() {
        guard preferences.currentDeviceId != nil else { return }
        startCards()
    }

    /// 本机转写 when it is on, else the user's service with a transcription model, else nil.
    func transcriber(library: RecordingLibrary) -> (any SpeechTranscribing)? {
        TranscriberChoice.current(preferences: preferences, library: library, assistant: assistantConfig)
    }
}

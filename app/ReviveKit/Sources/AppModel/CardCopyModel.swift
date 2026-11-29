import CardLink
import CardProtocol
import CardService
import Foundation
import Library
import Observation
import SyncEngine

/// The Mac's card (#165): finds a card nearby and copies its recordings into this library
/// without taking the card over. The card stays bonded to its iPhone, so this model never
/// pairs (`0xA0`, `0xA2`), never starts or stops a recording (the card refuses either from an
/// unbonded device, #38) and never deletes (`SyncEngine.Options.downloadsOnly`): only the
/// device that owns the card deletes from it. Connecting reads `0x80` and sets the card's clock,
/// as on the iPhone.
@MainActor
@Observable
public final class CardCopyModel {
    public let service: CardService
    public let engine: SyncEngine
    @ObservationIgnored private let library: RecordingLibrary
    @ObservationIgnored private let preferences: Preferences

    public private(set) var linkState: LinkState
    /// Cards seen by the current scan.
    public private(set) var candidates: [CardCandidate] = []
    public private(set) var isScanning = false
    /// The card this Mac copies, once it has been connected once; remembered across launches.
    public private(set) var card: Device?
    /// On the link and named by its first `0x80`: syncing may run.
    public private(set) var isConnected = false
    public private(set) var info: DeviceInfo?
    /// Firmware outside the verified table (CLAUDE.md rule 7): said on screen, never a block.
    public private(set) var unverifiedFirmware: String?
    /// The last connect that failed, in words for the screen; nil once a connect succeeds.
    public private(set) var errorText: String?
    /// The user chose 断开: no automatic connect until they connect again.
    public private(set) var userDisconnected = false
    /// The card the connect sheet is connecting to, until it answers or the user cancels.
    public private(set) var choosing: UUID?

    public init(link: any CardLink, library: RecordingLibrary, preferences: Preferences,
                timing: CardService.Timing = CardService.Timing(),
                syncOptions: SyncEngine.Options = SyncEngine.Options()) throws {
        // No bond is ever read or written here, so nothing reaches the Keychain.
        service = CardService(link: link, bondStore: InMemoryBondStore(), timing: timing)
        var options = syncOptions
        options.downloadsOnly = true
        options.deleteAfterSync = false
        engine = try SyncEngine(source: CardSyncSource(service), library: library, options: options)
        self.library = library
        self.preferences = preferences
        linkState = link.state
        card = preferences.currentDeviceId.flatMap { try? library.device(id: $0) }
        // Each pass stamps the card's row (battery, space, peripheral): keep it, and remember it.
        engine.onDeviceSaved = { [weak self] device in
            // A connect the user cancelled must not become the card opened at next launch.
            guard let self, !self.userDisconnected else { return }
            self.card = device
            self.preferences.currentDeviceId = device.id
        }
        let events = service.events
        Task { [weak self] in
            for await event in events { self?.handle(event) }
        }
    }

    /// Bluetooth itself is unusable (off, no permission, unsupported); nil when it is on.
    public var bluetoothProblem: CardServiceError? {
        switch linkState {
        case .poweredOff: .bluetoothOff
        case .unauthorized: .bluetoothUnauthorized
        case .unsupported: .bluetoothUnsupported
        default: nil
        }
    }

    /// One line for the window (product-spec.md P05's sync line, worded for a Mac that only
    /// copies): what the card is doing and what to do next.
    public var statusText: String {
        if let problem = bluetoothProblem { return problem.userText ?? "蓝牙暂时不可用" }
        guard isConnected else {
            if card == nil { return "还没有连接录音卡" }
            if userDisconnected { return "已断开" }
            if linkState == .connecting {
                return "等录音卡出现：按一下卡上的录音键唤醒它。iPhone 连着这张卡时，Mac 连不上，先在 iPhone 上断开"
            }
            return errorText ?? "没有连上"
        }
        switch engine.status {
        case .syncing:
            if let progress = engine.progress { return "正在同步第 \(progress.index) / \(progress.total) 条" }
            return "正在同步"
        case .waitingForRecording:
            return "录音卡正在录音，录完再同步"
        case .stopped:
            return "同步没有完成，点「立即同步」再试"
        case .idle:
            if engine.isRunning { return "正在查看卡上的录音" }
            let failures = engine.failures
            if failures.retryable > 0 {
                return failures.autoRetrying > 0
                    ? "\(failures.retryable) 条没同步成功，稍后自动重试"
                    : "\(failures.retryable) 条没同步成功，点「立即同步」再试"
            }
            if failures.undecryptable > 0 { return "\(failures.undecryptable) 条录音无法解密，已保留在卡上" }
            return "卡上的录音都已同步到这台 Mac"
        }
    }

    public func startScan() {
        candidates = []
        isScanning = true
        service.startScan()
    }

    public func stopScan() {
        isScanning = false
        service.stopScan()
    }

    /// Connects to a card from the scan; it becomes the card this Mac copies once it answers.
    public func connect(_ candidate: CardCandidate) async {
        stopScan()
        userDisconnected = false
        errorText = nil
        // 换一张卡: drop the card on the link (or the pending connect) first.
        if linkState == .connected || linkState == .connecting { service.disconnect() }
        choosing = candidate.id
        do {
            try await service.connect(candidate.id)
        } catch {
            // A cancelled connect fails too; say nothing about it.
            if choosing == candidate.id {
                choosing = nil
                errorText = Self.text(for: error)
            }
        }
    }

    /// 取消 in the connect sheet: the connect it started stops, and if the card has already
    /// answered, nothing is copied from it and it is not remembered.
    public func cancelConnect() {
        guard choosing != nil else { return }
        choosing = nil
        userDisconnected = true
        service.disconnect()
    }

    /// Waits for the remembered card and connects when it shows up (at launch, after Bluetooth is
    /// ready, after the link dropped). Nothing to do without a card, after 断开, or while a card
    /// is on the link or pending.
    /// `afterUserChoice`: the user asked (连接), which also ends a 断开.
    public func connectRememberedCard(afterUserChoice: Bool = false) {
        if afterUserChoice { userDisconnected = false }
        guard !userDisconnected, let id = card?.peripheralId.flatMap(UUID.init) else { return }
        // After a drop (`.lost`) the link has registered the pending connect itself.
        guard linkState == .idle || linkState == .disconnected(.requested) else { return }
        do { try service.connectWhenSeen(id) } catch { errorText = Self.text(for: error) }
    }

    /// 断开: drops the link and stops waiting for the card.
    public func disconnect() {
        userDisconnected = true
        service.disconnect()
    }

    /// 立即同步.
    public func syncNow() {
        guard isConnected else { return }
        engine.requestSync(.manual)
    }

    private static func text(for error: Error) -> String {
        (error as? CardServiceError)?.userText ?? "连不上这张录音卡，请重试"
    }

    private func handle(_ event: CardEvent) {
        switch event {
        case .discovered(let found):
            let candidate = CardCandidate(found)
            if let i = candidates.firstIndex(where: { $0.id == candidate.id }) {
                candidates[i] = candidate
            } else {
                candidates.append(candidate)
            }
        case .stateChanged(let state):
            linkState = state
            if state != .connected { isConnected = false }
            if state == .idle { connectRememberedCard() }
        case .disconnected(let reason):
            linkState = .disconnected(reason)
            isConnected = false
        case .deviceInfo(let newInfo):
            info = newInfo
            // The first 0x80 after connecting names the card: only then may a pass run, as on
            // the iPhone (CardSession.identify).
            if !isConnected, linkState == .connected {
                guard !userDisconnected else { return }  // cancelled while the card was answering
                choosing = nil
                isConnected = true
                errorText = nil
                engine.requestSync(.connection)
            }
        case .firmwareUnverified(let version):
            unverifiedFirmware = version
        case .recordingStopped:
            // A recording made with the card button: copy it once the card has closed the file.
            if isConnected { engine.handle(event) }
        case .recordingStarted:
            break
        }
    }
}

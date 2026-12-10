import Foundation

/// What a Shortcuts action, Siri or the Action button asked for (features.md X24). The intents
/// open the app and hand one of these to the main screen, which runs it like a tap. None of
/// them touches the network on its own: 开始录音, 停止录音 and 标重点 are device and library
/// actions (CLAUDE.md rule 3); 整理 and 提问 follow the same paths as their buttons.
public enum ShortcutCommand: Equatable, Sendable {
    case startRecording
    case stopRecording
    case mark
    case organizeLatest
    case ask(String)

    /// `wenjian://record`, which the Control Center button opens (features.md X24, iOS 18).
    public init?(url: URL) {
        guard url.scheme?.lowercased() == "wenjian", url.host?.lowercased() == "record" else { return nil }
        self = .startRecording
    }
}

/// Which recorder a shortcut acts on, decided from what is running now. Kept apart from the
/// views so the choice is tested (T-M2-63).
public enum ShortcutPlan {
    public enum Start: Equatable, Sendable {
        /// The card is connected and idle: it records.
        case card
        /// No connected card: the phone records (features.md X18).
        case phone
        /// Already recording on the card or the phone: its page opens, nothing new starts.
        case showCard, showPhone
        /// No card and no phone recorder (library unavailable).
        case unavailable
    }

    public enum Running: Equatable, Sendable {
        case card, phone, none
    }

    public static func start(card: DeviceStatus, phoneBusy: Bool, phoneAvailable: Bool) -> Start {
        if phoneBusy { return .showPhone }
        switch card {
        case .recording, .paused: return .showCard
        case .idle: return .card
        default: return phoneAvailable ? .phone : .unavailable
        }
    }

    /// The recording that 停止录音 and 标重点 apply to.
    public static func running(card: DeviceStatus, phoneBusy: Bool) -> Running {
        if phoneBusy { return .phone }
        return card == .recording || card == .paused ? .card : .none
    }

    /// The one line that says what 开始录音 did.
    public static func text(_ start: Start) -> String {
        switch start {
        case .card: "录音卡开始录音"
        case .phone: "录音卡没有连上，用手机开始录音"
        case .showCard: "录音卡已经在录音"
        case .showPhone: "手机已经在录音"
        case .unavailable: "现在不能录音"
        }
    }

    public static let nothingRecordingText = "现在没有在录音"
    public static let noRecordingText = "还没有录音可以整理"
    public static let alreadySummarizedText = "这一条已经有纪要了"
}

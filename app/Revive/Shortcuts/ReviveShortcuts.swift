// Shortcuts, Siri and the Action button (features.md X24). Every action opens 闻笺 and hands
// its command to the main screen, which runs it like the matching tap: recording, marking and
// stopping stay on the device (CLAUDE.md rule 3), and 整理 asks on the recording's page
// whatever its button would ask (§7.3b), so nothing is uploaded in the background.

import AppIntents
import AppModel
import Observation

/// Commands from intents waiting for the main screen. The intents run in the app's own process.
@MainActor
@Observable
final class ShortcutInbox {
    static let shared = ShortcutInbox()
    var pending: ShortcutCommand?

    func send(_ command: ShortcutCommand) { pending = command }
}

struct StartRecordingIntent: AppIntent {
    static var title: LocalizedStringResource { "开始录音" }
    static var description: IntentDescription { IntentDescription("录音卡连着时让卡录，没连上时用手机录。") }
    static var openAppWhenRun: Bool { true }

    @MainActor func perform() async throws -> some IntentResult {
        ShortcutInbox.shared.send(.startRecording)
        return .result()
    }
}

struct StopRecordingIntent: AppIntent {
    static var title: LocalizedStringResource { "停止录音" }
    static var description: IntentDescription { IntentDescription("停止录音卡或手机正在进行的录音。") }
    static var openAppWhenRun: Bool { true }

    @MainActor func perform() async throws -> some IntentResult {
        ShortcutInbox.shared.send(.stopRecording)
        return .result()
    }
}

struct MarkIntent: AppIntent {
    static var title: LocalizedStringResource { "标一个重点" }
    static var description: IntentDescription { IntentDescription("在正在进行的录音里标下这一刻。") }
    static var openAppWhenRun: Bool { true }

    @MainActor func perform() async throws -> some IntentResult {
        ShortcutInbox.shared.send(.mark)
        return .result()
    }
}

struct OrganizeLatestIntent: AppIntent {
    static var title: LocalizedStringResource { "整理最新一条" }
    static var description: IntentDescription {
        IntentDescription("把最新的一条录音转成文字并生成纪要；需要你确认的，会在闻笺里问你。")
    }
    static var openAppWhenRun: Bool { true }

    @MainActor func perform() async throws -> some IntentResult {
        ShortcutInbox.shared.send(.organizeLatest)
        return .result()
    }
}

struct AskRecordingsIntent: AppIntent {
    static var title: LocalizedStringResource { "问我的录音" }
    static var description: IntentDescription { IntentDescription("在知识库里用你的录音回答一个问题。") }
    static var openAppWhenRun: Bool { true }

    @Parameter(title: "问题", requestValueDialog: "想问什么？")
    var question: String

    @MainActor func perform() async throws -> some IntentResult {
        ShortcutInbox.shared.send(.ask(question))
        return .result()
    }
}

/// Ready in Shortcuts and Siri without setup; 开始录音 also goes on the Action button.
struct ReviveShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartRecordingIntent(),
                    phrases: ["用\(.applicationName)开始录音", "\(.applicationName)开始录音", "\(.applicationName)录音"],
                    shortTitle: "开始录音", systemImageName: "record.circle")
        AppShortcut(intent: StopRecordingIntent(),
                    phrases: ["\(.applicationName)停止录音", "用\(.applicationName)停止录音"],
                    shortTitle: "停止录音", systemImageName: "stop.circle")
        AppShortcut(intent: MarkIntent(),
                    phrases: ["\(.applicationName)标重点", "用\(.applicationName)标一个重点"],
                    shortTitle: "标重点", systemImageName: "flag")
        AppShortcut(intent: OrganizeLatestIntent(),
                    phrases: ["\(.applicationName)整理最新一条", "用\(.applicationName)整理最新录音"],
                    shortTitle: "整理最新一条", systemImageName: "text.badge.star")
        AppShortcut(intent: AskRecordingsIntent(),
                    phrases: ["问\(.applicationName)", "用\(.applicationName)问我的录音"],
                    shortTitle: "问我的录音", systemImageName: "questionmark.bubble")
    }
}

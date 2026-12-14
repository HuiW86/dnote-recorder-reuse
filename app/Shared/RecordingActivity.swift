// Compiled into both the app and the widget extension (features.md X25).

import ActivityKit
import AppIntents
import LiveStatus

/// One Live Activity at a time: recording, syncing, transcribing or summarizing.
struct RecordingActivityAttributes: ActivityAttributes {
    typealias ContentState = LiveActivityState
}

/// What the activity's buttons do, set by the app at launch. The widget extension never runs
/// them: a `LiveActivityIntent` is performed in the app's process.
@MainActor
enum ActivityActions {
    static var mark: (@MainActor () -> Void)?
}

/// 「标重点」 on the lock screen and in the Dynamic Island.
struct MarkFromActivityIntent: LiveActivityIntent {
    static var title: LocalizedStringResource { "标重点" }
    static var isDiscoverable: Bool { false }

    @MainActor func perform() async throws -> some IntentResult {
        ActivityActions.mark?()
        return .result()
    }
}

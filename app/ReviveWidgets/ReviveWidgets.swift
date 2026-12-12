// The widget extension: the Live Activity (features.md X25), from iOS 18 the Control Center
// button for 开始录音 (features.md X24), and the home-screen and lock-screen widgets (X35,
// LibraryWidgets.swift). Nothing here uses the network.

import AppIntents
import LiveStatus
import SwiftUI
import WidgetKit

@main
struct ReviveWidgets: WidgetBundle {
    var body: some Widget {
        RecordingLiveActivity()
        LibraryWidget()
        LockScreenRecordWidget()
        LockScreenLatestWidget()
        if #available(iOS 18.0, *) {
            StartRecordingControl()
        }
    }
}

private let accent = Color(red: 0xD7 / 255, green: 0x26 / 255, blue: 0x1E / 255)

struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            LockScreenActivity(state: context.state)
                .padding(16)
                .activityBackgroundTint(nil)
        } dynamicIsland: { context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(state.source.isEmpty ? "闻笺" : state.source, systemImage: activitySymbol(state))
                        .font(.subheadline)
                        .foregroundStyle(activityTint(state))
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Figure(state: state).font(.title3.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Text(state.line).font(.subheadline).lineLimit(1)
                        Spacer()
                        if state.canMark { MarkButton() }
                    }
                }
            } compactLeading: {
                Image(systemName: activitySymbol(state)).foregroundStyle(activityTint(state))
            } compactTrailing: {
                Figure(state: state).font(.caption.monospacedDigit()).frame(maxWidth: 52)
            } minimal: {
                Image(systemName: activitySymbol(state)).foregroundStyle(activityTint(state))
            }
        }
    }
}

/// The timer while recording, the seconds while paused, the percentage while syncing.
private struct Figure: View {
    let state: LiveActivityState

    var body: some View {
        if let start = state.timerStart, state.phase == .recording {
            Text(start, style: .timer).multilineTextAlignment(.trailing)
        } else if let seconds = state.elapsedSeconds {
            Text(String(format: "%d:%02d", seconds / 60, seconds % 60))
        } else if let progress = state.progress {
            Text("\(Int((progress * 100).rounded()))%")
        } else if state.phase == .finished {
            Image(systemName: "checkmark")
        } else {
            ProgressView().progressViewStyle(.circular)
        }
    }
}

private struct MarkButton: View {
    var body: some View {
        Button(intent: MarkFromActivityIntent()) {
            Label("标重点", systemImage: "flag.fill")
        }
        .tint(accent)
    }
}

private struct LockScreenActivity: View {
    let state: LiveActivityState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label("闻笺", systemImage: activitySymbol(state))
                    .font(.headline)
                    .foregroundStyle(activityTint(state))
                Spacer()
                Figure(state: state).font(.title2.monospacedDigit())
            }
            HStack {
                Text(state.line).font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                if state.canMark { MarkButton() }
            }
            if let progress = state.progress, state.phase == .syncing {
                ProgressView(value: progress).tint(accent)
            }
        }
    }
}

private func activitySymbol(_ state: LiveActivityState) -> String {
    switch state.phase {
    case .recording: "record.circle"
    case .paused: "pause.circle"
    case .syncing: "arrow.down.circle"
    case .transcribing: "text.bubble"
    case .summarizing: "list.bullet.rectangle"
    case .finished: "checkmark.circle"
    }
}

private func activityTint(_ state: LiveActivityState) -> Color {
    state.phase == .recording ? accent : .primary
}

/// 开始录音 in Control Center and on the Lock Screen (iOS 18): opens 闻笺 with
/// `wenjian://record`, which runs like the Shortcuts action (card if connected, else the phone).
@available(iOS 18.0, *)
struct StartRecordingControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.huiw86.revive.start-recording") {
            ControlWidgetButton(action: OpenRecorderIntent()) {
                Label("开始录音", systemImage: "record.circle")
            }
        }
        .displayName("开始录音")
        .description("打开闻笺开始录音：录音卡连着时用卡，否则用手机。")
    }
}

@available(iOS 18.0, *)
struct OpenRecorderIntent: AppIntent {
    static var title: LocalizedStringResource { "开始录音" }
    static var isDiscoverable: Bool { false }

    func perform() async throws -> some IntentResult & OpensIntent {
        .result(opensIntent: OpenURLIntent(URL(string: "wenjian://record")!))
    }
}

import Foundation
import Library
import WidgetFeed

/// The widgets' recordings (features.md X35), from the library on this phone.
public enum WidgetFeedPlan {
    /// The newest recordings not in 最近删除, titled as the list titles them.
    public static func recents(_ recordings: [Recording]) -> [WidgetSnapshot.Recent] {
        recordings
            .filter { $0.trashedAt == nil }
            .sorted { $0.startedAt > $1.startedAt }
            .prefix(WidgetSnapshot.recentLimit)
            .map { WidgetSnapshot.Recent(id: $0.id, title: RecordingText.title($0), startedAt: $0.startedAt,
                                         durationSeconds: $0.durationMs / 1000) }
    }
}

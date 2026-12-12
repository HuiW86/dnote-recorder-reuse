// Home-screen and lock-screen widgets (features.md X35). They only read the snapshot the app
// writes to the shared container: no network, no card, nothing that wakes Bluetooth.

import SwiftUI
import WidgetFeed
import WidgetKit

private let accent = Color(red: 0xD7 / 255, green: 0x26 / 255, blue: 0x1E / 255)

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

/// One entry from the snapshot. The app reloads the widgets when it writes; the next midnight
/// entry only moves 「14:02 读到」 to 「昨天读到」.
struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        let stored = WidgetSnapshotStore.shared()?.read()
        completion(SnapshotEntry(date: Date(), snapshot: stored ?? (context.isPreview ? .sample : .empty)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        let now = Date()
        let snapshot = WidgetSnapshotStore.shared()?.read() ?? .empty
        let midnight = Calendar.current.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0),
                                                 matchingPolicy: .nextTime) ?? now.addingTimeInterval(86_400)
        completion(Timeline(entries: [SnapshotEntry(date: now, snapshot: snapshot)], policy: .after(midnight)))
    }
}

extension WidgetSnapshot {
    /// The widget gallery's example; never written anywhere.
    static let sample = WidgetSnapshot(
        card: .init(name: "录音卡", connected: true, battery: 85),
        recent: [
            .init(id: UUID(), title: "周会", startedAt: Date().addingTimeInterval(-3600), durationSeconds: 1380),
            .init(id: UUID(), title: "客户访谈", startedAt: Date().addingTimeInterval(-26_000), durationSeconds: 2700),
            .init(id: UUID(), title: "读书笔记", startedAt: Date().addingTimeInterval(-90_000), durationSeconds: 600),
        ],
        openTodos: 3)
}

// MARK: - Home screen

/// 闻笺 on the home screen: the card, the newest recordings, the open to-dos, and 开始录音.
struct LibraryWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.huiw86.revive.library", provider: SnapshotProvider()) { entry in
            LibraryWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("闻笺")
        .description("录音卡是否连着、最近的录音和没做完的待办。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct LibraryWidgetView: View {
    let entry: SnapshotEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .systemMedium: medium
        default: small
        }
    }

    private var snapshot: WidgetSnapshot { entry.snapshot }

    private var cardLine: some View {
        Label(WidgetText.cardLine(snapshot.card, now: entry.date), systemImage: cardSymbol)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var cardSymbol: String {
        snapshot.card?.connected == true ? "dot.radiowaves.left.and.right" : "rectangle.portrait"
    }

    private var todosLabel: some View {
        Label(WidgetText.todos(snapshot.openTodos), systemImage: "checklist")
            .font(.caption)
            .foregroundStyle(snapshot.openTodos > 0 ? accent : .secondary)
    }

    private var recordButton: some View {
        Link(destination: WidgetLink.record) {
            Image(systemName: "record.circle.fill")
                .font(.title2)
                .foregroundStyle(accent)
                .accessibilityLabel("开始录音")
        }
    }

    /// Small: the card, the newest recording and the to-dos. A small widget is one tap target
    /// (WidgetKit ignores links in it): it opens that recording, or 闻笺 when there is none.
    private var small: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("闻笺").font(.headline)
            cardLine
            Spacer(minLength: 0)
            if let latest = snapshot.recent.first {
                RecentRow(recent: latest, now: entry.date)
            } else {
                Text("还没有录音").font(.subheadline).foregroundStyle(.secondary)
            }
            todosLabel
        }
        .widgetURL(snapshot.recent.first.map { WidgetLink.recording($0.id) })
    }

    /// Medium: the card and the to-dos beside the three newest recordings, each its own link.
    private var medium: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("闻笺").font(.headline)
                cardLine
                Spacer(minLength: 0)
                Link(destination: WidgetLink.todos) { todosLabel }
                recordButton
            }
            .frame(width: 112, alignment: .leading)
            VStack(alignment: .leading, spacing: 8) {
                if snapshot.recent.isEmpty {
                    Text("还没有录音").font(.subheadline).foregroundStyle(.secondary)
                }
                ForEach(snapshot.recent, id: \.id) { recent in
                    Link(destination: WidgetLink.recording(recent.id)) {
                        RecentRow(recent: recent, now: entry.date)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct RecentRow: View {
    let recent: WidgetSnapshot.Recent
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(WidgetText.title(recent)).font(.subheadline).lineLimit(1)
            Text("\(WidgetText.when(recent.startedAt, now: now)) · \(WidgetText.duration(recent.durationSeconds))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

// MARK: - Lock screen

/// 开始录音 on the lock screen: opens 闻笺 with `wenjian://record`, like the Control Center button.
struct LockScreenRecordWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.huiw86.revive.lock-record", provider: SnapshotProvider()) { _ in
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "record.circle").font(.title2)
            }
            .widgetURL(WidgetLink.record)
            .accessibilityLabel("开始录音")
            .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("开始录音")
        .description("打开闻笺开始录音：录音卡连着时用卡，否则用手机。")
        .supportedFamilies([.accessoryCircular])
    }
}

/// The newest recording on the lock screen. While 面容 ID 锁 is on, only its time shows.
struct LockScreenLatestWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "com.huiw86.revive.lock-latest", provider: SnapshotProvider()) { entry in
            LatestView(entry: entry)
                .containerBackground(.clear, for: .widget)
        }
        .configurationDisplayName("最近一条录音")
        .description("最近一条录音和待办数，点一下打开。")
        .supportedFamilies([.accessoryRectangular])
    }
}

private struct LatestView: View {
    let entry: SnapshotEntry

    var body: some View {
        let latest = entry.snapshot.recent.first
        VStack(alignment: .leading, spacing: 1) {
            Label("闻笺", systemImage: "waveform").font(.caption2.weight(.semibold))
            if let latest {
                Text(WidgetText.title(latest)).font(.headline).lineLimit(1)
                Text("\(WidgetText.when(latest.startedAt, now: entry.date)) · \(WidgetText.duration(latest.durationSeconds))")
                    .font(.caption2)
            } else {
                Text("还没有录音").font(.headline)
            }
            if entry.snapshot.openTodos > 0 {
                Text(WidgetText.todos(entry.snapshot.openTodos)).font(.caption2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .widgetURL(latest.map { WidgetLink.recording($0.id) })
    }
}

import Foundation

/// What the home-screen and lock-screen widgets show (features.md X35). The app writes it to the
/// container it shares with its widget extension; the widgets only read it. Foundation only:
/// no network and no card, so a widget never wakes Bluetooth or a service (CLAUDE.md rule 3).
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    /// The card the home screen is about, as last seen.
    public struct Card: Codable, Equatable, Sendable {
        public var name: String
        public var connected: Bool
        /// Percent, as last read from the card; kept after it disconnects.
        public var battery: Int?
        /// When `battery` was read. Shown only once the card is no longer connected.
        public var batteryReadAt: Date?

        public init(name: String, connected: Bool, battery: Int? = nil, batteryReadAt: Date? = nil) {
            self.name = name
            self.connected = connected
            self.battery = battery
            self.batteryReadAt = batteryReadAt
        }
    }

    /// One of the newest recordings.
    public struct Recent: Codable, Equatable, Sendable {
        public var id: UUID
        /// The title as the app shows it; empty while 面容 ID 锁 is on (features.md X37), when the
        /// widget shows only the time.
        public var title: String
        public var startedAt: Date
        public var durationSeconds: Int

        public init(id: UUID, title: String, startedAt: Date, durationSeconds: Int) {
            self.id = id
            self.title = title
            self.startedAt = startedAt
            self.durationSeconds = durationSeconds
        }
    }

    /// Format of the file; a widget treats any other as no snapshot.
    public static let currentVersion = 1
    /// How many recordings the widgets list.
    public static let recentLimit = 3

    public var version: Int
    /// Nil when no card is paired.
    public var card: Card?
    /// Newest first, at most `recentLimit`.
    public var recent: [Recent]
    /// Unticked to-dos across summaries.
    public var openTodos: Int
    /// 面容 ID 锁 is on: no titles were written.
    public var locked: Bool

    public init(card: Card? = nil, recent: [Recent] = [], openTodos: Int = 0, locked: Bool = false) {
        self.version = Self.currentVersion
        self.card = card
        self.recent = recent
        self.openTodos = openTodos
        self.locked = locked
    }

    /// Before the app has written anything: what a widget in the gallery shows.
    public static let empty = WidgetSnapshot()

    /// What the card is doing now, from the app.
    public struct CardNow: Equatable, Sendable {
        public var name: String
        public var connected: Bool
        /// Nil while not connected or not read yet.
        public var battery: Int?

        public init(name: String, connected: Bool, battery: Int?) {
            self.name = name
            self.connected = connected
            self.battery = battery
        }
    }

    /// The next snapshot. The battery read while connected is kept once the card goes away, with
    /// the time it went away, so the widget can say 「85%，14:02 读到」. `now` is used only when
    /// something changed, so the same state gives the same snapshot and the widgets are not
    /// reloaded for nothing.
    public static func make(card: CardNow?, recent: [Recent], openTodos: Int, locked: Bool,
                            previous: WidgetSnapshot?, now: Date) -> WidgetSnapshot {
        var snapshot = WidgetSnapshot(recent: Array(recent.prefix(recentLimit)), openTodos: max(0, openTodos),
                                      locked: locked)
        if locked {
            snapshot.recent = snapshot.recent.map { Recent(id: $0.id, title: "", startedAt: $0.startedAt,
                                                           durationSeconds: $0.durationSeconds) }
        }
        guard let card else { return snapshot }
        // A reading of another card is not this one's.
        let before = previous?.card.flatMap { $0.name == card.name ? $0 : nil }
        var out = Card(name: card.name, connected: card.connected, battery: before?.battery,
                       batteryReadAt: before?.batteryReadAt)
        if card.connected {
            // A new reading, or the first since connecting, is stamped; the same one keeps its time.
            if let battery = card.battery, !(before?.connected == true && before?.battery == battery) {
                out.battery = battery
                out.batteryReadAt = now
            }
        } else if before?.connected == true, before?.battery != nil {
            // Just went away: the reading held until now.
            out.batteryReadAt = now
        }
        snapshot.card = out
        return snapshot
    }
}

/// Reads and writes the snapshot as JSON. The app writes, the widget extension reads.
public struct WidgetSnapshotStore: Sendable {
    /// The App Group both the app and its widget extension belong to.
    public static let appGroup = "group.com.huiw86.revive"
    public static let fileName = "widget.json"

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// The store in the shared container; nil when the app group is not available (an unsigned
    /// build), where the widgets show `WidgetSnapshot.empty`.
    public static func shared(fileManager: FileManager = .default) -> WidgetSnapshotStore? {
        #if os(iOS) || os(macOS)
        guard let dir = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else { return nil }
        return WidgetSnapshotStore(url: dir.appendingPathComponent(fileName))
        #else
        return nil
        #endif
    }

    /// The written snapshot; nil when there is none or it is of another format.
    public func read() -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? Self.decoder.decode(WidgetSnapshot.self, from: data),
              snapshot.version == WidgetSnapshot.currentVersion else { return nil }
        return snapshot
    }

    /// Writes when different from what is there; true when it wrote (the widgets need a reload).
    @discardableResult
    public func write(_ snapshot: WidgetSnapshot) throws -> Bool {
        if read() == snapshot { return false }
        try Self.encoder.encode(snapshot).write(to: url, options: .atomic)
        return true
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// The `wenjian://` links a widget opens (features.md X35). The app also accepts
/// `wenjian://recording/<id>` (from reminders) and `wenjian://record` (from Control Center).
public enum WidgetLink {
    public static let record = URL(string: "wenjian://record")!
    public static let todos = URL(string: "wenjian://todos")!

    public static func recording(_ id: UUID) -> URL {
        URL(string: "wenjian://recording/\(id.uuidString)")!
    }

    /// `wenjian://todos`: 总览, where the open to-dos are.
    public static func isTodos(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "wenjian" && url.host?.lowercased() == "todos"
    }
}

/// Words the widgets show; here so they are tested.
public enum WidgetText {
    /// 「已连接 · 85%」「未连接 · 85%，14:02 读到」「未连接」「还没有配对录音卡」.
    public static func cardLine(_ card: WidgetSnapshot.Card?, now: Date, calendar: Calendar = .current) -> String {
        guard let card else { return "还没有配对录音卡" }
        if card.connected {
            return card.battery.map { "已连接 · \($0)%" } ?? "已连接"
        }
        guard let battery = card.battery else { return "未连接" }
        guard let at = card.batteryReadAt else { return "未连接 · \(battery)%" }
        let read = when(at, now: now, calendar: calendar)
        // 「14:02 读到」 with a space after the digits, 「昨天读到」 without.
        return "未连接 · \(battery)%，\(read)\(read.last?.isNumber == true ? " " : "")读到"
    }

    /// 「14:02」 today, 「昨天」, else 「12月3日」.
    public static func when(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            let c = calendar.dateComponents([.hour, .minute], from: date)
            return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "昨天"
        }
        let c = calendar.dateComponents([.month, .day], from: date)
        return "\(c.month ?? 0)月\(c.day ?? 0)日"
    }

    /// The title, or 「12月3日 14:02」 when it was left out (面容 ID 锁).
    public static func title(_ recent: WidgetSnapshot.Recent, calendar: Calendar = .current) -> String {
        if !recent.title.isEmpty { return recent.title }
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: recent.startedAt)
        return String(format: "%d月%d日 %02d:%02d", c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    /// 「23 分钟」, 「45 秒」.
    public static func duration(_ seconds: Int) -> String {
        seconds < 60 ? "\(max(0, seconds)) 秒" : "\(seconds / 60) 分钟"
    }

    /// 「3 件待办」「没有待办」.
    public static func todos(_ count: Int) -> String {
        count > 0 ? "\(count) 件待办" : "没有待办"
    }
}

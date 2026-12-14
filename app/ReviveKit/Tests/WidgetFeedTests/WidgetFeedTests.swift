import Foundation
import Testing
import WidgetFeed

private let shanghai: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return c
}()

/// 2026-12-12 14:02 in Shanghai.
private let noon = Date(timeIntervalSince1970: 1_797_055_320)

private func recent(_ n: Int, title: String = "周会") -> WidgetSnapshot.Recent {
    WidgetSnapshot.Recent(id: UUID(), title: "\(title)\(n)", startedAt: noon.addingTimeInterval(Double(-n * 3600)),
                          durationSeconds: 60 * n)
}

@Suite struct WidgetSnapshotTests {
    @Test func keepsTheNewestThreeRecordings() {
        let s = WidgetSnapshot.make(card: nil, recent: (1...5).map { recent($0) }, openTodos: 4, locked: false,
                                    previous: nil, now: noon)
        #expect(s.recent.map(\.title) == ["周会1", "周会2", "周会3"])
        #expect(s.openTodos == 4)
        #expect(s.card == nil)
    }

    @Test func lockedSnapshotHoldsNoTitles() {
        let s = WidgetSnapshot.make(card: nil, recent: [recent(1)], openTodos: 1, locked: true, previous: nil, now: noon)
        #expect(s.locked)
        #expect(s.recent.allSatisfy { $0.title.isEmpty })
        // The widget shows the time instead.
        #expect(WidgetText.title(s.recent[0], calendar: shanghai) == "12月12日 13:02")
    }

    @Test func batteryIsKeptWithTheTimeTheCardLeft() {
        let connected = WidgetSnapshot.make(card: .init(name: "卡 A", connected: true, battery: 85), recent: [],
                                            openTodos: 0, locked: false, previous: nil, now: noon)
        #expect(connected.card?.battery == 85)
        #expect(connected.card?.batteryReadAt == noon)

        // The same reading an hour later: nothing changes, so the widgets are not reloaded.
        let later = noon.addingTimeInterval(3600)
        let same = WidgetSnapshot.make(card: .init(name: "卡 A", connected: true, battery: 85), recent: [],
                                       openTodos: 0, locked: false, previous: connected, now: later)
        #expect(same == connected)

        let gone = WidgetSnapshot.make(card: .init(name: "卡 A", connected: false, battery: nil), recent: [],
                                       openTodos: 0, locked: false, previous: same, now: later)
        #expect(gone.card == .init(name: "卡 A", connected: false, battery: 85, batteryReadAt: later))
        #expect(WidgetText.cardLine(gone.card, now: later, calendar: shanghai) == "未连接 · 85%，15:02 读到")

        // Still away the next day: the reading and its time stay as they were.
        let nextDay = later.addingTimeInterval(86_400)
        let still = WidgetSnapshot.make(card: .init(name: "卡 A", connected: false, battery: nil), recent: [],
                                        openTodos: 0, locked: false, previous: gone, now: nextDay)
        #expect(still == gone)
        #expect(WidgetText.cardLine(still.card, now: nextDay, calendar: shanghai) == "未连接 · 85%，昨天读到")
    }

    @Test func anotherCardDoesNotInheritTheBattery() {
        let a = WidgetSnapshot.make(card: .init(name: "卡 A", connected: true, battery: 85), recent: [],
                                    openTodos: 0, locked: false, previous: nil, now: noon)
        let b = WidgetSnapshot.make(card: .init(name: "卡 B", connected: false, battery: nil), recent: [],
                                    openTodos: 0, locked: false, previous: a, now: noon)
        #expect(b.card == .init(name: "卡 B", connected: false))
        #expect(WidgetText.cardLine(b.card, now: noon) == "未连接")
    }

    @Test func cardLines() {
        #expect(WidgetText.cardLine(nil, now: noon) == "还没有配对录音卡")
        #expect(WidgetText.cardLine(.init(name: "卡", connected: true), now: noon) == "已连接")
        #expect(WidgetText.cardLine(.init(name: "卡", connected: true, battery: 40), now: noon) == "已连接 · 40%")
        #expect(WidgetText.duration(45) == "45 秒")
        #expect(WidgetText.duration(23 * 60 + 5) == "23 分钟")
        #expect(WidgetText.todos(0) == "没有待办")
        #expect(WidgetText.todos(3) == "3 件待办")
    }
}

@Suite struct WidgetSnapshotStoreTests {
    private func temporaryStore() -> WidgetSnapshotStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return WidgetSnapshotStore(url: dir.appendingPathComponent(WidgetSnapshotStore.fileName))
    }

    @Test func roundTripsAndWritesOnlyChanges() throws {
        let store = temporaryStore()
        #expect(store.read() == nil)
        let s = WidgetSnapshot.make(card: .init(name: "卡 A", connected: true, battery: 60), recent: [recent(1)],
                                    openTodos: 2, locked: false, previous: nil, now: noon)
        #expect(try store.write(s))
        #expect(store.read() == s)
        #expect(try store.write(s) == false)
    }

    @Test func anotherFormatReadsAsNothing() throws {
        let store = temporaryStore()
        try Data(#"{"version":99,"recent":[],"openTodos":0,"locked":false}"#.utf8).write(to: store.url)
        #expect(store.read() == nil)
    }
}

@Suite struct WidgetLinkTests {
    @Test func links() {
        let id = UUID()
        #expect(WidgetLink.recording(id).absoluteString == "wenjian://recording/\(id.uuidString)")
        #expect(WidgetLink.record.absoluteString == "wenjian://record")
        #expect(WidgetLink.isTodos(WidgetLink.todos))
        #expect(!WidgetLink.isTodos(WidgetLink.record))
    }
}

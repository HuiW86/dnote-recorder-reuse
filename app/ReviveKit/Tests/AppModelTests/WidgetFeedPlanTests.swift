import AppModel
import Foundation
import Library
import Testing
import WidgetFeed

/// features.md X35 (T-M4-26): the widgets list the newest recordings, not deleted ones.
@Test func widgetsListTheNewestRecordingsNotInRecentlyDeleted() {
    let base = Date(timeIntervalSince1970: 1_765_500_000)
    func recording(_ title: String, hoursAgo: Double, trashed: Bool = false) -> Recording {
        let started = base.addingTimeInterval(-hoursAgo * 3600)
        var r = Recording(deviceId: nil, source: .phone, cardFileName: nil, cardFileSize: nil, startedAt: started,
                          durationMs: 125_000, audioPath: "audio/x.m4a", audioSha256: "", title: title,
                          createdAt: started, updatedAt: started)
        r.trashedAt = trashed ? base : nil
        return r
    }
    let list = [recording("旧", hoursAgo: 9), recording("周会", hoursAgo: 1), recording("草稿", hoursAgo: 0, trashed: true),
                recording("访谈", hoursAgo: 2), recording("课", hoursAgo: 3)]
    let recents = WidgetFeedPlan.recents(list)
    #expect(recents.map(\.title) == ["周会", "访谈", "课"])
    #expect(recents[0].durationSeconds == 125)
    #expect(recents[0].id == list[1].id)
}

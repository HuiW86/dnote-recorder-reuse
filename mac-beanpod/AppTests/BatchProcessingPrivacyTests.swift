import Foundation
import Testing
@testable import RevivePodApp

@MainActor
struct BatchProcessingPrivacyTests {
    @Test func batchProcessingExcludesDNoteCardsAndQueuesNormalPendingRecordings() {
        let store = BeanStore(forTesting: true)

        var normalPending = Recording(id: 1, size: 1024, date: .now, duration: 42)
        normalPending.downloaded = true

        var dnoteCardPending = Recording(id: 2, size: 2048, date: .now, duration: 90)
        dnoteCardPending.downloaded = true
        dnoteCardPending.origin = Recording.dnoteCardOrigin

        var dictationPending = Recording(id: 3, size: 512, date: .now, duration: 10)
        dictationPending.downloaded = true
        dictationPending.origin = Recording.dictationOrigin

        var alreadyAnalyzed = Recording(id: 4, size: 1024, date: .now, duration: 30)
        alreadyAnalyzed.downloaded = true
        alreadyAnalyzed.summary = "done"

        store.recordings = [normalPending, dnoteCardPending, dictationPending, alreadyAnalyzed]

        // Dashboard pending count and batch queue must agree and exclude D·NOTE cards.
        #expect(store.pendingBatchRecordings.map(\.id) == [1])

        store.processAllPending()

        // Normal pending recording is queued; D·NOTE card recording must NEVER enter the batch queue.
        #expect(store.workQueue == [1])
        #expect(store.stages[1] != nil)
        #expect(store.stages[2] == nil)
        #expect(store.stages[3] == nil)
        #expect(store.stages[4] == nil)
    }

    @Test func explicitSingleRecordingProcessStillAllowsDNoteCardWhenUserRequestsIt() {
        let store = BeanStore(forTesting: true)

        var dnoteCard = Recording(id: 10, size: 2048, date: .now, duration: 60)
        dnoteCard.downloaded = true
        dnoteCard.origin = Recording.dnoteCardOrigin
        store.recordings = [dnoteCard]

        store.process(10)

        #expect(store.workQueue == [10])
        #expect(store.stages[10] != nil)
    }
}

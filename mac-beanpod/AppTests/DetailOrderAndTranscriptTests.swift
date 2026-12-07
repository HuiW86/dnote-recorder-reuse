import Foundation
import Testing
@testable import RevivePodApp

/// #199: detail tab order, the forced local / cloud re-transcription, and the transcript lookups
/// that replaced per-row O(N²) scans.
@MainActor
struct DetailOrderAndTranscriptTests {
    // MARK: Tabs

    @Test func detailTabsAreNotesMindMapTranscriptRewrite() {
        // The tab bar, the body and the Export menu all switch over this enum, so order lives here only.
        #expect(DetailTab.allCases == [.notes, .mindMap, .transcript, .rewrite])
    }

    // MARK: Re-transcription route

    @Test func localRouteNeverGoesToTheCloudEvenWhenSettingsSayCloud() {
        func pick(_ qwen: Bool) -> TranscriptionEngine {
            BeanStore.transcriptionEngine(route: .local, preferred: .cloud, cloudConfigured: true, qwenReady: qwen)
        }
        #expect(pick(true) == .qwen)
        #expect(pick(false) == .system)
        // Settings on Qwen: still Qwen; Settings on system recognition: that choice is kept.
        #expect(BeanStore.transcriptionEngine(route: .local, preferred: .qwen, cloudConfigured: true, qwenReady: true) == .qwen)
        #expect(BeanStore.transcriptionEngine(route: .local, preferred: .apple, cloudConfigured: true, qwenReady: true) == .system)
    }

    @Test func cloudRouteUsesTheCloudWheneverItIsConfigured() {
        for preferred in AppSettings.Engine.allCases {
            #expect(BeanStore.transcriptionEngine(route: .cloud, preferred: preferred, cloudConfigured: true, qwenReady: true) == .cloud)
        }
        // Not configured: falls back like the automatic route (the menu item is disabled then anyway).
        #expect(BeanStore.transcriptionEngine(route: .cloud, preferred: .qwen, cloudConfigured: false, qwenReady: true) == .qwen)
        #expect(BeanStore.transcriptionEngine(route: .cloud, preferred: .cloud, cloudConfigured: false, qwenReady: true) == .system)
    }

    @Test func automaticRouteFollowsSettingsAsBefore() {
        #expect(BeanStore.transcriptionEngine(route: .automatic, preferred: .cloud, cloudConfigured: true, qwenReady: true) == .cloud)
        #expect(BeanStore.transcriptionEngine(route: .automatic, preferred: .cloud, cloudConfigured: false, qwenReady: true) == .system)
        #expect(BeanStore.transcriptionEngine(route: .automatic, preferred: .qwen, cloudConfigured: true, qwenReady: true) == .qwen)
        #expect(BeanStore.transcriptionEngine(route: .automatic, preferred: .qwen, cloudConfigured: true, qwenReady: false) == .system)
        #expect(BeanStore.transcriptionEngine(route: .automatic, preferred: .apple, cloudConfigured: true, qwenReady: true) == .system)
    }

    @Test func processRemembersTheRouteForThatRecordingOnly() {
        let store = BeanStore(forTesting: true)
        var a = Recording(id: 1, size: 1024, date: .now, duration: 42)
        a.downloaded = true
        var b = Recording(id: 2, size: 1024, date: .now, duration: 42)
        b.downloaded = true
        var c = Recording(id: 3, size: 1024, date: .now, duration: 42)
        c.downloaded = true
        store.recordings = [a, b, c]

        store.process(1, retranscribe: true, route: .local)
        store.process(2, retranscribe: true, route: .cloud)
        store.process(3, retranscribe: true)

        #expect(store.workQueue == [1, 2, 3])
        #expect(store.transcriptionRoutes[1] == .local)
        #expect(store.transcriptionRoutes[2] == .cloud)
        #expect(store.transcriptionRoutes[3] == nil)
        #expect(store.retranscribing == [1, 2, 3])
    }

    // MARK: Transcript lookups

    /// The pre-#199 per-row scans, kept here as the oracle.
    private func oldNext(_ starts: [TimeInterval], _ i: Int) -> TimeInterval {
        starts.first { $0 > starts[i] } ?? .infinity
    }
    private func oldMarks(_ starts: [TimeInterval], _ marks: [TimeInterval], _ i: Int) -> [TimeInterval] {
        let next = oldNext(starts, i)
        let first = starts.first == starts[i]
        return marks.filter { ($0 >= starts[i] || first) && $0 < next }
    }

    @Test func lookupsMatchTheOldPerRowScans() {
        var rng = SystemRandomNumberGenerator()
        for trial in 0..<40 {
            // Sorted with occasional equal starts; every 5th trial shuffled (hand-edited data).
            var t: TimeInterval = 0
            var starts: [TimeInterval] = (0..<Int.random(in: 0...60, using: &rng)).map { _ in
                if Int.random(in: 0..<6, using: &rng) > 0 { t += Double(Int.random(in: 1...40, using: &rng)) / 10 }
                return t
            }
            if trial % 5 == 4 { starts.shuffle(using: &rng) }
            let marks = (0..<Int.random(in: 0...8, using: &rng)).map { _ in Double.random(in: -1...(t + 2), using: &rng) }
            let index = TranscriptIndex(starts: starts, marks: marks)

            for i in starts.indices {
                #expect(index.nextStart[i] == oldNext(starts, i))
                #expect((index.marks[i] ?? []) == oldMarks(starts, marks, i))
            }
            for probe in stride(from: -1.0, through: t + 2, by: 0.37) {
                #expect(index.current(at: probe) == starts.lastIndex { $0 <= probe + 0.05 })
                for i in starts.indices {
                    #expect(index.contains(i, time: probe) == (probe >= starts[i] && probe < oldNext(starts, i)))
                }
            }
        }
    }

    @Test func longTranscriptIndexesWithoutQuadraticWork() {
        // 5 000 sentences: the old per-row scans did ~25M comparisons per render; this stays linear.
        let starts = (0..<5_000).map { Double($0) * 2.5 }
        let index = TranscriptIndex(starts: starts, marks: [10, 1_000.2, 12_497])
        #expect(index.nextStart.count == 5_000)
        #expect(index.nextStart.last == .infinity)
        #expect(index.marks.keys.sorted() == [4, 400, 4_998])
        #expect(index.current(at: 6_250) == 2_500)
        #expect(index.current(at: -3) == nil)
    }

    @Test func manyMarksAreBucketedWithoutScanningAllOfThemPerSentence() {
        // 5 000 sentences × 5 000 marks: one mark per sentence, given out of order.
        let starts = (0..<5_000).map { Double($0) * 2.5 }
        let marks = (0..<5_000).reversed().map { Double($0) * 2.5 + 1 }
        let index = TranscriptIndex(starts: starts, marks: marks)
        #expect(index.marks.count == 5_000)
        #expect(index.marks[0] == [1])
        #expect(index.marks[4_999] == [4_999 * 2.5 + 1])
    }
}

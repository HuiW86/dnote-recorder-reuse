import Foundation
import LiveStatus
import Testing

// X25: what the Live Activity shows.
struct ActivityPlanTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func recordingCountsFromItsStart() {
        let state = ActivityPlan.state(.init(recorder: .card, recordedSeconds: 65), now: now)
        #expect(state == LiveActivityState(phase: .recording, source: "录音卡",
                                       timerStart: now.addingTimeInterval(-65), line: "录音卡录音中", canMark: true))
        let paused = ActivityPlan.state(.init(recorder: .phone, paused: true, recordedSeconds: 30), now: now)
        #expect(paused == LiveActivityState(phase: .paused, source: "手机", elapsedSeconds: 30, line: "手机录音已暂停"))
    }

    @Test func recordingComesBeforeEverythingElse() {
        let busy = ActivityPlan.Input(recorder: .phone, syncIndex: 1, syncTotal: 2, syncFraction: 0.5,
                                      transcribing: 1, summarizing: 1)
        #expect(ActivityPlan.state(busy, now: now)?.phase == .recording)
        var noRecording = busy
        noRecording.recorder = nil
        #expect(ActivityPlan.state(noRecording, now: now)?.phase == .syncing)
        noRecording.syncIndex = nil
        #expect(ActivityPlan.state(noRecording, now: now)?.line == "正在生成纪要")
        noRecording.summarizing = 0
        noRecording.transcribing = 3
        #expect(ActivityPlan.state(noRecording, now: now)?.line == "正在转文字（3 条）")
        noRecording.transcribing = 0
        #expect(ActivityPlan.state(noRecording, now: now) == nil)
    }

    @Test func syncShowsTheFileAndStepsOfFivePercent() {
        let state = ActivityPlan.state(.init(syncIndex: 2, syncTotal: 5, syncFraction: 0.53), now: now)
        #expect(state?.line == "正在同步 第 2/5 条")
        // (1 + 0.53) / 5 = 0.306 -> 0.3
        #expect(state?.progress == 0.3)
        #expect(state?.canMark == false)
    }

    @Test func finishedSaysWhatEnded() {
        let recording = LiveActivityState(phase: .recording, source: "录音卡", line: "录音卡录音中", canMark: true)
        #expect(ActivityPlan.finished(after: recording) == LiveActivityState(phase: .finished, source: "录音卡",
                                                                       line: "录音卡录音已结束"))
        #expect(ActivityPlan.finished(after: LiveActivityState(phase: .syncing, line: "")).line == "同步完成")
        #expect(ActivityPlan.finished(after: LiveActivityState(phase: .summarizing, line: "")).line == "纪要好了")
        #expect(ActivityPlan.finishedLinger <= 300)
    }
}

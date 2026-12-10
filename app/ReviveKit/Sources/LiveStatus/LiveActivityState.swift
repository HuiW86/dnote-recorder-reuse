import Foundation

/// What the Live Activity on the lock screen and in the Dynamic Island shows (features.md X25).
/// Foundation only, shared by the app and its widget extension. It is updated from the app on
/// this device; no push service and no network (CLAUDE.md rule 3).
public struct LiveActivityState: Codable, Hashable, Sendable {
    public enum Phase: String, Codable, Hashable, Sendable {
        case recording, paused, syncing, transcribing, summarizing, finished
    }

    public var phase: Phase
    /// 「录音卡」 or 「手机」 while recording; empty otherwise.
    public var source: String
    /// While recording: when the timer would have started, so the system counts on its own.
    public var timerStart: Date?
    /// While paused: seconds recorded so far.
    public var elapsedSeconds: Int?
    /// The one line under the title: 「录音卡录音中」「正在同步 第 2/5 条」「正在转文字」.
    public var line: String
    /// 0...1 while syncing, in steps of 5 % so the activity is not updated for every packet.
    public var progress: Double?
    /// 「标重点」 is offered: something is recording.
    public var canMark: Bool

    public init(phase: Phase, source: String = "", timerStart: Date? = nil, elapsedSeconds: Int? = nil,
                line: String, progress: Double? = nil, canMark: Bool = false) {
        self.phase = phase
        self.source = source
        self.timerStart = timerStart
        self.elapsedSeconds = elapsedSeconds
        self.line = line
        self.progress = progress
        self.canMark = canMark
    }
}

/// Builds the activity's state from what the app is doing; nil when there is nothing to show.
public enum ActivityPlan {
    public enum Recorder: Equatable, Sendable { case card, phone }

    public struct Input: Equatable, Sendable {
        public var recorder: Recorder?
        public var paused: Bool
        public var recordedSeconds: Int?
        /// 1-based file being synced, of `syncTotal`; `syncFraction` is that file's progress.
        public var syncIndex: Int?
        public var syncTotal: Int?
        public var syncFraction: Double?
        public var transcribing: Int
        public var summarizing: Int

        public init(recorder: Recorder? = nil, paused: Bool = false, recordedSeconds: Int? = nil,
                    syncIndex: Int? = nil, syncTotal: Int? = nil, syncFraction: Double? = nil,
                    transcribing: Int = 0, summarizing: Int = 0) {
            self.recorder = recorder
            self.paused = paused
            self.recordedSeconds = recordedSeconds
            self.syncIndex = syncIndex
            self.syncTotal = syncTotal
            self.syncFraction = syncFraction
            self.transcribing = transcribing
            self.summarizing = summarizing
        }
    }

    /// How long a finished activity stays before the system removes it (within the 5 minutes
    /// of the acceptance criteria).
    public static let finishedLinger: TimeInterval = 120

    /// Recording first, then syncing, then summaries, then transcripts.
    public static func state(_ input: Input, now: Date) -> LiveActivityState? {
        if let recorder = input.recorder {
            let source = recorder == .card ? "录音卡" : "手机"
            let seconds = max(0, input.recordedSeconds ?? 0)
            if input.paused {
                return LiveActivityState(phase: .paused, source: source, elapsedSeconds: seconds,
                                     line: "\(source)录音已暂停", canMark: false)
            }
            let start = Date(timeIntervalSince1970: (now.timeIntervalSince1970 - Double(seconds)).rounded())
            return LiveActivityState(phase: .recording, source: source, timerStart: start, line: "\(source)录音中",
                                 canMark: true)
        }
        if let index = input.syncIndex, let total = input.syncTotal, total > 0 {
            let fraction = min(1, max(0, input.syncFraction ?? 0))
            let overall = (Double(min(index, total) - 1) + fraction) / Double(total)
            return LiveActivityState(phase: .syncing, line: "正在同步 第 \(index)/\(total) 条",
                                 progress: (max(0, overall) * 20).rounded(.down) / 20)
        }
        if input.summarizing > 0 {
            return LiveActivityState(phase: .summarizing,
                                 line: input.summarizing == 1 ? "正在生成纪要" : "正在生成纪要（\(input.summarizing) 条）")
        }
        if input.transcribing > 0 {
            return LiveActivityState(phase: .transcribing,
                                 line: input.transcribing == 1 ? "正在转文字" : "正在转文字（\(input.transcribing) 条）")
        }
        return nil
    }

    /// The last state shown once the work is over, before the activity goes away.
    public static func finished(after last: LiveActivityState) -> LiveActivityState {
        let line = switch last.phase {
        case .recording, .paused: "\(last.source)录音已结束"
        case .syncing: "同步完成"
        case .transcribing: "文字稿好了"
        case .summarizing: "纪要好了"
        case .finished: last.line
        }
        return LiveActivityState(phase: .finished, source: last.source, line: line)
    }
}

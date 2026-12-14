import AVFoundation
import Diarization
import Foundation
import Library
import Observation

/// 朗读录入 in 说话人管理 (features.md X38, ADR-018 decision 2; 讯飞听见's first way in): the
/// person reads a passage aloud for about 30 seconds and their voice is kept as a sample. The
/// reading goes to a temporary file that is removed once the voiceprint is made: only the
/// voiceprint stays, never the audio.
@MainActor
@Observable
public final class VoiceReading: NSObject {
    public enum State: Equatable, Sendable {
        case idle
        case recording
        /// Working out the voiceprint on this device.
        case saving
        case saved
    }

    public private(set) var state: State = .idle
    /// What went wrong, shown under the passage; nil when nothing did.
    public private(set) var problem: String?

    /// Below this the reading is not used.
    public static let minimumSeconds: TimeInterval = 10
    /// Enough for a steady voiceprint (ADR-016 decision 5's 30 s).
    public static let targetSeconds: TimeInterval = 30
    /// Stops by itself here.
    public static let maximumSeconds: TimeInterval = 60

    /// A passage with varied sounds to read; any speech works, this only saves thinking.
    public static let passage = """
        今天的会议主要讨论三件事：第一，下个季度的工作计划；第二，新产品上线前还要准备的材料；\
        第三，客户上周反馈的几个问题。请大家先看一下手里的资料，有不清楚的地方随时提出来。\
        我们争取在一个小时之内把这些事情说清楚，会后把结论整理成纪要，发给每一位同事。
        """

    @ObservationIgnored private let library: RecordingLibrary
    @ObservationIgnored private let modelsDirectory: URL
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var file: URL?

    public init(library: RecordingLibrary, modelsDirectory: URL = SpeakerModels.directory) {
        self.library = library
        self.modelsDirectory = modelsDirectory
    }

    public var elapsed: TimeInterval { recorder?.currentTime ?? 0 }

    /// The models are on this device; without them no voiceprint can be made.
    public var canRead: Bool { SpeakerDiarizer.isSupportedSystem && SpeakerModels.arePresent(in: modelsDirectory) }

    public func start() async {
        guard state == .idle || state == .saved else { return }
        problem = nil
        guard canRead else {
            problem = "先在「设置」里下载发言人模型"
            return
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            problem = "没有麦克风权限，打开后才能朗读录入"
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reading-\(UUID().uuidString).caf")
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker])
            try session.setActive(true)
            #endif
            let recorder = try AVAudioRecorder(url: url, settings: PhoneRecorder.recordingSettings)
            guard recorder.record(forDuration: Self.maximumSeconds) else { throw CocoaError(.fileWriteUnknown) }
            self.recorder = recorder
            file = url
            state = .recording
        } catch {
            try? FileManager.default.removeItem(at: url)
            problem = "无法开始录音，请重试"
        }
    }

    /// Stops and keeps the reading as a sample of `person`. A reading under `minimumSeconds` is
    /// thrown away.
    public func finish(as person: UUID) async {
        guard state == .recording, let recorder, let file else { return }
        let seconds = recorder.currentTime > 0 ? recorder.currentTime : Self.maximumSeconds
        recorder.stop()
        self.recorder = nil
        self.file = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        defer { try? FileManager.default.removeItem(at: file) }
        guard seconds >= Self.minimumSeconds else {
            state = .idle
            problem = "读得太短了，至少读 \(Int(Self.minimumSeconds)) 秒"
            return
        }
        state = .saving
        #if os(macOS)
        let source = VoiceSource.mac
        #else
        let source = VoiceSource.phone
        #endif
        do {
            try await SpeakerRecognizer.keepReading(file, durationMs: Int(seconds * 1000), source: source, as: person,
                                                    library: library, modelsDirectory: modelsDirectory)
            state = .saved
        } catch {
            state = .idle
            problem = "没能保存声纹，请重试"
        }
    }

    /// Stops without keeping anything.
    public func cancel() {
        recorder?.stop()
        recorder = nil
        if let file { try? FileManager.default.removeItem(at: file) }
        file = nil
        if state == .recording { state = .idle }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}

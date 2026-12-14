@preconcurrency import AVFoundation
import AppKit
import Foundation
import SwiftUI

// "Try one sentence" (#272): Settings → Models shows the local Qwen3-ASR model recognising one
// sentence that this Mac speaks with its built-in voice. It uses its own QwenASR instance (never
// `QwenASR.shared`), no microphone, no recording library, no network beyond the local
// llama-server, and it never changes the engine or any other setting.
// UI text lives in its own string table, QwenSelfTest.xcstrings.

/// Recognises one audio file and can be stopped. The live one wraps a private `QwenASR()`;
/// tests inject a stand-in.
nonisolated protocol QwenSelfTestRecognizing: Sendable {
    func recognize(_ audio: URL, serverPath: String) async throws -> String
    /// Releases whatever the recogniser started (the private llama-server). Safe to call twice.
    func stop() async
}

/// The real path: the same `QwenASR.transcribe(_:serverPath:context:progress:)` recordings go
/// through, on an instance of its own so the shared one is never started, stopped or queued.
///
/// `QwenASR.stop()` terminates the `sh` wrapper it launched; the llama-server under it can outlive
/// that. So this recogniser notes the one wrapper that appeared when its own run began, remembers
/// that wrapper's llama-server, and after `stop()` ends that server if it is still alive. It never
/// looks at processes that existed before its run, so the shared instance's server is left alone.
actor QwenSelfTestLiveRecognizer: QwenSelfTestRecognizing {
    let asr = QwenASR()
    private var before: Set<Int32> = []
    /// This run's `sh` wrapper and the llama-server under it, once seen. For evidence in tests.
    private(set) var wrapper: Int32?
    private(set) var servers: Set<Int32> = []

    func recognize(_ audio: URL, serverPath: String) async throws -> String {
        before = Self.wrappers()
        let watch = Task { await self.claimWrapper() }
        defer { watch.cancel() }
        // No hotwords: the experimental context could bend the result toward the user's own terms.
        let segments = try await asr.transcribe(audio, serverPath: serverPath, context: nil) { _ in }
        return segments.map(\.text).joined()
    }

    func stop() async {
        noteServers()
        await asr.stop()
        for pid in servers where Self.isOwnServer(pid) {
            kill(pid, SIGTERM)
            for _ in 0..<30 where Self.isAlive(pid) { try? await Task.sleep(for: .milliseconds(100)) }
            if Self.isOwnServer(pid) { kill(pid, SIGKILL) }
        }
    }

    /// True while this run's wrapper or server process still exists.
    var leftRunning: Bool {
        (wrapper.map(Self.isAlive) ?? false) || servers.contains(where: Self.isAlive)
    }

    /// The wrapper is started at the beginning of the run; take it only when exactly one new one shows up.
    private func claimWrapper() async {
        for _ in 0..<100 where !Task.isCancelled {
            if wrapper == nil {
                let fresh = Self.wrappers().subtracting(before)
                if fresh.count == 1 { wrapper = fresh.first } else if fresh.count > 1 { return }
            }
            noteServers()
            if !servers.isEmpty { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func noteServers() {
        guard let wrapper, Self.isAlive(wrapper) else { return }
        servers.formUnion(Self.pids(["-P", String(wrapper)]))
    }

    nonisolated private static func wrappers() -> Set<Int32> {
        pids(["-f", "beanpod-asr \(ProcessInfo.processInfo.processIdentifier) "])
    }

    nonisolated private static func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    /// Still alive and still a Qwen3-ASR llama-server (guards against a reused process id).
    nonisolated private static func isOwnServer(_ pid: Int32) -> Bool {
        isAlive(pid) && output("/bin/ps", ["-o", "command=", "-p", String(pid)]).contains(QwenASR.projectorName)
    }

    nonisolated private static func pids(_ args: [String]) -> Set<Int32> {
        Set(output("/usr/bin/pgrep", args).split(whereSeparator: \.isNewline).compactMap { Int32($0) })
    }

    nonisolated private static func output(_ tool: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Speaks a sentence into an audio file with the Mac's built-in Chinese voice. Nothing is played aloud.
nonisolated enum QwenSelfTestSpeech {
    nonisolated enum Failure: Error { case noVoice, noAudio }

    static func chineseVoice() -> AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice(language: "zh-CN")
            ?? AVSpeechSynthesisVoice.speechVoices().first { $0.language.hasPrefix("zh-CN") }
            ?? AVSpeechSynthesisVoice.speechVoices().first { $0.language.hasPrefix("zh") }
    }

    static func synthesize(_ text: String, to url: URL) async throws {
        guard let voice = chineseVoice() else { throw Failure.noVoice }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        let synthesizer = AVSpeechSynthesizer()
        let sink = Sink(url: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                sink.arm(continuation)
                synthesizer.write(utterance) { buffer in sink.take(buffer) }
            }
        } onCancel: {
            sink.finish(.failure(CancellationError()))
        }
        withExtendedLifetime(synthesizer) {}
    }

    /// Collects the synthesiser's buffers into a file; an empty buffer marks the end.
    nonisolated private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private let url: URL
        private var file: AVAudioFile?
        private var frames: AVAudioFramePosition = 0
        private var continuation: CheckedContinuation<Void, Error>?
        private var outcome: Result<Void, Error>?

        init(url: URL) { self.url = url }

        func arm(_ c: CheckedContinuation<Void, Error>) {
            lock.lock(); defer { lock.unlock() }
            if let outcome { c.resume(with: outcome) } else { continuation = c }
        }

        func take(_ buffer: AVAudioBuffer) {
            lock.lock(); defer { lock.unlock() }
            guard outcome == nil, let pcm = buffer as? AVAudioPCMBuffer else { return }
            if pcm.frameLength == 0 {
                settle(frames > 0 ? .success(()) : .failure(Failure.noAudio))
                return
            }
            do {
                if file == nil {
                    file = try AVAudioFile(forWriting: url, settings: pcm.format.settings,
                                           commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
                }
                try file?.write(from: pcm)
                frames += AVAudioFramePosition(pcm.frameLength)
            } catch {
                settle(.failure(error))
            }
        }

        func finish(_ result: Result<Void, Error>) {
            lock.lock(); defer { lock.unlock() }
            settle(result)
        }

        private func settle(_ result: Result<Void, Error>) {
            guard outcome == nil else { return }
            outcome = result
            file = nil                      // closes and flushes the file before anyone reads it
            continuation?.resume(with: result)
            continuation = nil
        }
    }
}

@Observable
final class QwenSelfTestRunner {
    /// Fixed, digit-free Mandarin so the expected text has one written form.
    nonisolated static let sentence = "今天天气很好，我们一起去公园散步。"
    nonisolated static let defaultTimeout: Duration = .seconds(150)

    nonisolated enum Step: Equatable { case checking, synthesizing, recognizing, cancelling }
    nonisolated enum Failure: Equatable { case busy, noServer, serverIsFolder, noModel, loadFailed, synthesisFailed, empty, mismatch, timedOut, cancelled }
    nonisolated enum State: Equatable {
        case idle
        case running(Step)
        case passed(heard: String, seconds: Double)
        case failed(Failure, heard: String?, seconds: Double?)
    }

    struct Dependencies {
        /// Quick file checks before any work: which piece is missing, if any.
        var preflight: (_ serverPath: String) -> Failure?
        /// What the program and model files look like now; a finished result only stands while this is unchanged.
        var fingerprint: (_ serverPath: String) -> String
        var synthesize: @Sendable (_ text: String, _ url: URL) async throws -> Void
        var makeRecognizer: () -> any QwenSelfTestRecognizing
        var timeout: Duration
        /// Each run makes one folder of its own in here and removes it when done.
        var tempRoot: URL

        static var live: Dependencies {
            Dependencies(
                preflight: QwenSelfTestRunner.livePreflight,
                fingerprint: QwenSelfTestRunner.liveFingerprint,
                synthesize: { try await QwenSelfTestSpeech.synthesize($0, to: $1) },
                makeRecognizer: { QwenSelfTestLiveRecognizer() },
                timeout: QwenSelfTestRunner.defaultTimeout,
                tempRoot: FileManager.default.temporaryDirectory)
        }
    }

    private(set) var state: State = .idle
    private let deps: Dependencies
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var recognizer: (any QwenSelfTestRecognizing)?
    @ObservationIgnored private var testedFingerprint: String?
    /// Set when the run was stopped because something changed under it: it ends with no result at all.
    @ObservationIgnored private var discard = false

    init(_ deps: Dependencies = .live) { self.deps = deps }

    var isRunning: Bool { if case .running = state { true } else { false } }

    /// Starts one run. Ignored while one is running; refused (not queued) while the app is
    /// transcribing or recording, so it never competes with real work.
    func start(serverPath: String, busy: Bool) {
        guard !isRunning else { return }
        if busy { state = .failed(.busy, heard: nil, seconds: nil); return }
        state = .running(.checking)
        testedFingerprint = deps.fingerprint(serverPath)
        discard = false
        if let missing = deps.preflight(serverPath) { state = .failed(missing, heard: nil, seconds: nil); return }

        let folder = deps.tempRoot.appendingPathComponent("revive-qwen-self-test-\(UUID().uuidString)", isDirectory: true)
        let audio = folder.appendingPathComponent("sentence.caf")
        let recognizer = deps.makeRecognizer()
        self.recognizer = recognizer
        let synthesize = deps.synthesize
        let deadline = ContinuousClock.now.advanced(by: deps.timeout)
        let started = ContinuousClock.now

        task = Task { [weak self] in
            let outcome: State
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                self?.advance(.synthesizing)
                do {
                    try await Self.race(until: deadline, onTimeout: {}) { try await synthesize(Self.sentence, audio) }
                    guard Self.hasAudio(audio) else { throw QwenSelfTestSpeech.Failure.noAudio }
                } catch { throw Stage.synthesis(error) }
                self?.advance(.recognizing)
                let heard: String
                do {
                    heard = try await Self.race(until: deadline, onTimeout: { await recognizer.stop() }) {
                        try await recognizer.recognize(audio, serverPath: serverPath)
                    }
                } catch { throw Stage.recognition(error) }
                let seconds = Self.seconds(since: started)
                if Task.isCancelled { outcome = .failed(.cancelled, heard: nil, seconds: nil) }
                else if heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { outcome = .failed(.empty, heard: nil, seconds: seconds) }
                else if Self.matches(heard) { outcome = .passed(heard: heard, seconds: seconds) }
                else { outcome = .failed(.mismatch, heard: heard, seconds: seconds) }
            } catch {
                let reason: Failure = Task.isCancelled ? .cancelled : Self.failure(for: error)
                outcome = .failed(reason, heard: nil, seconds: reason == .cancelled ? nil : Self.seconds(since: started))
            }
            // Clean up before reporting: the private server is stopped and the temporary audio removed
            // whatever happened, so a finished state always means nothing is left behind.
            await recognizer.stop()
            try? FileManager.default.removeItem(at: folder)
            guard let self else { return }
            self.state = self.discard ? .idle : outcome
            self.discard = false
            self.task = nil
            self.recognizer = nil
        }
    }

    /// Stops a run; it ends as cancelled once its server is stopped and its audio removed.
    func cancel() {
        guard isRunning, let task else { return }
        state = .running(.cancelling)
        task.cancel()
        if let recognizer { Task { await recognizer.stop() } }
    }

    /// Drops a finished result (page re-entered). A running test is left alone.
    func forget() {
        guard !isRunning else { return }
        state = .idle
    }

    /// Something the test depends on changed (path, download, install) or real work started:
    /// a running test is cancelled and ends with no result; a finished one is dropped.
    func invalidate() {
        if isRunning {
            discard = true
            cancel()
        } else {
            state = .idle
        }
    }

    /// Called when the window comes back to the front: the result stays only if the program and
    /// model files are the ones that were tested.
    func refresh(serverPath: String) {
        guard state != .idle, deps.fingerprint(serverPath) != testedFingerprint else { return }
        invalidate()
    }

    /// For tests: waits for the current run, cleanup included.
    func finish() async { await task?.value }

    private func advance(_ step: Step) {
        if case .running(let current) = state, current != .cancelling, current != step { state = .running(step) }
    }

    // MARK: Pure parts

    /// Quick file checks. `locateServer` accepts anything executable, folders included, so a folder
    /// is caught here before the model is loaded.
    nonisolated static func livePreflight(serverPath: String) -> Failure? {
        guard let server = QwenASR.locateServer(custom: serverPath) else { return .noServer }
        if isFolder(server) { return .serverIsFolder }
        guard let files = QwenASR.locateModel(), !isFolder(files.model), !isFolder(files.projector) else { return .noModel }
        return nil
    }

    nonisolated static func liveFingerprint(serverPath: String) -> String {
        let files = QwenASR.locateModel()
        let urls = [QwenASR.locateServer(custom: serverPath), files?.model, files?.projector]
        let parts = urls.map { url -> String in
            guard let url else { return "-" }
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
            return "\(url.path)|\(v?.fileSize ?? -1)|\(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(v?.isDirectory ?? false)"
        }
        return ([serverPath] + parts).joined(separator: "\n")
    }

    nonisolated private static func isFolder(_ url: URL) -> Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue
    }

    nonisolated private enum Stage: Error { case synthesis(Error), recognition(Error) }
    nonisolated private struct TimedOut: Error {}

    nonisolated static func failure(for error: Error) -> Failure {
        switch error {
        case Stage.synthesis(let inner):
            return inner is TimedOut ? .timedOut : inner is CancellationError ? .cancelled : .synthesisFailed
        case Stage.recognition(let inner):
            if inner is TimedOut { return .timedOut }
            if inner is CancellationError { return .cancelled }
            switch inner as? ASRError {
            case .noServer?: return .noServer
            case .noModel?: return .noModel
            case .badAudio?: return .synthesisFailed
            default: return .loadFailed
            }
        default:
            return .synthesisFailed     // the temporary folder could not be made
        }
    }

    /// Punctuation, symbols and spaces do not count; everything else must match exactly.
    nonisolated static func normalized(_ text: String) -> String {
        let skip = CharacterSet.punctuationCharacters.union(.symbols).union(.whitespacesAndNewlines)
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !skip.contains($0) })).lowercased()
    }

    nonisolated static func matches(_ heard: String, expected: String = sentence) -> Bool {
        let h = normalized(heard)
        return !h.isEmpty && h == normalized(expected)
    }

    nonisolated private static func hasAudio(_ url: URL) -> Bool {
        ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) > 0
    }

    nonisolated private static func seconds(since start: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: .now).components
        return Double(d.seconds) + Double(d.attoseconds) / 1e18
    }

    /// Runs `operation` until `deadline`. On time-out `onTimeout` runs first (to stop a server
    /// that may be stuck loading), then `TimedOut` is thrown.
    nonisolated private static func race<T: Sendable>(until deadline: ContinuousClock.Instant,
                                                     onTimeout: @escaping @Sendable () async -> Void,
                                                     _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                await onTimeout()
                throw TimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }
}

// MARK: View

/// The compact card under the transcription card in Settings → Models.
struct QwenSelfTestCard: View {
    @Environment(BeanStore.self) private var store
    @Environment(Dictation.self) private var dictation
    @State private var runner = QwenSelfTestRunner()

    private static let table = "QwenSelfTest"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "text.badge.checkmark").font(.system(size: 16)).foregroundStyle(.secondary)
                    .frame(width: 26).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("试转一句", tableName: Self.table).font(.body.weight(.semibold))
                    Text("让这台 Mac 念一句中文，交给本机 Qwen3‑ASR 识别，看模型能不能用。不录音、不上传，也不改你的设置。", tableName: Self.table)
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                actionButton
            }
            if runner.state != .idle { details.padding(.leading, 36) }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(radius: Theme.Radius.panel)
        .onAppear { runner.forget() }
        .onDisappear { runner.invalidate() }
        // What was tested changed: stop a running test and drop any result.
        .onChange(of: store.settings.llamaServerPath) { runner.invalidate() }
        .onChange(of: store.asrAvailable) { runner.invalidate() }
        .onChange(of: store.asrJob == nil) { runner.invalidate() }
        .onChange(of: store.serverInstall == nil) { runner.invalidate() }
        // Real work started: give way to it.
        .onChange(of: store.isRecording) { _, on in if on { runner.invalidate() } }
        .onChange(of: store.liveActive) { _, on in if on { runner.invalidate() } }
        .onChange(of: store.stages.isEmpty) { _, idle in if !idle { runner.invalidate() } }
        // Files may have changed while the app was in the background.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            runner.refresh(serverPath: store.settings.llamaServerPath)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            runner.refresh(serverPath: store.settings.llamaServerPath)
        }
    }

    @ViewBuilder private var actionButton: some View {
        switch runner.state {
        case .running(.cancelling):
            Button { } label: { Text("正在取消…", tableName: Self.table) }.disabled(true)
        case .running:
            Button { runner.cancel() } label: { Text("取消", tableName: Self.table) }
        case .idle:
            Button { start() } label: { Text("试转一句", tableName: Self.table) }
        case .passed, .failed:
            Button { start() } label: { Text("再试一次", tableName: Self.table) }
        }
    }

    @ViewBuilder private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            row(String(localized: "原句", table: Self.table), QwenSelfTestRunner.sentence)
            switch runner.state {
            case .idle:
                EmptyView()
            case .running(let step):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(stepText(step)).foregroundStyle(.secondary)
                }
            case .passed(let heard, let seconds):
                row(String(localized: "识别结果", table: Self.table), heard)
                row(String(localized: "用时", table: Self.table), secondsText(seconds))
                Label { Text("通过：本机模型能正常识别。", tableName: Self.table) } icon: { Image(systemName: "checkmark.circle.fill") }
                    .foregroundStyle(.green)
            case .failed(let reason, let heard, let seconds):
                if reason == .empty || reason == .mismatch {
                    row(String(localized: "识别结果", table: Self.table), heard ?? String(localized: "（没有文字）", table: Self.table))
                }
                if let seconds { row(String(localized: "用时", table: Self.table), secondsText(seconds)) }
                Label { Text(Self.headline(reason)) } icon: { Image(systemName: reason == .cancelled ? "xmark.circle" : "exclamationmark.triangle.fill") }
                    .foregroundStyle(reason == .cancelled ? Color.secondary : Theme.amber)
                Text(Self.nextStep(reason)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary).frame(minWidth: 64, alignment: .leading)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func start() {
        let dictating: Bool = switch dictation.phase {
        case .preparing, .listening, .working: true
        default: false
        }
        // `worker` is not observed, so this is read at the moment of the click.
        let busy = store.worker != nil || store.liveActive || store.live != nil || store.macLiveFeed != nil
            || store.isRecording || dictating || !store.stages.isEmpty
            || store.asrJob != nil || store.serverInstall != nil      // model downloading, llama.cpp installing
        runner.start(serverPath: store.settings.llamaServerPath, busy: busy)
    }

    private func stepText(_ step: QwenSelfTestRunner.Step) -> String {
        switch step {
        case .checking: String(localized: "正在检查程序和模型文件…", table: Self.table)
        case .synthesizing: String(localized: "正在用系统语音合成这句话…", table: Self.table)
        case .recognizing: String(localized: "正在加载模型并识别，第一次可能要半分钟…", table: Self.table)
        case .cancelling: String(localized: "正在取消…", table: Self.table)
        }
    }

    private func secondsText(_ seconds: Double) -> String {
        let value = seconds.formatted(.number.precision(.fractionLength(1)))
        return String(localized: "\(value) 秒", table: Self.table)
    }

    static func headline(_ reason: QwenSelfTestRunner.Failure) -> String {
        switch reason {
        case .busy: String(localized: "现在正在转写、录音或下载安装，没有开始。", table: table)
        case .noServer: String(localized: "没找到本机推理程序 llama.cpp。", table: table)
        case .serverIsFolder: String(localized: "填的 llama-server 位置是一个文件夹，不是程序。", table: table)
        case .noModel: String(localized: "没找到 Qwen3‑ASR 模型文件。", table: table)
        case .loadFailed: String(localized: "模型没能加载或没有回应。", table: table)
        case .synthesisFailed: String(localized: "这台 Mac 没能合成这句话。", table: table)
        case .empty: String(localized: "没有识别出文字。", table: table)
        case .mismatch: String(localized: "识别结果和原句不一致。", table: table)
        case .timedOut: String(localized: "等太久还没有结果，已停止。", table: table)
        case .cancelled: String(localized: "已取消。", table: table)
        }
    }

    static func nextStep(_ reason: QwenSelfTestRunner.Failure) -> String {
        switch reason {
        case .busy: String(localized: "等录音、转写或下载安装做完再试。", table: table)
        case .noServer: String(localized: "在上面「本机运行环境」里安装 llama.cpp，或填写它的位置，再试一次。", table: table)
        case .serverIsFolder: String(localized: "在上面「本机运行环境 › 高级」里填 llama-server 程序本身的路径（例如 /opt/homebrew/bin/llama-server），或者清空让闻笺自己找，再试一次。", table: table)
        case .noModel: String(localized: "在上面的转写卡里下载模型，下完再试一次。", table: table)
        case .loadFailed: String(localized: "关掉占内存多的 App 后再试一次；还不行，在上面点「重新检查」，看推理程序和模型是不是都已就绪。", table: table)
        case .synthesisFailed: String(localized: "在「系统设置 › 辅助功能 › 朗读内容」里添加一个中文声音，再试一次。", table: table)
        case .empty, .mismatch: String(localized: "再试一次；连着几次都不对，再到上面看模型是不是已下载完整。", table: table)
        case .timedOut: String(localized: "关掉占内存多的 App 后再试一次。", table: table)
        case .cancelled: String(localized: "需要时点「再试一次」。", table: table)
        }
    }
}

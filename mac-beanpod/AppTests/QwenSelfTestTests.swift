import Foundation
import Testing
@testable import RevivePodApp

/// "Try a sentence" in Settings → Models (#272; test-spec.md T-M5-80). Every test here uses
/// stand-ins for the voice and the recogniser: a pass here is not a real model run. The two
/// live tests at the end run only when asked for (see `live`), so CI needs no model.
@MainActor
struct QwenSelfTestTests {
    /// A recogniser that answers as told and records what it was asked.
    actor FakeRecognizer: QwenSelfTestRecognizing {
        nonisolated enum Behaviour: Sendable { case answer(String), fail(ASRError), hang }
        let behaviour: Behaviour
        private(set) var calls = 0
        private(set) var stops = 0
        private(set) var sawAudio = false
        init(_ behaviour: Behaviour) { self.behaviour = behaviour }

        func recognize(_ audio: URL, serverPath: String) async throws -> String {
            calls += 1
            sawAudio = FileManager.default.fileExists(atPath: audio.path)
            switch behaviour {
            case .answer(let text): return text
            case .fail(let error): throw error
            case .hang:
                try await Task.sleep(for: .seconds(3600))
                return QwenSelfTestRunner.sentence
            }
        }

        func stop() async { stops += 1 }
    }

    /// Counts calls from a `@Sendable` closure.
    nonisolated final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Records a failure with an explicit `String` comment.
    func fail(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        Issue.record(Comment(rawValue: text), sourceLocation: sourceLocation)
    }

    /// The fingerprint the stand-in "files" have; tests change it to simulate a moved model or new path.
    nonisolated final class Files: @unchecked Sendable {
        private let lock = NSLock()
        private var value = "v1"
        var current: String { lock.lock(); defer { lock.unlock() }; return value }
        func change(_ to: String) { lock.lock(); value = to; lock.unlock() }
    }

    struct Rig {
        let runner: QwenSelfTestRunner
        let recognizer: FakeRecognizer
        let synthesized: Counter
        let files: Files
        let root: URL

        /// Folders this rig's runs left in its own temp root (should always be none after a run).
        var leftovers: [String] { (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] }
    }

    func rig(_ behaviour: FakeRecognizer.Behaviour,
             preflight: QwenSelfTestRunner.Failure? = nil,
             synthesis: (@Sendable (URL) async throws -> Void)? = nil,
             timeout: Duration = .seconds(30)) throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("qwen-self-test-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let recognizer = FakeRecognizer(behaviour)
        let counter = Counter()
        let files = Files()
        let write: @Sendable (URL) async throws -> Void = synthesis ?? { url in try Data([1, 2, 3, 4]).write(to: url) }
        let runner = QwenSelfTestRunner(.init(
            preflight: { _ in preflight },
            fingerprint: { path in path + "|" + files.current },
            synthesize: { _, url in counter.bump(); try await write(url) },
            makeRecognizer: { recognizer },
            timeout: timeout,
            tempRoot: root))
        return Rig(runner: runner, recognizer: recognizer, synthesized: counter, files: files, root: root)
    }

    @Test func passesWhenOnlyPunctuationAndSpacesDiffer() async throws {
        let r = try rig(.answer("今天 天气很好 我们一起去公园散步"))
        r.runner.start(serverPath: "", busy: false)
        await r.runner.finish()
        guard case .passed(let heard, let seconds) = r.runner.state else { fail("\(r.runner.state)"); return }
        #expect(heard == "今天 天气很好 我们一起去公园散步")
        #expect(seconds >= 0)
        #expect(await r.recognizer.sawAudio)
        #expect(await r.recognizer.stops >= 1)
        #expect(r.leftovers.isEmpty)
    }

    @Test func emptyAndWrongTextFail() async throws {
        for (answer, expected) in [("", QwenSelfTestRunner.Failure.empty), ("  ", .empty),
                                   ("。，", .mismatch), ("今天天气不好", .mismatch)] {
            let r = try rig(.answer(answer))
            r.runner.start(serverPath: "", busy: false)
            await r.runner.finish()
            guard case .failed(let reason, _, _) = r.runner.state else { fail("\(answer): \(r.runner.state)"); continue }
            #expect(reason == expected, "\(answer)")
            #expect(r.leftovers.isEmpty)
        }
    }

    @Test func missingProgramOrModelStopsBeforeAnyWork() async throws {
        for missing in [QwenSelfTestRunner.Failure.noServer, .noModel] {
            let r = try rig(.answer(QwenSelfTestRunner.sentence), preflight: missing)
            r.runner.start(serverPath: "/nowhere", busy: false)
            await r.runner.finish()
            #expect(r.runner.state == .failed(missing, heard: nil, seconds: nil))
            #expect(r.synthesized.count == 0)
            #expect(await r.recognizer.calls == 0)
        }
    }

    @Test func busyAppIsNotInterrupted() async throws {
        let r = try rig(.answer(QwenSelfTestRunner.sentence))
        r.runner.start(serverPath: "", busy: true)
        await r.runner.finish()
        #expect(r.runner.state == .failed(.busy, heard: nil, seconds: nil))
        #expect(r.synthesized.count == 0)
        #expect(await r.recognizer.calls == 0)
    }

    @Test func recognizerErrorsAreFailures() async throws {
        let cases: [(ASRError, QwenSelfTestRunner.Failure)] = [
            (.noServer, .noServer), (.noModel, .noModel), (.startFailed("x"), .loadFailed),
            (.http(500, "x"), .loadFailed), (.badAudio, .synthesisFailed),
        ]
        for (error, expected) in cases {
            let r = try rig(.fail(error))
            r.runner.start(serverPath: "", busy: false)
            await r.runner.finish()
            guard case .failed(let reason, _, _) = r.runner.state else { fail("\(error): \(r.runner.state)"); continue }
            #expect(reason == expected, "\(error)")
            #expect(await r.recognizer.stops >= 1)
            #expect(r.leftovers.isEmpty)
        }
    }

    @Test func synthesisFailureNeverReachesTheModel() async throws {
        struct NoVoice: Error {}
        let synthesisCases: [@Sendable (URL) async throws -> Void] = [
            { @Sendable _ in throw NoVoice() },
            { @Sendable _ in /* writes nothing */ },
        ]
        for synthesis in synthesisCases {
            let r = try rig(.answer(QwenSelfTestRunner.sentence), synthesis: synthesis)
            r.runner.start(serverPath: "", busy: false)
            await r.runner.finish()
            guard case .failed(let reason, _, _) = r.runner.state else { fail("\(r.runner.state)"); continue }
            #expect(reason == .synthesisFailed)
            #expect(await r.recognizer.calls == 0)
            #expect(r.leftovers.isEmpty)
        }
    }

    @Test func timeOutStopsTheServerAndCleansUp() async throws {
        let r = try rig(.hang, timeout: .milliseconds(200))
        r.runner.start(serverPath: "", busy: false)
        await r.runner.finish()
        guard case .failed(let reason, _, _) = r.runner.state else { fail("\(r.runner.state)"); return }
        #expect(reason == .timedOut)
        #expect(await r.recognizer.stops >= 1)
        #expect(r.leftovers.isEmpty)
    }

    @Test func slowSynthesisAlsoTimesOut() async throws {
        let r = try rig(.answer(QwenSelfTestRunner.sentence), synthesis: { _ in try await Task.sleep(for: .seconds(3600)) },
                        timeout: .milliseconds(200))
        r.runner.start(serverPath: "", busy: false)
        await r.runner.finish()
        guard case .failed(let reason, _, _) = r.runner.state else { fail("\(r.runner.state)"); return }
        #expect(reason == .timedOut)
        #expect(await r.recognizer.calls == 0)
        #expect(r.leftovers.isEmpty)
    }

    @Test func cancelEndsAsCancelledAndCleansUp() async throws {
        let r = try rig(.hang)
        r.runner.start(serverPath: "", busy: false)
        // Wait until the stand-in model is actually working.
        for _ in 0..<200 {
            if await r.recognizer.calls > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await r.recognizer.calls == 1)
        r.runner.cancel()
        #expect(r.runner.state == .running(.cancelling))
        await r.runner.finish()
        #expect(r.runner.state == .failed(.cancelled, heard: nil, seconds: nil))
        #expect(await r.recognizer.stops >= 1)
        #expect(r.leftovers.isEmpty)
    }

    @Test func secondStartWhileRunningIsIgnored() async throws {
        let r = try rig(.hang)
        r.runner.start(serverPath: "", busy: false)
        r.runner.start(serverPath: "", busy: false)
        r.runner.forget()                       // a running test is not dropped
        #expect(r.runner.isRunning)
        r.runner.cancel()
        await r.runner.finish()
        #expect(r.synthesized.count <= 1)
        #expect(await r.recognizer.calls <= 1)
    }

    @Test func forgetDropsAFinishedResult() async throws {
        let r = try rig(.answer(QwenSelfTestRunner.sentence))
        r.runner.start(serverPath: "", busy: false)
        await r.runner.finish()
        guard case .passed = r.runner.state else { fail("\(r.runner.state)"); return }
        r.runner.forget()
        #expect(r.runner.state == .idle)
    }

    @Test func changeDuringARunCancelsItAndLeavesNoResult() async throws {
        let r = try rig(.hang)
        r.runner.start(serverPath: "", busy: false)
        for _ in 0..<200 {
            if await r.recognizer.calls > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        r.runner.invalidate()                   // e.g. the llama-server path was edited mid-run
        await r.runner.finish()
        #expect(r.runner.state == .idle)
        #expect(await r.recognizer.stops >= 1)
        #expect(r.leftovers.isEmpty)
        // The next run starts clean and reports its own result.
        r.runner.start(serverPath: "", busy: true)
        #expect(r.runner.state == .failed(.busy, heard: nil, seconds: nil))
    }

    @Test func invalidateDropsAFinishedPass() async throws {
        let r = try rig(.answer(QwenSelfTestRunner.sentence))
        r.runner.start(serverPath: "/a", busy: false)
        await r.runner.finish()
        guard case .passed = r.runner.state else { fail(String(describing: r.runner.state)); return }
        r.runner.invalidate()
        #expect(r.runner.state == .idle)
    }

    @Test func focusBackKeepsAPassOnlyForTheSameFiles() async throws {
        let r = try rig(.answer(QwenSelfTestRunner.sentence))
        r.runner.start(serverPath: "/a", busy: false)
        await r.runner.finish()
        r.runner.refresh(serverPath: "/a")      // nothing changed
        guard case .passed = r.runner.state else { fail(String(describing: r.runner.state)); return }
        r.runner.refresh(serverPath: "/b")      // another program
        #expect(r.runner.state == .idle)

        r.runner.start(serverPath: "/a", busy: false)
        await r.runner.finish()
        r.files.change("v2")                    // model replaced while the app was in the background
        r.runner.refresh(serverPath: "/a")
        #expect(r.runner.state == .idle)
    }

    @Test func aFolderIsNotTheProgram() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("qwen-self-test-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // macOS reports folders as executable, so `locateServer` returns it; the pre-check must not.
        #expect(QwenSelfTestRunner.livePreflight(serverPath: folder.path) == .serverIsFolder)
    }

    @Test func matchingIgnoresOnlyPunctuationAndSpace() {
        #expect(QwenSelfTestRunner.matches("今天天气很好，我们一起去公园散步。"))
        #expect(QwenSelfTestRunner.matches("今天天气很好 我们一起去公园散步!"))
        #expect(!QwenSelfTestRunner.matches(""))
        #expect(!QwenSelfTestRunner.matches("今天天气很好，我们一起去公园散步。今天"))
        #expect(!QwenSelfTestRunner.matches("今天天气很好，我们一起去公園散步。"))
    }

    @Test func everyFailureHasTextAndANextStep() {
        let all: [QwenSelfTestRunner.Failure] = [.busy, .noServer, .serverIsFolder, .noModel, .loadFailed, .synthesisFailed,
                                                 .empty, .mismatch, .timedOut, .cancelled]
        for reason in all {
            #expect(!QwenSelfTestCard.headline(reason).isEmpty)
            #expect(!QwenSelfTestCard.nextStep(reason).isEmpty)
        }
    }

    // MARK: Live, on a Mac with llama.cpp and the model (off unless asked for)

    /// `TEST_RUNNER_REVIVE_QWEN_SELF_TEST=1 xcodebuild test …` turns these on.
    nonisolated static let live = ProcessInfo.processInfo.environment["REVIVE_QWEN_SELF_TEST"] == "1"

    /// The whole real path: system voice → private QwenASR → match, then proof that its server exited.
    @Test(.enabled(if: live)) func liveRunPasses() async throws {
        let recognizer = QwenSelfTestLiveRecognizer()
        var deps = QwenSelfTestRunner.Dependencies.live
        deps.makeRecognizer = { recognizer }
        let runner = QwenSelfTestRunner(deps)
        runner.start(serverPath: ProcessInfo.processInfo.environment["REVIVE_QWEN_SERVER"] ?? "", busy: false)
        await runner.finish()
        print("QwenSelfTest live:", runner.state)
        print("QwenSelfTest live processes: wrapper", await recognizer.wrapper as Any, "servers", await recognizer.servers,
              "left running", await recognizer.leftRunning)
        guard case .passed = runner.state else { fail(String(describing: runner.state)); return }
        #expect(await recognizer.wrapper != nil)
        #expect(await !recognizer.servers.isEmpty)
        #expect(await !recognizer.leftRunning)
    }

    /// Cancel while the real model is loading or recognising: ends as cancelled and its server exits.
    @Test(.enabled(if: live)) func liveCancelStopsItsServer() async throws {
        let recognizer = QwenSelfTestLiveRecognizer()
        var deps = QwenSelfTestRunner.Dependencies.live
        deps.makeRecognizer = { recognizer }
        let runner = QwenSelfTestRunner(deps)
        runner.start(serverPath: ProcessInfo.processInfo.environment["REVIVE_QWEN_SERVER"] ?? "", busy: false)
        for _ in 0..<300 {
            if await !recognizer.servers.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        runner.cancel()
        await runner.finish()
        print("QwenSelfTest live cancel:", runner.state, "wrapper", await recognizer.wrapper as Any,
              "servers", await recognizer.servers, "left running", await recognizer.leftRunning)
        #expect(runner.state == .failed(.cancelled, heard: nil, seconds: nil))
        #expect(await !recognizer.servers.isEmpty)
        #expect(await !recognizer.leftRunning)
    }

    /// A real local sample (`REVIVE_QWEN_SELF_TEST_AUDIO`) through the same private recogniser;
    /// with `REVIVE_QWEN_SELF_TEST_EXPECT` the result must match it.
    @Test(.enabled(if: live && ProcessInfo.processInfo.environment["REVIVE_QWEN_SELF_TEST_AUDIO"] != nil))
    func liveSampleIsRecognized() async throws {
        let env = ProcessInfo.processInfo.environment
        let recognizer = QwenSelfTestLiveRecognizer()
        let heard: String
        do {
            heard = try await recognizer.recognize(URL(fileURLWithPath: env["REVIVE_QWEN_SELF_TEST_AUDIO"]!),
                                                   serverPath: env["REVIVE_QWEN_SERVER"] ?? "")
        } catch {
            await recognizer.stop()
            throw error
        }
        await recognizer.stop()
        print("QwenSelfTest sample heard:", heard)
        #expect(!heard.isEmpty)
        #expect(await !recognizer.leftRunning)
        if let expected = env["REVIVE_QWEN_SELF_TEST_EXPECT"] { #expect(QwenSelfTestRunner.matches(heard, expected: expected)) }
    }
}

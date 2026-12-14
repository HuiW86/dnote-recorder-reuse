import Foundation

/// What local Qwen3-ASR still needs on this Mac (#271): the llama-server program and the two model
/// files, checked separately so the UI can say "only one step is missing" instead of asking for a
/// download the user already has.
///
/// Looking only reads the file system: no install, no network, no permission prompt, no engine
/// change, no file removed. "Ready" means the files are in place and can be tried; whether
/// recognition actually works is a separate check (it needs the server to start).
nonisolated struct LocalASRCheck: Equatable, Sendable {
    enum Server: Equatable, Sendable {
        /// An executable llama-server. `borrowed` when it ships inside another app.
        case found(URL, borrowed: Bool)
        /// The user typed a location that is not an executable file, and no other copy exists.
        case customInvalid(String)
        /// The user typed a location that is a folder. QwenASR would pick it before any other copy
        /// and fail to start, so this is never ready, even when Homebrew has a copy.
        case customIsFolder(String)
        case missing
    }

    enum Model: Equatable, Sendable {
        /// Both files, each the size the project's list gives. `borrowed` when they come from
        /// another app's folder.
        case ready(URL, borrowed: Bool)
        /// Some files are in our folder, some are not (an interrupted download, or one deleted).
        case incomplete(missing: [String])
        /// Both files exist but at least one differs in size from the list. We cannot tell why,
        /// so the UI must not call them damaged.
        case sizeMismatch(URL, names: [String])
        /// The size could not be read; the files may still be fine.
        case unknownSize(URL, names: [String])
        case missing
    }

    /// The one thing to do next, in the order the user should do it.
    enum Next: Equatable, Sendable {
        case ready
        case installServer
        case downloadModel
        case installServerAndDownloadModel
        case fixCustomPath
        case checkModelFiles
    }

    var server: Server
    var model: Model
    /// The user's own location does not work, but another copy was found and is used instead.
    var customIgnored: String?

    var serverReady: Bool { if case .found = server { true } else { false } }
    var modelReady: Bool { if case .ready = model { true } else { false } }
    var ready: Bool { serverReady && modelReady }

    var next: Next {
        switch (server, model) {
        case (.customInvalid, _), (.customIsFolder, _): .fixCustomPath
        case (_, .sizeMismatch), (_, .unknownSize): .checkModelFiles
        case (.found, .ready): .ready
        case (.found, _): .downloadModel
        case (.missing, .ready): .installServer
        case (.missing, _): .installServerAndDownloadModel
        }
    }

    // MARK: Inspection

    /// `defaultServer` is what `QwenASR.locateServer(custom: "")` finds (Homebrew, then a copy
    /// inside another app). The user's own path is judged here so a broken one can be named.
    static func inspect(custom: String, folders: [URL], files: [ModelFile],
                        defaultServer: URL?) -> LocalASRCheck {
        let fm = FileManager.default
        var server = Server.missing
        var ignored: String?
        // Not trimmed: QwenASR uses the text exactly as typed, so a stray space must show up here too.
        if !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let url = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if exists, isDir.boolValue {
                server = .customIsFolder(custom)
            } else if exists, fm.isExecutableFile(atPath: url.path) {
                server = .found(url, borrowed: borrowed(url))
            } else if let fallback = defaultServer {
                server = .found(fallback, borrowed: borrowed(fallback))
                ignored = custom
            } else {
                server = .customInvalid(custom)
            }
        } else if let fallback = defaultServer {
            server = .found(fallback, borrowed: borrowed(fallback))
        }
        return LocalASRCheck(server: server, model: inspectModel(folders: folders, files: files), customIgnored: ignored)
    }

    /// Mirrors `QwenASR.locateModel`: the first folder holding every file is the one transcription
    /// would use, so that is the one whose sizes count. A partly filled first folder (ours) is
    /// reported only when no folder is complete.
    static func inspectModel(folders: [URL], files: [ModelFile]) -> Model {
        let fm = FileManager.default
        for (i, folder) in folders.enumerated() {
            let present = files.filter { fm.fileExists(atPath: folder.appendingPathComponent($0.name).path) }
            guard present.count == files.count, !files.isEmpty else { continue }
            var wrong: [String] = [], unknown: [String] = []
            for f in files {
                // attributesOfItem does not follow a symlink (older setups link the model in from
                // elsewhere), so read the file the link points to, and only count a regular file.
                let target = folder.appendingPathComponent(f.name).resolvingSymlinksInPath()
                let attrs = try? fm.attributesOfItem(atPath: target.path)
                guard let attrs, let size = (attrs[.size] as? NSNumber)?.int64Value else { unknown.append(f.name); continue }
                if attrs[.type] as? FileAttributeType != .typeRegular || size != f.size { wrong.append(f.name) }
            }
            if !wrong.isEmpty { return .sizeMismatch(folder, names: wrong) }
            if !unknown.isEmpty { return .unknownSize(folder, names: unknown) }
            return .ready(folder, borrowed: i > 0)
        }
        if let ours = folders.first {
            let missing = files.filter { !fm.fileExists(atPath: ours.appendingPathComponent($0.name).path) }.map(\.name)
            if !missing.isEmpty, missing.count < files.count { return .incomplete(missing: missing) }
        }
        return .missing
    }

    private static func borrowed(_ url: URL) -> Bool { url.path.hasPrefix("/Applications/") }

    /// The model folders QwenASR reads, ours first.
    static var modelFolders: [URL] {
        [QwenASR.modelFolder, FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/so.cap.desktop/transcription_models/qwen3-asr-0.6b")]
    }

    // MARK: Words

    /// One line for the status: what is there and the one step left.
    var headline: String {
        switch next {
        case .ready: String(localized: "运行程序和模型都在，可以试用本机转写")
        case .installServer: String(localized: "模型已下载，只需安装运行程序")
        case .downloadModel:
            if case .incomplete(let missing) = model {
                String(localized: "运行程序已就绪，模型还差 \(missing.count) 个文件")
            } else {
                String(localized: "运行程序已就绪，只需下载模型（约 1 GB）")
            }
        case .installServerAndDownloadModel: String(localized: "需要安装运行程序，并下载模型（约 1 GB）")
        case .fixCustomPath: String(localized: "你指定的运行程序位置用不了")
        case .checkModelFiles: String(localized: "模型文件需要核对")
        }
    }

    /// A short reason for places outside Settings (dictation, live text, the transcription toast).
    var shortReason: String {
        switch next {
        case .ready: String(localized: "本机转写可以试用。")
        case .installServer: String(localized: "模型已下载，还差运行程序 llama.cpp。到 设置 → 模型 安装或指定它的位置。")
        case .downloadModel: String(localized: "运行程序已就绪，还差 Qwen 模型。到 设置 → 模型 下载。")
        case .installServerAndDownloadModel: String(localized: "本机转写还没装好：需要运行程序和模型。到 设置 → 模型 看下一步。")
        case .fixCustomPath: String(localized: "设置里指定的运行程序位置用不了。到 设置 → 模型 改一下或清空。")
        case .checkModelFiles: String(localized: "模型文件大小和清单对不上。到 设置 → 模型 看看。")
        }
    }

    /// Details for the expanded view: what was found, so the user can tell the two apart.
    var detail: String {
        switch model {
        case .incomplete(let missing):
            String(localized: "还缺：\(missing.joined(separator: "、"))。点「下载」只下缺的，已有的不会重下。")
        case .sizeMismatch(_, let names):
            String(localized: "\(names.joined(separator: "、")) 的大小和项目清单不一致，没法确认能不能用。可以在访达里看看；挪走后点「下载」会重新下。")
        case .unknownSize(_, let names):
            String(localized: "读不到 \(names.joined(separator: "、")) 的大小，没法确认是否完整。可以点「重新检查」再试。")
        default: ""
        }
    }
}

/// Runs one program with fixed arguments (never a shell string) and gives up after `timeout`,
/// so an install cannot spin forever. Output goes to a temporary file, not a pipe: Homebrew's
/// child processes can keep a pipe open after the program itself is stopped.
nonisolated enum BoundedProcess {
    struct Result: Equatable, Sendable {
        var status: Int32
        var timedOut: Bool
        var output: String
        var ok: Bool { !timedOut && status == 0 }
    }

    static func run(_ executable: URL, _ arguments: [String], timeout: Duration,
                    environment: [String: String]? = nil) async -> Result {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("revive-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: log) }
        guard let handle = try? FileHandle(forWritingTo: log) else { return Result(status: -1, timedOut: false, output: "") }
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        if let environment { p.environment = environment }
        p.standardOutput = handle
        p.standardError = handle
        p.standardInput = FileHandle.nullDevice
        let done = ExitFlag()
        let exited = AsyncStream<Void> { c in p.terminationHandler = { _ in done.set(); c.yield(); c.finish() } }
        do { try p.run() } catch {
            try? handle.close()
            return Result(status: -1, timedOut: false, output: error.localizedDescription)
        }
        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask { for await _ in exited { break }; return false }
            group.addTask { try? await Task.sleep(for: timeout); return true }
            let first = await group.next() ?? false
            if first, !done.value { p.terminate() }
            group.cancelAll()
            return first
        }
        if timedOut {
            // Give it five seconds to stop on SIGTERM, then make sure it does.
            // (The termination handler, not isRunning: isRunning can lag behind the exit.)
            for _ in 0..<50 where !done.value { try? await Task.sleep(for: .milliseconds(100)) }
            if !done.value { kill(p.processIdentifier, SIGKILL) }
            p.waitUntilExit()
        }
        try? handle.close()
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return Result(status: p.terminationStatus, timedOut: timedOut, output: text)
    }
}

nonisolated private final class ExitFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = false
    var value: Bool { lock.withLock { _value } }
    func set() { lock.withLock { _value = true } }
}

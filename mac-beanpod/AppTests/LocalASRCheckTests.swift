import Foundation
import Testing
@testable import RevivePodApp

/// #271: Settings says which of the two local-transcription pieces is missing, and only that one.
/// Every case runs on temporary folders; nothing here installs, downloads or touches the real model.
struct LocalASRCheckTests {
    /// Small stand-ins for the two model files; the real list is checked in `usesTheProjectManifest`.
    private let files = [
        ModelFile(name: "mmproj.gguf", repo: "r", revision: "v", size: 10, sha256: ""),
        ModelFile(name: "model.gguf", repo: "r", revision: "v", size: 20, sha256: ""),
    ]

    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("asr-check-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A sparse file of exactly `size` bytes.
    private func put(_ name: String, size: Int64, in folder: URL) throws {
        let url = folder.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: UInt64(size))
        try h.close()
    }

    private func fakeServer(executable: Bool = true) throws -> URL {
        let url = try tempDir().appendingPathComponent("llama-server")
        FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
        return url
    }

    private func fullModel() throws -> URL {
        let dir = try tempDir()
        for f in files { try put(f.name, size: f.size, in: dir) }
        return dir
    }

    // MARK: A1: the four combinations, plus one file short

    @Test func modelPresentServerMissingAsksOnlyForTheProgram() throws {
        let check = LocalASRCheck.inspect(custom: "", folders: [try fullModel()], files: files, defaultServer: nil)
        #expect(check.modelReady && !check.serverReady && !check.ready)
        #expect(check.next == .installServer)
    }

    @Test func serverPresentModelMissingAsksOnlyForTheModel() throws {
        let check = LocalASRCheck.inspect(custom: "", folders: [try tempDir()], files: files, defaultServer: try fakeServer())
        #expect(check.serverReady && !check.modelReady)
        #expect(check.model == .missing)
        #expect(check.next == .downloadModel)
    }

    @Test func bothMissing() throws {
        let check = LocalASRCheck.inspect(custom: "", folders: [try tempDir()], files: files, defaultServer: nil)
        #expect(check.next == .installServerAndDownloadModel)
    }

    @Test func bothPresentIsReadyToTry() throws {
        let server = try fakeServer()
        let check = LocalASRCheck.inspect(custom: "", folders: [try fullModel()], files: files, defaultServer: server)
        #expect(check.ready && check.next == .ready)
        #expect(check.server == .found(server, borrowed: false))
    }

    @Test func oneModelFileShortNamesOnlyThatFile() throws {
        let dir = try tempDir()
        try put(files[0].name, size: files[0].size, in: dir)
        let check = LocalASRCheck.inspect(custom: "", folders: [dir], files: files, defaultServer: try fakeServer())
        #expect(check.model == .incomplete(missing: [files[1].name]))
        #expect(check.next == .downloadModel)
        let noServer = LocalASRCheck.inspect(custom: "", folders: [dir], files: files, defaultServer: nil)
        #expect(noServer.next == .installServerAndDownloadModel)
    }

    /// A half-downloaded `.part` is not a model file: it stays "missing" so the paused job resumes it.
    @Test func partialDownloadIsNotCountedAsPresent() throws {
        let dir = try tempDir()
        try put(files[1].name + ".part", size: 5, in: dir)
        #expect(LocalASRCheck.inspectModel(folders: [dir], files: files) == .missing)
    }

    // MARK: A2: sizes from the list; never called damaged

    @Test func sizeMismatchIsNotReadyAndNotCalledDamaged() throws {
        let dir = try tempDir()
        try put(files[0].name, size: files[0].size, in: dir)
        try put(files[1].name, size: files[1].size - 1, in: dir)
        let check = LocalASRCheck.inspect(custom: "", folders: [dir], files: files, defaultServer: try fakeServer())
        #expect(check.model == .sizeMismatch(dir, names: [files[1].name]))
        #expect(!check.ready && check.next == .checkModelFiles)
        for text in [check.headline, check.shortReason, check.detail] {
            #expect(!text.contains("损坏") && !text.localizedCaseInsensitiveContains("corrupt") && !text.localizedCaseInsensitiveContains("damaged"))
        }
    }

    /// Older setups link the model files in from elsewhere: the size that counts is the target's,
    /// not the link's own few bytes.
    @Test func symlinkedModelFilesAreCheckedAtTheirTarget() throws {
        let real = try fullModel(), linked = try tempDir()
        for f in files {
            try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent(f.name),
                                                       withDestinationURL: real.appendingPathComponent(f.name))
        }
        #expect(LocalASRCheck.inspectModel(folders: [linked], files: files) == .ready(linked, borrowed: false))
    }

    @Test func symlinkChainToAWrongSizeIsNotReady() throws {
        let real = try tempDir(), hop = try tempDir(), linked = try tempDir()
        try put(files[0].name, size: files[0].size, in: real)
        try put(files[1].name, size: files[1].size + 1, in: real)
        for f in files {
            try FileManager.default.createSymbolicLink(at: hop.appendingPathComponent(f.name), withDestinationURL: real.appendingPathComponent(f.name))
            try FileManager.default.createSymbolicLink(at: linked.appendingPathComponent(f.name), withDestinationURL: hop.appendingPathComponent(f.name))
        }
        #expect(LocalASRCheck.inspectModel(folders: [linked], files: files) == .sizeMismatch(linked, names: [files[1].name]))
    }

    /// A link to a folder (or a folder with the model's name) is not a model file.
    @Test func symlinkToAFolderIsNotAModelFile() throws {
        let dir = try tempDir()
        try put(files[0].name, size: files[0].size, in: dir)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(files[1].name), withDestinationURL: try tempDir())
        #expect(LocalASRCheck.inspectModel(folders: [dir], files: files) == .sizeMismatch(dir, names: [files[1].name]))
    }

    /// A dangling link is a missing file, as for QwenASR.
    @Test func danglingSymlinkCountsAsMissing() throws {
        let dir = try tempDir()
        try put(files[0].name, size: files[0].size, in: dir)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent(files[1].name),
                                                   withDestinationURL: dir.appendingPathComponent("gone.gguf"))
        #expect(LocalASRCheck.inspectModel(folders: [dir], files: files) == .incomplete(missing: [files[1].name]))
    }

    @Test func usesTheProjectManifest() throws {
        let dir = try tempDir()
        for f in BeanStore.asrFiles { try put(f.name, size: f.size, in: dir) }
        #expect(LocalASRCheck.inspectModel(folders: [dir], files: BeanStore.asrFiles) == .ready(dir, borrowed: false))
        #expect(Set(BeanStore.asrFiles.map(\.name)) == [QwenASR.modelName, QwenASR.projectorName])
    }

    // MARK: A2: borrowed copies stay usable

    @Test func borrowedModelFolderIsUsedWhenOursIsEmpty() throws {
        let theirs = try fullModel()
        #expect(LocalASRCheck.inspectModel(folders: [try tempDir(), theirs], files: files) == .ready(theirs, borrowed: true))
    }

    /// Same order as `QwenASR.locateModel`: a complete borrowed folder wins over our partial one.
    @Test func completeBorrowedFolderWinsOverOurPartialOne() throws {
        let ours = try tempDir()
        try put(files[0].name, size: files[0].size, in: ours)
        let theirs = try fullModel()
        #expect(LocalASRCheck.inspectModel(folders: [ours, theirs], files: files) == .ready(theirs, borrowed: true))
    }

    // MARK: A5: the user's own location

    @Test func brokenCustomPathFallsBackAndSaysSo() throws {
        let fallback = try fakeServer()
        let check = LocalASRCheck.inspect(custom: "/nonexistent/llama-server", folders: [try fullModel()], files: files, defaultServer: fallback)
        #expect(check.server == .found(fallback, borrowed: false))
        #expect(check.customIgnored == "/nonexistent/llama-server")
        #expect(check.ready)
    }

    @Test func brokenCustomPathWithoutFallbackGoesBackToDiagnosis() throws {
        let check = LocalASRCheck.inspect(custom: "/nonexistent/llama-server", folders: [try fullModel()], files: files, defaultServer: nil)
        #expect(check.server == .customInvalid("/nonexistent/llama-server"))
        #expect(check.next == .fixCustomPath && !check.ready)
    }

    @Test func nonExecutableCustomFileIsNotAProgram() throws {
        let plain = try fakeServer(executable: false)
        let check = LocalASRCheck.inspect(custom: plain.path, folders: [try fullModel()], files: files, defaultServer: nil)
        #expect(check.server == .customInvalid(plain.path))
    }

    /// QwenASR would pick a folder before Homebrew's copy and fail to start, so never call it ready.
    @Test func customFolderIsNeverReady() throws {
        let folder = try tempDir()
        let check = LocalASRCheck.inspect(custom: folder.path, folders: [try fullModel()], files: files, defaultServer: try fakeServer())
        #expect(check.server == .customIsFolder(folder.path))
        #expect(!check.ready && check.next == .fixCustomPath)
    }

    @Test func blankCustomPathMeansSearchAutomatically() throws {
        let fallback = try fakeServer()
        let check = LocalASRCheck.inspect(custom: "  ", folders: [try fullModel()], files: files, defaultServer: fallback)
        #expect(check.server == .found(fallback, borrowed: false) && check.customIgnored == nil)
    }

    @Test func workingCustomPathIsUsed() throws {
        let mine = try fakeServer()
        let check = LocalASRCheck.inspect(custom: mine.path, folders: [try fullModel()], files: files, defaultServer: try fakeServer())
        #expect(check.server == .found(mine, borrowed: false))
        #expect(check.customIgnored == nil)
    }

    // MARK: A3: looking changes nothing

    @Test func inspectingLeavesFilesAlone() throws {
        let ours = try tempDir()
        try put(files[0].name, size: files[0].size, in: ours)
        try put(files[1].name + ".part", size: 3, in: ours)
        let before = try FileManager.default.contentsOfDirectory(atPath: ours.path).sorted()
        _ = LocalASRCheck.inspect(custom: "", folders: [ours, ours.appendingPathComponent("missing")], files: files, defaultServer: nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ours.path).sorted() == before)
        #expect(!FileManager.default.fileExists(atPath: ours.appendingPathComponent("missing").path))
    }

    // MARK: A5: installs end, one way or the other

    @Test func boundedProcessReportsSuccessAndFailure() async {
        #expect(await BoundedProcess.run(URL(fileURLWithPath: "/usr/bin/true"), [], timeout: .seconds(10)).ok)
        let failed = await BoundedProcess.run(URL(fileURLWithPath: "/usr/bin/false"), [], timeout: .seconds(10))
        #expect(!failed.ok && !failed.timedOut && failed.status != 0)
    }

    @Test func boundedProcessStopsAtTheTimeout() async {
        let start = Date()
        let r = await BoundedProcess.run(URL(fileURLWithPath: "/bin/sleep"), ["30"], timeout: .milliseconds(300))
        #expect(r.timedOut && !r.ok)
        #expect(Date().timeIntervalSince(start) < 10)
    }

    /// Arguments go to the program as they are; nothing is read by a shell.
    @Test func boundedProcessPassesArgumentsLiterally() async {
        let r = await BoundedProcess.run(URL(fileURLWithPath: "/bin/echo"), ["$(whoami); echo hi"], timeout: .seconds(10))
        #expect(r.ok && r.output == "$(whoami); echo hi\n")
    }

    @Test func missingProgramFailsWithoutHanging() async {
        let r = await BoundedProcess.run(URL(fileURLWithPath: "/nonexistent/brew"), ["install", "llama.cpp"], timeout: .seconds(10))
        #expect(!r.ok && !r.timedOut)
    }
}
